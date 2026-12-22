# src/transports/http_v2.jl
# What the HTTP transport does differently on HTTP.jl 2, with its public functions only,
# except in `watch_peer`. See http_v1.jl for the same functions on HTTP.jl 1; the two files
# define the same names.
#
# HTTP.jl 2 itself marks a response that starts while request data is unread
# `Connection: close`, closes the sending side and discards the rest, and it sends
# `100 Continue` only when the handler reads the body.

# HTTP/1.1 only, as on HTTP.jl 1: a cleartext HTTP/2 request has no `Host` header for the
# DNS-rebinding check to look at. The head of a request may be as long as there, 64 KiB
const LISTEN_OPTIONS = (; allow_h2c = false, max_header_bytes = 64 * 1024)

"""
    response_startable(stream::HTTP.Stream) -> Bool

Whether a response can still be started on `stream`: nothing of one has been written.
Sets the status to 500 when it can.
"""
function response_startable(stream::HTTP.Stream)::Bool
    try
        HTTP.setstatus(stream, 500)  # documented to throw once writing has started
        return true
    catch e
        e isa ArgumentError || rethrow()
        return false
    end
end

"""
    client_went_away(e) -> Bool

Whether an exception raised while serving a request means that the client has left.
"""
function client_went_away(e)::Bool
    (e isa EOFError || e isa Base.IOError) && return true
    # A body that breaks off and one that is malformed are both a ParseError; the client
    # that sent the second is still there and gets its answer
    e isa HTTP.ParseError && return occursin("truncated", sprint(showerror, e))
    e isa Exception && HTTP.isrecoverable(e)
end

# A `GET` stream is the last thing on its connection: `watch_peer` reads from that
# connection, which a next request would do too
const STREAM_CONNECTION = "close"

"""
    watch_peer(stream::HTTP.Stream) -> Threads.Atomic{Bool}

Watch the connection of a `GET` stream and return a flag that is set once the client has
gone. Such a request has no body, so the only thing its connection can still report is
its end; writing alone notices a closed connection only after a message was lost to it.
HTTP.jl 2 has no public function for this. Without the internal one used here the flag is
never set, and a departed client is noticed when a write fails.
"""
function watch_peer(stream::HTTP.Stream)::Threads.Atomic{Bool}
    gone = Threads.Atomic{Bool}(false)
    (isdefined(HTTP, :_fill_conn_reader!) && stream.reader !== nothing) || return gone
    @async try
        HTTP._fill_conn_reader!(stream.reader) == 0 && (gone[] = true)
    catch
        gone[] = true
    end
    gone
end

"""
    acknowledge!(stream::HTTP.Stream) -> Nothing

Send the response set on `stream`, which has no body, now and not when the handler ends.
"""
acknowledge!(stream::HTTP.Stream) = write_response!(stream, "")

"""
    write_response!(stream::HTTP.Stream, body::AbstractString) -> Nothing

Send the response set on `stream` in full: its status line and headers, `body`, and the
end of the body.
"""
function write_response!(stream::HTTP.Stream, body::AbstractString)
    HTTP.startwrite(stream)
    write(stream, body)
    closewrite(stream)
    nothing
end

"""
    respond_early!(stream::HTTP.Stream, status::Integer, body::AbstractString;
                   content_type::Union{String,Nothing}="text/plain", headers=()) -> Nothing

Send a complete response for a request whose body has not been read: a rejection or a
body-less endpoint.

# Arguments
- `stream::HTTP.Stream`: The request/response stream; nothing written yet
- `status::Integer`: The response status
- `body::AbstractString`: The response body
- `content_type`: The `Content-Type`, or `nothing` when `headers` carries it
- `headers`: Further response headers, as pairs

# Returns
- `Nothing`
"""
function respond_early!(stream::HTTP.Stream, status::Integer, body::AbstractString;
                        content_type::Union{String,Nothing}="text/plain", headers=())
    HTTP.setstatus(stream, status)
    for (k, v) in headers
        HTTP.setheader(stream, String(k) => String(v))
    end
    content_type === nothing || HTTP.setheader(stream, "Content-Type" => content_type)
    HTTP.setheader(stream, "Content-Length" => string(ncodeunits(body)))
    write_response!(stream, body)
end

"""
    answer_unanswered!(stream::HTTP.Stream) -> Bool

Send a bare 500 when no response has been started on `stream`: HTTP.jl 2 would send an
empty 200.

# Arguments
- `stream::HTTP.Stream`: The request/response stream, after its handler ended

# Returns
- `Bool`: Whether no response had been started
"""
function answer_unanswered!(stream::HTTP.Stream)::Bool
    response_startable(stream) || return false
    try
        HTTP.setheader(stream, "Content-Length" => "0")
        HTTP.setheader(stream, "Connection" => "close")
        write_response!(stream, "")
    catch e
        client_went_away(e) || rethrow()
    end
    true
end
