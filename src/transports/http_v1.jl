# src/transports/http_v1.jl
# What the HTTP transport does differently on HTTP.jl 1. See http_v2.jl for the same
# functions on HTTP.jl 2; the two files define the same names.

# Extra keywords of `HTTP.listen!`
const LISTEN_OPTIONS = (;)

"""
    response_startable(stream::HTTP.Stream) -> Bool

Whether a response can still be started on `stream`: nothing of one has been written.
"""
response_startable(stream::HTTP.Stream)::Bool = stream.nwritten < 0

"""
    client_went_away(e) -> Bool

Whether an exception raised while serving a request means that the client has left.
"""
client_went_away(e)::Bool = e isa EOFError || e isa Base.IOError

# The `Connection` header of a `GET` stream
const STREAM_CONNECTION = "keep-alive"

"""
    watch_peer(stream::HTTP.Stream) -> Threads.Atomic{Bool}

Watch the connection of a `GET` stream and return a flag that is set once the client has
gone. Such a request has no body, so the only thing its connection can still report is
its end; writing alone notices a closed connection only after a message was lost to it.
"""
function watch_peer(stream::HTTP.Stream)::Threads.Atomic{Bool}
    gone = Threads.Atomic{Bool}(false)
    @async try
        eof(stream.stream.io) && (gone[] = true)
    catch
        gone[] = true
    end
    gone
end

# A response sent before the request body was read (a rejection, a health
# check). The unread body is read and discarded within these bounds; beyond
# either, the connection is closed after the response instead.
const EARLY_RESPONSE_DRAIN_BYTES = 1024 * 1024
const EARLY_RESPONSE_DRAIN_SECONDS = 5.0
# After such a close, how long the server keeps discarding what the client is
# still sending, so that the response is not lost to a connection reset
const EARLY_RESPONSE_LINGER_SECONDS = 1.0

"""
    drain_request_body(stream::HTTP.Stream; max_bytes::Int=EARLY_RESPONSE_DRAIN_BYTES,
                       max_seconds::Real=EARLY_RESPONSE_DRAIN_SECONDS) -> Bool

Read and discard the body of a request that will not be processed, so that its
connection can serve the client's next request. Bounded in bytes and in time: a
declared length over `max_bytes` is not read at all, no read takes more than the
bytes still allowed, and a body that has not fully arrived after `max_seconds`
is given up on.

# Arguments
- `stream::HTTP.Stream`: The request stream
- `max_bytes::Int`: The most body bytes to read
- `max_seconds::Real`: The longest to wait for the body

# Returns
- `Bool`: `true` when the whole body was read (or there was none) and the
  connection is reusable; `false` when the connection must be closed
"""
function drain_request_body(stream::HTTP.Stream; max_bytes::Int=EARLY_RESPONSE_DRAIN_BYTES,
                            max_seconds::Real=EARLY_RESPONSE_DRAIN_SECONDS)::Bool
    request = stream.message
    chunked = any(((k, v),) -> lowercase(String(k)) == "transfer-encoding" &&
                               occursin("chunked", lowercase(String(v))), request.headers)
    if !chunked
        declared = tryparse(Int, strip(HTTP.header(request, "Content-Length", "0")))
        declared === nothing && return false   # unreadable length: do not guess
        declared == 0 && return true
        declared > max_bytes && return false
    end
    # The reads block until data arrives, so they run in their own task and this
    # one waits for whichever comes first: the end of the body, or the deadline.
    # (Both may report; the channel holds both without blocking either.)
    outcome = Channel{Bool}(2)
    @async put!(outcome, try
        remaining = max_bytes
        complete = false
        probed = false
        while true
            if eof(stream)
                complete = true
                break
            end
            if remaining <= 0
                # The allowance is used up. A chunked body may end exactly here,
                # with only its terminating chunk left: one read of zero bytes
                # lets that framing be consumed without taking more of the body
                probed && break
                probed = true
                readavailable(stream, 0)
                continue
            end
            remaining -= length(readavailable(stream, remaining))
        end
        complete
    catch
        false
    end)
    deadline = Timer(_ -> put!(outcome, false), max_seconds)
    complete = take!(outcome)
    Base.close(deadline)
    complete
end

"""
    close_after_response(stream::HTTP.Stream)

Close a connection whose request body was not read to the end, after the response
has been written. The response is flushed and the sending side shut down first,
and what the client is still sending is discarded for a short while
(`EARLY_RESPONSE_LINGER_SECONDS`): closing at once, with request data unread,
resets the connection and can destroy the response before the client reads it.

# Arguments
- `stream::HTTP.Stream`: The stream, with its response already written
"""
function close_after_response(stream::HTTP.Stream)
    connection = stream.stream
    io = connection.io
    try
        io isa TCPSocket && closewrite(io)
        give_up = Timer(_ -> Base.close(io), EARLY_RESPONSE_LINGER_SECONDS)
        try
            discarded = 0
            while discarded <= EARLY_RESPONSE_DRAIN_BYTES && !eof(io)
                discarded += length(readavailable(io))
            end
        finally
            Base.close(give_up)
        end
    catch
        # the client went away first: nothing left to protect
    end
    try
        Base.close(io)
    catch
    end
    nothing
end

"""
    respond_early!(stream::HTTP.Stream, status::Integer, body::AbstractString;
                   content_type::Union{String,Nothing}="text/plain", headers=()) -> Nothing

Send a complete response for a request whose body has not been read: a rejection
(401, 403, 404, 405, 415) or a body-less endpoint (the health check, the
well-known metadata). The request body is read and discarded first, within
bounds, so the connection stays usable for the client's next request; without
that the server drops the connection and a client that pools connections loses
the request it sends next. When the body cannot be discarded within the bounds,
the response says `Connection: close` and the connection is closed after it.

The response is always framed explicitly (status line, `Content-Length`): after
`Expect: 100-continue` the connection is already writable, and a bare `write`
would send the body with no status line.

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
    reusable = drain_request_body(stream)
    HTTP.setstatus(stream, status)
    for (k, v) in headers
        HTTP.setheader(stream, String(k) => String(v))
    end
    content_type === nothing || HTTP.setheader(stream, "Content-Type" => content_type)
    HTTP.setheader(stream, "Content-Length" => string(ncodeunits(body)))
    reusable || HTTP.setheader(stream, "Connection" => "close")
    HTTP.startwrite(stream)
    write(stream, body)
    reusable || close_after_response(stream)
    nothing
end

"""
    acknowledge!(stream::HTTP.Stream) -> Nothing

Send the response set on `stream`, which has no body, now and not when the handler ends.
"""
acknowledge!(stream::HTTP.Stream) = (HTTP.startwrite(stream); nothing)

"""
    write_response!(stream::HTTP.Stream, body::AbstractString) -> Nothing

Send the response set on `stream` in full: its status line and headers, `body`, and the end of the body.

The status and headers are the ones set with `HTTP.setstatus` and
`HTTP.setheader`. They are written explicitly. A bare `write` leaves that to
HTTP.jl, which sends them only while the connection is not yet writable, and
after `Expect: 100-continue` it already is: the body would follow the interim
`100 Continue` with no status line and no headers.

The body is ended here as well (the last chunk of a chunked body). HTTP.jl ends
it after the handler returns, but not when it then fails to read the rest of the
request, as it does after a malformed chunked request body: the client would get
an error response that never ends.

# Arguments
- `stream::HTTP.Stream`: The request/response stream; status and headers set, nothing of the response written yet
- `body::AbstractString`: The whole response body

# Returns
- `Nothing`
"""
function write_response!(stream::HTTP.Stream, body::AbstractString)
    HTTP.startwrite(stream)
    write(stream, body)
    HTTP.closebody(stream)
    nothing
end

"""
    answer_unanswered!(stream::HTTP.Stream) -> Bool

Send a bare 500 when no response has been started on `stream`.

# Arguments
- `stream::HTTP.Stream`: The request/response stream, after its handler ended

# Returns
- `Bool`: `true` when no response had been started and the stream was open, so the 500 was sent (or the client was gone); `false` when a response had been started
"""
function answer_unanswered!(stream::HTTP.Stream)::Bool
    (response_startable(stream) && isopen(stream)) || return false
    try
        HTTP.setstatus(stream, 500)
        HTTP.startwrite(stream)
        HTTP.closebody(stream)
    catch e
        # the client went away: there is nobody to answer
        e isa Base.IOError || rethrow()
    end
    true
end
