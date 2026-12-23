# Where the messages a tool sends while it runs go over HTTP: a legacy background
# task pushes nothing onto the stream every connected client may read, and progress
# sent from a Julia task the handler starts reaches its caller and nobody else, in
# both protocol eras. Stdio is checked alongside: there nothing changes.

@testset "Where a tool's messages go over HTTP" begin

    init_2025 = """{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"""

    @testset "a legacy background task pushes nothing onto the HTTP stream every client reads" begin
        # Constructed input only: two made-up users, a made-up path and customer number
        report = MCPTool(name = "report", description = "d", parameters = ToolParameter[],
            handler = (args, ctx) -> begin
                send_progress(ctx, 1; total = 2, message = "progress-text-of-the-owner")
                @info "log-text-of-the-owner"
                # A task the handler starts does not inherit task-local storage
                wait(Threads.@spawn begin
                    @info "log-text-of-a-child-task"
                    send_progress(ctx, 2; total = 2, message = "progress-text-of-a-child-task")
                end)
                sleep(0.3)
                error("error-text-of-the-owner")
            end,
            task_support = :optional)
        call = """{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"report","arguments":{},"task":{"ttl":60000},"_meta":{"progressToken":"owner-token"}}}"""

        port = 18942
        validator = ModelContextProtocol.SimpleTokenValidator()
        for name in ("owner", "other")
            add_token!(validator, "sk-$name", ModelContextProtocol.AuthenticatedUser(
                subject = name, provider = "api_key", username = name))
        end
        transport = HttpTransport(port = port, auth = ModelContextProtocol.AuthMiddleware(
            config = ModelContextProtocol.OAuthConfig(issuer = "local", audience = "local"),
            validator = validator))
        server = mcp_server(name = "task-pushes", version = "0.0.1", tools = [report])
        server.transport = transport
        ModelContextProtocol.connect(transport)
        server_task = @async start!(server)
        sleep(2)

        post(token, body) = HTTP.post("http://127.0.0.1:$port/",
            ["Content-Type" => "application/json", "Accept" => "application/json, text/event-stream",
             "Authorization" => "Bearer $token"], body; status_exception = false)

        # The other user only listens on the standalone GET stream
        heard = String[]
        listener = @async try
            HTTP.open("GET", "http://127.0.0.1:$port/",
                      ["Accept" => "text/event-stream", "Authorization" => "Bearer sk-other"]) do io
                while !eof(io)
                    push!(heard, readline(io))
                end
            end
        catch
            # Connection torn down at cleanup
        end
        deadline = time() + 10
        while time() < deadline && !any(contains("connection"), heard)
            sleep(0.05)
        end
        @test any(contains("connection"), heard)

        try
            @test post("sk-owner", init_2025).status == 200
            @test post("sk-other", init_2025).status == 200
            created = JSON.parse(codeunits(String(post("sk-owner", call).body)))
            tid = String(created.result.task.taskId)

            # The owner reads the task's state by asking, as before
            get_task_as(token) = JSON.parse(codeunits(String(post(token,
                """{"jsonrpc":"2.0","id":4,"method":"tasks/get","params":{"taskId":"$tid"}}""").body)))
            deadline = time() + 10
            state = get_task_as("sk-owner")
            while time() < deadline && state.result.status == "working"
                sleep(0.1)
                state = get_task_as("sk-owner")
            end
            @test state.result.status == "failed"
            ended = JSON.parse(codeunits(String(post("sk-owner",
                """{"jsonrpc":"2.0","id":5,"method":"tasks/result","params":{"taskId":"$tid"}}""").body)))
            @test occursin("error-text-of-the-owner", ended.result.content[1].text)
            @test get_task_as("sk-other").error.code == -32602

            # A message put on the stream afterwards arrives, so the stream is live
            # and everything the task pushed would have arrived before it
            other = only(s for s in values(transport.sessions) if occursin("other", s.owner))
            ModelContextProtocol.send_session_notification(transport, other,
                """{"jsonrpc":"2.0","method":"notifications/resources/list_changed"}""")
            deadline = time() + 10
            while time() < deadline && !any(contains("list_changed"), heard)
                sleep(0.05)
            end
            received = join(heard, "\n")
            @test contains(received, "list_changed")
            @test !contains(received, "notifications/tasks/status")
            @test !contains(received, "notifications/progress")
            @test !contains(received, tid)
            @test !contains(received, "owner-token")
            @test !contains(received, "progress-text-of-the-owner")
            @test !contains(received, "log-text-of-the-owner")
            @test !contains(received, "log-text-of-a-child-task")
            @test !contains(received, "progress-text-of-a-child-task")
            @test !contains(received, "error-text-of-the-owner")
        finally
            server.active = false
            ModelContextProtocol.close(transport)
        end

        # The rule is a method per transport type, and its answer is inferred
        @test @inferred(ModelContextProtocol.task_pushes_allowed(transport)) == false
        @test @inferred(ModelContextProtocol.task_pushes_allowed(
            StdioTransport(input = IOBuffer(), output = IOBuffer()))) == true

        # On stdio there is one client, and the same task still pushes its progress
        # and its status
        stdio_server = mcp_server(name = "task-pushes-stdio", version = "0.0.1", tools = [report])
        out = IOBuffer()
        stdio_server.transport = StdioTransport(input = IOBuffer(), output = out)
        state = ServerState()
        process_message(stdio_server, state, init_2025)
        process_message(stdio_server, state, call)
        deadline = time() + 10
        written = ""
        while time() < deadline && !contains(written, "notifications/tasks/status")
            sleep(0.05)
            written = String(copy(out.data[1:out.size]))
        end
        @test contains(written, "notifications/tasks/status")
        @test contains(written, "progress-text-of-the-owner")
    end

    @testset "progress sent from a task the handler starts reaches its caller and nobody else" begin
        late = Channel{Any}(Inf)      # what send_progress returned after the answer had gone
        answered = Base.Event()
        fan_out = MCPTool(name = "fan_out", description = "d", parameters = ToolParameter[],
            handler = (args, ctx) -> begin
                send_progress(ctx, 1; total = 2, message = "from-the-handler")
                sent = fetch(Threads.@spawn send_progress(ctx, 2; total = 2, message = "from-its-task"))
                Threads.@spawn begin
                    wait(answered)
                    put!(late, send_progress(ctx, 3; total = 3, message = "after-the-answer"))
                end
                TextContent(text = "sent: $sent")
            end)
        port = 18943
        transport = HttpTransport(port = port)
        server = mcp_server(name = "fan-out", version = "0.0.1", tools = [fan_out])
        server.transport = transport
        ModelContextProtocol.connect(transport)
        server_task = @async start!(server)
        sleep(2)
        post(body, headers...) = String(HTTP.post("http://127.0.0.1:$port/",
            ["Content-Type" => "application/json", "Accept" => "application/json, text/event-stream", headers...],
            body; status_exception = false).body)

        # Another client listens on the standalone GET stream
        heard = String[]
        listener = @async try
            HTTP.open("GET", "http://127.0.0.1:$port/", ["Accept" => "text/event-stream"]) do io
                while !eof(io)
                    push!(heard, readline(io))
                end
            end
        catch
            # Connection torn down at cleanup
        end
        hears(text) = timedwait(() -> any(contains(text), heard), 10; pollint = 0.05) === :ok
        @test hears("connection")

        try
            post(init_2025)
            legacy = """{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"fan_out","arguments":{},"_meta":{"progressToken":"caller"}}}"""
            modern = """{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"fan_out","arguments":{},"_meta":{"progressToken":"caller","io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientInfo":{"name":"t","version":"1"},"io.modelcontextprotocol/clientCapabilities":{}}}}"""
            modern_headers = ("MCP-Protocol-Version" => "2026-07-28", "Mcp-Method" => "tools/call", "Mcp-Name" => "fan_out")
            for reply in (post(legacy), post(modern, modern_headers...))
                @test contains(reply, "from-the-handler")
                @test contains(reply, "from-its-task")
                @test contains(reply, "sent: true")
            end
            # Both answers are out and the server has let go of both requests: a
            # message sent now has no request to travel on
            @test timedwait(10; pollint = 0.05) do
                lock(() -> isempty(transport.response_channels), transport.channels_lock)
            end === :ok
            notify(answered)
            @test timedwait(() -> Base.n_avail(late) == 2, 10; pollint = 0.05) === :ok
            @test take!(late) === false
            @test take!(late) === false

            # The stream is live, and whatever had been put on it came before this
            ModelContextProtocol.send_notification(transport,
                """{"jsonrpc":"2.0","method":"notifications/resources/list_changed"}""")
            @test hears("list_changed")
            @test !any(contains("notifications/progress"), heard)
        finally
            notify(answered)
            server.active = false
            ModelContextProtocol.close(transport)
        end
    end
end
