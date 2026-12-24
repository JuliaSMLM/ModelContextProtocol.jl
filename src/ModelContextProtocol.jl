"""
    ModelContextProtocol

Julia implementation of the Model Context Protocol (MCP), enabling standardized
communication between AI applications and external tools, resources, and data sources.

# Quick Start

Create and start an MCP server:

```julia
using ModelContextProtocol

# Create a simple server with a tool
server = mcp_server(
    name = "my-server",
    tools = [
        MCPTool(
            name = "hello",
            description = "Say hello",
            parameters = [],
            handler = (p) -> TextContent(text = "Hello, world!")
        )
    ]
)

start!(server)
```

# API Overview

For a comprehensive overview of the API, use the help mode on `api`:

    ?ModelContextProtocol.api

Or access the complete API documentation programmatically:

    docs = ModelContextProtocol.api()

# See Also

- `mcp_server` - Create an MCP server instance
- `MCPTool` - Define tools that can be invoked by clients
- `MCPResource` - Define resources that can be accessed by clients
- `MCPPrompt` - Define prompt templates for LLMs
"""
module ModelContextProtocol

using JSON, URIs, DataStructures, OrderedCollections, Logging, Dates, MacroTools, Base64

# 0. JSON parsing of outside text
import HTTP
# The package runs on HTTP.jl 1 and 2 (see transports/http_v1.jl and http_v2.jl)
const HTTP_V2 = pkgversion(HTTP) >= v"2"

include("utils/json.jl")

# 1. All Types (consolidated in dependency order)
include("types.jl")

# 2. Protocol Messages
include("protocol/messages.jl")

# 2b. Protocol version negotiation (dependency-free; used by transport + handlers)
include("protocol/versioning.jl")

# 2c. Authentication — OAuth Resource Server (defines the auth types the HTTP transport references)
include("auth/auth.jl")

# 3. Transport Layer
include("transports/base.jl")
include("transports/stdio.jl")
include("transports/http.jl")

# 3b. Task store for MCP Tasks (SEP-1686, experimental; Server holds a TaskStore)
include("features/tasks.jl")
include("features/subscriptions.jl")
include("features/skills.jl")

# 4. Server Type (depends on Transport)
include("server_types.jl")

# 5. Utils
include("utils/errors.jl")
include("utils/logging.jl")

# 5. Implementation
include("protocol/jsonrpc.jl")
include("core/capabilities.jl")
include("core/server.jl")
include("core/init.jl")
include("protocol/mrtr.jl")
include("protocol/handlers.jl")
include("protocol/modern.jl")
include("protocol/subscriptions.jl")
include("protocol/tasks_ext.jl")
include("protocol/skills.jl")

# 6. Serialization (needs all types)
include("utils/serialization.jl")

# 7. Features (types are now in types.jl, no separate feature files needed)

# 9. API documentation
include("api.jl")

# Export only the essential public API
export 

    # Primary interface function 
    mcp_server,
    
    # Server operations
    start!, stop!, register!,
    
    # Component types for defining MCP components
    MCPTool, ToolParameter, MCPIcon,
    MCPResource, ResourceTemplate,
    MCPPrompt, PromptArgument, PromptMessage,
    MCPSkill,  # Skills extension (io.modelcontextprotocol/skills): Agent Skills served over MCP
    
    # Content types for tool/resource responses
    Content, ResourceContents,  # Abstract types for type annotations
    TextContent, ImageContent, AudioContent,
    TextResourceContents, BlobResourceContents,
    EmbeddedResource, ResourceLink,
    CallToolResult,  # For explicit error handling in tools
    
    # Transport types for server configuration
    Transport,  # Abstract type for type annotations
    StdioTransport, HttpTransport,
    connect,  # For HTTP transport initialization
    
    # Advanced features
    Server,  # For type annotations in user code
    send_progress,  # Progress reporting from tool handlers (RequestContext is intentionally not exported)
    task_cancelled,  # Cooperative cancellation check inside task-augmented tool handlers
    task_detach,  # Hand a modern-era tool call off to background task execution (tasks extension, SEP-2663)
    task_await_input, TaskCancelledException, ProtocolFailure,  # Mid-task client input from a detached handler (tasks extension, SEP-2663)
    subscribe!, unsubscribe!,  # Resource subscription management (legacy in-process callbacks)
    notify_list_changed, notify_resource_updated,  # Announce changes to subscribed clients (listen streams + the legacy session)
    InputRequired, elicit_request, elicit_url_request, sampling_request, roots_request,  # MRTR (2026-07-28): handlers requesting client input
    input_responses, input_state, client_supports,  # MRTR accessors for ctx-aware handlers
    content2dict,  # Utility for debugging/testing

    # Protocol version negotiation and feature gating (MCP 2025-11-25)
    LATEST_PROTOCOL_VERSION, SUPPORTED_PROTOCOL_VERSIONS, FEATURE_VERSIONS,
    negotiate_version, supports, is_supported_version,

    # Authentication — OAuth Resource Server (MCP 2025-11-25 authorization)
    AuthProvider, TokenValidator, AuthenticatedUser,
    OAuthConfig, AuthResult, AuthMiddleware, ProtectedResourceMetadata,
    SimpleTokenValidator, JWTValidator, JWKSValidator, IntrospectionValidator,
    create_auth_middleware, create_simple_auth, disable_auth,
    create_protected_resource_metadata, create_github_resource_metadata,
    authenticate_request, validate_token, extract_bearer_token,
    GitHubOAuthValidator, create_github_auth, clear_cache!,
    is_auth_enabled

# Precompile the request hot path (parse -> dispatch -> serialize) so a fresh server
# answers its first real request without paying runtime JIT. Sockets can't precompile;
# this covers everything up to the transport write.
using PrecompileTools: @setup_workload, @compile_workload

@setup_workload begin
    _pc_tool = MCPTool(
        name = "echo",
        description = "precompile echo",
        parameters = [ToolParameter(name = "message", description = "msg", type = "string", required = true)],
        handler = args -> TextContent(text = String(args["message"])),
    )
    _pc_prompt = MCPPrompt(
        name = "pc_prompt",
        description = "precompile prompt",
        arguments = [PromptArgument(name = "x", description = "x")],
        messages = [PromptMessage(content = TextContent(text = "hello {x}"))],
    )
    _pc_resource = MCPResource(uri = "precompile://r", name = "r", data_provider = () -> Dict("ok" => true))
    _pc_msgs = [
        """{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"pc","version":"1"}},"id":1}""",
        """{"jsonrpc":"2.0","method":"tools/list","params":{},"id":2}""",
        """{"jsonrpc":"2.0","method":"tools/call","params":{"name":"echo","arguments":{"message":"hi"}},"id":3}""",
        """{"jsonrpc":"2.0","method":"prompts/list","params":{},"id":4}""",
        """{"jsonrpc":"2.0","method":"prompts/get","params":{"name":"pc_prompt","arguments":{"x":"y"}},"id":5}""",
        """{"jsonrpc":"2.0","method":"resources/list","params":{},"id":6}""",
        """{"jsonrpc":"2.0","method":"resources/read","params":{"uri":"precompile://r"},"id":7}""",
        """{"jsonrpc":"2.0","method":"ping","id":8}""",
    ]
    # The 2026-07-28 path. A client that probes a stdio server with `server/discover`
    # may fall back to the legacy handshake when the first answer is slow, and skills
    # are only offered on a 2026-07-28 connection: these requests, and building a
    # skill, must not compile in the server's first seconds.
    _pc_meta = """"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/clientInfo":{"name":"pc","version":"1"}}"""
    append!(_pc_msgs, [
        """{"jsonrpc":"2.0","method":"server/discover","params":{$_pc_meta},"id":9}""",
        """{"jsonrpc":"2.0","method":"tools/list","params":{$_pc_meta},"id":10}""",
        """{"jsonrpc":"2.0","method":"tools/call","params":{"name":"echo","arguments":{"message":"hi"},$_pc_meta},"id":11}""",
        """{"jsonrpc":"2.0","method":"prompts/list","params":{$_pc_meta},"id":12}""",
        """{"jsonrpc":"2.0","method":"resources/list","params":{$_pc_meta},"id":13}""",
        """{"jsonrpc":"2.0","method":"skills/list","params":{$_pc_meta},"id":14}""",
        """{"jsonrpc":"2.0","method":"resources/read","params":{"uri":"skill://pc-skill/SKILL.md",$_pc_meta},"id":15}""",
    ])
    @compile_workload begin
        # One skill from a folder and one from memory: the two ways a skill is built.
        _pc_folder_skill = mktempdir() do dir
            root = joinpath(dir, "pc-folder-skill")
            mkpath(joinpath(root, "reference"))
            write(joinpath(root, "SKILL.md"), "# pc\n\nbody\n")
            write(joinpath(root, "reference", "note.md"), "note\n")
            MCPSkill(path = root, description = "precompile folder skill")
        end
        _pc_server = mcp_server(
            name = "precompile", version = "1.0.0",
            tools = [_pc_tool], prompts = [_pc_prompt], resources = [_pc_resource],
            skills = [
                MCPSkill(name = "pc-skill", description = "precompile skill", body = "# pc\n\nbody\n"),
                _pc_folder_skill,
            ],
        )
        _pc_state = ServerState()
        for m in _pc_msgs
            process_message(_pc_server, _pc_state, m)
        end
    end
end

end # module