# src/transports/base.jl

"""
    Transport

Abstract base type for all MCP transport implementations.
Defines the interface for reading and writing messages between client and server.
"""
abstract type Transport end

"""
    TransportError(message::String) <: Exception

Exception type for transport-specific errors.

# Fields
- `message::String`: The error message describing what went wrong
"""
struct TransportError <: Exception
    message::String
end

# The transport verbs are methods of the standard functions, not functions of this
# package with the same names: `connect` is exported, and a second function called
# `connect` would make the name ambiguous in a program that also loads Sockets
import Base: close, flush
import Sockets: connect

# Required interface methods that must be implemented by concrete transports

"""
    read_message(transport::Transport) -> Union{String,Nothing}

Read a single message from the transport.

# Arguments
- `transport::Transport`: The transport instance to read from

# Returns
- `Union{String,Nothing}`: The message string if available, or nothing if no message or connection closed
"""
function read_message end

"""
    pending_auth_context(transport::Transport) -> Union{Nothing,Any}

Return the authenticated user associated with the message most recently read from
`transport`, or `nothing` when the transport has no per-request authentication
(e.g. stdio). Transports that authenticate requests override this; the default is
`nothing`.
"""
pending_auth_context(::Transport) = nothing

"""
    pending_param_headers(transport::Transport) -> Union{Nothing,Dict{String,Any}}

Return the `Mcp-Param-*` custom headers (SEP-2243 parameter mirroring) of the
message most recently read from `transport`: a Dict keyed by LOWERCASED header
suffix, with `String` values (OWS-stripped) or `:invalid` for duplicated/unsafe
headers — or `nothing` when the transport carries no HTTP headers (e.g. stdio),
which disables the mirroring validation entirely. HTTP overrides this; the
default is `nothing`.
"""
pending_param_headers(::Transport) = nothing

"""
    write_message(transport::Transport, message::String) -> Nothing

Write a message to the transport.

# Arguments
- `transport::Transport`: The transport instance to write to
- `message::String`: The message to send

# Returns
- `Nothing`

# Throws
- `TransportError`: If the message cannot be sent
"""
function write_message end

"""
    send_notification(transport::Transport, message::String) -> Nothing

Deliver a server-to-client JSON-RPC notification over `transport`.

The default writes the message directly — correct for stdio, where notifications and
responses share one stream. Transports that multiplex per-request responses (e.g. HTTP,
where `write_message` routes to the *calling request's* response channel) override this to
send notifications over a separate out-of-band channel, so a mid-request notification
never corrupts that request's response.

# Arguments
- `transport::Transport`: The transport instance to send over
- `message::String`: The serialized JSON-RPC notification

# Returns
- `Nothing`
"""
send_notification(transport::Transport, message::String) = write_message(transport, message)

"""
    notification_route(transport::Transport) -> Any

Return the route handle identifying the request the transport just handed to the
server loop, for request-scoped notification delivery. The loop stores it in
task-local storage around message processing so `send_notification` can route
notifications emitted during synchronous handling onto that request's response
stream. The default returns `nothing` — stdio has a single shared stream, so
notifications need no routing. HTTP overrides this with the current request's ID.

# Arguments
- `transport::Transport`: The transport instance

# Returns
- An opaque route handle, or `nothing` when the transport needs no routing
"""
notification_route(::Transport) = nothing

"""
    deliver_notification(transport::Transport, route::Any, message::String) -> Bool

Deliver a notification on a route captured earlier with `capture_response_route`,
used by `subscriptions/listen` streams (whose request never completes, so its route
carries notifications instead). Returns whether delivery succeeded — `false` means
the client is gone and the subscription should be pruned.

The default writes to the shared stream (correct for stdio, where all messages share
one channel and the `io.modelcontextprotocol/subscriptionId` tag demultiplexes them).
Transports that route per request (HTTP) override this to push onto that request's
response stream.

# Arguments
- `transport::Transport`: The transport instance
- `route::Any`: The handle returned by `capture_response_route`
- `message::String`: The serialized JSON-RPC notification

# Returns
- `Bool`: true when the notification was delivered
"""
function deliver_notification(transport::Transport, ::Any, message::String)::Bool
    try
        write_message(transport, message)
        return true
    catch e
        @debug "Failed to deliver subscription notification" error=e
        return false
    end
end

"""
    deliver_log_notification(transport::Transport, route::Any, message::String) -> Bool

Deliver a request-scoped log notification (`ModernRequestLogger`) on a request's
response route. Distinct from `deliver_notification` because the failure policy
differs: a `subscriptions/listen` stream that cannot keep up is load-shed by
CLOSING it, but a request's response channel must never be closed under log
pressure — the final response still has to travel it. Implementations drop the
record (returning `false`, which sends it to the logger's fallback stream) rather
than sacrifice the channel.

The default delegates to `deliver_notification` (correct for stdio's shared
stream, which has no per-request channel to protect).

# Arguments
- `transport::Transport`: The transport instance
- `route::Any`: The request's captured notification route
- `message::String`: The serialized JSON-RPC notification

# Returns
- `Bool`: true when the notification was delivered
"""
deliver_log_notification(transport::Transport, route::Any, message::String)::Bool =
    deliver_notification(transport, route, message)

"""
    route_alive(transport::Transport, route::Any) -> Bool

Whether the client behind a captured response route is still reachable — used by
subscription broadcasts to sweep dead streams without writing anything to them.

The default returns `true`: stream transports (stdio) have no per-request route
whose death is observable here, and their delivery attempt reports failure itself.
HTTP overrides this to check whether the route's channel still exists and is open.

# Arguments
- `transport::Transport`: The transport instance
- `route::Any`: The handle returned by `capture_response_route`

# Returns
- `Bool`: true when the route may still deliver
"""
route_alive(::Transport, ::Any)::Bool = true

"""
    capture_response_route(transport::Transport) -> Any

Capture a route handle for delivering the CURRENT request's response later, from
outside the server loop (used by `tasks/result`, which must block until the task
completes without blocking the loop). The returned handle is passed to
`deliver_response`.

The default returns `nothing` — for stream transports like stdio, responses carry
their correlation in the JSON-RPC `id`, so no per-request route exists. Transports
that route responses per request (HTTP) override this to detach and return the
current request's route so the loop can move on to the next request.

# Arguments
- `transport::Transport`: The transport instance

# Returns
- An opaque route handle understood by `deliver_response` for this transport
"""
capture_response_route(::Transport) = nothing

"""
    deliver_response(transport::Transport, route::Any, message::String) -> Nothing

Deliver a serialized JSON-RPC response for a request whose route was captured earlier
with `capture_response_route`. Safe to call from a background task. The default
ignores the route and writes to the shared stream (correct for stdio, where
`write_message` is lock-serialized).

# Arguments
- `transport::Transport`: The transport instance
- `route::Any`: The handle returned by `capture_response_route`
- `message::String`: The serialized JSON-RPC response

# Returns
- `Nothing`
"""
deliver_response(transport::Transport, ::Any, message::String) = write_message(transport, message)

"""
    set_negotiated_version!(transport::Transport, version::String) -> Nothing

Inform the transport of the protocol version negotiated during `initialize`, so
transports that advertise a version per response (e.g. the HTTP `MCP-Protocol-Version`
header) echo the negotiated one rather than a static default. Default is a no-op
(stdio carries no version metadata).

# Arguments
- `transport::Transport`: The transport instance to update
- `version::String`: The negotiated MCP protocol version

# Returns
- `Nothing`
"""
set_negotiated_version!(::Transport, ::String) = nothing

"""
    close(transport::Transport) -> Nothing

Close the transport connection and clean up resources.

# Arguments
- `transport::Transport`: The transport instance to close

# Returns
- `Nothing`
"""
close(transport::Transport)

"""
    is_connected(transport::Transport) -> Bool

Check if the transport is currently connected and operational.

# Arguments
- `transport::Transport`: The transport instance to check

# Returns
- `Bool`: true if connected and ready, false otherwise
"""
function is_connected end

# Optional interface methods with default implementations

"""
    connect(transport::Transport) -> Nothing

Establish the transport connection.
Default implementation does nothing (for transports that are always connected).

# Arguments
- `transport::Transport`: The transport instance to connect

# Returns
- `Nothing`

# Throws
- `TransportError`: If connection cannot be established
"""
function connect(transport::Transport)
    # Default: no-op for transports that don't need explicit connection
    nothing
end

"""
    flush(transport::Transport) -> Nothing

Flush any buffered data in the transport.
Default implementation does nothing.

# Arguments
- `transport::Transport`: The transport instance to flush

# Returns
- `Nothing`
"""
function flush(transport::Transport)
    # Default: no-op for unbuffered transports
    nothing
end