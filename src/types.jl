# src/types_consolidated.jl
# Consolidated type definitions in dependency order

#==============================================================================
# 1. Core Enums and Type Aliases
==============================================================================#

"""
    Role

Enum representing roles in the MCP protocol.

# Values
- `user`: Content or messages from the user
- `assistant`: Content or messages from the assistant
"""
@enum Role user assistant

"""
    RequestId

Type alias for JSON-RPC request identifiers.

# Type
Union{String,Int} - Can be either a string or integer identifier
"""
const RequestId = Union{String,Int}

"""
    ProgressToken

Type alias for tokens used to track long-running operations.

# Type
Union{String,Int} - Can be either a string or integer identifier
"""
const ProgressToken = Union{String,Int}

#==============================================================================
# 2. Abstract Base Types
==============================================================================#

"""
    MCPMessage

Abstract base type for all message types in the MCP protocol.
Serves as the root type for requests, responses, and notifications.
"""
abstract type MCPMessage end

"""
    Request <: MCPMessage

Abstract base type for client-to-server requests in the MCP protocol.
Request messages expect a corresponding response from the server.
"""
abstract type Request <: MCPMessage end

"""
    Response <: MCPMessage

Abstract base type for server-to-client responses in the MCP protocol.
Response messages are sent from the server in reply to client requests.
"""
abstract type Response <: MCPMessage end

"""
    Notification <: MCPMessage

Abstract base type for one-way notifications in the MCP protocol.
Notification messages don't expect a corresponding response.
"""
abstract type Notification <: MCPMessage end

"""
    RequestParams

Abstract base type for all parameter structures in MCP protocol requests.
Concrete subtypes define parameters for specific request methods.
"""
abstract type RequestParams end

"""
    ResponseResult

Abstract base type for all result structures in MCP protocol responses.
Concrete subtypes define result formats for specific response methods.
"""
abstract type ResponseResult end

"""
    Content

Abstract base type for all content formats in the MCP protocol.
Content can be exchanged between clients and servers in various formats.
"""
abstract type Content end

"""
    ResourceContents

Abstract base type for resource content formats in the MCP protocol.
Resources can contain different types of content based on their MIME type.
"""
abstract type ResourceContents end

"""
    Capability

Abstract base type for all MCP protocol capabilities.
Capabilities represent protocol features that servers can support.
Concrete implementations define configuration for specific feature sets.
"""
abstract type Capability end

"""
    Tool

Abstract base type for all MCP tools.
Tools represent operations that can be invoked by clients.
"""
abstract type Tool end

"""
    Resource

Abstract base type for all MCP resources.
Resources represent data that can be read by clients.
"""
abstract type Resource end

#==============================================================================
# 3. Content Types (needed by tools, prompts, resources)
==============================================================================#

"""
    TextContent(; type::String="text", text::String, 
                annotations::Union{Nothing,Dict{String,Any}}=nothing,
                _meta::Union{Nothing,Dict{String,Any}}=nothing) <: Content

Text-based content for messages and tool responses.

# Fields
- `type::String`: Content type identifier (always "text")
- `text::String`: The actual text content
- `annotations::Union{Nothing,Dict{String,Any}}`: Optional annotations for the client
- `_meta::Union{Nothing,Dict{String,Any}}`: Optional metadata for protocol extensions
"""
Base.@kwdef struct TextContent <: Content
    type::String = "text"
    text::String
    annotations::Union{Nothing,Dict{String,Any}} = nothing
    _meta::Union{Nothing,Dict{String,Any}} = nothing
end

"""
    ImageContent(; type::String="image", data::Vector{UInt8}, mime_type::String,
                 annotations::Union{Nothing,Dict{String,Any}}=nothing,
                 _meta::Union{Nothing,Dict{String,Any}}=nothing) <: Content

Image content for messages and tool responses.

# Fields
- `type::String`: Content type identifier (always "image")
- `data::Vector{UInt8}`: Raw image data (automatically base64-encoded when serialized)
- `mime_type::String`: MIME type of the image (e.g., "image/png")
- `annotations::Union{Nothing,Dict{String,Any}}`: Optional annotations for the client
- `_meta::Union{Nothing,Dict{String,Any}}`: Optional metadata for protocol extensions
"""
Base.@kwdef struct ImageContent <: Content
    type::String = "image"
    data::Vector{UInt8}
    mime_type::String
    annotations::Union{Nothing,Dict{String,Any}} = nothing
    _meta::Union{Nothing,Dict{String,Any}} = nothing
end

"""
    AudioContent(; type::String="audio", data::Vector{UInt8}, mime_type::String,
                 annotations::Union{Nothing,Dict{String,Any}}=nothing,
                 _meta::Union{Nothing,Dict{String,Any}}=nothing) <: Content

Audio content for messages and tool responses (protocol 2025-03-26+).

# Fields
- `type::String`: Content type identifier (always "audio")
- `data::Vector{UInt8}`: Raw audio data (automatically base64-encoded when serialized)
- `mime_type::String`: MIME type of the audio (e.g., "audio/wav"), serialized as `mimeType`
- `annotations::Union{Nothing,Dict{String,Any}}`: Optional annotations for the client
- `_meta::Union{Nothing,Dict{String,Any}}`: Optional metadata for protocol extensions
"""
Base.@kwdef struct AudioContent <: Content
    type::String = "audio"
    data::Vector{UInt8}
    mime_type::String
    annotations::Union{Nothing,Dict{String,Any}} = nothing
    _meta::Union{Nothing,Dict{String,Any}} = nothing
end

"""
    TextResourceContents(; uri::URI, mime_type::String="text/plain", text::String) <: ResourceContents

Text content for resources in the MCP protocol.

# Fields
- `uri::URI`: Resource identifier
- `mime_type::String`: MIME type of the text content
- `text::String`: The actual text content
"""
Base.@kwdef struct TextResourceContents <: ResourceContents
    uri::URI
    mime_type::String = "text/plain"
    text::String
end

"""
    BlobResourceContents(; uri::URI, mime_type::String="application/octet-stream", 
                        blob::Vector{UInt8}) <: ResourceContents

Binary content for resources.

# Fields
- `uri::URI`: Resource identifier
- `mime_type::String`: MIME type of the binary content
- `blob::Vector{UInt8}`: Raw binary data (automatically base64-encoded when serialized)
"""
Base.@kwdef struct BlobResourceContents <: ResourceContents
    uri::URI
    mime_type::String = "application/octet-stream"
    blob::Vector{UInt8}
end

"""
    EmbeddedResource(; type::String="resource", resource::Dict{String,Any},
                     annotations::Union{Nothing,Dict{String,Any}}=nothing,
                     _meta::Union{Nothing,Dict{String,Any}}=nothing) <: Content

Embedded resource content for inline resource data.

# Fields
- `type::String`: Content type identifier (always "resource")
- `resource::Dict{String,Any}`: The embedded resource data
- `annotations::Union{Nothing,Dict{String,Any}}`: Optional annotations for the client
- `_meta::Union{Nothing,Dict{String,Any}}`: Optional metadata for protocol extensions
"""
Base.@kwdef struct EmbeddedResource <: Content
    type::String = "resource"
    resource::Dict{String,Any}
    annotations::Union{Nothing,Dict{String,Any}} = nothing
    _meta::Union{Nothing,Dict{String,Any}} = nothing
end

"""
    ResourceLink(; type::String="resource_link", uri::String, name::String,
                 description::Union{String,Nothing}=nothing,
                 mime_type::Union{String,Nothing}=nothing,
                 title::Union{String,Nothing}=nothing,
                 annotations::Union{Nothing,Dict{String,Any}}=nothing,
                 _meta::Union{Nothing,Dict{String,Any}}=nothing) <: Content

Link to a resource a tool result can reference without embedding it (protocol 2025-06-18).
Serialized per the MCP spec as `{"type": "resource_link", "uri": ..., "name": ..., ...}`.

# Fields
- `type::String`: Content type identifier (always "resource_link")
- `uri::String`: URI of the linked resource
- `name::String`: Name of the resource
- `description::Union{String,Nothing}`: Optional description of the resource
- `mime_type::Union{String,Nothing}`: Optional MIME type, serialized as `mimeType`
- `size::Union{Int,Nothing}`: Optional resource size in bytes
- `title::Union{String,Nothing}`: Optional human-readable title
- `annotations::Union{Nothing,Dict{String,Any}}`: Optional annotations for the client
- `_meta::Union{Nothing,Dict{String,Any}}`: Optional metadata for protocol extensions
"""
Base.@kwdef struct ResourceLink <: Content
    type::String = "resource_link"
    uri::String
    name::String
    description::Union{String,Nothing} = nothing
    mime_type::Union{String,Nothing} = nothing
    size::Union{Int,Nothing} = nothing
    title::Union{String,Nothing} = nothing
    annotations::Union{Nothing,Dict{String,Any}} = nothing
    _meta::Union{Nothing,Dict{String,Any}} = nothing
end

#==============================================================================
# 3b. Icon Type (MCP 2025-11-25)
==============================================================================#

"""
    MCPIcon(; src::String, mimeType=nothing, sizes=nothing, theme=nothing)

Icon metadata for tools, resources, prompts, and server info (MCP 2025-11-25).

# Fields
- `src::String`: URI pointing to the icon (http/https URL or data: URI)
- `mimeType::Union{String,Nothing}`: MIME type override (e.g., "image/png", "image/svg+xml")
- `sizes::Union{Vector{String},Nothing}`: Size hints (e.g., ["48x48", "any"])
- `theme::Union{String,Nothing}`: Which background the icon is designed for ("light" or "dark")
"""
Base.@kwdef struct MCPIcon
    src::String
    mimeType::Union{String,Nothing} = nothing
    sizes::Union{Vector{String},Nothing} = nothing
    theme::Union{String,Nothing} = nothing
end

"""
    icon_to_dict(icon::MCPIcon) -> LittleDict{String,Any}

Serialize an MCPIcon to a dictionary, omitting nothing fields.
"""
function icon_to_dict(icon::MCPIcon)
    d = LittleDict{String,Any}("src" => icon.src)
    !isnothing(icon.mimeType) && (d["mimeType"] = icon.mimeType)
    !isnothing(icon.sizes) && (d["sizes"] = icon.sizes)
    !isnothing(icon.theme) && (d["theme"] = icon.theme)
    return d
end

#==============================================================================
# 4. Tool Types
==============================================================================#

"""
    ToolParameter(; name::String, description::String, type::String, required::Bool=false,
                  default::Any=nothing, header::Union{String,Nothing}=nothing)

Define a parameter for an MCP tool.

# Fields
- `name::String`: The parameter name (used as the key in the params dictionary)
- `description::String`: Human-readable description of the parameter
- `type::String`: Type of the parameter as specified in the MCP schema (e.g., "string", "number", "boolean")
- `required::Bool`: Whether the parameter is required for tool invocation
- `default::Any`: Default value for the parameter if not provided (nothing means no default)
- `header::Union{String,Nothing}`: Optional SEP-2243 header-mirroring suffix,
  emitted as `x-mcp-header` in the generated schema: modern HTTP clients mirror
  the argument as an `Mcp-Param-<header>` request header (for routing), which
  the server validates against the body
"""
Base.@kwdef struct ToolParameter
    name::String
    description::String
    type::String
    required::Bool = false
    default::Any = nothing
    header::Union{String,Nothing} = nothing
end

# Back-compat: the pre-header five-field positional shape still constructs.
# GENERIC (untyped) like the released autogenerated constructor, whose
# converting method accepted convertible argument types
ToolParameter(name, description, type, required, default) =
    ToolParameter(name, description, type, required, default, nothing)

"""
    MCPTool(; name::String, description::String, parameters::Vector{ToolParameter}=ToolParameter[],
          input_schema::Union{Nothing,AbstractDict}=nothing, handler::Function,
          return_type::Type=Vector{Content}) <: Tool

Implement a tool that can be invoked by clients in the MCP protocol.

# Fields
- `name::String`: Unique identifier for the tool
- `description::String`: Human-readable description of the tool's purpose
- `parameters::Vector{ToolParameter}`: Simple parameters (ignored if input_schema is provided)
- `input_schema::Union{Nothing,AbstractDict}`: Raw JSON Schema for complex parameter types
- `handler::Function`: Function that implements the tool's functionality
- `return_type::Type`: Expected return type of the handler (defaults to Vector{Content})
- `annotations::Union{Nothing,Dict{String,Any}}`: Optional tool annotations (behavioral
  hints for clients), e.g. `Dict("readOnlyHint" => true, "destructiveHint" => false,
  "idempotentHint" => true, "openWorldHint" => false). Emitted verbatim in `tools/list`.
- `output_schema::Union{Nothing,AbstractDict}`: Optional JSON Schema for the tool's
  structured result, emitted as `outputSchema` in `tools/list`. Pair it with a
  `CallToolResult(structured_content=…)` so clients can validate the structured output.
- `_meta::Union{Nothing,Dict{String,Any}}`: Optional metadata for protocol extensions,
  emitted verbatim in `tools/list` when set
- `task_support::Symbol`: Task-augmented execution support (MCP 2025-11-25, experimental):
  `:forbidden` (default — calls run synchronously), `:optional` (client may run the call
  as a task), or `:required` (client must run the call as a task). Emitted as
  `execution.taskSupport` in `tools/list` for clients that negotiated 2025-11-25.
- `required_scopes::Vector{String}`: OAuth scopes the caller must hold to invoke this
  tool. Enforced at `tools/call` dispatch when the request carries an authenticated
  principal (HTTP auth active): every listed scope must be present on
  `ctx.authenticated_user.scopes` or the call is refused with an insufficient-scope
  error. Empty (default) means no per-tool requirement. When auth is not configured
  (no authenticated user) the check is skipped — the server performs no authorization.
  Not emitted in `tools/list` (it is server-side policy, not part of the tool's schema).

# Parameter Definition
Tools can define parameters in two ways:

1. **Simple parameters** using `parameters::Vector{ToolParameter}`:
   Good for flat schemas with basic types (string, number, boolean).

2. **Complex schemas** using `input_schema::AbstractDict`:
   Supports arrays, enums, nested objects, and any valid JSON Schema.
   When provided, `input_schema` takes precedence over `parameters`.

# Handler Return Types
The tool handler can return various types which are automatically converted:
- An instance of the specified Content type (TextContent, ImageContent, etc.)
- A Vector{<:Content} for multiple content items (can mix TextContent, ImageContent, etc.)
- A Dict (automatically converted to JSON and wrapped in TextContent)
- A String (automatically wrapped in TextContent)
- A Tuple{Vector{UInt8}, String} (automatically wrapped in ImageContent)
- A CallToolResult object for full control over the response (including error handling)

When return_type is Vector{Content} (default), single Content items are automatically wrapped in a vector.
Note: When returning CallToolResult directly, the return_type field is ignored.
"""
Base.@kwdef struct MCPTool <: Tool
    name::String
    description::String
    parameters::Vector{ToolParameter} = ToolParameter[]
    input_schema::Union{Nothing,AbstractDict} = nothing
    handler::Function
    return_type::Type = Vector{Content}  # Can be Content subtype or Vector{<:Content}
    title::Union{String,Nothing} = nothing
    icons::Union{Vector{MCPIcon},Nothing} = nothing
    annotations::Union{Nothing,Dict{String,Any}} = nothing
    output_schema::Union{Nothing,AbstractDict} = nothing
    _meta::Union{Nothing,Dict{String,Any}} = nothing  # emitted verbatim in tools/list when set
    task_support::Symbol = :forbidden  # :forbidden | :optional | :required (MCP Tasks, experimental)
    required_scopes::Vector{String} = String[]  # OAuth scopes required to call this tool (enforced when HTTP auth is active)
end

#==============================================================================
# 5. Prompt Types
==============================================================================#

"""
    PromptArgument(; name::String, description::String="", required::Bool=false,
                  title::Union{String,Nothing}=nothing)

Define an argument that a prompt template can accept.

# Fields
- `name::String`: The argument name (used in template placeholders)
- `description::String`: Human-readable description of the argument
- `required::Bool`: Whether the argument is required when using the prompt
- `title::Union{String,Nothing}`: Optional human-friendly display name
"""
Base.@kwdef struct PromptArgument
    name::String
    description::String = ""
    required::Bool = false
    title::Union{String,Nothing} = nothing
end

"""
    PromptMessage(; content::Union{TextContent, ImageContent, AudioContent, ResourceLink, EmbeddedResource}, role::Role=user)

Represent a single message in a prompt template.

# Fields
- `content::Union{TextContent, ImageContent, AudioContent, ResourceLink, EmbeddedResource}`: The content of the message
- `role::Role`: Whether this message is from the user or assistant (defaults to user)
"""
Base.@kwdef struct PromptMessage
    content::Union{TextContent, ImageContent, AudioContent, ResourceLink, EmbeddedResource}
    role::Role = user  # Set default in the kwdef constructor
end

"""
    PromptMessage(content::Union{TextContent, ImageContent, AudioContent, ResourceLink, EmbeddedResource}) -> PromptMessage

Create a prompt message with only content (role defaults to user).

# Arguments
- `content::Union{TextContent, ImageContent, AudioContent, ResourceLink, EmbeddedResource}`: The message content

# Returns
- `PromptMessage`: A new prompt message with the default user role
"""
function PromptMessage(content::Union{TextContent, ImageContent, AudioContent, ResourceLink, EmbeddedResource})
    PromptMessage(content = content)
end

"""
    MCPPrompt(; name::String, description::String="",
            arguments::Vector{PromptArgument}=PromptArgument[],
            messages::Vector{PromptMessage}=PromptMessage[],
            title::Union{String,Nothing}=nothing,
            icons::Union{Vector{MCPIcon},Nothing}=nothing,
            completions::Union{Nothing,Dict{String,Any}}=nothing,
            handler::Union{Function,Nothing}=nothing)

Implement a prompt or prompt template as defined in the MCP schema.
Prompts can include variables that are replaced with arguments when retrieved.

A prompt is either a template (`messages`, with `{variable}` placeholders filled
from the arguments) or dynamic (`handler`, a function that builds the messages on
each `prompts/get`). When `handler` is set, `messages` is not used.

# Fields
- `name::String`: Unique identifier for the prompt
- `description::String`: Human-readable description of the prompt's purpose
- `arguments::Vector{PromptArgument}`: Arguments that this prompt accepts
- `messages::Vector{PromptMessage}`: The sequence of messages in the prompt
- `title::Union{String,Nothing}`: Optional human-friendly display name
- `icons::Union{Vector{MCPIcon},Nothing}`: Optional icons for UI display
- `_meta::Union{Nothing,Dict{String,Any}}`: Optional metadata for protocol extensions,
  emitted verbatim in `prompts/list` when set
- `completions::Union{Nothing,Dict{String,Any}}`: Optional `completion/complete`
  sources per argument name: a `Vector{String}` (served filtered by prefix
  against the partial value) or a function `value -> values` /
  `(value, context_args) -> values` returning the suggestions
- `handler::Union{Function,Nothing}`: Optional function `args -> messages` or
  `(args, ctx) -> messages` called on each `prompts/get` with the supplied
  arguments (a `String` to `String` dictionary). It returns a `PromptMessage`, a
  content value, a string, or a vector of these. On a 2026-07-28 request it may
  instead return [`InputRequired`](@ref) to ask the client for input first; it then
  runs again on the client's retry, with `input_responses(ctx)` filled
"""
Base.@kwdef struct MCPPrompt
    name::String
    description::String = ""
    arguments::Vector{PromptArgument} = PromptArgument[]
    messages::Vector{PromptMessage} = PromptMessage[]
    title::Union{String,Nothing} = nothing
    icons::Union{Vector{MCPIcon},Nothing} = nothing
    _meta::Union{Nothing,Dict{String,Any}} = nothing  # emitted verbatim in prompts/list when set
    completions::Union{Nothing,Dict{String,Any}} = nothing  # completion/complete sources per argument
    handler::Union{Function,Nothing} = nothing  # builds the messages per prompts/get; may return InputRequired (MRTR)
end

# Back-compat: the earlier positional shapes still construct: seven fields
# (pre-completions) and eight (pre-handler).
# GENERIC (untyped) like the released autogenerated constructor, whose converting
# method accepted e.g. `[]` for the vectors and SubString names — an exactly-typed
# forwarder would restore only half the released surface
MCPPrompt(name, description, arguments, messages, title, icons, _meta) =
    MCPPrompt(name, description, arguments, messages, title, icons, _meta, nothing, nothing)
MCPPrompt(name, description, arguments, messages, title, icons, _meta, completions) =
    MCPPrompt(name, description, arguments, messages, title, icons, _meta, completions, nothing)

"""
    MCPPrompt(name::String, description::String, arguments::Vector{PromptArgument}, text::String) -> MCPPrompt

Create a prompt with a single text message.

# Arguments
- `name::String`: Unique identifier for the prompt
- `description::String`: Human-readable description
- `arguments::Vector{PromptArgument}`: Arguments the prompt accepts
- `text::String`: Text content for the prompt message

# Returns
- `MCPPrompt`: A new prompt with a single user message containing the text
"""
function MCPPrompt(name::String, description::String, arguments::Vector{PromptArgument}, text::String)
    MCPPrompt(
        name = name,
        description = description,
        arguments = arguments,
        messages = [PromptMessage(content = TextContent(text = text), role = user)]
    )
end

#==============================================================================
# 6. Resource Types
==============================================================================#

"""
    MCPResource <: Resource

Implement a resource that clients can access in the MCP protocol.
Resources represent data that can be read by models and tools.

# Fields
- `uri::URI`: Unique identifier for the resource
- `name::String`: Human-readable name for the resource
- `description::String`: Detailed description of the resource
- `mime_type::String`: MIME type of the resource data
- `data_provider::Function`: Zero-argument function returning the resource data for
  `resources/read`. Return a `TextResourceContents`/`BlobResourceContents` (or a vector
  of them) for full control — `BlobResourceContents` is how binary resources are served
  (base64 `blob` on the wire). A `String` is used as the text verbatim; any other value
  is JSON-encoded into a text contents entry with the resource's `mime_type`.
- `annotations::AbstractDict{String,Any}`: Additional metadata for the resource
"""
struct MCPResource <: Resource
    uri::URI
    name::String
    description::String
    mime_type::String
    data_provider::Function
    annotations::AbstractDict{String,Any}
    title::Union{String,Nothing}
    icons::Union{Vector{MCPIcon},Nothing}
    _meta::Union{Nothing,Dict{String,Any}}  # emitted verbatim in resources/list when set
end

"""
    MCPResource(; uri, name::String="", description::String="",
              mime_type::String="application/json", data_provider::Function,
              annotations::AbstractDict{String,Any}=LittleDict{String,Any}(),
              title::Union{String,Nothing}=nothing,
              icons::Union{Vector{MCPIcon},Nothing}=nothing) -> MCPResource

Create a resource with automatic URI conversion from strings or URIs.

# Arguments
- `uri`: String or URI identifier for the resource
- `name::String`: Human-readable name for the resource
- `description::String`: Detailed description
- `mime_type::String`: MIME type of the resource
- `data_provider::Function`: Zero-argument function returning the resource data
  (`ResourceContents`/vector for full control incl. binary `blob`; `String` verbatim;
  anything else JSON-encoded — see `MCPResource` field docs)
- `annotations::AbstractDict{String,Any}`: Additional metadata for the resource
- `title::Union{String,Nothing}`: Optional human-friendly display name
- `icons::Union{Vector{MCPIcon},Nothing}`: Optional icons for UI display
- `_meta::Union{Nothing,Dict{String,Any}}`: Optional metadata for protocol extensions,
  emitted verbatim in `resources/list` when set

# Returns
- `MCPResource`: A new resource with the provided configuration
"""
function MCPResource(; uri,
    name::String = "",
    description::String = "",
    mime_type::String = "application/json",
    data_provider::Function,
    annotations::AbstractDict{String,Any} = LittleDict{String,Any}(),
    title::Union{String,Nothing} = nothing,
    icons::Union{Vector{MCPIcon},Nothing} = nothing,
    _meta::Union{Nothing,Dict{String,Any}} = nothing)
    uri_obj = uri isa URI ? uri : URI(uri)
    MCPResource(uri_obj, name, description, mime_type, data_provider, annotations, title, icons, _meta)
end

"""
    ResourceTemplate(; name::String, uri_template::String,
                   mime_type::Union{String,Nothing}=nothing, description::String="",
                   title::Union{String,Nothing}=nothing,
                   icons::Union{Vector{MCPIcon},Nothing}=nothing,
                   data_provider::Union{Function,Nothing}=nothing,
                   _meta::Union{Nothing,Dict{String,Any}}=nothing)

Define a parameterized family of resources: an RFC 6570 URI template (level-1 `{var}`
placeholders, advertised via `resources/templates/list`) plus a provider that serves
any `resources/read` whose URI matches the template.

# Fields
- `name::String`: Name of the resource template
- `uri_template::String`: URI template with `{var}` placeholders; each placeholder
  matches one path segment (no `/`)
- `mime_type::Union{String,Nothing}`: MIME type shared by all matching resources
- `description::String`: Human-readable description of the template
- `title::Union{String,Nothing}`: Optional human-friendly display name
- `icons::Union{Vector{MCPIcon},Nothing}`: Optional icons for UI display
- `data_provider::Union{Function,Nothing}`: Called for a matching `resources/read` as
  `provider(uri::String)` — or opt into `provider(uri::String, vars::Dict{String,String})`
  to receive the extracted template variables. Return values follow the same contract as
  `MCPResource` providers (`ResourceContents`/vector, `String` verbatim, JSON fallback).
  Templates without a provider are advertised but not readable.
- `_meta::Union{Nothing,Dict{String,Any}}`: Optional metadata for protocol extensions,
  emitted verbatim in `resources/templates/list` when set
- `completions::Union{Nothing,Dict{String,Any}}`: Optional `completion/complete`
  sources per template variable name: a `Vector{String}` (served filtered by
  prefix against the partial value) or a function `value -> values` /
  `(value, context_args) -> values` returning the suggestions
"""
Base.@kwdef struct ResourceTemplate
    name::String
    uri_template::String
    mime_type::Union{String,Nothing} = nothing
    description::String = ""
    title::Union{String,Nothing} = nothing
    icons::Union{Vector{MCPIcon},Nothing} = nothing
    data_provider::Union{Function,Nothing} = nothing  # provider(uri) or provider(uri, vars); see resources/read routing
    _meta::Union{Nothing,Dict{String,Any}} = nothing  # emitted verbatim in resources/templates/list when set
    completions::Union{Nothing,Dict{String,Any}} = nothing  # completion/complete sources per template variable
end

# Back-compat: the pre-0.5.4 six-field positional shape still constructs
ResourceTemplate(name::String, uri_template::String, mime_type::Union{String,Nothing},
                 description::String, title::Union{String,Nothing},
                 icons::Union{Vector{MCPIcon},Nothing}) =
    ResourceTemplate(name, uri_template, mime_type, description, title, icons, nothing, nothing, nothing)

# Back-compat: the pre-completions eight-field positional shape still constructs.
# GENERIC (untyped) like the released autogenerated constructor (see the
# MCPPrompt shim above for why)
ResourceTemplate(name, uri_template, mime_type, description, title, icons,
                 data_provider, _meta) =
    ResourceTemplate(name, uri_template, mime_type, description, title, icons,
                     data_provider, _meta, nothing)

#==============================================================================
# 7. Subscription and Progress Types
==============================================================================#

"""
    Subscription(; uri::String, callback::Function, created_at::DateTime=now())

Define a subscription to resource updates in the MCP protocol.

# Fields
- `uri::String`: The URI of the subscribed resource
- `callback::Function`: Function to call when the resource is updated
- `created_at::DateTime`: When the subscription was created
"""
Base.@kwdef struct Subscription
    uri::String
    callback::Function
    created_at::DateTime = now()
end

"""
    Progress(; token::Union{String,Int}, current::Float64, 
            total::Union{Float64,Nothing}=nothing, message::Union{String,Nothing}=nothing)

Track progress of long-running operations in the MCP protocol.

# Fields
- `token::Union{String,Int}`: Unique identifier for the progress tracker
- `current::Float64`: Current progress value
- `total::Union{Float64,Nothing}`: Optional total expected value
- `message::Union{String,Nothing}`: Optional status message
"""
Base.@kwdef struct Progress
    token::Union{String,Int}
    current::Float64
    total::Union{Float64,Nothing} = nothing
    message::Union{String,Nothing} = nothing
end

#==============================================================================
# 8. Server Configuration Types
==============================================================================#

"""
    ServerConfig(; name::String, version::String="1.0.0",
               description::String="", capabilities::Vector{Capability}=Capability[],
               instructions::String="",
               title::Union{String,Nothing}=nothing,
               icons::Union{Vector{MCPIcon},Nothing}=nothing)

Define configuration settings for an MCP server instance.

# Fields
- `name::String`: The server name shown to clients
- `version::String`: Server implementation version (e.g., "1.0.0", "2.3.1") - YOUR server's version, not the protocol version
- `description::String`: Human-readable server description
- `capabilities::Vector{Capability}`: Protocol capabilities supported by the server
- `instructions::String`: Usage instructions for clients
- `title::Union{String,Nothing}`: Optional human-friendly display name
- `icons::Union{Vector{MCPIcon},Nothing}`: Optional icons for UI display
"""
Base.@kwdef struct ServerConfig
    name::String
    version::String = "1.0.0"  # Default server version for convenience
    description::String = ""
    capabilities::Vector{Capability} = Capability[]
    instructions::String = ""
    title::Union{String,Nothing} = nothing
    icons::Union{Vector{MCPIcon},Nothing} = nothing
end

"""
    ServerState()

Track the internal state of an MCP server during operation.

# Fields
- `initialized::Bool`: Whether the server has been initialized by a client
- `running::Bool`: Whether the server main loop is active
- `last_request_id::Int`: Last used request ID for server-initiated requests
- `pending_requests::Dict{RequestId,String}`: Map of request IDs to method names
- `protocol_version::Union{String,Nothing}`: MCP protocol version negotiated during initialization (see `negotiate_version`), or `nothing` before the client initializes. Not data-raced: all handler execution is serialized through `run_server_loop`
- `wire_subscriptions::Set{String}`: Resource URIs the client subscribed to via `resources/subscribe`
- `log_level::Union{LogLevel,Nothing}`: The level the client chose with `logging/setLevel`

One value belongs to one legacy session. A stdio server has one; over HTTP each client
that initializes has its own (`HttpSession`).
"""
mutable struct ServerState
    initialized::Bool
    running::Bool
    last_request_id::Int
    pending_requests::Dict{RequestId, String}  # method name for each pending request
    protocol_version::Union{String,Nothing}    # negotiated MCP protocol version (set on initialize)
    wire_subscriptions::Set{String}            # URIs subscribed via resources/subscribe
    log_level::Union{LogLevel,Nothing}         # chosen via logging/setLevel

    ServerState() = new(false, false, 0, Dict(), nothing, Set{String}(), nothing)
end

# Server type moved to server_types.jl to resolve Transport dependency

"""
    ServerError(message::String) <: Exception

Exception type for MCP server-specific errors.

# Fields
- `message::String`: The error message describing what went wrong
"""
struct ServerError <: Exception
    message::String
end

#==============================================================================
# 9. Utility Functions and Type Conversions
==============================================================================#

"""
    convert(::Type{URI}, s::String) -> URI

Convert a string to a URI object.

# Arguments
- `s::String`: The string to convert

# Returns
- `URI`: The resulting URI object
"""
Base.convert(::Type{URI}, s::String) = URI(s)

# Pretty printing
Base.show(io::IO, config::ServerConfig) = print(io, "ServerConfig($(config.name) v$(config.version))")