# src/utils/json.jl

"""
    valid_utf8(text::String) -> String

Replace what is not UTF-8 in `text` by U+FFFD. A protocol message must be UTF-8, and one
that is not cannot be read at all by a strict client; a tool can return such text from a
Latin-1 file or another program's output.

# Arguments
- `text::String`: The text of a message

# Returns
- `String`: `text` itself when it is valid
"""
valid_utf8(text::String)::String =
    isvalid(text) ? text : map(c -> isvalid(c) ? c : '\ufffd', text)

"""
    JSONProblem(what::String)

What is wrong with a part of a client's JSON, and where it sits. The place is put together
only on the way back from a problem (see [`inside`](@ref)), innermost part first: written
for every value of a message, it would cost more than reading the message.
"""
struct JSONProblem
    what::String
    path::Vector{String}
end
JSONProblem(what::String) = JSONProblem(what, String[])

# The client chose the keys: a long one is cut, in the place and in the whole
const MAX_PLACE_CHARS = 200
inside(p::JSONProblem, key::AbstractString) = (push!(p.path, "." * first(key, MAX_PLACE_CHARS)); p)
inside(p::JSONProblem, index::Integer) = (push!(p.path, "[$index]"); p)

"""
    describe(p::JSONProblem, root::String="") -> String

Say where the problem is and what it is, as in `params.arguments.s is not valid UTF-8`.
"""
function describe(p::JSONProblem, root::String = "")::String
    place = lstrip(root * join(Iterators.reverse(p.path)), '.')
    isempty(place) && (place = "the message")
    length(place) > MAX_PLACE_CHARS && (place = first(place, MAX_PLACE_CHARS) * "…")
    "$place $(p.what)"
end

"""
    plain_json(x) -> Any

Check what `JSON.parse` returned for text from outside, and put its numbers in one form.

- A string that is not valid UTF-8 (JSON.jl accepts an unpaired surrogate escape) and a
  number outside the range of a `Float64` are refused: a [`JSONProblem`](@ref) is returned.
- A whole number within `Int64` is an `Int64`, however it is written (`10`, `10.0`, `1e1`):
  JSON Schema knows no difference, and a handler can use it as an index or a size. Any
  other number is a `Float64`. In an array that starts with numbers that are not whole, the
  whole ones after them are `Float64` too, so that `[1.5, 2]` is an array of one kind.

These are the numbers JSON3.jl gave up to 0.7.3. The digest that binds a request state to
its request is made of them, so a change here refuses the requests in progress.

# Arguments
- `x`: A value returned by `JSON.parse`

# Returns
- `Any`: The value, with arrays changed in place, or a `JSONProblem`
"""
plain_json(@nospecialize(x)) = x
plain_json(x::String) = isvalid(x) ? x : JSONProblem("is not valid UTF-8")
plain_json(x::Bool) = x
plain_json(x::Int64) = x
function plain_json(x::Number)
    f = Float64(x)
    isfinite(f) || return JSONProblem("is outside the range of a 64-bit float")
    isinteger(x) && typemin(Int64) <= x <= typemax(Int64) ? Int64(x) : f
end

function plain_json(x::AbstractVector)
    only_floats = true      # no number before this one is an Int64, and nothing else is there
    seen_float = false
    for i in eachindex(x)
        old = x[i]
        new = plain_json(old)
        new isa JSONProblem && return inside(new, i)
        if new isa Float64
            seen_float = true
        elseif new isa Int64 && only_floats && seen_float
            new = Float64(old)      # of the text: `-0.0` stays what it is
        elseif new !== nothing
            only_floats = false
        end
        new === old || (x[i] = new)
    end
    x
end

function plain_json(x::JSON.Object{String,Any})
    values = Any[]
    changed = false
    for (key, old) in x
        isvalid(key) || return JSONProblem("has a key that is not valid UTF-8")
        new = plain_json(old)
        new isa JSONProblem && return inside(new, key)
        changed |= new !== old
        push!(values, new)
    end
    # Built again and not set key by key: each `x[key] = new` would search from the start
    changed ? JSON.Object{String,Any}(zip(keys(x), values)) : x
end

"""
    read_json_object(text::AbstractString) -> Dict{String,Any}

Read text from outside that must be one JSON object, such as the claims of a token or an
identity service's answer, with the checks of [`plain_json`](@ref). Throws when it is not.
"""
function read_json_object(text::AbstractString)::Dict{String,Any}
    x = plain_json(JSON.parse(text))
    x isa JSONProblem && throw(ArgumentError(describe(x)))
    x isa JSON.Object || throw(ArgumentError("the text is not a JSON object"))
    Dict{String,Any}(x)
end
