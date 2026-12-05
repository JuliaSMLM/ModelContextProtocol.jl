# ext/ModelContextProtocolStructTypesExt.jl

"""
    ModelContextProtocolStructTypesExt

Loaded when StructTypes is, which JSON3 also loads.
It keeps two things working that the move from JSON3 to JSON.jl would otherwise break: the StructTypes mapping of this package's own types, so `JSON3.write` of a `CallToolResult` still gives `isError`, and a provider type's own StructTypes mapping (`StructTypes.lower`, `names`, `excludes`, `omitempties`) when this package writes it.
"""
module ModelContextProtocolStructTypesExt

using ModelContextProtocol
using StructTypes
using Dates: TimeType
using OrderedCollections: LittleDict

const MCP = ModelContextProtocol

# --- this package's types, mapped for JSON3 users as before the move to JSON.jl ---

for T in (MCP.TextContent, MCP.ImageContent, MCP.AudioContent, MCP.TextResourceContents,
          MCP.BlobResourceContents, MCP.EmbeddedResource, MCP.ClientCapabilities,
          MCP.Implementation, MCP.InitializeParams, MCP.RequestMeta, MCP.ErrorInfo,
          MCP.ListResourcesParams, MCP.ListPromptsParams, MCP.GetPromptParams,
          MCP.PromptMessage, MCP.MCPPrompt)
    @eval StructTypes.StructType(::Type{$T}) = StructTypes.Struct()
end
StructTypes.StructType(::Type{T}) where {T<:MCP.RequestParams} = StructTypes.Struct()
StructTypes.StructType(::Type{T}) where {T<:MCP.ResponseResult} = StructTypes.Struct()

# A prompt's handler is code, not data.
StructTypes.excludes(::Type{MCP.MCPPrompt}) = (:handler,)
StructTypes.omitempties(::Type{MCP.ClientCapabilities}) = (:experimental, :roots, :sampling)
StructTypes.omitempties(::Type{MCP.ListPromptsResult}) = (:nextCursor,)
StructTypes.names(::Type{MCP.CallToolResult}) = ((:is_error, :isError), (:structured_content, :structuredContent))
StructTypes.omitempties(::Type{MCP.CallToolResult}) = (:structured_content, :_meta)

# --- a provider type's own mapping, applied when this package writes it ---

# Values JSON.jl writes natively, and this package's own types, which follow the package's JSON.jl rules.
_native(x) = x isa Union{AbstractString,Number,Bool,Nothing,Missing,Symbol,AbstractDict,
                         AbstractVector,Tuple,NamedTuple,TimeType,Base.UUID} ||
             parentmodule(typeof(x)) === MCP

"""
    structtypes_wire_value(x) -> Any

Lower `x` the way JSON3 wrote it: a `CustomStruct` by its `StructTypes.lower`, a `StringType` as its string, and a `Struct` with `names`, `excludes` or `omitempties` as a dictionary that applies them.
Any other value is returned unchanged, for JSON.jl to write by its own rules.

# Arguments
- `x`: A value supplied by a handler or provider

# Returns
- `Any`: The value to write in place of `x`, or `x` itself
"""
function structtypes_wire_value(@nospecialize(x))
    _native(x) && return x
    T = typeof(x)
    st = StructTypes.StructType(T)
    if st isa StructTypes.CustomStruct
        return StructTypes.lower(x)
    elseif st isa StructTypes.StringType
        return string(x)
    elseif st isa Union{StructTypes.Struct,StructTypes.Mutable} && isstructtype(T)
        renames = StructTypes.names(T)
        excluded = StructTypes.excludes(T)
        omit = StructTypes.omitempties(T)
        # Without any of them, JSON3's field-by-field form is the one JSON.jl writes anyway.
        (isempty(renames) && isempty(excluded) && (omit === false || omit == ())) && return x
        out = LittleDict{String,Any}()
        for i in 1:fieldcount(T)
            field = fieldname(T, i)
            field in excluded && continue
            isdefined(x, i) || continue
            if (omit === true || (omit isa Tuple && field in omit)) && StructTypes.isempty(T, x, i)
                continue
            end
            key = field
            for (julia_name, json_name) in renames
                julia_name === field && (key = json_name; break)
            end
            out[String(key)] = getfield(x, i)
        end
        return out
    end
    return x
end

__init__() = (MCP.USER_WIRE_LOWER[] = structtypes_wire_value)

end # module
