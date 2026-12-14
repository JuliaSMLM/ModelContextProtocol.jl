# More defects found by a whole-package review of 0.7.0, each with the test that
# fails without its fix. Second group: tool arguments and returns, components loaded
# from a folder, and the HTTP transport's edges.

# Build a server from a folder and serve it, all inside one function call: the
# folder's handlers are defined while this function is already running
function _review_serve_folder(dir::AbstractString, messages::Vector{String})
    out = IOBuffer()
    server = mcp_server(name = "review-folder", version = "0.0.1", auto_register_dir = dir)
    start!(server; transport = StdioTransport(input = IOBuffer(join(messages, "\n") * "\n"), output = out))
    replies = Dict{Int,Any}()
    for line in split(String(take!(out)), '\n'; keepempty = false)
        msg = JSON3.read(codeunits(line))
        haskey(msg, :id) && (replies[msg.id] = msg)
    end
    return replies
end

@testset "Review defects (0.7.0), second group" begin

    legacy_call(server, state, id, name, arguments = nothing) = begin
        params = Dict{String,Any}("name" => name)
        arguments === nothing || (params["arguments"] = arguments)
        JSON3.read(codeunits(process_message(server, state, JSON3.write(Dict(
            "jsonrpc" => "2.0", "id" => id, "method" => "tools/call", "params" => params)))))
    end

    @testset "what a tool handler receives and may return" begin
        typed = MCPTool(name = "typed", description = "a handler that names its argument type",
            parameters = ToolParameter[],
            handler = function (args::Dict{String,Any})
                TextContent(text = "got $(length(args)) arguments")
            end)
        collector = MCPTool(name = "collector", description = "changes its default in place",
            parameters = [ToolParameter(name = "tags", type = "array", description = "tags",
                                        default = String[])],
            handler = args -> (push!(args["tags"], "added"); TextContent(text = string(length(args["tags"])))))
        silent = MCPTool(name = "silent", description = "returns nothing",
            parameters = ToolParameter[], handler = args -> nothing)
        absent = MCPTool(name = "absent", description = "returns missing",
            parameters = ToolParameter[], return_type = TextContent, handler = args -> missing)
        server = mcp_server(name = "tool-args", version = "0.0.1", tools = [typed, collector, silent, absent])
        state = ServerState()

        # A call with no `arguments` member reaches a handler written for Dict{String,Any}
        reply = legacy_call(server, state, 1, "typed")
        @test reply.result.content[1].text == "got 0 arguments"
        @test legacy_call(server, state, 2, "typed", Dict("a" => 1)).result.content[1].text == "got 1 arguments"

        # A default the handler changes is not changed for the next call, nor in the schema
        @test legacy_call(server, state, 3, "collector").result.content[1].text == "1"
        @test legacy_call(server, state, 4, "collector").result.content[1].text == "1"
        @test isempty(collector.parameters[1].default)
        listed = JSON3.read(codeunits(process_message(server, state,
            """{"jsonrpc":"2.0","id":5,"method":"tools/list","params":{}}""")))
        listed_collector = only(t for t in listed.result.tools if t.name == "collector")
        @test isempty(listed_collector.inputSchema.properties.tags.default)

        # `nothing` and `missing` are an empty content array, whatever the return_type
        for (id, name) in ((6, "silent"), (7, "absent"))
            reply = legacy_call(server, state, id, name)
            @test haskey(reply, :result)
            @test isempty(reply.result.content)
            @test reply.result.isError == false
        end
    end

    @testset "components loaded from a folder" begin
        initialize = """{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"""
        call = """{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"folder_tool"}}"""
        mktempdir() do dir
            components = joinpath(dir, "components")
            mkpath(joinpath(components, "tools"))
            write(joinpath(components, "tools", "helper.inc"), "greeting() = \"from a helper file\"\n")
            write(joinpath(components, "tools", "folder_tool.jl"), """
                include("helper.inc")
                MCPTool(name = "folder_tool", description = "uses a helper file",
                        parameters = ToolParameter[],
                        handler = args -> TextContent(text = greeting()))
                """)

            # Built and served inside one function call, and the file includes a helper
            replies = with_logger(NullLogger()) do
                _review_serve_folder(components, [initialize, call])
            end
            @test haskey(replies, 2)
            @test haskey(replies[2], :result)
            @test replies[2].result.content[1].text == "from a helper file"

            # A relative path is read from the working directory
            cd(dir) do
                server = with_logger(NullLogger()) do
                    mcp_server(name = "relative", version = "0.0.1", auto_register_dir = "components")
                end
                @test [t.name for t in server.tools] == ["folder_tool"]
            end

            # A folder that is not there, or holds no component folder, says so
            @test_logs (:warn, r"does not exist") match_mode = :any mcp_server(
                name = "missing", version = "0.0.1", auto_register_dir = joinpath(dir, "nowhere"))
            empty_dir = joinpath(dir, "empty")
            mkpath(empty_dir)
            @test_logs (:warn, r"no tools, resources or prompts folder") match_mode = :any mcp_server(
                name = "empty", version = "0.0.1", auto_register_dir = empty_dir)
        end
    end

    @testset "the key for multi-round state is the server's own copy" begin
        key = rand(UInt8, 32)
        kept = copy(key)
        server = mcp_server(name = "key", version = "0.0.1", mrtr_state_key = key)
        fill!(key, 0x00)
        @test server.mrtr_state_key == kept
    end

    @testset "stop! on a server that is not running does nothing" begin
        server = mcp_server(name = "stop", version = "0.0.1")
        @test stop!(server) === nothing
        @test stop!(server) === nothing
        @test !server.active
    end

    @testset "the transport verbs are the standard functions" begin
        # A program that loads Sockets beside this package can still write connect(transport)
        @test nameof(parentmodule(ModelContextProtocol.connect)) == :Sockets
        @test ModelContextProtocol.close === Base.close
        @test ModelContextProtocol.flush === Base.flush
        @test hasmethod(ModelContextProtocol.connect, Tuple{HttpTransport})
        @test hasmethod(Base.close, Tuple{StdioTransport})
    end

    @testset "scopes in a token's scp claim, written either way" begin
        claim_scopes = ModelContextProtocol.claim_scopes
        @test claim_scopes(Dict{String,Any}("scp" => "tools.read tools.write")) == ["tools.read", "tools.write"]
        @test claim_scopes(Dict{String,Any}("scp" => Any["tools.read", "tools.write"])) == ["tools.read", "tools.write"]
        @test claim_scopes(Dict{String,Any}("scope" => "a b", "scp" => "c")) == ["a", "b"]
        @test claim_scopes(Dict{String,Any}("scope" => Any["a", "b"])) == ["a", "b"]
        @test claim_scopes(Dict{String,Any}("scp" => 7)) == String[]
        @test claim_scopes(Dict{String,Any}()) == String[]
        # An array that holds anything but strings grants nothing, not its string part
        @test claim_scopes(Dict{String,Any}("scope" => Any["read", 7])) == String[]
        @test claim_scopes(Dict{String,Any}("scp" => Any["read", nothing])) == String[]

        # Through the validator: a string scp claim authenticates and carries its scopes
        claims = Dict{String,Any}("iss" => "https://issuer.test", "aud" => "api://review",
                                  "sub" => "user-1", "scp" => "tools.read tools.write",
                                  "exp" => round(Int, time()) + 600)
        config = ModelContextProtocol.OAuthConfig(issuer = "https://issuer.test", audience = "api://review",
                                                  required_scopes = ["tools.read"])
        result = ModelContextProtocol.validate_jwt_claims(claims, config, 60)
        @test result.success
        @test result.user.scopes == ["tools.read", "tools.write"]
        short = ModelContextProtocol.OAuthConfig(issuer = "https://issuer.test", audience = "api://review",
                                                 required_scopes = ["admin"])
        @test !ModelContextProtocol.validate_jwt_claims(claims, short, 60).success

        # A claim that names the user and is not a string is refused, not thrown on
        open_config = ModelContextProtocol.OAuthConfig(issuer = "", audience = "")
        for (key, value) in ("sub" => 7, "sub" => Any["a"], "iss" => Dict{String,Any}(),
                             "preferred_username" => Any["alice"], "name" => 7)
            bad = Dict{String,Any}("sub" => "user-1", "exp" => round(Int, time()) + 600, key => value)
            result = ModelContextProtocol.validate_jwt_claims(bad, open_config, 60)
            @test !result.success
            @test result.error_code == :invalid_token
        end
        # A null claim is an absent one
        nulls = Dict{String,Any}("sub" => "user-1", "exp" => round(Int, time()) + 600,
                                 "preferred_username" => nothing, "name" => "Ann")
        result = ModelContextProtocol.validate_jwt_claims(nulls, open_config, 60)
        @test result.success && result.user.username == "Ann"
    end

    @testset "the metadata URL of a resource URL that has a query" begin
        url(resource) = ModelContextProtocol.protected_resource_metadata_url(
            ModelContextProtocol.create_protected_resource_metadata(resource, ["https://issuer.example.test"]))
        @test url("https://h.test/mcp?tenant=1") == "https://h.test/mcp/.well-known/oauth-protected-resource?tenant=1"
        @test url("https://h.test/mcp/") == "https://h.test/mcp/.well-known/oauth-protected-resource"
        @test url("https://h.test") == "https://h.test/.well-known/oauth-protected-resource"
    end

    @testset "a handler defined after the calling function began to run" begin
        # Everything happens inside one function call, so the handlers are newer
        # than the world that function runs in
        function late_roundtrip()
            tool_handler = Core.eval(@__MODULE__, :(args -> TextContent(text = "late tool")))
            provider = Core.eval(@__MODULE__, :(() -> "late resource"))
            prompt_handler = Core.eval(@__MODULE__, :(args -> "late prompt"))
            server = mcp_server(name = "late", version = "1",
                tools = [MCPTool(name = "late", description = "d", parameters = [], handler = tool_handler)],
                resources = [MCPResource(uri = "late://r", name = "r", mime_type = "text/plain",
                                         data_provider = provider)],
                prompts = [MCPPrompt(name = "p", description = "d", handler = prompt_handler)])
            state = ServerState()
            send(text) = begin
                reply = process_message(server, state, text)
                task_local_storage(:mcp_suppress_log_notifications, false)
                JSON3.read(codeunits(reply))
            end
            send("""{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}""")
            (send("""{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"late","arguments":{}}}"""),
             send("""{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"late://r"}}"""),
             send("""{"jsonrpc":"2.0","id":4,"method":"prompts/get","params":{"name":"p"}}"""))
        end
        tool_reply, resource_reply, prompt_reply = late_roundtrip()
        @test tool_reply.result.content[1].text == "late tool"
        @test resource_reply.result.contents[1].text == "late resource"
        @test prompt_reply.result.messages[1].content.text == "late prompt"

        # The helper itself, on functions newer than its caller: the form that takes
        # the optional argument is found and used, the form without it is the
        # fallback, and `nothing` can be the optional argument
        function late_forms()
            one = Core.eval(@__MODULE__, :(x -> (x,)))
            two = Core.eval(@__MODULE__, :((x, y) -> (x, y)))
            call = ModelContextProtocol.call_author_function
            (call(one, 1; optional = 2), call(two, 1; optional = 2),
             call(two, 1; optional = nothing), call(one, 1))
        end
        without_optional, with_optional, nothing_passed, none_given = late_forms()
        @test without_optional == (1,)
        @test with_optional == (1, 2)
        @test nothing_passed == (1, nothing)
        @test none_given == (1,)
    end

    @testset "HTTP: a mounted server's metadata, an empty body, a refused initialize" begin
        port = 18931
        validator = ModelContextProtocol.SimpleTokenValidator()
        add_token!(validator, "sk-review", ModelContextProtocol.AuthenticatedUser(
            subject = "u", provider = "api_key", username = "u"))
        transport = HttpTransport(port = port, endpoint = "/mcp",
            auth = ModelContextProtocol.AuthMiddleware(
                config = ModelContextProtocol.OAuthConfig(issuer = "local", audience = "local"),
                validator = validator),
            resource_metadata = ModelContextProtocol.create_protected_resource_metadata(
                "https://mcp.example.test/mcp/", ["https://issuer.example.test"]))
        server = mcp_server(name = "review-http", version = "0.0.1")
        server.transport = transport
        ModelContextProtocol.connect(transport)
        server_task = @async with_logger(NullLogger()) do
            start!(server)
        end
        sleep(2)
        base = "http://127.0.0.1:$port"
        headers = ["Content-Type" => "application/json", "Accept" => "application/json, text/event-stream",
                   "Authorization" => "Bearer sk-review"]
        get(path) = HTTP.get(base * path; status_exception = false, retry = false, readtimeout = 5)
        post(body; h = headers) = HTTP.post(base * "/mcp", h, body; status_exception = false,
                                            retry = false, readtimeout = 5)
        try
            # The 401 names a metadata URL, and the path of that URL is served
            unauthorized = post("""{"jsonrpc":"2.0","id":1,"method":"ping"}""";
                                h = ["Content-Type" => "application/json"])
            @test unauthorized.status == 401
            challenge = HTTP.header(unauthorized, "WWW-Authenticate", "")
            named = match(r"resource_metadata=\"([^\"]+)\"", challenge)
            @test named !== nothing
            @test named[1] == "https://mcp.example.test/mcp/.well-known/oauth-protected-resource"
            named_path = HTTP.URI(named[1]).path
            for path in (named_path, "/.well-known/oauth-protected-resource",
                         "/.well-known/oauth-protected-resource/mcp")
                r = get(path)
                @test r.status == 200
                @test JSON3.read(r.body).resource == "https://mcp.example.test/mcp/"
            end
            @test get("/elsewhere/.well-known/oauth-protected-resource").status == 404

            # An empty body is answered, and at once
            for body in ("", "  \n")
                t0 = time()
                r = post(body)
                @test time() - t0 < 3
                @test r.status == 400
                @test JSON3.read(r.body).error.code == -32700
            end

            # An initialize the server refuses starts no session; the next good one does
            refused = post("""{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":7}}""")
            @test haskey(JSON3.read(refused.body), :error)
            @test HTTP.header(refused, "Mcp-Session-Id", "") == ""
            @test transport.session_id === nothing
            # An initialize sent as a notification is no handshake and starts none either
            notified = post("""{"jsonrpc":"2.0","method":"initialize","params":{}}""")
            @test notified.status == 202
            @test HTTP.header(notified, "Mcp-Session-Id", "") == ""
            @test transport.session_id === nothing
            accepted = post("""{"jsonrpc":"2.0","id":3,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}""")
            @test haskey(JSON3.read(accepted.body), :result)
            session = HTTP.header(accepted, "Mcp-Session-Id", "")
            @test !isempty(session)

            # With a session started, a refused initialize is not told its id, and the session stays
            refused = post("""{"jsonrpc":"2.0","id":4,"method":"initialize","params":{"protocolVersion":7}}""")
            @test haskey(JSON3.read(refused.body), :error)
            @test HTTP.header(refused, "Mcp-Session-Id", "") == ""
            notified = post("""{"jsonrpc":"2.0","method":"initialize","params":{}}""")
            @test HTTP.header(notified, "Mcp-Session-Id", "") == ""
            @test transport.session_id == session
            # A later accepted initialize is given the session that exists, as before
            again = post("""{"jsonrpc":"2.0","id":5,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}""")
            @test HTTP.header(again, "Mcp-Session-Id", "") == session
        finally
            server.active = false
            ModelContextProtocol.close(transport)
            timer = Timer(2)
            while !istaskdone(server_task) && isopen(timer)
                sleep(0.1)
            end
            Base.close(timer)
        end
    end
end
