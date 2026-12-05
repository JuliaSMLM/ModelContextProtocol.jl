# src/utils/serialization.jl

"""
    JSON serialization rules for MCP types

JSON.jl serializes structs by field name. Wire-key renames live on the struct
definitions as `JSON.@kwarg` field tags (e.g. `CallToolResult.is_error` → `isError`);
the type-level `omit_null`/`omit_empty` rules below drop optional fields from the wire.
"""

"""
    JSON.omit_null(::Type{ClientCapabilities}) -> Bool

Omit `nothing`-valued capability fields (`experimental`, `roots`, `sampling`) from JSON.
"""
JSON.omit_null(::Type{ClientCapabilities}) = true

"""
    JSON.omit_empty(::Type{ClientCapabilities}) -> Bool

Omit empty capability objects from JSON.
"""
JSON.omit_empty(::Type{ClientCapabilities}) = true

"""
    StructUtils.fieldtags(::StructUtils.StructStyle, ::Type{MCPPrompt}) -> NamedTuple

Leave a prompt's `handler` out of its JSON form.
A handler is code, not data, so the JSON form is the same for a static prompt as before the field existed.
The tag is supplied through this method rather than on the struct definition, because `MCPPrompt` keeps `Base.@kwdef` and its hand-written back-compat constructors.
"""
JSON.StructUtils.fieldtags(::JSON.StructUtils.StructStyle, ::Type{MCPPrompt}) = (handler = (json = (ignore = true,),),)

"""
    JSON.omit_null(::Type{ListPromptsResult}) -> Bool

Omit `nextCursor` from JSON when it is `nothing`.
"""
JSON.omit_null(::Type{ListPromptsResult}) = true

"""
    JSON.omit_null(::Type{CallToolResult}) -> Bool

Omit `structuredContent` and `_meta` from the response when they are `nothing`, so
tools that don't use them emit no `structuredContent`/`_meta` keys.
"""
JSON.omit_null(::Type{CallToolResult}) = true

"""
    content2dict(content::Content) -> Dict{String,Any}

Convert a Content object to its dictionary representation for JSON serialization.

# Arguments
- `content::Content`: The content object to convert

# Returns
- `Dict{String,Any}`: Dictionary representation of the content

# Examples
```julia
text_content = TextContent(text="Hello", type="text")
dict = content2dict(text_content)
# Returns: Dict("type" => "text", "text" => "Hello", "annotations" => Dict())
```
"""
function content2dict end

# TextContent conversion
function content2dict(content::TextContent)
    result = LittleDict{String,Any}(
        "type" => "text",
        "text" => content.text
    )
    # Add optional fields if present
    !isnothing(content.annotations) && (result["annotations"] = content.annotations)
    !isnothing(content._meta) && (result["_meta"] = content._meta)
    return result
end

# ImageContent conversion
function content2dict(content::ImageContent)
    result = LittleDict{String,Any}(
        "type" => "image",
        "data" => base64encode(content.data),
        "mimeType" => content.mime_type
    )
    # Add optional fields if present
    !isnothing(content.annotations) && (result["annotations"] = content.annotations)
    !isnothing(content._meta) && (result["_meta"] = content._meta)
    return result
end

# AudioContent conversion
function content2dict(content::AudioContent)
    result = LittleDict{String,Any}(
        "type" => "audio",
        "data" => base64encode(content.data),
        "mimeType" => content.mime_type
    )
    # Add optional fields if present
    !isnothing(content.annotations) && (result["annotations"] = content.annotations)
    !isnothing(content._meta) && (result["_meta"] = content._meta)
    return result
end

# EmbeddedResource conversion
function content2dict(content::EmbeddedResource)
    result = LittleDict{String,Any}(
        "type" => "resource",
        "resource" => content.resource
    )
    # Add optional fields if present
    !isnothing(content.annotations) && (result["annotations"] = content.annotations)
    !isnothing(content._meta) && (result["_meta"] = content._meta)
    return result
end

# ResourceLink conversion (new in MCP protocol 2025-06-18)
function content2dict(content::ResourceLink)
    result = LittleDict{String,Any}(
        "type" => "resource_link",
        "uri" => content.uri,
        "name" => content.name
    )

    # Add optional fields if present
    !isnothing(content.description) && (result["description"] = content.description)
    !isnothing(content.mime_type) && (result["mimeType"] = content.mime_type)
    !isnothing(content.size) && (result["size"] = content.size)
    !isnothing(content.title) && (result["title"] = content.title)
    !isnothing(content.annotations) && (result["annotations"] = content.annotations)
    !isnothing(content._meta) && (result["_meta"] = content._meta)

    return result
end

# Generic fallback for unknown content types
function content2dict(content::Content)
    throw(ArgumentError("Unsupported content type: $(typeof(content))"))
end

# Let `Content` objects be placed directly into fields/collections typed
# `Dict{String,Any}` — notably `CallToolResult.content::Vector{Dict{String,Any}}`. Tool
# handlers (and the docs) construct
# `CallToolResult(content = [TextContent(...)], is_error = true)`; without this method the
# per-element field conversion throws `MethodError(convert, Dict{String,Any}, TextContent)`.
# Routing through `content2dict` makes the wire shape identical to the auto-wrap path.
Base.convert(::Type{Dict{String,Any}}, content::Content) = Dict{String,Any}(content2dict(content))


"""
    WireStyle()

The JSON.jl style for every value this package writes to the wire.
It behaves exactly as JSON.jl's default style, except that a value supplied by a handler or provider passes through `user_wire_value` first.
That is where a provider type's own wire mapping is applied, for example a `StructTypes.lower` method when StructTypes is loaded.
"""
struct WireStyle <: JSON.JSONStyle end

"""
    USER_WIRE_LOWER

The lowering applied to handler- and provider-supplied values before they are written, or `nothing` for none.
The StructTypes extension installs one that honors a type's StructTypes mapping, as JSON3 did.
"""
const USER_WIRE_LOWER = Ref{Any}(nothing)

"""
    user_wire_value(x) -> Any

Apply the installed provider lowering to `x`, repeating until it no longer changes, or return `x` when none is installed.

# Arguments
- `x`: A value supplied by a handler or provider

# Returns
- `Any`: The value to write
"""
function user_wire_value(@nospecialize(x))
    lower = USER_WIRE_LOWER[]
    lower === nothing && return x
    # A mapping may lower to another mapped type; the bound stops a mapping that never settles.
    for _ in 1:16
        y = lower(x)
        y === x && return x
        x = y
    end
    return x
end

# The writer calls applyany for a value held in an Any-typed container (Dict{String,Any}, Vector{Any}) whose type is not one JSON.jl writes natively, which is where provider values sit in tool results, structuredContent and resource data.
# A provider value in a concretely typed container or field is written by JSON.jl's own rules; define JSON.lower for such a type to control its form.
JSON.applyany(st::WireStyle, f, key, @nospecialize(value)) =
    f(key, JSON.StructUtils.lower(st, user_wire_value(value)))

"""
    wire_json(x) -> String

Serialize `x` for the wire with `WireStyle`, so provider values keep their own wire mapping.

# Arguments
- `x`: The value to serialize

# Returns
- `String`: The JSON text
"""
wire_json(x) = JSON.json(user_wire_value(x); style = WireStyle())
