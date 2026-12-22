# src/utils/json.jl

"""
    read_json(text::AbstractString) -> Any
    read_json(text::AbstractString, ::Type{T}) -> T
    read_json(bytes::AbstractVector{UInt8}) -> Any
    read_json(bytes::AbstractVector{UInt8}, ::Type{T}) -> T

Parse JSON text as text, never as the name of a file.

`JSON3.read` given a string shorter than 255 bytes that names an existing file reads
that file in place of the string. Text from a client, a token or a remote service can
be such a name, so every parse in this package goes through this function, which
hands JSON3 the bytes.

# Arguments
- `text::AbstractString`: The JSON text
- `bytes::AbstractVector{UInt8}`: The JSON text as bytes
- `T`: Optionally, the type to read into

# Returns
- The parsed value, as `JSON3.read` returns it
"""
read_json(text::AbstractString) = JSON3.read(codeunits(text))
read_json(text::AbstractString, ::Type{T}) where {T} = JSON3.read(codeunits(text), T)
read_json(bytes::AbstractVector{UInt8}) = JSON3.read(bytes)
read_json(bytes::AbstractVector{UInt8}, ::Type{T}) where {T} = JSON3.read(bytes, T)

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
    wire_json(value) -> String

Write `value` as the text of a protocol message (see [`valid_utf8`](@ref)).
"""
wire_json(value)::String = valid_utf8(JSON3.write(value))
