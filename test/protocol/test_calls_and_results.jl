# What reaches a tool, and what reaches the client: required arguments, the result of a
# task that runs long, text that is not UTF-8, and printing on a stdio server.
# No `using` here by convention: runtests.jl provides the imports.

@testset "A call that leaves out a required argument" begin
    ran = String[]
    tool(name; kw...) = MCPTool(; name = name, description = "d",
        handler = args -> (push!(ran, name); "ran"), kw...)
    param(name; kw...) = ToolParameter(; name = name, description = "d", type = "string", kw...)
    server = mcp_server(name = "args", version = "1", tools = [
        tool("simple"; parameters = [param("path"; required = true), param("why")], task_support = :optional),
        tool("defaulted"; parameters = [param("path"; required = true, default = "/tmp")]),
        tool("two"; parameters = [param("a"; required = true), param("b"; required = true)]),
        tool("schema"; input_schema = Dict{String,Any}("type" => "object", "required" => ["id"],
            "properties" => Dict("id" => Dict("type" => "string")))),
        tool("tuple"; input_schema = Dict{String,Any}("type" => "object", "required" => ("id",)))])
    state = ServerState()
    ask(method, params; modern = false) = JSON.parse(process_message(server, modern ? ServerState() : state,
        JSON.json(Dict("jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => !modern ? params :
            merge(Dict{String,Any}(params), Dict{String,Any}("_meta" => Dict(
                "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities" => Dict())))))))
    ask("initialize", Dict("protocolVersion" => "2025-11-25", "capabilities" => Dict(),
                           "clientInfo" => Dict("name" => "t", "version" => "1")))

    for modern in (false, true)
        call(name, args) = ask("tools/call", Dict("name" => name, "arguments" => args); modern).result
        empty!(ran)
        for (name, args, says) in (("simple", Dict(), "path"), ("simple", Dict("pth" => "x"), "path"),
                                   ("two", Dict("a" => "x"), "argument: b"), ("two", Dict(), "a, b"),
                                   ("schema", Dict("other" => 1), "id"), ("tuple", Dict(), "id"))
            r = call(name, args)
            @test r.isError
            @test occursin("Missing required", r.content[1].text) && occursin(says, r.content[1].text)
        end
        @test isempty(ran)
        for (name, args) in (("simple", Dict("path" => "x")), ("defaulted", Dict()),
                             ("two", Dict("a" => "x", "b" => "y")), ("schema", Dict("id" => "x")))
            @test !call(name, args).isError
        end
        @test ran == ["simple", "defaulted", "two", "schema"]
    end

    # As a background task it fails, with the same text
    empty!(ran)
    id = ask("tools/call", Dict("name" => "simple", "arguments" => Dict(), "task" => Dict())).result.task.taskId
    @test timedwait(() -> ask("tasks/get", Dict("taskId" => id)).result.status == "failed", 10.0; pollint = 0.05) === :ok
    @test isempty(ran)
end

@testset "A failing call is a result the model reads" begin
    got = Ref{Any}()
    tool(name; kw...) = MCPTool(; name = name, description = "d",
        handler = args -> (got[] = args; "ran"), kw...)
    param(name, type; kw...) = ToolParameter(; name = name, description = "d", type = type, kw...)
    kinds = ("string", "number", "integer", "boolean", "array", "object")
    server = mcp_server(name = "types", version = "1", tools = [
        tool("all"; parameters = [param(k, k) for k in kinds]),
        tool("needed"; parameters = [param("a", "string"; required = true), param("n", "integer"; required = true)]),
        tool("odd"; parameters = [param("f", "float"), param("d", "string"; default = 5),
                                  param("z", "integer"; default = 0)]),
        tool("twice"; parameters = [param("n", "string"), param("n", "integer")]),
        tool("named"; input_schema = Dict{String,Any}("type" => "object",
            "properties" => (n = (type = "integer",), m = (type = Set(["integer", "null"]),)))),
        tool("schema"; input_schema = Dict{String,Any}("type" => "object", "required" => ["id"], "properties" => Dict(
            "id" => Dict("type" => "integer"), "either" => Dict("type" => ["number", "string"]),
            "nullable" => Dict("type" => ["string", "null"]), "any" => Dict("description" => "d"), "odd" => true))),
        tool("symbols"; input_schema = Dict{String,Any}("type" => "object",
            "properties" => Dict(:n => Dict(:type => :integer)))),
        tool("set"; input_schema = Dict{String,Any}("type" => "object", "required" => Set(["id"]),
            "properties" => Dict("id" => Dict("type" => "integer")))),
        MCPTool(name = "nan", description = "d", parameters = [], handler = args -> CallToolResult(
            content = Dict{String,Any}[], structured_content = Dict("mean" => NaN))),
        MCPTool(name = "throws", description = "d", parameters = [], handler = args -> error("boom")),
        MCPTool(name = "bug", description = "d", parameters = [], handler = args -> sqrt("secret")),
        MCPTool(name = "wrong", description = "d", parameters = [], return_type = ImageContent, handler = args -> "text")])
    ask(name, args; modern) = JSON.parse(process_message(server, ServerState(), """{"jsonrpc":"2.0","id":1,\
        "method":"tools/call","params":{"name":"$name","arguments":$args$(!modern ? "" : ""","_meta":{\
        "io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}""")}}"""))

    for modern in (false, true)
        call(name, args) = ask(name, args; modern).result
        # Each kind of value against each declared type
        values = ("string" => "\"5\"", "number" => "1.5", "integer" => "10.0", "integer" => "7",
                  "integer" => "123456789012345678901234567890", "boolean" => "true", "array" => "[1]", "object" => "{}")
        for (given, text) in values, declared in kinds
            r = call("all", """{"$declared":$text}""")
            fits = given == declared || (given == "integer" && declared == "number")
            @test r.isError == !fits
            fits || @test r.content[1].text == "Argument `$declared` must be of type $declared, got $given"
        end
        # A null: let through unless the argument is required
        @test !call("all", """{"string":null}""").isError && got[]["string"] === nothing
        @test call("needed", """{"a":null,"n":1}""").content[1].text == "Argument `a` must be of type string, got null"
        # All that is wrong is said at once, and the handler does not run
        got[] = :not_run
        @test call("needed", """{"n":"x"}""").content[1].text ==
              "Missing required argument: a\nArgument `n` must be of type integer, got string"
        @test got[] === :not_run
        # A type JSON Schema does not have is not compared, nor an author's own default
        @test !call("odd", """{"f":"x"}""").isError
        @test got[]["d"] == 5
        @test call("odd", """{"d":5}""").isError
        @test call("odd", """{"z":false}""").isError   # equal to the default for Julia
        # Of two parameters with one name the last is the one tools/list shows
        @test !call("twice", """{"n":7}""").isError
        @test call("twice", """{"n":"7"}""").isError
        @test call("named", """{"n":"1"}""").isError && call("named", """{"m":"1"}""").isError
        @test !call("named", """{"n":1,"m":null}""").isError

        @test !call("schema", """{"id":1,"either":"x","nullable":null,"any":[1],"odd":2,"more":3}""").isError
        @test !call("schema", """{"id":1,"either":2}""").isError
        @test call("schema", """{"id":1,"either":true}""").content[1].text ==
              "Argument `either` must be of type number or string, got boolean"
        @test call("schema", """{"id":"1"}""").isError
        @test call("symbols", """{"n":"1"}""").isError
        @test call("set", "{}").content[1].text == "Missing required argument: id"

        # A handler that throws, and one whose value does not fit its return_type
        thrown = ask("throws", "{}"; modern)
        @test !haskey(thrown, "error") && thrown.result.isError
        @test occursin("boom", thrown.result.content[1].text)
        bug = call("bug", "{}")
        @test bug.isError && bug.content[1].text == "Tool execution failed: MethodError"
        @test call("wrong", "{}").isError
        # Structured content that JSON cannot hold
        nan = ask("nan", "{}"; modern)
        @test !haskey(nan, "error") && nan.result.isError
        @test occursin("NaN", nan.result.content[1].text) && !haskey(nan.result, "structuredContent")
        # The request log still says that the call failed
        for (name, ok) in (("throws", false), ("all", true), ("none", false))
            logs, _ = Test.collect_test_logs(() -> ask(name, "{}"; modern); min_level = Logging.Debug)
            @test only(l for l in logs if l.message == "request completed").kwargs[:ok] == ok
        end
        # A tool that does not exist stays a protocol error
        @test haskey(ask("none", "{}"; modern), "error")
    end
end

@testset "A task that runs longer than its ttl" begin
    MCP = ModelContextProtocol
    store = TaskStore()
    for (era, requested) in ((:legacy, 300), (:ext, 300))
        record = create_task!(store, "tools/call"; requested_ttl_ms = requested, era = era)
        sleep(0.5)
        @test finish_task!(store, record, CallToolResult(content = Dict{String,Any}[], is_error = false))
        # The result is there for the ttl granted, counted from now
        kept = get_task(store, record.task_id, nothing; era = era)
        @test kept !== nothing && kept.status == "completed"
        @test record.ttl_ms >= 500 + requested
        sleep(0.5)
        @test get_task(store, record.task_id, nothing; era = era) === nothing
    end

    # On the wire: a client that polls gets the result
    question = Ref{Any}(nothing)
    long = MCPTool(name = "long", description = "d", parameters = ToolParameter[], task_support = :required,
        handler = (args, ctx) -> (task_detach(ctx; ttl_ms = 600); sleep(1.0); "the result"))
    asks = MCPTool(name = "asks", description = "d", parameters = ToolParameter[], task_support = :required,
        handler = (args, ctx) -> begin
            task_detach(ctx; ttl_ms = 600)
            sleep(1.0)
            question[] = task_await_input(ctx, elicit_request("ok?"))
            "answered"
        end)
    out = Base.BufferStream()
    server = mcp_server(name = "long", version = "1", tools = [long, asks])
    server.transport = StdioTransport(input = IOBuffer(), output = out)
    ask(id, method, params) = process_message(server, ServerState(), JSON.json(Dict("jsonrpc" => "2.0",
        "id" => id, "method" => method, "params" => merge(Dict{String,Any}(params), Dict{String,Any}("_meta" => Dict(
            "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities" => Dict("elicitation" => Dict(),
                "extensions" => Dict("io.modelcontextprotocol/tasks" => Dict()))))))))
    start(name) = (ask(1, "tools/call", Dict("name" => name, "arguments" => Dict()));
                   JSON.parse(readline(out)).result.taskId)
    get_status(id) = JSON.parse(ask(2, "tasks/get", Dict("taskId" => id)))
    id = start("long")
    final = nothing
    @test timedwait(10.0; pollint = 0.05) do
        final = get_status(id)
        haskey(final, :error) || final.result.status != "working"
    end === :ok
    @test !haskey(final, :error) && final.result.status == "completed"
    haskey(final, :error) || @test final.result.result.content[1].text == "the result"

    # A question asked late still reaches the client
    id = start("asks")
    @test timedwait(10.0; pollint = 0.05) do
        final = get_status(id)
        haskey(final, :error) || final.result.status != "working"
    end === :ok
    @test !haskey(final, :error) && final.result.status == "input_required"
    haskey(final, :error) || ask(3, "tasks/cancel", Dict("taskId" => id))
end

@testset "A task that ended while nobody asked" begin
    # Cancelled, or expired while it waited for its client: kept for the granted time too
    store = ModelContextProtocol.TaskStore()
    for era in (:legacy, :ext)
        record = create_task!(store, "tools/call"; requested_ttl_ms = 200, era = era)
        sleep(0.3)
        @test cancel_task!(store, record)
        kept = get_task(store, record.task_id, nothing; era = era)
        @test kept !== nothing && kept.status == "cancelled"
    end
    record = create_task!(store, "tools/call"; requested_ttl_ms = 200, era = :ext)
    lock(() -> (record.status = "input_required"), store.lock)
    sleep(0.3)
    for _ in 1:2
        kept = get_task(store, record.task_id, nothing; era = :ext)
        @test kept !== nothing && kept.status == "failed"
    end
end

@testset "A task's result needs the scopes its tool needs" begin
    tool = MCPTool(name = "guarded", description = "d", parameters = ToolParameter[],
        task_support = :optional, required_scopes = ["admin"], handler = _ -> "guarded-result")
    server = mcp_server(name = "s", version = "1", tools = [tool])
    server.transport = StdioTransport(input = IOBuffer(), output = IOBuffer())
    state = ServerState(); state.protocol_version = "2025-11-25"; state.initialized = true
    user(scopes) = AuthenticatedUser(subject = "ann", provider = "p", scopes = scopes)
    call(method, params, scopes) = JSON.parse(process_message(server, state, JSON.json(Dict("jsonrpc" => "2.0",
        "id" => 1, "method" => method, "params" => params)); authenticated_user = user(scopes)))
    made = call("tools/call", Dict("name" => "guarded", "arguments" => Dict(), "task" => Dict()), ["admin"])
    id = made.result.task.taskId
    @test timedwait(() -> call("tasks/get", Dict("taskId" => id), ["admin"]).result.status == "completed",
                    10.0; pollint = 0.05) === :ok
    for method in ("tasks/get", "tasks/result", "tasks/cancel")
        @test haskey(call(method, Dict("taskId" => id), String[]), :error)
    end
    @test call("tasks/result", Dict("taskId" => id), ["admin"]).result.content[1].text == "guarded-result"
end

@testset "More progress than a reply stream holds" begin
    cap = ModelContextProtocol.NOTIFICATION_QUEUE_SOFTCAP
    transport = HttpTransport(port = 0)
    channel = Channel{Tuple{Symbol,String}}(Inf)
    transport.response_channels["r"] = channel
    for i in 1:cap+5
        @test ModelContextProtocol.deliver_log_notification(transport, "r", "step $i"; drop_oldest = true)
    end
    # A log record is not worth an older message
    @test !ModelContextProtocol.deliver_log_notification(transport, "r", "log")
    waiting = [take!(channel)[2] for _ in 1:Base.n_avail(channel)]
    @test length(waiting) == cap
    @test first(waiting) == "step 6" && last(waiting) == "step $(cap + 5)"
end

@testset "Text that is not UTF-8" begin
    latin1 = String(UInt8[0x63, 0x61, 0x66, 0xe9])
    server = mcp_server(name = "latin", version = "1",
        tools = [MCPTool(name = "file", description = "d", parameters = ToolParameter[], handler = _ -> latin1)],
        resources = [MCPResource(uri = "l://1", name = "r", description = "d", mime_type = "text/plain",
                                 data_provider = () -> latin1)])
    for (method, params) in (("tools/call", Dict("name" => "file", "arguments" => Dict())),
                             ("resources/read", Dict("uri" => "l://1")))
        reply = process_message(server, ServerState(), JSON.json(Dict("jsonrpc" => "2.0", "id" => 1,
            "method" => method, "params" => params)))
        @test isvalid(reply)
        @test occursin("caf\ufffd", reply)
        @test haskey(JSON.parse(reply), :result)
    end
    pushed = ModelContextProtocol.subscription_notification("notifications/tasks", Dict("text" => latin1), 1)
    @test isvalid(pushed) && occursin("caf\ufffd", pushed)
    log = IOBuffer()
    with_logger(() -> (@warn "x $latin1"), MCPLogger(log))
    @test isvalid(String(take!(log)))
    @test ModelContextProtocol.valid_utf8("naïve 😀") == "naïve 😀"
end

@testset "What a stdio server's tools print" begin
    script = """
        using ModelContextProtocol
        tool(name, f) = MCPTool(name = name, description = "d", parameters = ToolParameter[], handler = f)
        start!(mcp_server(name = "p", tools = [
            tool("prints", _ -> (println("loading data..."); "one")),
            tool("subprocess", _ -> (run(`\$(Base.julia_cmd()) --startup-file=no -e 'print("from-subprocess")'`); "two"))]))
        println("after the server")
        """
    messages = join((JSON.json(Dict("jsonrpc" => "2.0", "id" => i, "method" => m, "params" => p)) for (i, m, p) in (
        (1, "initialize", Dict("protocolVersion" => "2025-11-25", "capabilities" => Dict(),
                               "clientInfo" => Dict("name" => "t", "version" => "1"))),
        (2, "tools/call", Dict("name" => "prints", "arguments" => Dict())),
        (3, "tools/call", Dict("name" => "subprocess", "arguments" => Dict())))), "\n") * "\n"
    for color in ("yes", "no")   # Julia wraps the stream it prints to in one of the two
        command = `$(Base.julia_cmd()) --startup-file=no --color=$color --project=$(Base.active_project()) -e $script`
        out, errors = IOBuffer(), IOBuffer()
        process = run(pipeline(ignorestatus(command); stdin = IOBuffer(messages), stdout = out, stderr = errors))
        written, printed = split(String(take!(out)), '\n'; keepempty = false), String(take!(errors))
        success(process) || println(stderr, "the server exited with ", process.exitcode, ":\n", printed)
        @test success(process)
        @test length(written) == 4
        @test [JSON.parse(line).id for line in written[1:3]] == [1, 2, 3]
        @test [JSON.parse(line).result.content[1].text for line in written[2:3]] == ["one", "two"]
        # Standard output is the program's again once the server has stopped
        @test written[4] == "after the server"
        @test occursin("loading data...", printed) && occursin("from-subprocess", printed)
    end
end
