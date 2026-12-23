# ext/ModelContextProtocolStructTypesExt.jl

"""
    ModelContextProtocolStructTypesExt

Loaded when StructTypes is, which JSON3 also loads.
It keeps two things working that the move from JSON3 to JSON.jl would otherwise break: the StructTypes mapping of this package's own types, so `JSON3.write` of a `CallToolResult` still gives `isError`, and a provider type's own StructTypes mapping (`StructTypes.lower`, `names`, `excludes`, `omitempties`) when this package writes it.
"""
module ModelContextProtocolStructTypesExt

using ModelContextProtocol
using StructTypes
using Dates: Dates, TimeType
using OrderedCollections: OrderedDict

const MCP = ModelContextProtocol
const JSON = ModelContextProtocol.JSON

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

# --- a caller's type with a mapping, wherever a value of it sits in what this package writes ---

const STYLE = JSON.JSONWriteStyle()

"""
    is_mapped(x) -> Bool

Whether the type of `x` says in StructTypes how it is written. `StructType` answers for every
type, so what counts is an answer other than the one StructTypes gives a type of that kind.
All other values are JSON.jl's to write: a type mapped with `JSON.lower` or field tags must
not lose them because some package loaded StructTypes.
"""
function is_mapped(@nospecialize(x))::Bool
    T = typeof(x)
    (parentmodule(T) === MCP || x isa Type) && return false
    st = StructTypes.StructType(x)
    usual = x isa Union{AbstractDict,Pair} ? StructTypes.DictType :
        x isa Union{AbstractArray,AbstractSet,Tuple} ? StructTypes.ArrayType :
        x isa Union{Nothing,Missing} ? StructTypes.NullType :
        x isa Bool ? StructTypes.BoolType :
        x isa Real ? StructTypes.NumberType :
        x isa Union{AbstractString,Symbol,Enum,AbstractChar,Base.UUID,TimeType,VersionNumber,
                    Cstring,Cwstring,Regex} ? StructTypes.StringType :
        x isa Function ? StructTypes.NoStructType :
        x isa Some ? StructTypes.CustomStruct :
        Union{StructTypes.Struct,StructTypes.SingletonType}
    st isa usual || return true
    st isa StructTypes.NumberType && return StructTypes.numbertype(T) !== T
    st isa StructTypes.Struct && return !(isempty(StructTypes.names(T)) && isempty(StructTypes.excludes(T)) &&
        StructTypes.omitempties(T) === () && isempty(StructTypes.keywordargs(T)))
    return false
end

# A `JSON.lower` written for the type itself wins over its StructTypes mapping. JSON.jl has
# rules of its own for lists, enums and dates, and asks a `JSON.lower(x)` for no such type:
# then the one written changes nothing, and the mapping stands
function has_own_lower(@nospecialize(x))::Bool
    lower = JSON.StructUtils.lower
    asked = which(lower, Tuple{typeof(STYLE),typeof(x)})
    asked === which(lower, Tuple{JSON.StructUtils.StructStyle,Any}) && (asked = which(lower, Tuple{typeof(x)}))
    asked.module ∉ (JSON, JSON.StructUtils)
end

# Values that hold no other value, and lists of them, are JSON.jl's to write
const Plain = Union{String,SubString{String},Symbol,Char,Bool,Base.BitInteger,Base.IEEEFloat,BigInt,BigFloat,
                    Nothing,Missing,Base.UUID,VersionNumber,Regex,Rational,Complex,Type,Module,
                    JSON.JSONText,JSON.Omit,JSON.Null}

"""
What a walk through a value knows: the values it is inside of, whether it met a mapped one,
and which types have a `JSON.lower` of their own. A walk that only looks (`look`), for a log
record, runs no generator and no `JSON.lower`: either can use up what it reads.
"""
struct Walk
    above::Vector{Any}
    found::Base.RefValue{Bool}
    own_lower::IdDict{Any,Bool}
    look::Bool
end

must_map(@nospecialize(x), walk::Walk) = is_mapped(x) && !lowers_itself(x, walk)
lowers_itself(@nospecialize(x), walk::Walk) = get!(() -> has_own_lower(x), walk.own_lower, typeof(x))

"""
    mapped_value(x, look::Bool=false) -> (value, found::Bool)

`x` in the form it is written in, with every value of a mapped type in it, at any depth, in
the form its mapping gives, as JSON3 wrote it; and whether there was one. Everything else is
left to JSON.jl, by the rules it has without StructTypes: each value is put through
`JSON.lower` once, and what that returned is what is written.

# Arguments
- `x`: A value supplied by a handler or provider
- `look::Bool`: Whether to leave alone what a look could use up (see `Walk`)

# Returns
- `Tuple{Any,Bool}`: The value to write in place of `x`, and whether it held a mapped value
"""
function mapped_value(@nospecialize(x), look::Bool = false)
    walk = Walk(Any[], Ref(false), IdDict{Any,Bool}(), look)
    value = written(x, walk, nothing)
    (value, walk.found[])
end

# `dateformat` is the one a mapping gives for the dates in x
function written(@nospecialize(x), walk::Walk, dateformat)
    x isa Plain && return x
    x isa MCP.Lowered && return keep_lowered(x.value, walk, dateformat)
    must_map(x, walk) && return mapped(x, walk, dateformat)
    x isa TimeType && return dateformat === nothing ? x : Dates.format(x, dateformat)
    x isa AbstractArray && eltype(x) <: Plain && return x
    walk.look && (x isa Base.Generator || lowers_itself(x, walk) || has_tags(x)) && return only_looked_at(x, walk)
    y = JSON.StructUtils.lower(STYLE, x)
    y === x ? parts(x, walk, dateformat) : keep_lowered(y, walk, dateformat)
end

function mapped(@nospecialize(x), walk::Walk, dateformat)
    walk.found[] = true
    inside(() -> mapped_form(StructTypes.StructType(x), x, walk, dateformat), x, walk)
end

has_tags(@nospecialize(x)) = !isempty(JSON.StructUtils.fieldtags(STYLE, typeof(x)))

# The name of the type stands for the value; its fields are only searched for a mapped one
function only_looked_at(@nospecialize(x), walk::Walk)
    is_mapped(x) && (walk.found[] = true)
    inside(x, walk) do
        foreach(i -> isdefined(x, i) && written(getfield(x, i), walk, nothing), 1:nfields(x))
    end
    string(nameof(typeof(x)))
end

# y came out of `JSON.lower`, which must not be asked again; a mapping has not been asked yet
function keep_lowered(@nospecialize(y), walk::Walk, dateformat)
    y isa Plain && return JSON.StructUtils.lower(STYLE, y) === y ? y : MCP.Lowered(y)
    must_map(y, walk) && return mapped(y, walk, dateformat)
    y isa TimeType && dateformat !== nothing && return Dates.format(y, dateformat)
    new = parts(y, walk, dateformat)
    new === y ? MCP.Lowered(y) : new
end

# A value inside itself is written as null, as JSON.jl does
function inside(f, @nospecialize(x), walk::Walk)
    any(a -> a === x, walk.above) && return nothing
    push!(walk.above, x)
    try
        f()
    finally
        pop!(walk.above)
    end
end

# A key is text: of a mapped type, the text of its mapped form
function key_text(@nospecialize(k), walk::Walk)
    w = written(k, walk, nothing)
    w isa Union{AbstractString,Symbol,Number} ? string(w) : JSON.json(w)
end

# x with its parts in written form, or x itself when they all are
parts(@nospecialize(x), walk::Walk, dateformat) = inside(x, walk) do
    if x isa Union{AbstractDict,AbstractVector{<:Pair}}
        entries = Pair{Any,Any}[(is_mapped(k) ? key_text(k, walk) : k) => written(v, walk, dateformat) for (k, v) in x]
        same = all(((e, (k, v)),) -> e.first === k && e.second === v, zip(entries, x))
        same ? x : OrderedDict{String,Any}(string(JSON.StructUtils.lowerkey(STYLE, k)) => v for (k, v) in entries)
    elseif x isa AbstractVector
        # JSON3 wrote an element that is not assigned as null
        values = Any[isassigned(x, i) ? written(x[i], walk, dateformat) : nothing for i in eachindex(x)]
        all(((v, i),) -> isassigned(x, i) && v === x[i], zip(values, eachindex(x))) ? x : values
    elseif x isa Union{Tuple,AbstractSet,Base.Generator}
        values = Any[written(v, walk, dateformat) for v in x]   # a generator is run once, here
        !(x isa Base.Generator) && all(((new, old),) -> new === old, zip(values, x)) ? x : values
    elseif JSON.StructUtils.structlike(STYLE, x)
        struct_parts(x, walk, dateformat)
    else
        x
    end
end

"The style that reads the fields of a struct by JSON.jl's rules, and leaves their values as they are"
struct FieldStyle <: JSON.JSONStyle end
JSON.StructUtils.lower(::FieldStyle, x, tags) =
    x isa TimeType && haskey(tags, :dateformat) ? Dates.format(x, tags.dateformat) :
    haskey(tags, :lower) ? MCP.Lowered(tags.lower(x)) : x

function struct_parts(@nospecialize(x), walk::Walk, dateformat)
    fields = OrderedDict{String,Any}()
    changed = Ref(false)
    JSON.StructUtils.applyeach(FieldStyle(), x) do key, v
        new = written(v, walk, dateformat)
        changed[] |= new !== v || v isa MCP.Lowered     # a field's `lower` ran: not again
        fields[string(key)] = new
        nothing
    end
    changed[] || return x
    # What JSON.jl leaves out of this type
    T = typeof(x)
    plain(v) = v isa MCP.Lowered ? v.value : v
    JSON.omit_null(STYLE, T) && filter!(kv -> plain(kv.second) !== nothing, fields)
    JSON.omit_empty(STYLE, T) && filter!(kv -> !JSON.is_empty(plain(kv.second)), fields)
    filter!(kv -> !(kv.second isa JSON.Omit), fields)
end

mapped_form(::StructTypes.CustomStruct, x, walk, df) = written(StructTypes.lower(x), walk, df)
mapped_form(::StructTypes.NullType, x, walk, df) = nothing
mapped_form(::StructTypes.BoolType, x, walk, df) = StructTypes.construct(Bool, x)
mapped_form(::StructTypes.NumberType, x, walk, df) = StructTypes.construct(StructTypes.numbertype(typeof(x)), x)
mapped_form(::StructTypes.StringType, x, walk, df) =
    x isa TimeType && df !== nothing ? Dates.format(x, df) : string(x)
mapped_form(::StructTypes.SingletonType, x, walk, df) = string(x)
mapped_form(::StructTypes.ArrayType, x, walk, df) = Any[written(v, walk, df) for v in x]
mapped_form(::StructTypes.DictType, x, walk, df) =
    OrderedDict{String,Any}((is_mapped(k) ? key_text(k, walk) : string(k)) => written(v, walk, df) for (k, v) in StructTypes.keyvaluepairs(x))
function mapped_form(::Union{StructTypes.Struct,StructTypes.Mutable}, x, walk, df)
    out = OrderedDict{String,Any}()
    add(i, name, FT, v; dateformat = df, kw...) = (out[string(name)] = written(v, walk, dateformat); nothing)
    StructTypes.foreachfield(add, x)
    out
end
# Such as JSON3.RawType: to write the fields instead could send what the mapping hides
mapped_form(st::StructTypes.StructType, x, walk, df) = throw(ArgumentError(
    "a $(typeof(x)) cannot be written: its StructTypes mapping $(typeof(st)) is not supported; define JSON.lower for it"))

__init__() = (MCP.USER_WIRE_LOWER[] = mapped_value)

end # module
