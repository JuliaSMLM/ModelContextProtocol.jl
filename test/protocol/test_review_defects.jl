# Defects found by a whole-package review of 0.7.0, each with the test that fails
# without its fix.

# A caller's own struct, as a sampling message
struct _ReviewMessage
    role::String
    content::Dict{String,Any}
end

# A struct that cannot be written as JSON, and one that is not an object schema
struct _ReviewUnwritable
    x::Float64
end
struct _ReviewNotASchema
    x::Int
end

# Other kinds of value a caller may define: an enum, a type written as a string, a
# type with no fields, a struct holding an integer beyond Int64, and a struct used
# as a schema's `properties`
@enum _ReviewPriority _review_low _review_high
struct _ReviewTag
    name::String
end
Base.string(t::_ReviewTag) = t.name
ModelContextProtocol.StructTypes.StructType(::Type{_ReviewTag}) = ModelContextProtocol.StructTypes.StringType()
struct _ReviewEmpty end
struct _ReviewWide
    n::Int128
end
struct _ReviewProperties
    name::NamedTuple
end

# An exception that cannot be shown
struct _ReviewUnshowable <: Exception end
Base.show(::IO, ::_ReviewUnshowable) = throw(_ReviewUnshowable())

@testset "Review defects (0.7.0)" begin

    @testset "JSON text that names a file is parsed as text" begin
        mktempdir() do dir
            # A file holding a valid request, and one holding text that is not JSON
            request_file = joinpath(dir, "r.json")
            write(request_file, """{"jsonrpc":"2.0","id":7,"method":"ping"}""")
            secret_file = joinpath(dir, "s.txt")
            write(secret_file, "review-secret-4711")

            # The helper every parse goes through reads the text, not the file
            @test_throws Exception ModelContextProtocol.read_json(request_file)
            @test_throws Exception ModelContextProtocol.read_json(request_file, Dict{String,Any})
            @test ModelContextProtocol.read_json("""{"a":1}""").a == 1
            @test ModelContextProtocol.read_json(codeunits("""{"a":1}"""), Dict{String,Any})["a"] == 1

            # A message that is a file's path is a parse error, and the answer
            # holds nothing of the file
            for path in (request_file, secret_file)
                parsed = ModelContextProtocol.parse_message(path)
                @test parsed isa JSONRPCError
                @test parsed.error.code == -32700
                @test !occursin("review-secret", parsed.error.message)
                @test !occursin(dir, parsed.error.message)
            end

            server = mcp_server(name = "file-read", version = "0.0.1")
            state = ServerState()
            for path in (request_file, secret_file)
                reply = process_message(server, state, path)
                @test occursin("-32700", reply)
                @test !occursin("review-secret", reply)
                @test !occursin("\"result\"", reply)   # the request in the file did not run
            end
        end
        # No source line parses a string with JSON3 directly
        src = joinpath(dirname(dirname(pathof(ModelContextProtocol))), "src")
        offenders = String[]
        for (root, _, files) in walkdir(src), f in files
            endswith(f, ".jl") || continue
            path = joinpath(root, f)
            endswith(path, joinpath("utils", "json.jl")) && continue
            occursin(r"JSON3\.read!?\(", read(path, String)) && push!(offenders, relpath(path, src))
        end
        @test isempty(offenders)
    end

    @testset "A prompt template is filled in one pass" begin
        fill = ModelContextProtocol.process_template
        # Plain placeholders, unknown ones kept
        @test fill("Hello {name}, {other}", Dict("name" => "Ada")) == "Hello Ada, {other}"
        # A conditional block is kept or dropped by whether its argument was given
        @test fill("A{?x? [{x}]}B", Dict("x" => "1")) == "A [1]B"
        @test fill("A{?x? [{x}]}B", Dict{String,String}()) == "AB"
        # Nested blocks
        @test fill("{?a?a={a}{?b?, b={b}}}", Dict("a" => "1", "b" => "2")) == "a=1, b=2"
        @test fill("{?a?a={a}{?b?, b={b}}}", Dict("a" => "1")) == "a=1"
        # Text outside ASCII inside a block
        @test fill("{?name?Café {name}} ok", Dict("name" => "Zoë")) == "Café Zoë ok"
        @test fill("naïve {?x?→ {x} ←}", Dict("x" => "é")) == "naïve → é ←"
        # A value is copied, never read as template text: one that holds its own
        # block used to loop forever
        loop = "{?x?Good {x}}"
        result = fill("Hello {?x?Good {x}} end", Dict("x" => loop))
        @test result == "Hello Good $loop end"
        @test fill("{a}", Dict("a" => "{b}", "b" => "leak")) == "{b}"
        @test fill("{?a?{a}}", Dict("a" => "{?b?x}", "b" => "1")) == "{?b?x}"
        # A placeholder's name is read from the template and looked up: an empty
        # name, a name that holds a closing brace, and many arguments
        @test fill("{}", Dict("" => "empty")) == "empty"
        @test fill("{a}b} and {a}", Dict("a}b" => "long", "a" => "short")) == "long and short"
        many = Dict("n$i" => "v$i" for i in 1:50_000)
        template = repeat("{n7} {none} ", 2_000)
        elapsed = @elapsed filled = fill(template, many)
        @test filled == repeat("v7 {none} ", 2_000)
        @test elapsed < 5   # trying every argument at every brace is 200 million comparisons here
        # An unfinished block is ordinary text
        @test fill("{?x no end", Dict("x" => "1")) == "{?x no end"
        @test fill("{?x?open {x}", Dict("x" => "1")) == "{?x?open 1"

        # Through prompts/get, within a time limit
        prompt = MCPPrompt(
            name = "loop-prompt", description = "d",
            arguments = [PromptArgument(name = "x", description = "x")],
            messages = [PromptMessage(content = TextContent(text = "Hello {?x?Good {x}} end"))])
        server = Server(ServerConfig(name = "test"))
        register!(server, prompt)
        ctx = RequestContext(server = server, request_id = 1)
        task = Threads.@spawn handle_get_prompt(ctx, GetPromptParams(name = "loop-prompt", arguments = Dict("x" => loop)))
        @test timedwait(() -> istaskdone(task), 20.0) == :ok
        if istaskdone(task)
            @test fetch(task).response.result["messages"][1]["content"]["text"] == "Hello Good $loop end"
        end
    end

    @testset "An input request takes what 0.7.0 took" begin
        # A form schema written as a NamedTuple
        schema = (type = "object", properties = (name = (type = "string",),), required = ["name"])
        r = elicit_request("Who?"; requested_schema = schema)
        @test r.method == "elicitation/create"
        frozen = ModelContextProtocol._frozen_input_request(r)
        @test frozen.params["requestedSchema"]["type"] == "object"
        @test frozen.params["requestedSchema"]["properties"]["name"]["type"] == "string"
        @test JSON3.read(JSON3.write(frozen.params)).requestedSchema.required[1] == "name"
        # Still an object schema, whatever it is written as
        @test_throws ArgumentError elicit_request("Who?"; requested_schema = (type = "string",))
        @test_throws ArgumentError elicit_request("Who?"; requested_schema = (type = "object", properties = 3))
        @test_throws ArgumentError elicit_request("Who?"; requested_schema = _ReviewNotASchema(1))

        # A sampling message that is the caller's own struct
        msg = _ReviewMessage("user", Dict{String,Any}("type" => "text", "text" => "hi"))
        s = sampling_request(Dict("messages" => [msg], "maxTokens" => 5))
        ir = ModelContextProtocol.frozen_input_required(InputRequired(Dict("k" => s)))
        params = ir.requests["k"].params
        sent() = JSON3.read(codeunits(JSON3.write(params)))
        @test sent().messages[1].role == "user"
        @test sent().messages[1].content.text == "hi"
        # fixed when the request is handed over: a later change to the struct is not sent
        msg.content["text"] = "changed"
        @test sent().messages[1].content.text == "hi"
        msg.content["text"] = "hi"

        # The other kinds of value a caller defines are sent as 0.7.0 sent them
        kinds = sampling_request(Dict("messages" => Any[], "maxTokens" => 5, "metadata" => Dict(
            "priority" => _review_high, "tag" => _ReviewTag("ok"), "empty" => _ReviewEmpty(),
            "wide" => _ReviewWide(Int128(2)^70 + 1))))
        kinds_json = JSON3.write(ModelContextProtocol._frozen_input_request(kinds).params)
        @test kinds_json == JSON3.write(kinds.params)   # the text 0.7.0 wrote for the same values
        @test occursin("\"priority\":\"_review_high\"", kinds_json)
        @test occursin("\"tag\":\"ok\"", kinds_json)
        @test occursin("1180591620717411303425", kinds_json)   # exact, not a rounded float

        # So are values of Base types that 0.7.0 wrote as JSON
        base_kinds = sampling_request(Dict("messages" => Any[], "maxTokens" => 5, "metadata" => Dict(
            "pair" => ("a" => 1), "version" => v"1.2.3", "matrix" => [1 2; 3 4], "ratio" => 3//4)))
        base_json = JSON3.write(ModelContextProtocol._frozen_input_request(base_kinds).params)
        @test base_json == JSON3.write(base_kinds.params)
        @test occursin("\"version\":\"1.2.3\"", base_json)
        # A matrix is fixed like anything else: a later change is not sent
        grid = [1 2; 3 4]
        fixed = ModelContextProtocol._frozen_input_request(
            sampling_request(Dict{String,Any}("messages" => Any[], "grid" => grid)))
        grid[1, 1] = 99
        @test !occursin("99", JSON3.write(fixed.params))

        # A dictionary schema whose properties are a struct is an object schema too
        by_struct = elicit_request("Who?"; requested_schema = Dict{String,Any}(
            "type" => "object", "properties" => _ReviewProperties((type = "string",))))
        @test JSON3.read(codeunits(JSON3.write(ModelContextProtocol._frozen_input_request(by_struct).params))
                        ).requestedSchema.properties.name.type == "string"
        @test_throws ArgumentError elicit_request("Who?"; requested_schema = Dict{String,Any}(
            "type" => "object", "properties" => _ReviewNotASchema[]))
        # A schema that cannot be written says so
        unwritable = try
            elicit_request("Who?"; requested_schema = (type = "object",
                properties = (n = (type = "number", default = NaN),)))
            nothing
        catch e
            e
        end
        @test unwritable isa ArgumentError
        @test occursin("cannot be written as JSON", unwritable.msg)

        # A struct that has no JSON form is refused when the request is fixed
        bad = sampling_request(Dict("messages" => [_ReviewUnwritable(NaN)], "maxTokens" => 5))
        @test_throws ArgumentError ModelContextProtocol.frozen_input_required(InputRequired(Dict("k" => bad)))

        # Through a tool call on a 2026-07-28 request
        tool = MCPTool(name = "ask", description = "ask",
            parameters = ToolParameter[],
            handler = (args, ctx) -> InputRequired(Dict(
                "name" => elicit_request("Who?"; requested_schema = schema),
                "draft" => sampling_request(Dict("messages" => [msg], "maxTokens" => 5)))))
        server = mcp_server(name = "compat", version = "0.0.1", tools = [tool])
        meta = """"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{"elicitation":{},"sampling":{}},"io.modelcontextprotocol/clientInfo":{"name":"t","version":"1"}}"""
        reply = JSON3.read(process_message(server, ServerState(),
            """{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"ask","arguments":{},$meta}}"""))
        @test !haskey(reply, :error)
        @test reply.result.resultType == "input_required"
        @test reply.result.inputRequests.name.params.requestedSchema.properties.name.type == "string"
        @test reply.result.inputRequests.draft.params.messages[1].role == "user"
    end

    @testset "tasks/list stays withheld when HTTP auth is disabled" begin
        for auth in (nothing, disable_auth())
            server = mcp_server(name = "tasks-http", version = "0.0.1")
            server.transport = auth === nothing ? HttpTransport(port = 39998) :
                HttpTransport(port = 39998, auth = auth)
            @test !ModelContextProtocol.tasks_list_offered(server)
            state = ServerState()
            init = JSON3.read(process_message(server, state,
                """{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"""))
            @test !haskey(init.result.capabilities.tasks, :list)
            listed = JSON3.read(process_message(server, state,
                """{"jsonrpc":"2.0","id":2,"method":"tasks/list","params":{}}"""))
            @test listed.error.code == -32601
        end
    end

    @testset "A tool that throws an exception that cannot be shown still gets an answer" begin
        message = ModelContextProtocol.tool_failure_message(_ReviewUnshowable())
        @test message isa String
        @test startswith(message, "Tool execution failed")
        @test ModelContextProtocol.tool_failure_message(ErrorException("boom")) ==
              "Tool execution failed: ErrorException(\"boom\")"

        tool = MCPTool(name = "ugly", description = "throws", parameters = ToolParameter[],
            handler = args -> throw(_ReviewUnshowable()), task_support = :optional)
        server = mcp_server(name = "ugly", version = "0.0.1", tools = [tool])
        state = ServerState()
        process_message(server, state,
            """{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}""")
        # An ordinary call
        plain = JSON3.read(process_message(server, state,
            """{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"ugly","arguments":{}}}"""))
        @test haskey(plain, :error) || plain.result.isError
        # A background task: it ends, it does not stay "working"
        created = JSON3.read(process_message(server, state,
            """{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"ugly","arguments":{},"task":{}}}"""))
        tid = created.result.task.taskId
        status = ""
        ended = timedwait(20.0; pollint = 0.05) do
            got = JSON3.read(process_message(server, state,
                """{"jsonrpc":"2.0","id":4,"method":"tasks/get","params":{"taskId":"$tid"}}"""))
            status = String(got.result.status)
            status != "working"
        end
        @test ended == :ok
        @test status == "failed"

        # Logging such an exception does not throw out of the catch block that logs it
        logged = IOBuffer()
        with_logger(MCPLogger(logged, Logging.Info)) do
            @error "caught" exception = _ReviewUnshowable()
        end
        @test occursin("caught", String(take!(logged)))

        # The same exception from a prompt handler, a resource and a completion
        # source: each request gets its answer
        prompt = MCPPrompt(name = "ugly-prompt", description = "throws",
            handler = (args, ctx) -> throw(_ReviewUnshowable()))
        resource = MCPResource(uri = "review://ugly", name = "ugly-resource", description = "throws",
            mime_type = "text/plain", data_provider = () -> throw(_ReviewUnshowable()))
        other = mcp_server(name = "ugly-others", version = "0.0.1", prompts = [prompt], resources = [resource])
        other_state = ServerState()
        process_message(other, other_state,
            """{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}""")
        for (id, method, params) in ((2, "prompts/get", """{"name":"ugly-prompt"}"""),
                                     (3, "resources/read", """{"uri":"review://ugly"}"""))
            reply = JSON3.read(codeunits(process_message(other, other_state,
                """{"jsonrpc":"2.0","id":$id,"method":"$method","params":$params}""")))
            @test reply.id == id
            @test reply.error.code == -32603
        end
    end
end
