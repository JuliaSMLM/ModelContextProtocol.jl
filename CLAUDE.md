# ModelContextProtocol.jl Guide

## HTTP Transport Usage

### Windows Localhost Issues
On Windows, use `127.0.0.1` instead of `localhost` to avoid IPv6 connection issues:
- Server: `HttpTransport(host="127.0.0.1", port=3000)`
- Client: `http://127.0.0.1:3000/`
- MCP Remote: `npx mcp-remote http://127.0.0.1:3000 --allow-http`

### Testing HTTP Transport
1. **Direct curl test**:
   ```bash
   curl -X POST http://127.0.0.1:3000/ -H "Content-Type: application/json" -d '{"jsonrpc":"2.0","method":"tools/list","id":1}'
   ```

2. **MCP Inspector with mcp-remote bridge**:
   ```bash
   npx @modelcontextprotocol/inspector -- npx mcp-remote http://127.0.0.1:3000 --allow-http
   ```

3. **Claude Desktop configuration**:
   ```json
   {
     "mcpServers": {
       "julia-http": {
         "command": "npx",
         "args": ["mcp-remote", "http://127.0.0.1:3000", "--allow-http"]
       }
     }
   }
   ```

### HTTP Transport Implementation
The HTTP transport implements the Streamable HTTP specification:
- **POST requests**: JSON-RPC messages with immediate JSON responses
- **GET requests**: SSE streams for server-to-client notifications (requires `Accept: text/event-stream` header)

## Testing MCP Servers as a Client

### stdio Transport Testing
Test stdio servers using pipe communication:

```bash
# Single request
echo '{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test-client","version":"1.0.0"}},"id":1}' | julia --project examples/time_server.jl 2>/dev/null | jq .

# Multiple requests (initialize, then list tools)
echo -e '{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test-client","version":"1.0.0"}},"id":1}\n{"jsonrpc":"2.0","method":"tools/list","params":{},"id":2}' | julia --project examples/time_server.jl 2>/dev/null | tail -1 | jq .

# Call a tool
echo -e '{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test-client","version":"1.0.0"}},"id":1}\n{"jsonrpc":"2.0","method":"tools/call","params":{"name":"get_time","arguments":{"format":"HH:MM:SS"}},"id":2}' | julia --project examples/time_server.jl 2>/dev/null | tail -1 | jq .
```

### Streamable HTTP Transport Testing

1. **Start the server** (in one terminal):
   ```bash
   julia --project examples/simple_http_server.jl
   ```

2. **Test with curl** (in another terminal):
   ```bash
   # Initialize
   curl -X POST http://localhost:3000/ \
     -H 'Content-Type: application/json' \
     -H 'MCP-Protocol-Version: 2025-06-18' \
     -H 'Accept: application/json' \
     -d '{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test-client","version":"1.0.0"}},"id":1}' | jq .
   
   # List tools (include session ID if provided)
   curl -X POST http://localhost:3000/ \
     -H 'Content-Type: application/json' \
     -H 'Mcp-Session-Id: <session-id-from-init>' \
     -d '{"jsonrpc":"2.0","method":"tools/list","params":{},"id":2}' | jq .
   
   # Call a tool
   curl -X POST http://localhost:3000/ \
     -H 'Content-Type: application/json' \
     -H 'Mcp-Session-Id: <session-id-from-init>' \
     -d '{"jsonrpc":"2.0","method":"tools/call","params":{"name":"echo","arguments":{"message":"Hello MCP!"}},"id":3}' | jq .
   ```

3. **Test SSE streaming**:
   ```bash
   # Connect SSE client
   curl -N -H 'Accept: text/event-stream' http://localhost:3000/
   ```

### Common Test Scenarios

1. **Protocol negotiation**:
   - Test with different protocol versions
   - Verify server capabilities response

2. **Tool testing**:
   - List available tools
   - Call tools with valid arguments
   - Test error handling with invalid arguments
   - Test missing required parameters

3. **Session management** (HTTP only):
   - Verify session ID generation on init
   - Test requests with/without session ID
   - Verify 400 Bad Request for missing session when required

4. **Error scenarios**:
   - Call non-existent methods
   - Send malformed JSON
   - Test with invalid tool names
   - Exceed parameter limits

### Automated Testing Script
Create a test script for comprehensive testing:

```julia
# test_client.jl
using HTTP, JSON3

function test_mcp_server(url)
    # Initialize
    init_response = HTTP.post(url,
        ["Content-Type" => "application/json"],
        JSON3.write(Dict(
            "jsonrpc" => "2.0",
            "method" => "initialize",
            "params" => Dict(
                "protocolVersion" => "2025-06-18",
                "clientInfo" => Dict("name" => "test", "version" => "1.0")
            ),
            "id" => 1
        ))
    )
    println("Init: ", String(init_response.body))
    
    # Extract session ID if present
    session_id = HTTP.header(init_response, "Mcp-Session-Id", "")
    
    # List tools
    headers = ["Content-Type" => "application/json"]
    if !isempty(session_id)
        push!(headers, "Mcp-Session-Id" => session_id)
    end
    
    tools_response = HTTP.post(url, headers,
        JSON3.write(Dict(
            "jsonrpc" => "2.0",
            "method" => "tools/list",
            "params" => Dict(),
            "id" => 2
        ))
    )
    println("Tools: ", String(tools_response.body))
end

test_mcp_server("http://localhost:3000/")
```

## Troubleshooting

### Session Validation in HTTP Transport

**Problem**: Session validation happens before checking if request is initialization, causing init requests to fail.

**Solution**: Read and parse request body BEFORE validating session:
```julia
# ✅ CORRECT: Parse body first, then check session
body = String(read(stream))
msg = JSON3.read(body)
is_initialize = get(msg, "method", "") == "initialize"

if !is_initialize && transport.session_required
    # Check session only for non-initialization requests
end

# ❌ WRONG: Don't use HTTP.payload(request) - causes streaming issues
```

### Common Port Conflicts

Use less common ports to avoid conflicts:
- **8765**: Good default test port (less common than 8080)
- **3000-3999**: Often used by web dev servers
- **8080**: Commonly used by proxies/web servers
- **5000-5999**: Often used by Flask/Python servers

Check for running servers:
```bash
ps aux | grep -E "julia.*(server|mcp)" | grep -v grep
```

### Notification Handling (202 Accepted)

Notifications (requests without `id` field) must return 202 Accepted with no body:
```julia
if is_notification
    HTTP.setstatus(stream, 202)
    HTTP.setheader(stream, "Content-Length" => "0")
    HTTP.startwrite(stream)  # Send headers
    # No body for 202 per spec
end
```

### SSE Stream Flushing

Use `Base.flush()` explicitly for HTTP streams to avoid naming conflicts:
```julia
write(stream, event)
Base.flush(stream)  # Not just flush(stream)
```

## Commands
- Build: `using Pkg; Pkg.build("ModelContextProtocol")`
- Test all: `using Pkg; Pkg.test("ModelContextProtocol")`
- Test single: `julia --project -e 'using Pkg; Pkg.test("ModelContextProtocol", test_args=["specific_test.jl"])'`
- Documentation: `julia --project=docs docs/make.jl`
- Documentation deployment: Automatic via GitHub Actions on push to main
- REPL: `using ModelContextProtocol` after activating project
- Example server: `julia --project examples/multi_content_tool.jl`

## Integration Tests

Integration tests with external MCP clients (Python SDK) are located in `dev/integration_tests/`. These tests are separate from the main test suite and require additional setup:

### Running Integration Tests

1. **Setup the integration test environment**:
   ```bash
   cd dev/integration_tests
   julia --project -e 'using Pkg; Pkg.instantiate()'
   pip install -r requirements.txt
   ```

2. **Run individual integration tests**:
   ```bash
   # Basic STDIO communication test
   julia --project test_basic_stdio.jl
   
   # Full integration test with Python MCP client
   julia --project test_integration.jl
   
   # Python client compatibility test
   julia --project test_python_client.jl
   ```

3. **Run all integration tests**:
   ```bash
   julia --project runtests.jl
   ```

### What Integration Tests Cover

- **STDIO Protocol**: Tests bidirectional JSON-RPC communication over stdio
- **Python Client Compatibility**: Validates that Julia MCP servers work with the official Python MCP SDK
- **Real Protocol Compliance**: End-to-end testing with actual MCP clients
- **Cross-Language Interoperability**: Ensures the Julia implementation follows the MCP specification correctly

### When to Run Integration Tests

- Before releasing new versions
- When making protocol-level changes
- When adding new MCP features
- For debugging client compatibility issues

**Note**: Integration tests are not run automatically in CI and require manual execution due to their external Python dependencies.

## Project Structure
```
src/
├── ModelContextProtocol.jl     # Main module entry point
├── core/                       # Core server functionality
│   ├── capabilities.jl         # Protocol capability management
│   ├── init.jl                 # Initialization logic
│   ├── server.jl               # Server implementation
│   ├── server_types.jl         # Server-specific types
│   └── types.jl                # Core type definitions
├── features/                   # MCP feature implementations
│   ├── prompts.jl              # Prompt handling
│   ├── resources.jl            # Resource management
│   └── tools.jl                # Tool implementation
├── protocol/                   # JSON-RPC protocol layer
│   ├── handlers.jl             # Request handlers
│   ├── jsonrpc.jl              # JSON-RPC implementation
│   └── messages.jl             # Protocol message types
├── types.jl                    # Public type exports
└── utils/                      # Utility functions
    ├── errors.jl               # Error handling
    ├── logging.jl              # MCP-compliant logging
    └── serialization.jl        # Message serialization
```

## Code Style
- Imports: Group related imports (e.g., `using JSON3, URIs, DataStructures`)
- Types: Use abstract type hierarchy, concrete types with `Base.@kwdef`
- Naming: 
  - PascalCase for types (e.g., `MCPTool`, `TextContent`)
  - snake_case for functions and variables (e.g., `mcp_server`, `request_id`)
  - Use descriptive names that reflect purpose
- Utility Functions:
  - `content2dict(content::Content)`: Convert Content objects to Dict for JSON serialization
  - Uses multiple dispatch for different content types (TextContent, ImageContent, EmbeddedResource)
  - Automatically handles base64 encoding for binary data
- Documentation: 
  - Add full docstrings for all types and methods
  - Use imprative phrasing for the one line description in docstrings "Scan a directory" not "Scans a directory"
  - Use triple quotes with function signature at top including all parameters and return type:
    ```julia
    """
        function_name(param1::Type1, param2::Type2) -> ReturnType
    
    Brief, one line imperative phrase of the function's action.
    
    # Arguments
    - `param1::Type1`: Description of the first parameter
    - `param2::Type2`: Description of the second parameter
    
    # Returns
    - `ReturnType`: Description of the return value
    """
    ```
  - For structs and types, include the constructor pattern and all fields:
    ```julia
    """
        StructName(; field1::Type1=default1, field2::Type2=default2)
    
    Description of the struct's purpose.
    
    # Fields
    - `field1::Type1`: Description of the first field
    - `field2::Type2`: Description of the second field
    """
    ```
  - Include a concise description after the signature
  - Always separate sections with blank lines
  - No examples block required 
- Error handling: Use `ErrorCodes` enum for structured error reporting
- Organization: Follow modular structure with core, features, protocol, utils
- Type annotations: Use for function parameters and struct fields
- Constants: Use UPPER_CASE for true constants

## Key Features
- **Multi-Content Tool Returns**: Tools can return either a single `Content` object or a `Vector{<:Content}` for multiple items
  - Single: `return TextContent(text = "result")`
  - Multiple: `return [TextContent(text = "item1"), ImageContent(data = ..., mime_type = "image/png")]`
  - Mixed content types in same response supported
  - Default `return_type` is `Vector{Content}` - single items are auto-wrapped
  - Set `return_type = TextContent` to validate single content returns
- **MCP Protocol Compliance**: Tools are only returned via `tools/list` request, not in initialization response
  - Initialization response only indicates tool support with `{"tools": {"listChanged": true/false}}`
  - Clients must call `tools/list` after initialization to discover available tools
- **Tool Parameter Defaults**: Tool parameters can have default values specified in ToolParameter struct
  - Define using `default` field: `ToolParameter(name="timeout", type="number", default=30.0)`
  - Handler automatically applies defaults when parameters are not provided
  - Defaults are included in the tool schema returned by `tools/list`
- **Direct CallToolResult Returns**: Tool handlers can return CallToolResult objects directly
  - Provides full control over response structure including error handling
  - Example: `return CallToolResult(content=[...], is_error=true)`
  - When returning CallToolResult, the tool's return_type field is ignored
  - Useful for tools that need to indicate errors or complex response patterns

## Context-Aware Handlers and Progress Notifications

Tool handlers may opt into a two-argument form to receive the per-request context:

```julia
handler = (args, ctx) -> begin
    for i in 1:n
        send_progress(ctx, i; total = n, message = "step $i")  # notifications/progress
        work(i)
    end
    TextContent(text = "done")
end
```

- Plain `handler(args)` keeps working; dispatch is by `applicable`.
- `ctx` carries `request_id`, `progress_token` (parsed from `params._meta.progressToken`),
  `authenticated_user` (when HTTP auth is enabled), and `state` (negotiated protocol
  version for `supports(version, :feature)` gating — merge `ctx.protocol_version`,
  set on modern requests, with `ctx.state.protocol_version`, set on legacy sessions).
- `send_progress(ctx, progress; total, message)` is a safe no-op (returns `false`) when the
  client sent no `progressToken` or no transport is connected.
- Delivery is per transport: stdio writes to stdout (responses and notifications share
  the stream); over Streamable HTTP progress travels on the request's own reply stream,
  found through `ctx.route` and not through task-local storage, which a task the handler
  starts does not inherit. A message with no route goes to the standalone `GET` stream,
  which every connected client may read: put nothing there that belongs to one caller.
  Never call `write_message` for notifications on HTTP (it routes into the calling
  request's response channel).
- `RequestContext` is intentionally NOT exported: handlers use the `ctx` value and
  exported helpers without naming the type, keeping its shape free to evolve.
- Note: synchronous requests are processed serially by a single server loop. For long
  tool calls, **MCP Tasks** (see below) move the work off-loop: a task-augmented call
  returns immediately and the loop stays free for polls/cancels while the handler runs
  in a background Julia task. Inside such handlers, `task_cancelled(ctx)` observes a
  client's `tasks/cancel` cooperatively.

## Technical Notes
- Use 127.0.0.1 instead of localhost on Windows for HTTP transport
- Julia JIT compilation takes 5-10 seconds on first server start
- Port 8765 is good alternative to avoid common conflicts (3000, 8080, etc.)

## MCP Server Testing & Management

### Finding Running Servers
When testing MCP servers, check for running processes:
```bash
# Check for running Julia MCP servers
ps aux | grep "julia.*examples.*" | grep -v grep

# Check specific ports (HTTP servers)
netstat -tlnp | grep ":300[0-9]"  # Common MCP HTTP ports 3000-3009
netstat -tlnp | grep ":8765"      # Alternative test port
```

### Shutting Down Servers
```bash
# Kill specific processes by PID
kill PID1 PID2 PID3

# Kill all Julia MCP processes (use carefully)
pkill -f "julia.*examples.*"

# Force kill if needed
pkill -9 -f "julia.*examples.*"
```

### Best Practices for MCP Client Testing
1. **Always check for running servers before starting new ones**
2. **Use different ports for concurrent testing** (3000, 3001, 3002, etc.)
3. **Kill servers after testing** to free ports and resources
4. **Allow 5-10 seconds for Julia JIT compilation** before making requests
5. **Use proper session management** for HTTP servers (Mcp-Session-Id header)

### Common Issues
- **Port conflicts**: Use `netstat` to check occupied ports
- **Hanging processes**: Use `kill -9` for force termination
- **JIT compilation timeouts**: Allow adequate time for server startup
- **Session validation**: HTTP servers require proper session headers after initialization

## MCP Protocol Compliance Status

Latest spec: **2026-07-28** (stateless modern era). The server is **dual-era**: a
request carrying `io.modelcontextprotocol/protocolVersion` in params `_meta` is served
statelessly under `2026-07-28` (`MODERN_PROTOCOL_VERSIONS`, `handle_modern_request` in
`src/protocol/modern.jl`), while `initialize` selects legacy semantics negotiated
across `2025-11-25`, `2025-06-18`, `2025-03-26`, and `2024-11-05` (`negotiate_version`
/ `SUPPORTED_PROTOCOL_VERSIONS`; HTTP response headers echo the negotiated version per
session). Modern-era coverage so far: per-request `_meta` validation (-32602),
`server/discover` (with `ttlMs`/`cacheScope`), `resultType` + `serverInfo` result
envelope, error codes -32020/-32021/-32022, removed-method surface (`ping`,
`logging/setLevel`, `resources/subscribe|unsubscribe`, core `tasks/*` → -32601).
Modern-era HTTP is in place too: SEP-2243 header validation (`Mcp-Method`/`Mcp-Name`
mirroring the body, -32020), status mapping (404/-32601, 400/-32022), session-ignore
and 405 on GET. `subscriptions/listen` replaces the GET stream and
`resources/subscribe` (ack-first, `subscriptionId`-tagged, filtered; announce changes
with the exported `notify_list_changed` / `notify_resource_updated`). MRTR
(SEP-2322) is in: tool handlers and prompt handlers (`MCPPrompt(handler=...)`)
return `InputRequired` (built from `elicit_request`/`elicit_url_request`/
`sampling_request`/`roots_request`) and re-run on the client's retry with
`input_responses(ctx)`/`input_state(ctx)`; elicitation is mode-aware (form and
URL mode; `client_supports(ctx, request)` lets a handler check first);
undeclared capabilities → -32021 with `requiredCapabilities`; `requestState` is HMAC-bound to principal +
TTL + original-params digest. Per-request `logLevel` (SEP-2575) is in: a request
whose `_meta` sets `io.modelcontextprotocol/logLevel` receives
`notifications/message` at-or-above that level on its OWN response stream only
(unrecognized level → -32602; no opt-in → none, the modern MUST; requires the
logging capability, which `server/discover` advertises; a `debug` opt-in
re-scopes the logger so records below the operator's installed level flow for
that request without touching global state). The **tasks extension core**
(SEP-2663, `io.modelcontextprotocol/tasks`) is in: server-directed task creation
from `tools/call` via the exported `task_detach(ctx)` (handler runs off-loop;
flat `CreateTaskResult` with `resultType:"task"`/`ttlMs`/`pollIntervalMs`),
`tasks/get` with inlined terminal `result`/`error` (isError → completed; failed
reserved for JSON-RPC errors), ack-only idempotent `tasks/cancel`, `tasks/update`
(ack; ignores not-outstanding keys), -32021 gating on undeclared clients
(`:required` tools reject pre-handler; `:optional` fall through to sync),
`capabilities.extensions` advertisement in `server/discover`, `Mcp-Name` =
`params.taskId` on HTTP, era-tagged store isolation from legacy SEP-1686 tasks,
and MRTR→task composition (InputRequired before detach = the MRTR round). The
**mid-task input flow** is in too: a detached handler blocks in the exported
`task_await_input(ctx, request)` (single or vector form; requests from the MRTR
constructors), the task parks as `input_required` with server-minted
never-reused keys, `tasks/get` inlines the outstanding `inputRequests` snapshot,
and `tasks/update` delivers `inputResponses` to the waiter (partial fulfillment
accepted, not-outstanding keys ignored, pending-empty → back to `working`;
cancel unblocks the waiter via the exported `TaskCancelledException`;
undeclared-capability requests refuse at the await, failing the task). The
conformance `tasks-*` scenarios — including `tasks-mrtr-input` and
`tasks-mrtr-composition` — pass every check the suite runs (its former
wire-schema gap for the extension's CreateTaskResult shape is fixed upstream at
the current pin; `tasks-status-notifications` is skipped by the suite, so
notification delivery is covered by the package's own tests only).
The draft `server-stateless` conformance scenario passes 30/30, and
`completion/complete` is served in both eras (prompt arguments + template
variables from per-component `completions` sources; `CompletionCapability`
advertised in initialize and `server/discover`) — the modern-dated suite passes
41/41, and the frozen `--requirements 2026-07-28` set passes 196/196 (all 14
MRTR `input-required-result-*` scenarios). `resources/read` providers cannot
return `InputRequired` yet; no scenario covers that. `notifications/tasks` is in: `subscriptions/listen` accepts a `taskIds`
filter (-32021 without the declared extension; ack echoes only the ids the
requestor could `tasks/get`), and every extension-era status transition pushes
the complete DetailedTask to subscribed streams. `x-mcp-header` parameter
mirroring is in too (`ToolParameter(header=...)` or raw-schema `x-mcp-header`;
`Mcp-Param-<suffix>` validated against the body with strict Base64 sentinel
handling, -32020/400 on violation; conformance
`http-custom-header-server-validation` 10/10) — **the modern-era surface is
complete: every MUST of the 2026-07-28 spec's server side is implemented.** One
optional piece is not: `resources/read` providers cannot return `InputRequired`
(the spec permits MRTR there; tools and prompts can).

### ✅ Implemented

- **Transports**: stdio; Streamable HTTP + SSE; one session per legacy client (`Mcp-Session-Id`, `HttpSession`);
  Origin validation, localhost-by-default, secure session IDs; JSON-RPC 2.0 with batch
  rejection per spec
- **Version negotiation + feature gating**: `supports(version, :feature)` (merge
  `ctx.protocol_version` with `ctx.state.protocol_version`)
- **Content types**: `TextContent`, `ImageContent`, `AudioContent`, `EmbeddedResource`,
  `ResourceLink` (spec wire shape `{"type":"resource_link","uri",...,"name",...}`);
  full ContentBlock union valid in prompt messages; multi-content tool returns
- **Tools**: parameters or raw `input_schema` (generated schemas declare JSON Schema
  2020-12); `annotations` (readOnlyHint etc.); structured output (`output_schema` +
  `CallToolResult.structured_content` → `structuredContent`); spec `isError` wire key;
  direct `CallToolResult` returns
- **Metadata**: `title`/`icons` on server/tools/resources/prompts; `serverInfo.description`;
  `_meta` on component definitions, Content types, and `CallToolResult`
- **Progress notifications** from ctx-aware handlers (see section above); transport-correct
  delivery (stdout / SSE)
- **Tasks (SEP-1686, experimental)**: task-augmented `tools/call` (opt-in per tool via
  `MCPTool(task_support = :optional | :required)`, advertised as `execution.taskSupport`);
  `tasks/get`, blocking `tasks/result` (delivered out-of-loop via
  `capture_response_route`/`deliver_response` so the serial loop stays free),
  `tasks/cancel` (terminal cancels rejected -32602), paginated `tasks/list`,
  `notifications/tasks/status` (stdio only; a background task pushes nothing over HTTP);
  bound to provider and subject under HTTP auth, `tasks/list` withheld
  on unauthenticated HTTP; capability only advertised to 2025-11-25 sessions (older
  sessions: task metadata ignored, sync execution per spec); `task_cancelled(ctx)` for
  cooperative cancellation
- **Skills extension (SEP-2640, `io.modelcontextprotocol/skills`, Beta)**:
  `MCPSkill(path=... | body=..., description=...)` registered via
  `mcp_server(skills=...)`/`register!`. A skill is a sealed snapshot
  (`src/features/skills.jl`): files read once, digest/size computed from the served
  bytes, and the `SKILL.md` header WRITTEN by the package (`key: <JSON value>` lines,
  extra-escaped) from the same frontmatter `skills/list` reports — hosts deep-compare
  the two, and an on-disk header is replaced, never parsed (no YAML dependency, by
  decision). `skills/list`/`skills/get`/`resources/directory/read`
  (`src/protocol/skills.jl`) in both eras, skill files via `resources/read`, SKILL.md
  listed in `resources/list`; advertised (`directoryRead: true`) in `server/discover`
  and legacy `initialize` only while a skill is registered (methods are -32601
  otherwise). The extension's limits (512 files, 16 MiB) are errors; host-specific
  ones (Claude Code: SKILL.md 1 MB, URI 2048 bytes, 100 skills, 512 KiB listing,
  header collection count and depth) are warnings. Nested skills are refused; a
  skill file's URI cannot be taken by a resource (either order); the server serves
  its own copy of a registered skill; registration is serialized by a lock and
  published as one `SkillCatalog` (read with `skill_catalog(server)`); everything
  under a skill's root URI is reserved for its snapshot, with URIs compared in the
  form `skill_uri_key` writes (scheme and authority lowercased, percent-escapes and
  dot segments resolved). The `resources` capability a skill needs is derived from
  the catalog by `server_capabilities(server)`: anything that asks about the
  resources capability reads through it (Tasks and Logging readers may read
  `server.config.capabilities`, which registration never replaces). In the `skill`
  scheme a URI with no comparison form (userinfo, a port, a query, a fragment, a
  malformed escape) is neither registered nor served while a skill is registered.
  A skill folder is read through open directory handles on POSIX (`openat`, no
  symbolic links followed). Frontmatter keys `<<` and `__proto__` are refused. Tests read the
  generated header with YAML.jl (a test-only dependency).
  Conformance `sep-2640-skills-*` pass 32/32, 6/6, 7/7. Claude Code reads skills only
  on a 2026-07-28 connection, and a stdio server slow to answer the first probe is
  connected as legacy for that session (see `dev/claude_code/README.md`)
- **Tasks extension (SEP-2663, modern era), complete**: `task_detach(ctx)`
  server-directed handoff, `tasks/get`/`tasks/update`/`tasks/cancel` with -32021
  capability gating, era-isolated from the legacy store, `task_await_input(ctx, ...)`
  mid-task input (input_required parking, `inputRequests` snapshots, `tasks/update`
  delivery with partial fulfillment), and `notifications/tasks` status pushes via
  `subscriptions/listen` `taskIds` (see the compliance-status paragraph above for
  the full delta list)
- **logging/setLevel** (eight RFC-5424 levels) + per-request lifecycle `@debug` log
  (method/id/duration_ms/ok), runtime-enableable
- **Completion** (`completion/complete`, both eras): prompt-argument and
  resource-template-variable suggestions from per-component `completions` sources
  (static prefix-filtered vectors or `value`/`(value, context_args)` functions);
  `CompletionCapability` in the defaults; values capped at 100 with
  `total`/`hasMore`
- **OAuth Resource Server** (2025-11-25 authorization): bearer validation (`JWKSValidator`
  with RFC 7517 signature verification + rate-limited key rotation, JWT claims,
  RFC 7662 introspection, GitHub tokens + allowlist/org), RFC 9728 Protected Resource
  Metadata at `/.well-known/oauth-protected-resource`, per-request auth context.
  NOTE: `JWTValidator` (claims-only) remains for trusted-issuer setups; prefer `JWKSValidator`
- **Resources**: exact-URI reads with rich provider returns (`ResourceContents`/vector
  incl. binary `blob`, `String` verbatim, JSON fallback); **URI templates** (RFC 6570
  level-1 `{var}`) with `resources/templates/list` + read routing to template providers
- **Auto-registration** of components from directories

### ❌ Not Yet Implemented

- **OAuth Authorization Server** (token issuance — DCR, PKCE; tracked in issue #51) and
  remaining RS hardening (scopes on resources and prompts)
- **Legacy-era elicitation/sampling** (server-initiated requests; the modern era
  covers these via MRTR `input_required` instead — the four remaining legacy
  conformance failures are exactly this surface, a documented non-goal)
- **MRTR from `resources/read`** (a resource provider asking the client for input;
  optional in the spec, offered for tools and prompts only)
- **Stream resumption** (Last-Event-ID); **concurrent SYNC request handling** (Tasks give
  long calls background execution, but plain requests still go through the single serialized
  server loop today)

### Versioning policy

Additive work ships as patch releases on the current minor; a new minor marks
either a breaking cluster (0.6.0: OAuth RS hardening) or a protocol-spec
milestone even when additive (**0.7.0: the full 2026-07-28 release**;
HTTP.jl 2 remains parked for a future breaking cluster). See CHANGELOG.md for what shipped in each
release; this section states capabilities only.

### 🧪 Verification

- 941-test suite incl. two e2e layers that spawn real server subprocesses; the
  wire-conformance e2e (`test/e2e/test_wire_conformance.jl`) asserts serialized bodies
  AND HTTP headers over both transports, and runs on every PR via `.github/workflows/e2e.yml`
- MCP Inspector (external Node client) drives stdio + HTTP example servers on every PR
- Python-SDK cross-client tests in `dev/integration_tests/` (manual; env repair tracked
  in issue #52)
