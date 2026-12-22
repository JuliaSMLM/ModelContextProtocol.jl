@testset "HttpTransport" begin
    @testset "Basic HTTP Server" begin
        # Create a unique port to avoid conflicts
        port = 8090 + rand(1:1000)
        
        # Create transport 
        transport = HttpTransport(port=port)
        
        # Create server with tool
        test_tool = MCPTool(
            name = "test_tool",
            description = "Test tool",
            handler = function(params)
                return TextContent(text = "test response")
            end,
            parameters = []  # No parameters for this tool
        )
        
        server = mcp_server(
            name = "test-http-server",
            version = "1.0.0",
            tools = [test_tool]
        )
        
        # Set transport
        server.transport = transport
        
        # Connect transport
        ModelContextProtocol.connect(transport)
        
        # Start server in background
        server_task = @async start!(server)
        
        # Give server time to start (JIT compilation)
        sleep(2)
        
        # Test initialization
        response = HTTP.post(
            "http://127.0.0.1:$port/",
            ["Content-Type" => "application/json",
             "MCP-Protocol-Version" => "2025-06-18",
             "Accept" => "application/json, text/event-stream"],
            JSON3.write(Dict(
                "jsonrpc" => "2.0",
                "method" => "initialize",
                "params" => Dict(
                    "protocolVersion" => "2025-06-18",
                    "capabilities" => Dict(),
                    "clientInfo" => Dict("name" => "test-client", "version" => "1.0.0")
                ),
                "id" => 1
            ))
        )
        
        @test response.status == 200
        @test HTTP.header(response, "Content-Type") == "application/json"
        
        # Parse response
        result = JSON3.read(String(response.body))
        @test result["jsonrpc"] == "2.0"
        @test result["id"] == 1
        @test haskey(result, "result")
        @test result["result"]["protocolVersion"] == "2025-06-18"
        @test result["result"]["serverInfo"]["name"] == "test-http-server"
        
        # Get session ID for subsequent requests
        session_id = HTTP.header(response, "Mcp-Session-Id", "")
        @test !isempty(session_id)
        
        # Test tools/list
        response = HTTP.post(
            "http://127.0.0.1:$port/",
            ["Content-Type" => "application/json",
             "Mcp-Session-Id" => session_id,
             "Accept" => "application/json, text/event-stream"],
            JSON3.write(Dict(
                "jsonrpc" => "2.0",
                "method" => "tools/list",
                "params" => Dict(),
                "id" => 2
            ))
        )
        
        @test response.status == 200
        result = JSON3.read(String(response.body))
        @test result["id"] == 2
        @test length(result["result"]["tools"]) == 1
        @test result["result"]["tools"][1]["name"] == "test_tool"
        
        # Stop server
        server.active = false
        ModelContextProtocol.close(transport)
        
        # Wait for server task to complete (with timeout)
        timer = Timer(2)
        while !istaskdone(server_task) && isopen(timer)
            sleep(0.1)
        end
        Base.close(timer)
    end
    
    @testset "Tool Execution" begin
        port = 9090 + rand(1:1000)
        
        transport = HttpTransport(port=port)
        
        # Create a tool with parameters
        echo_tool = MCPTool(
            name = "echo",
            description = "Echo tool",
            parameters = [
                ToolParameter(
                    name = "message",
                    type = "string",
                    description = "Message to echo",
                    required = true
                )
            ],
            handler = function(params)
                msg = params["message"]
                return TextContent(text = "Echo: $msg")
            end
        )
        
        server = mcp_server(
            name = "test-server",
            version = "1.0.0",
            tools = [echo_tool]
        )
        
        server.transport = transport
        ModelContextProtocol.connect(transport)
        server_task = @async start!(server)
        sleep(2)
        
        # Initialize first
        response = HTTP.post(
            "http://127.0.0.1:$port/",
            ["Content-Type" => "application/json",
             "MCP-Protocol-Version" => "2025-06-18",
             "Accept" => "application/json, text/event-stream"],
            JSON3.write(Dict(
                "jsonrpc" => "2.0",
                "method" => "initialize",
                "params" => Dict(
                    "protocolVersion" => "2025-06-18",
                    "capabilities" => Dict(),
                    "clientInfo" => Dict("name" => "test", "version" => "1.0")
                ),
                "id" => 1
            ))
        )
        
        session_id = HTTP.header(response, "Mcp-Session-Id", "")
        
        # Call the tool
        response = HTTP.post(
            "http://127.0.0.1:$port/",
            ["Content-Type" => "application/json",
             "Mcp-Session-Id" => session_id,
             "Accept" => "application/json, text/event-stream"],
            JSON3.write(Dict(
                "jsonrpc" => "2.0",
                "method" => "tools/call",
                "params" => Dict(
                    "name" => "echo",
                    "arguments" => Dict("message" => "Hello MCP")
                ),
                "id" => 2
            ))
        )
        
        @test response.status == 200
        result = JSON3.read(String(response.body))
        @test result["id"] == 2
        @test result["result"]["content"][1]["text"] == "Echo: Hello MCP"
        @test result["result"]["isError"] == false
        # Response header echoes the NEGOTIATED version (client initialized with 2025-06-18),
        # not the transport's static default
        @test HTTP.header(response, "MCP-Protocol-Version") == "2025-06-18"
        
        # Clean up
        server.active = false
        ModelContextProtocol.close(transport)
        
        timer = Timer(2)
        while !istaskdone(server_task) && isopen(timer)
            sleep(0.1)
        end
        Base.close(timer)
    end
    
    @testset "Session Management" begin
        port = 10090 + rand(1:1000)
        
        # Create transport with session requirement
        transport = HttpTransport(port=port, session_required=true)
        
        server = mcp_server(
            name = "session-test-server",
            version = "1.0.0"
        )
        
        server.transport = transport
        ModelContextProtocol.connect(transport)
        server_task = @async start!(server)
        sleep(2)
        
        # First initialize to get session
        response = HTTP.post(
            "http://127.0.0.1:$port/",
            ["Content-Type" => "application/json",
             "MCP-Protocol-Version" => "2025-06-18",
             "Accept" => "application/json, text/event-stream"],
            JSON3.write(Dict(
                "jsonrpc" => "2.0",
                "method" => "initialize",
                "params" => Dict(
                    "protocolVersion" => "2025-06-18",
                    "capabilities" => Dict(),
                    "clientInfo" => Dict("name" => "test", "version" => "1.0")
                ),
                "id" => 1
            ))
        )
        
        @test response.status == 200
        session_id = HTTP.header(response, "Mcp-Session-Id", "")
        @test !isempty(session_id)
        
        # Try request without session (should fail)
        try
            response = HTTP.post(
                "http://127.0.0.1:$port/",
                ["Content-Type" => "application/json",
                 "Accept" => "application/json, text/event-stream"],
                JSON3.write(Dict(
                    "jsonrpc" => "2.0",
                    "method" => "ping",
                    "params" => Dict(),
                    "id" => 2
                ))
            )
            @test response.status == 400  # Bad request without session
        catch e
            if e isa HTTP.ExceptionRequest.StatusError
                @test e.response.status == 400
            else
                # Unexpected error
                @test false
            end
        end
        
        # Try with wrong session
        try
            response = HTTP.post(
                "http://127.0.0.1:$port/",
                ["Content-Type" => "application/json",
                 "Mcp-Session-Id" => "wrong-session-id",
                 "Accept" => "application/json, text/event-stream"],
                JSON3.write(Dict(
                    "jsonrpc" => "2.0",
                    "method" => "ping",
                    "params" => Dict(),
                    "id" => 3
                ))
            )
            @test response.status == 404  # a session the server does not know: start a new one
        catch e
            if e isa HTTP.ExceptionRequest.StatusError
                @test e.response.status == 404
            else
                @test false
            end
        end
        
        # Try with correct session (should work)
        response = HTTP.post(
            "http://127.0.0.1:$port/",
            ["Content-Type" => "application/json",
             "Mcp-Session-Id" => session_id,
             "Accept" => "application/json, text/event-stream"],
            JSON3.write(Dict(
                "jsonrpc" => "2.0",
                "method" => "ping",
                "params" => Dict(),
                "id" => 4
            ))
        )
        
        @test response.status == 200
        result = JSON3.read(String(response.body))
        @test result["id"] == 4
        
        # Clean up
        server.active = false
        ModelContextProtocol.close(transport)
        
        timer = Timer(2)
        while !istaskdone(server_task) && isopen(timer)
            sleep(0.1)
        end
        Base.close(timer)
    end
    
    @testset "Notification Handling" begin
        port = 11090 + rand(1:1000)
        
        transport = HttpTransport(port=port)
        
        server = mcp_server(
            name = "notification-test",
            version = "1.0.0"
        )
        
        server.transport = transport
        ModelContextProtocol.connect(transport)
        server_task = @async start!(server)
        sleep(2)
        
        # Send a notification (no id field)
        response = HTTP.post(
            "http://127.0.0.1:$port/",
            ["Content-Type" => "application/json",
             "MCP-Protocol-Version" => "2025-06-18",
             "Accept" => "application/json, text/event-stream"],
            JSON3.write(Dict(
                "jsonrpc" => "2.0",
                "method" => "notifications/initialized",
                "params" => Dict()
                # No id field - this is a notification
            ))
        )
        
        # Notifications should return 202 Accepted with no body
        @test response.status == 202
        @test isempty(String(response.body))
        
        # Clean up
        server.active = false
        ModelContextProtocol.close(transport)
        
        timer = Timer(2)
        while !istaskdone(server_task) && isopen(timer)
            sleep(0.1)
        end
        Base.close(timer)
    end

    @testset "Health Check (Plain GET)" begin
        # Test that plain GET requests (without Accept: text/event-stream) return health status
        # This is needed for clients like Claude Code that perform simple health checks
        port = 12090 + rand(1:1000)

        transport = HttpTransport(port=port)

        server = mcp_server(
            name = "health-check-server",
            version = "1.0.0"
        )

        server.transport = transport
        ModelContextProtocol.connect(transport)
        server_task = @async start!(server)
        sleep(2)

        # Plain GET without Accept: text/event-stream should return health status
        response = HTTP.get(
            "http://127.0.0.1:$port/",
            ["Accept" => "application/json"]  # Not text/event-stream
        )

        @test response.status == 200
        @test HTTP.header(response, "Content-Type") == "application/json"

        result = JSON3.read(String(response.body))
        @test result["status"] == "ok"
        @test haskey(result, "protocol_version")
        @test result["protocol_version"] == LATEST_PROTOCOL_VERSION

        # Also test with no Accept header at all
        response = HTTP.get("http://127.0.0.1:$port/")

        @test response.status == 200
        result = JSON3.read(String(response.body))
        @test result["status"] == "ok"

        # Clean up
        server.active = false
        ModelContextProtocol.close(transport)

        timer = Timer(2)
        while !istaskdone(server_task) && isopen(timer)
            sleep(0.1)
        end
        Base.close(timer)
    end

    @testset "Lenient Accept Header for POST" begin
        # Test that POST requests work even without proper Accept header
        # This is needed for clients like Claude Code that may not send correct headers
        port = 13090 + rand(1:1000)

        transport = HttpTransport(port=port)

        test_tool = MCPTool(
            name = "test_tool",
            description = "Test tool",
            handler = function(params)
                return TextContent(text = "success")
            end,
            parameters = []
        )

        server = mcp_server(
            name = "lenient-header-server",
            version = "1.0.0",
            tools = [test_tool]
        )

        server.transport = transport
        ModelContextProtocol.connect(transport)
        server_task = @async start!(server)
        sleep(2)

        # POST with only application/json Accept (missing text/event-stream)
        response = HTTP.post(
            "http://127.0.0.1:$port/",
            ["Content-Type" => "application/json",
             "Accept" => "application/json"],  # Missing text/event-stream
            JSON3.write(Dict(
                "jsonrpc" => "2.0",
                "method" => "initialize",
                "params" => Dict(
                    "protocolVersion" => "2025-06-18",
                    "capabilities" => Dict(),
                    "clientInfo" => Dict("name" => "test", "version" => "1.0")
                ),
                "id" => 1
            ))
        )

        # Should succeed despite non-compliant Accept header
        @test response.status == 200
        result = JSON3.read(String(response.body))
        @test result["jsonrpc"] == "2.0"
        @test result["id"] == 1
        @test haskey(result, "result")

        session_id = HTTP.header(response, "Mcp-Session-Id", "")

        # Also test with */* Accept header
        response = HTTP.post(
            "http://127.0.0.1:$port/",
            ["Content-Type" => "application/json",
             "Mcp-Session-Id" => session_id,
             "Accept" => "*/*"],  # Wildcard accept
            JSON3.write(Dict(
                "jsonrpc" => "2.0",
                "method" => "tools/list",
                "params" => Dict(),
                "id" => 2
            ))
        )

        @test response.status == 200
        result = JSON3.read(String(response.body))
        @test result["id"] == 2
        @test length(result["result"]["tools"]) == 1

        # Clean up
        server.active = false
        ModelContextProtocol.close(transport)

        timer = Timer(2)
        while !istaskdone(server_task) && isopen(timer)
            sleep(0.1)
        end
        Base.close(timer)
    end

    @testset "DNS rebinding guard" begin
        ph = ModelContextProtocol.parse_host_header
        @test ph("localhost:8080") == "localhost"
        @test ph("127.0.0.1") == "127.0.0.1"
        @test ph("[::1]:8080") == "[::1]"
        @test ph("Evil.COM:80") == "evil.com"
        # Malformed values are rejected, not leniently truncated into loopback
        @test ph("[::1]evil.example") === nothing
        @test ph("[::1]@evil.example") === nothing
        @test ph("localhost:80:evil") === nothing
        @test ph("user@localhost") === nothing
        @test ph("localhost:notaport") === nothing
        @test ph("") === nothing

        lb = ModelContextProtocol.is_loopback_host
        @test lb("localhost") && lb("Localhost.") && lb("127.0.0.1") && lb("[::1]") && lb("::1")
        @test lb("127.0.0.2")            # all of 127/8 is loopback
        @test lb("::ffff:127.0.0.1")     # IPv4-mapped IPv6 loopback
        @test !lb("evil.com") && !lb("128.0.0.1") && !lb("::2")

        rv = ModelContextProtocol.rebinding_violation
        # Local Host/Origin values pass
        @test rv("localhost:9000", "", String[], String[]) === nothing
        @test rv("127.0.0.1:9000", "http://localhost:5173", String[], String[]) === nothing
        @test rv("[::1]:9000", "http://[::1]:5173", String[], String[]) === nothing
        @test rv("", "", String[], String[]) === nothing  # absent headers are fine
        # Rebinding attempts are flagged
        @test rv("evil.com", "", String[], String[]) !== nothing
        @test rv("evil.com:80", "http://evil.com", String[], String[]) !== nothing
        @test rv("localhost:9000", "http://evil.com", String[], String[]) !== nothing
        # Malformed Host is a violation
        @test rv("[::1]evil.example", "", String[], String[]) !== nothing
        # Allowlists open specific holes
        @test rv("mcp.example.org", "", ["mcp.example.org"], String[]) === nothing
        @test rv("localhost", "http://app.example", String[], ["http://app.example"]) === nothing
        # allowed_hosts governs the Host header ONLY — it must not admit browser
        # origins on that hostname (that is what allowed_origins is for)
        @test rv("", "http://proxy.example", ["proxy.example"], String[]) !== nothing
    end

    @testset "DNS rebinding guard rejects live requests" begin
        port = 18090 + rand(1:1000)
        transport = HttpTransport(port = port)
        server = mcp_server(name = "rebinding-test", version = "1.0.0")
        server.transport = transport
        ModelContextProtocol.connect(transport)
        server_task = @async start!(server)
        sleep(2)

        init_body = JSON3.write(Dict(
            "jsonrpc" => "2.0",
            "method" => "initialize",
            "params" => Dict(
                "protocolVersion" => "2025-11-25",
                "capabilities" => Dict(),
                "clientInfo" => Dict("name" => "test", "version" => "1.0")
            ),
            "id" => 1
        ))
        base_headers = ["Content-Type" => "application/json",
                        "MCP-Protocol-Version" => "2025-11-25",
                        "Accept" => "application/json, text/event-stream"]

        # Normal local request passes
        response = HTTP.post("http://127.0.0.1:$port/", base_headers, init_body)
        @test response.status == 200

        # A rebinding attempt (attacker's hostname in Host) is rejected with 403
        evil_host = HTTP.post("http://127.0.0.1:$port/",
            vcat(base_headers, ["Host" => "evil.example.com"]), init_body;
            status_exception = false)
        @test evil_host.status == 403

        # Same for a foreign Origin (browser-driven attack)
        evil_origin = HTTP.post("http://127.0.0.1:$port/",
            vcat(base_headers, ["Origin" => "http://evil.example.com"]), init_body;
            status_exception = false)
        @test evil_origin.status == 403

        # JSON-RPC message classification on the same live server: a client-sent
        # RESPONSE gets 202 (not stranded on the request path), and a bare `{}`
        # (neither request, notification, nor response) gets 400.
        resp_202 = HTTP.post("http://127.0.0.1:$port/", base_headers,
            JSON3.write(Dict("jsonrpc" => "2.0", "id" => 42, "result" => Dict()));
            status_exception = false)
        @test resp_202.status == 202

        resp_400 = HTTP.post("http://127.0.0.1:$port/", base_headers, "{}";
            status_exception = false)
        @test resp_400.status == 400
        @test JSON3.read(String(resp_400.body))["error"]["code"] == -32600

        # Clean up
        server.active = false
        ModelContextProtocol.close(transport)
        timer = Timer(2)
        while !istaskdone(server_task) && isopen(timer)
            sleep(0.1)
        end
        Base.close(timer)
    end
end