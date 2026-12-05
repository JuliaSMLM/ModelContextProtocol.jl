@testset "Message Parsing" begin
    # Test parsing initialize request
    init_req = """
    {
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": {
            "capabilities": {},
            "clientInfo": {"name": "test", "version": "1.0"},
            "protocolVersion": "1.0"
        }
    }
    """
    parsed = ModelContextProtocol.parse_message(init_req)
    @test parsed isa JSONRPCRequest
    @test parsed.method == "initialize"

    # Test parsing error response
    error_resp = """
    {
        "jsonrpc": "2.0",
        "id": 1,
        "error": {
            "code": -32600,
            "message": "Invalid Request"
        }
    }
    """
    parsed = ModelContextProtocol.parse_message(error_resp)
    @test parsed isa JSONRPCError
    @test parsed.error.code == -32600
end
@testset "Request params are checked for shape before they are constructed" begin
    modern_meta = Dict("io.modelcontextprotocol/protocolVersion" => "2026-07-28",
                       "io.modelcontextprotocol/clientCapabilities" => Dict())
    runs = Ref(0)
    server = mcp_server(name = "shapes", version = "1", tools = [
        MCPTool(name = "echo", description = "e", parameters = [],
                handler = args -> (runs[] += 1; TextContent(text = "ran")))])
    call(state, id, method, params) = begin
        r = process_message(server, state, JSON.json(
            Dict("jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params)))
        task_local_storage(:mcp_suppress_log_notifications, false)
        JSON.parse(r)
    end
    legacy = ServerState()
    call(legacy, 1, "initialize", Dict("protocolVersion" => "2025-11-25", "capabilities" => Dict(),
                                       "clientInfo" => Dict("name" => "c", "version" => "1")))

    # An array where tools/call needs an object: refused in both eras, and the tool never runs
    r = call(ServerState(), 2, "tools/call", Dict("name" => "echo", "arguments" => [], "_meta" => modern_meta))
    @test r["error"]["code"] == -32602
    r = call(legacy, 3, "tools/call", Dict("name" => "echo", "arguments" => []))
    @test r["error"]["code"] == -32603
    @test occursin("params.arguments must be an object, got array", r["error"]["message"])
    @test runs[] == 0
    # The same tool with well-formed arguments still runs
    @test call(legacy, 4, "tools/call", Dict("name" => "echo", "arguments" => Dict()))["result"]["isError"] == false
    @test runs[] == 1

    # The check recurses: a nested value of the wrong kind is refused too
    shape = ModelContextProtocol.json_shape_error
    @test shape(CallToolParams, Dict("name" => 5), "params") == "params.name must be a string, got number"
    @test shape(GetPromptParams, Dict("name" => "p", "arguments" => Dict("x" => 1)), "params") ==
          "params.arguments.x must be a string, got number"
    @test shape(InitializeParams, Dict("clientInfo" => []), "params") == "params.clientInfo must be an object, got array"
    @test shape(InitializeParams, Dict("capabilities" => Dict("roots" => Dict("listChanged" => "yes"))), "params") ==
          "params.capabilities.roots.listChanged must be a boolean, got string"
    # Well-formed and null optional values pass
    @test shape(CallToolParams, Dict("name" => "echo", "arguments" => Dict("a" => [1, 2])), "params") === nothing
    @test shape(CallToolParams, Dict("name" => "echo", "arguments" => nothing), "params") === nothing
end

@testset "A string that is not valid UTF-8 is refused" begin
    runs = Ref(0)
    server = mcp_server(name = "utf8", version = "1", tools = [
        MCPTool(name = "echo", description = "e",
                parameters = [ToolParameter(name = "s", type = "string", description = "s", required = true)],
                handler = args -> (runs[] += 1; TextContent(text = args["s"])))])
    state = ServerState()
    send(text) = (r = process_message(server, state, text); task_local_storage(:mcp_suppress_log_notifications, false); r)
    send("""{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}""")

    # An unpaired surrogate escape decodes to invalid UTF-8: refused with a valid response that keeps the id, and the tool never runs
    for escape in ("\\uD800", "\\uDC00")
        r = send("""{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo","arguments":{"s":"$escape"}}}""")
        @test isvalid(r)
        parsed = JSON.parse(r)
        @test parsed["id"] == 2
        @test parsed["error"]["code"] == -32603
        @test occursin("params.arguments.s is not valid UTF-8", parsed["error"]["message"])
    end
    # ...in a key too, which is not echoed into the message
    r = send("""{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"\\uD800":"x"}}}""")
    @test isvalid(r) && JSON.parse(r)["error"]["code"] == -32603
    @test runs[] == 0

    # A paired escape is a valid character and round-trips
    r = JSON.parse(send("""{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"echo","arguments":{"s":"\\ud83d\\ude00"}}}"""))
    @test r["result"]["content"][1]["text"] == "😀"
    @test runs[] == 1
end
