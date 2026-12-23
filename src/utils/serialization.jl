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
    Lowered(value)

A value that came out of `JSON.lower`. JSON.jl asks `JSON.lower` of everything it writes; this
answers with the value itself, so that it is not lowered a second time.
"""
struct Lowered
    value::Any
end
JSON.StructUtils.lower(x::Lowered) = x.value

"""
    USER_WIRE_LOWER

The function that puts what a handler or provider returned in the form its types say in
StructTypes, and tells whether one did. The StructTypes extension installs it when
StructTypes is loaded; JSON.jl's own rules (`JSON.lower`, field tags) need nothing here,
since JSON.jl applies them.
"""
const USER_WIRE_LOWER = Ref{Any}((x, look) -> (x, false))

"""
    mapped_wire_value(x, look::Bool=false) -> (value, found::Bool)

`x` with every value of a StructTypes-mapped type in its mapped form, and whether it held
one. Runs in the newest world: StructTypes, a type or its mapping may be defined after the
server loop started. With `look`, no generator is run and no `JSON.lower` called.
"""
mapped_wire_value(@nospecialize(x), look::Bool = false) =
    Base.invokelatest(USER_WIRE_LOWER[], x, look)::Tuple{Any,Bool}

wire_value(@nospecialize(x)) = first(mapped_wire_value(x))

"""
    wire_json(x) -> String

Write `x` as the text of a protocol message: values of a caller's types in their own mapped
form, and what is not UTF-8 replaced (see [`valid_utf8`](@ref)).

# Arguments
- `x`: The value to serialize

# Returns
- `String`: The JSON text
"""
wire_json(@nospecialize(x))::String = valid_utf8(Base.invokelatest(JSON.json, wire_value(x))::String)

# Types whose entries are what they show: a dictionary type of a caller may have a mapping
plain_container(@nospecialize(x)) = parentmodule(typeof(x)) in (Base, Core, OrderedCollections, JSON)

"""
    wire_entries(x::AbstractDict) -> AbstractDict

The entries of a dictionary a caller returned, to merge with others: of a type of the
caller's, those its mapping leaves, and not those it holds.
"""
function wire_entries(x::AbstractDict)
    plain_container(x) && return x
    entries = JSON.parse(wire_json(x))
    entries isa AbstractDict ? entries : LittleDict{String,Any}()
end

"""
    wire_text(x::AbstractString) -> String

The text a caller returned; of a string type of the caller's, what its mapping makes of it.
"""
function wire_text(x::AbstractString)::String
    plain_container(x) && return String(x)
    json = wire_json(x)
    text = JSON.parse(json)
    text isa AbstractString ? String(text) : json
end
