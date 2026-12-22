# Several clients on one HTTP server: what belongs to one of them stays with it.
# No `using` here by convention: runtests.jl provides the imports.

using Sockets: Sockets

# A server on a free port, closed after `f(server, transport, url, port)`
function with_http_server(f; auth = nothing, kwargs...)
    port, listener = Sockets.listenany(Sockets.localhost, rand(20000:40000))
    Base.close(listener)
    transport = HttpTransport(; port = Int(port), auth = auth, sse_keepalive_secs = 0.5)
    server = mcp_server(; name = "sessions", version = "1", kwargs...)
    server.transport = transport
    previous = global_logger()
    ModelContextProtocol.connect(transport)
    loop = @async start!(server)
    timedwait(() -> server.legacy_state !== nothing, 10.0; pollint = 0.05)
    try
        f(server, transport, "http://127.0.0.1:$(Int(port))/", Int(port))
    finally
        stop!(server)
        timedwait(() -> istaskdone(loop), 10.0; pollint = 0.05)
        global_logger(previous)
    end
end

struct TalkingValidator <: ModelContextProtocol.TokenValidator end
function ModelContextProtocol.validate_token(::TalkingValidator, token::AbstractString, config::OAuthConfig)
    @info "checked the token of $token"
    ModelContextProtocol.AuthResult(AuthenticatedUser(subject = String(token), provider = "local"))
end

_session_headers(session, token) = vcat(
    ["Content-Type" => "application/json", "Accept" => "application/json, text/event-stream"],
    session === nothing ? Pair{String,String}[] : ["Mcp-Session-Id" => session],
    token === nothing ? Pair{String,String}[] : ["Authorization" => "Bearer $token"])

_session_post(url, message; session = nothing, token = nothing) =
    HTTP.post(url, _session_headers(session, token), JSON3.write(message);
              status_exception = false, retry = false)

_session_call(url, method, params = Dict(); id = 1, kwargs...) =
    _session_post(url, Dict("jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params); kwargs...)

# Complete a handshake and return the session's id
function _join_server(url; version = "2025-11-25", token = nothing)
    r = _session_call(url, "initialize", Dict("protocolVersion" => version, "capabilities" => Dict(),
        "clientInfo" => Dict("name" => "t", "version" => "1")); token = token)
    session = HTTP.header(r, "Mcp-Session-Id", "")
    _session_post(url, Dict("jsonrpc" => "2.0", "method" => "notifications/initialized");
                  session = session, token = token)
    session
end

# Open a GET stream on a raw socket: what it receives is appended to the returned vector
function _listen_get(port, session)
    socket = Sockets.connect("127.0.0.1", port)
    write(socket, "GET / HTTP/1.1\r\nHost: 127.0.0.1:$port\r\nAccept: text/event-stream\r\n" *
                  (session === nothing ? "" : "Mcp-Session-Id: $session\r\n") * "\r\n")
    heard = String[]
    @async try
        while !eof(socket)
            push!(heard, readline(socket))
        end
    catch
    end
    timedwait(() -> any(contains("connected"), heard), 10.0; pollint = 0.02)
    socket, heard
end

@testset "Two clients on one HTTP server" begin
    task_tool = MCPTool(name = "later", description = "d", parameters = ToolParameter[],
                        handler = _ -> "done", task_support = :optional)
    warn_tool = MCPTool(name = "warn", description = "d", parameters = ToolParameter[],
                        handler = _ -> (@warn "a-warning"; "ok"))
    resource = MCPResource(uri = "s://1", name = "r", description = "d", mime_type = "text/plain",
                           data_provider = () -> "x")

    @testset "each has its own version, subscriptions and log level" begin
        with_http_server(tools = [task_tool, warn_tool], resources = [resource]) do server, transport, url, port
            a = _join_server(url)
            created = JSON3.read(_session_call(url, "tools/call",
                Dict("name" => "later", "arguments" => Dict(), "task" => Dict()); session = a).body)
            @test _session_call(url, "resources/subscribe", Dict("uri" => "s://1"); session = a).status == 200

            b = _join_server(url; version = "2024-11-05")
            @test !isempty(b) && b != a

            # The first client keeps what it negotiated
            r = _session_call(url, "tasks/get", Dict("taskId" => created.result.task.taskId); session = a)
            @test haskey(JSON3.read(r.body), :result)
            @test HTTP.header(r, "MCP-Protocol-Version") == "2025-11-25"
            @test HTTP.header(r, "Mcp-Session-Id") == a
            r = _session_call(url, "ping"; session = b)
            @test HTTP.header(r, "MCP-Protocol-Version") == "2024-11-05"
            @test HTTP.header(r, "Mcp-Session-Id") == b

            # Only the client that subscribed is told
            sa, heard_a = _listen_get(port, a)
            sb, heard_b = _listen_get(port, b)
            for _ in 1:10
                @test notify_resource_updated(server, "s://1") == 1
            end
            updates(heard) = count(contains("resources/updated"), heard)
            @test timedwait(() -> updates(heard_a) == 10, 10.0; pollint = 0.05) === :ok
            @test updates(heard_b) == 0
            # What is for everyone reaches everyone once
            @test notify_list_changed(server, :tools) == 2
            @test timedwait(10.0; pollint = 0.05) do
                count(contains("list_changed"), heard_a) == 1 && count(contains("list_changed"), heard_b) == 1
            end === :ok
            # A record that belongs to no request goes to neither client
            with_logger(() -> (@warn "nobody-in-particular"), global_logger())
            sleep(0.3)
            @test !any(contains("nobody-in-particular"), [heard_a; heard_b])

            # One client's log level is its own
            debugs(session) = occursin("request completed", String(_session_call(url, "tools/list"; session = session).body))
            _session_call(url, "logging/setLevel", Dict("level" => "debug"); session = a)
            @test debugs(a)
            @test !debugs(b)   # it chose no level: the default, not the other client's
            _session_call(url, "logging/setLevel", Dict("level" => "error"); session = b)
            warns(session) = occursin("a-warning", String(_session_call(url, "tools/call",
                Dict("name" => "warn", "arguments" => Dict()); session = session).body))
            @test warns(a)
            @test !warns(b)
            Base.close(sa); Base.close(sb)

            # A client that leaves its id out is not given the session of one that sends it
            r = _session_call(url, "resources/subscribe", Dict("uri" => "s://1"))
            @test r.status == 200
            @test HTTP.header(r, "Mcp-Session-Id", "") == ""
            @test notify_resource_updated(server, "s://1") == 1
        end
    end

    @testset "a client that sends its id has its session to itself" begin
        spawns = MCPTool(name = "spawns", description = "d", parameters = ToolParameter[],
            handler = _ -> (wait(@async @warn "from-a-child-task"); "ok"))
        running = MCPTool(name = "running", description = "d", parameters = ToolParameter[],
            handler = (args, ctx) -> string(ctx.state.running))
        with_http_server(tools = [spawns, running], resources = [resource]) do server, transport, url, port
            # A request that comes before the handshake does not end up in the session
            @test _session_call(url, "resources/subscribe", Dict("uri" => "s://1")).status == 200
            a = _join_server(url)
            @test notify_resource_updated(server, "s://1") == 0
            _session_call(url, "resources/subscribe", Dict("uri" => "s://1"); session = a)
            sa, heard_a = _listen_get(port, a)
            sb, heard_b = _listen_get(port, nothing)
            r = _session_call(url, "tools/call", Dict("name" => "spawns", "arguments" => Dict()))
            @test HTTP.header(r, "Mcp-Session-Id", "") == ""
            @test occursin("from-a-child-task", String(r.body))   # its own reply carries it
            @test notify_resource_updated(server, "s://1") == 1
            @test timedwait(() -> any(contains("resources/updated"), heard_a), 10.0; pollint = 0.05) === :ok
            sleep(0.3)
            @test !any(contains("resources/updated"), heard_b)
            @test !any(contains("from-a-child-task"), [heard_a; heard_b])
            Base.close(sa); Base.close(sb)
            for session in (a, _join_server(url))
                reply = String(_session_call(url, "tools/call",
                    Dict("name" => "running", "arguments" => Dict()); session = session).body)
                @test occursin("true", reply)
            end
        end
    end

    @testset "a stream opened before the client of its session was known" begin
        with_http_server(tools = [task_tool], resources = [resource]) do server, transport, url, port
            stranger, heard = _listen_get(port, nothing)
            r = _session_call(url, "initialize", Dict("protocolVersion" => "2025-11-25", "capabilities" => Dict(),
                "clientInfo" => Dict("name" => "t", "version" => "1")))
            a = HTTP.header(r, "Mcp-Session-Id")
            sleep(0.3)   # the stream found the session, whose client then sends its id
            _session_post(url, Dict("jsonrpc" => "2.0", "method" => "notifications/initialized"); session = a)
            @test _session_call(url, "resources/subscribe", Dict("uri" => "s://1"); session = a).status == 200
            stream, own = _listen_get(port, a)
            for _ in 1:10
                notify_resource_updated(server, "s://1")
            end
            @test timedwait(() -> count(contains("resources/updated"), own) == 10, 10.0; pollint = 0.05) === :ok
            @test !any(contains("resources/updated"), heard)
            Base.close(stranger); Base.close(stream)
        end
    end

    @testset "a client that leaves its stream and comes back" begin
        with_http_server(tools = [task_tool], resources = [resource]) do server, transport, url, port
            a = _join_server(url)
            _session_call(url, "resources/subscribe", Dict("uri" => "s://1"); session = a)
            for pause in (0.3, 1.5)   # after its last message, within a second and later
                stream, heard = _listen_get(port, a)
                notify_resource_updated(server, "s://1")
                @test timedwait(() -> any(contains("resources/updated"), heard), 10.0; pollint = 0.02) === :ok
                sleep(pause - 0.3)
                Base.close(stream)
                sleep(0.3)
                notify_resource_updated(server, "s://1")   # nobody listens: it waits
                sleep(0.3)
                back, heard = _listen_get(port, a)
                @test timedwait(() -> any(contains("resources/updated"), heard), 10.0; pollint = 0.02) === :ok
                Base.close(back)
                @test timedwait(() -> isempty(transport.sse_streams), 10.0; pollint = 0.02) === :ok
            end
            # Two streams of one session: a message goes to one, and neither falls silent
            one, heard1 = _listen_get(port, a); two, heard2 = _listen_get(port, a)
            sleep(1.2)
            for n in 1:5
                notify_resource_updated(server, "s://1")
                @test timedwait(() -> count(contains("resources/updated"), [heard1; heard2]) == n, 5.0; pollint = 0.02) === :ok
            end
            marks = (length(heard1), length(heard2))
            @test timedwait(() -> length(heard1) > marks[1] && length(heard2) > marks[2], 5.0; pollint = 0.05) === :ok
            Base.close(one); Base.close(two)
        end
    end

    @testset "what a token validator logs reaches no client" begin
        auth = create_auth_middleware(OAuthConfig(issuer = "local", audience = "local");
                                      validator = TalkingValidator())
        with_http_server(auth = auth) do server, transport, url, port
            a = _join_server(url; token = "ann")
            socket = Sockets.connect("127.0.0.1", port)
            write(socket, "GET / HTTP/1.1\r\nHost: 127.0.0.1:$port\r\nAccept: text/event-stream\r\n" *
                          "Authorization: Bearer ann\r\nMcp-Session-Id: $a\r\n\r\n")
            heard = String[]
            @async try while !eof(socket); push!(heard, readline(socket)); end catch end
            @test timedwait(() -> any(contains("connected"), heard), 10.0; pollint = 0.02) === :ok
            reply = String(_session_call(url, "ping"; token = "bob").body)
            sleep(0.7)
            @test !any(contains("checked"), [heard; reply])
            Base.close(socket)
        end
    end

    @testset "a lone client may leave its session id out" begin
        with_http_server(tools = [task_tool], resources = [resource]) do server, transport, url, port
            early, heard = _listen_get(port, nothing)   # opened before any handshake
            _session_call(url, "initialize", Dict("protocolVersion" => "2025-11-25", "capabilities" => Dict(),
                "clientInfo" => Dict("name" => "t", "version" => "1")))
            _session_post(url, Dict("jsonrpc" => "2.0", "method" => "notifications/initialized"))
            @test _session_call(url, "resources/subscribe", Dict("uri" => "s://1")).status == 200
            @test timedwait(() -> notify_resource_updated(server, "s://1") == 1, 5.0; pollint = 0.05) === :ok
            @test timedwait(() -> any(contains("resources/updated"), heard), 10.0; pollint = 0.05) === :ok
            Base.close(early)
            # One that connects again, and still never sends an id, goes on as before
            _session_call(url, "initialize", Dict("protocolVersion" => "2025-06-18", "capabilities" => Dict(),
                "clientInfo" => Dict("name" => "t", "version" => "1")))
            _session_post(url, Dict("jsonrpc" => "2.0", "method" => "notifications/initialized"))
            @test HTTP.header(_session_call(url, "ping"), "MCP-Protocol-Version") == "2025-06-18"
            # An availability check, which starts a session and leaves, does not take over
            stream, heard = _listen_get(port, nothing)
            _session_call(url, "initialize", Dict("protocolVersion" => "2024-11-05", "capabilities" => Dict(),
                "clientInfo" => Dict("name" => "probe", "version" => "1")))
            @test HTTP.header(_session_call(url, "ping"), "MCP-Protocol-Version") == "2025-06-18"
            # The subscription made before the client connected again is still served
            @test notify_resource_updated(server, "s://1") >= 1
            @test timedwait(() -> any(contains("resources/updated"), heard), 10.0; pollint = 0.05) === :ok
            Base.close(stream)
            # A session the server does not know: the client is told to start again
            stale = _session_call(url, "ping"; session = "from-before-the-restart")
            @test stale.status == 404
            @test HTTP.header(stale, "WWW-Authenticate", "") == ""
        end
    end

    @testset "a session belongs to the user who opened it" begin
        validator = SimpleTokenValidator()
        for name in ("ann", "bob")
            add_token!(validator, "sk-$name", AuthenticatedUser(subject = name, provider = "p"))
        end
        auth = AuthMiddleware(config = OAuthConfig(issuer = "local", audience = "local"), validator = validator)
        with_http_server(auth = auth, resources = [resource]) do server, transport, url, port
            ann = _join_server(url; token = "sk-ann")
            @test _session_call(url, "ping"; session = ann, token = "sk-ann").status == 200
            @test _session_call(url, "ping"; session = ann, token = "sk-bob").status == 404
            get = HTTP.get(url, ["Accept" => "text/event-stream", "Authorization" => "Bearer sk-bob",
                                 "Mcp-Session-Id" => ann]; status_exception = false, retry = false)
            @test get.status == 404
        end
    end

    @testset "a stream whose client left takes no messages" begin
        with_http_server(resources = [resource]) do server, transport, url, port
            session = _join_server(url)
            _session_call(url, "resources/subscribe", Dict("uri" => "s://1"); session = session)
            for _ in 1:20
                socket, _ = _listen_get(port, session)
                Base.close(socket)
            end
            @test timedwait(() -> isempty(transport.sse_streams), 10.0; pollint = 0.05) === :ok
            socket, heard = _listen_get(port, session)
            foreach(_ -> notify_resource_updated(server, "s://1"), 1:30)
            @test timedwait(() -> count(contains("resources/updated"), heard) == 30, 10.0; pollint = 0.05) === :ok
            # An idle stream is written to, so that a proxy keeps it and a peer that
            # vanished is noticed
            @test timedwait(() -> any(contains("keepalive"), heard), 10.0; pollint = 0.05) === :ok
            Base.close(socket)
        end
    end

    @testset "two clients may use the same request id for a listening stream" begin
        with_http_server(tools = [task_tool]) do server, transport, url, port
            body = JSON3.write(Dict("jsonrpc" => "2.0", "id" => 1, "method" => "subscriptions/listen",
                "params" => Dict("notifications" => Dict("toolsListChanged" => true),
                    "_meta" => Dict("io.modelcontextprotocol/protocolVersion" => "2026-07-28",
                                    "io.modelcontextprotocol/clientCapabilities" => Dict()))))
            streams = map(1:2) do _
                socket = Sockets.connect("127.0.0.1", port)
                write(socket, "POST / HTTP/1.1\r\nHost: 127.0.0.1:$port\r\nContent-Type: application/json\r\n" *
                    "Accept: application/json, text/event-stream\r\nMCP-Protocol-Version: 2026-07-28\r\n" *
                    "Mcp-Method: subscriptions/listen\r\nContent-Length: $(ncodeunits(body))\r\n\r\n" * body)
                heard = String[]
                @async try
                    while !eof(socket); push!(heard, readline(socket)); end
                catch
                end
                @test timedwait(() -> any(contains("acknowledged"), heard), 10.0; pollint = 0.05) === :ok
                socket, heard
            end
            @test notify_list_changed(server, :tools) == 2
            for (socket, heard) in streams
                @test timedwait(() -> any(contains("tools/list_changed"), heard), 10.0; pollint = 0.05) === :ok
                Base.close(socket)
            end
        end
    end

    @testset "the number of sessions is bounded" begin
        transport = HttpTransport(port = 1)
        for _ in 1:(ModelContextProtocol.MAX_HTTP_SESSIONS + 5)
            ModelContextProtocol.register_session!(transport, ModelContextProtocol.HttpSession(nothing))
        end
        @test length(transport.sessions) == ModelContextProtocol.MAX_HTTP_SESSIONS
        # One user's many sessions push out their own, and an open stream counts as use
        crowd = HttpTransport(port = 0)
        add(owner) = (s = ModelContextProtocol.HttpSession(owner; starting = true);
                      ModelContextProtocol.register_session!(crowd, s); s)
        ann = add("ann"); listening = add("bob"); listening.streams = 1
        ann.last_used = listening.last_used = 0.0
        for _ in 1:ModelContextProtocol.MAX_HTTP_SESSIONS; add("bob"); end
        @test haskey(crowd.sessions, ann.id) && haskey(crowd.sessions, listening.id)
        @test length(crowd.sessions) == ModelContextProtocol.MAX_HTTP_SESSIONS
        # A session that was dropped is not started again by a request still in the queue
        session = ModelContextProtocol.HttpSession(nothing; starting = true)
        ModelContextProtocol.register_session!(transport, session)
        @test !session.starting
    end
end
