# src/protocol/handlers.jl

"""
    RequestHandler

Define base type for all request handlers.
"""
abstract type RequestHandler end

"""
    RequestContext(; server::Server, state::ServerState=ServerState(),
                   request_id::Union{RequestId,Nothing}=nothing,
                   progress_token::Union{ProgressToken,Nothing}=nothing)

Store the current request context for MCP protocol handlers.

# Fields
- `server::Server`: The MCP server instance handling the request
- `state::ServerState`: The persistent server state, carrying the negotiated protocol version for feature gating (see `supports`)
- `request_id::Union{RequestId,Nothing}`: The ID of the current request (if any)
- `progress_token::Union{ProgressToken,Nothing}`: Optional token for progress reporting
"""
Base.@kwdef mutable struct RequestContext
    server::Server
    state::ServerState = ServerState()
    request_id::Union{RequestId,Nothing} = nothing
    progress_token::Union{ProgressToken,Nothing} = nothing
    authenticated_user::Union{AuthenticatedUser,Nothing} = nothing  # per-request identity from HTTP auth, else nothing; treat as read-only (may be shared from a validator cache)
    task::Union{TaskRecord,Nothing} = nothing  # set for task-augmented executions (MCP Tasks); enables task_cancelled(ctx)
    protocol_version::Union{String,Nothing} = nothing  # modern-era per-request version from _meta; nothing on legacy requests (which use state.protocol_version)
    input_responses::Union{Nothing,Dict{String,Any}} = nothing  # MRTR retry responses (read via input_responses(ctx))
    input_state::Any = nothing  # handler state from a VERIFIED MRTR requestState (read via input_state(ctx))
    client_capabilities::Any = nothing  # modern-era _meta clientCapabilities (raw parsed view); nothing on legacy requests
    params_digest::Union{Nothing,String} = nothing  # canonical params digest of a modern MRTR-method request
    detach::Union{Nothing,TaskDetachState} = nothing  # set for detachable modern tool calls (tasks extension); enables task_detach(ctx)
    route::Any = nothing  # where this request's own notifications go (see notification_route); kept here because a task the handler starts does not inherit the loop's task-local route
end

"""
    request_protocol_version(ctx::RequestContext) -> Union{String,Nothing}

The protocol version in effect for THIS request: the per-request version carried in
a modern-era request's `_meta` when present, otherwise the session version negotiated
by `initialize` (legacy era). `nothing` before any negotiation.
"""
function request_protocol_version(ctx::RequestContext)::Union{String,Nothing}
    ctx.protocol_version !== nothing ? ctx.protocol_version : ctx.state.protocol_version
end

"""
    send_progress(ctx::RequestContext, progress::Real;
                  total::Union{Real,Nothing}=nothing,
                  message::Union{String,Nothing}=nothing) -> Bool

Emit an MCP `notifications/progress` for the current request. A tool handler that
accepts the `RequestContext` (its second argument) can call this during a long
operation to report progress.

Returns `false` (a no-op) when the client did not supply a `progressToken`, no
transport is connected, the call is a detachable modern-era task call (tasks
extension: `notifications/progress` is not supported on tasks, and the spawned
handler has no request stream to route them to), or the call runs as a legacy
background task over HTTP (there the only stream left is one every connected
client may read), so it is always safe to call.
Send an increasing `progress`; include `total` for a determinate bar and
`message` for a status line.

It may be called from a task the handler starts. Over HTTP the message travels on the
reply stream of the request `ctx` belongs to and on no other; once that request has
been answered, or when its client is gone or has too many messages waiting, the
message is dropped and the call returns `false`.
"""
function send_progress(ctx::RequestContext, progress::Real;
                       total::Union{Real,Nothing}=nothing,
                       message::Union{String,Nothing}=nothing)::Bool
    (ctx.progress_token === nothing || ctx.server.transport === nothing ||
     ctx.detach !== nothing) && return false
    # A legacy background task has no request to answer on: see task_pushes_allowed
    (ctx.task !== nothing && !task_pushes_allowed(ctx.server.transport)) && return false
    params = Dict{String,Any}(
        "progressToken" => ctx.progress_token,
        "progress" => Float64(progress),
    )
    total !== nothing && (params["total"] = Float64(total))
    message !== nothing && (params["message"] = message)
    try
        notification = serialize_message(JSONRPCNotification(method="notifications/progress", params=params))
        # The request's own route, not the calling task's: a task the handler started
        # has none, and send_notification would put the message on the stream every
        # connected client may read
        ctx.route === nothing ||
            return deliver_log_notification(ctx.server.transport, ctx.route, notification; drop_oldest=true)
        send_notification(ctx.server.transport, notification)
        return true
    catch
        return false
    end
end

"""
    task_cancelled(ctx) -> Bool

Check whether the current task-augmented execution has been cancelled by the client
(via `tasks/cancel`). Long-running, context-aware tool handlers can poll this to stop
work early; the discarded result is never delivered (cancelled tasks stay cancelled).
Always `false` for ordinary (non-task) calls, so it is safe to call unconditionally.

```julia
handler = (args, ctx) -> begin
    for chunk in work_chunks
        task_cancelled(ctx) && return TextContent(text = "aborted")
        process(chunk)
    end
    TextContent(text = "done")
end
```
"""
task_cancelled(ctx::RequestContext)::Bool =
    ctx.task !== nothing && ctx.task.cancel_requested[]

"""
    input_responses(ctx) -> Dict{String,Any}

The client's `inputResponses` from an MRTR retry (2026-07-28), keyed like the
`inputRequests` the server issued. Empty on a first (non-retry) request — a handler
asks for input by returning [`InputRequired`](@ref) when the response it needs is
absent.

# Arguments
- `ctx`: The request context passed to a ctx-aware handler

# Returns
- `Dict{String,Any}`: The responses (empty when none)
"""
input_responses(ctx::RequestContext)::Dict{String,Any} =
    ctx.input_responses === nothing ? Dict{String,Any}() : ctx.input_responses

"""
    input_state(ctx) -> Any

The handler state carried through the verified `requestState` of an MRTR retry
(whatever the handler put in `InputRequired(...; state=...)`), or `nothing` on a
first request.

# Arguments
- `ctx`: The request context passed to a ctx-aware handler

# Returns
- The carried state, or `nothing`
"""
input_state(ctx::RequestContext) = ctx.input_state

"""
    client_supports(ctx, request::InputRequest) -> Bool

Whether the client that sent this request declared the capability an input
request needs, so a handler can choose what to ask for: for example a URL-mode
elicitation where the client offers it and a form (or an explanation) where it
does not. Returning an `InputRequired` with a request the client did not declare
is rejected with error -32021, so check first when support may vary.

Always `false` on a legacy-era request, which cannot carry input requests.

# Arguments
- `ctx`: The request context passed to a ctx-aware handler
- `request::InputRequest`: A request built with `elicit_request`,
  `elicit_url_request`, `sampling_request` or `roots_request`

# Returns
- `Bool`: true when `request` may be sent to this client
"""
client_supports(ctx::RequestContext, request::InputRequest)::Bool =
    ctx.protocol_version !== nothing && capability_satisfied(ctx.client_capabilities, request)

"""
    HandlerResult(; response::Union{Response,Nothing}=nothing,
                error::Union{ErrorInfo,Nothing}=nothing)

Represent the result of handling a request.

# Fields
- `response::Union{Response,Nothing}`: The response to send (if successful)
- `error::Union{ErrorInfo,Nothing}`: Error information (if request failed)
- `deferred::Bool`: When true, neither field is set and the response will be delivered
  out-of-loop via `deliver_response` (used by the blocking `tasks/result`)

A HandlerResult must contain either a response, an error, or be deferred.
"""
Base.@kwdef struct HandlerResult
    response::Union{Response,Nothing} = nothing
    error::Union{ErrorInfo,Nothing} = nothing
    deferred::Bool = false  # response will be delivered later via deliver_response (e.g. blocking tasks/result)
end

"""
    serialize_resource_contents(resource::ResourceContents) -> LittleDict{String,Any}

Serialize resource contents to the spec wire shape: `{uri, text, mimeType}` for
`TextResourceContents`, `{uri, blob, mimeType}` (base64) for `BlobResourceContents`.

# Arguments
- `resource::ResourceContents`: The resource contents to serialize

# Returns
- `LittleDict{String,Any}`: The serialized resource contents entry
"""
function serialize_resource_contents(resource::ResourceContents)
    if resource isa TextResourceContents
        LittleDict{String,Any}(
            "uri" => string(resource.uri),
            "text" => resource.text,
            "mimeType" => resource.mime_type
        )
    elseif resource isa BlobResourceContents
        LittleDict{String,Any}(
            "uri" => string(resource.uri),
            "blob" => base64encode(resource.blob),
            "mimeType" => resource.mime_type
        )
    else
        throw(ArgumentError("Unknown resource contents type: $(typeof(resource))"))
    end
end

"""
    normalize_read_contents(data, fallback_uri::String, fallback_mime::String)
        -> Vector{LittleDict{String,Any}}

Normalize a resource provider's return value into spec `resources/read` contents
entries: `TextResourceContents`/`BlobResourceContents` (or a vector of them) serialize
directly — the only path that can produce binary `blob` contents; a `String` becomes
the text verbatim; anything else (including custom `ResourceContents` subtypes) is
JSON-encoded into a text entry carrying `fallback_uri`/`fallback_mime`.
"""
function normalize_read_contents(data, fallback_uri::String, fallback_mime::String)
    wire_contents = Union{TextResourceContents,BlobResourceContents}
    if data isa wire_contents
        [serialize_resource_contents(data)]
    elseif data isa Vector && !isempty(data) && all(x -> x isa wire_contents, data)
        [serialize_resource_contents(x) for x in data]
    else
        [LittleDict{String,Any}(
            "uri" => fallback_uri,
            "text" => data isa AbstractString ? wire_text(data) : wire_json(data),
            "mimeType" => fallback_mime
        )]
    end
end

_regex_escape(s::AbstractString) =
    replace(s, r"([\\^\$\.\|\?\*\+\(\)\[\]\{\}])" => s"\\\1")

"""
    match_uri_template(template::String, uri::String) -> Union{Nothing,Dict{String,String}}

Match `uri` against an RFC 6570 level-1 URI template. Each `{var}` placeholder matches
one path segment (one or more characters excluding `/`). Returns the extracted
variables on a full match, `nothing` otherwise.

Deliberate subset of RFC 6570: variable names are `[A-Za-z0-9_]+` (no dotted or
pct-encoded names); adjacent placeholders with no literal between them (`{a}{b}`) are
ambiguous and never match; a repeated variable name must capture the same value in
every position.
"""
function match_uri_template(template::String, uri::String)::Union{Nothing,Dict{String,String}}
    names = String[]
    pattern = IOBuffer()
    print(pattern, "^")
    pos = 1
    for m in eachmatch(r"\{([A-Za-z0-9_]+)\}", template)
        # Adjacent placeholders ({a}{b}) have no separator to split the captures
        # on — ambiguous extraction and a regex-backtracking hazard on
        # client-controlled URIs. Treat the template as unmatchable.
        m.offset == pos && !isempty(names) && return nothing
        print(pattern, _regex_escape(template[pos:prevind(template, m.offset)]))
        push!(names, String(m.captures[1]))
        print(pattern, "([^/]+)")
        pos = m.offset + ncodeunits(m.match)
    end
    print(pattern, _regex_escape(template[pos:end]), "\$")
    mm = match(Regex(String(take!(pattern))), uri)
    mm === nothing && return nothing
    vars = Dict{String,String}()
    for (n, c) in zip(names, mm.captures)
        v = String(c)
        # A repeated variable name must capture one consistent value
        haskey(vars, n) && vars[n] != v && return nothing
        vars[n] = v
    end
    vars
end

# Marks "no optional argument" in call_author_function, so that `nothing` can be one
struct NoOptionalArgument end

"""
    call_author_function(f, args...; optional) -> Any

Call a function the server's author supplied (a tool or prompt handler, a resource
or template provider, a completion source) in the newest world.

A handler can be defined after the server loop began to run: a tool registered at
the REPL beside a running server, or a file included later. Called from the loop's
older world it would be a `MethodError`. With `optional` given, the function is
called with that extra last argument when it has a method that takes it, and
without it otherwise.

# Arguments
- `f`: The author's function
- `args...`: The arguments every form of the function takes
- `optional`: One more argument for the form that takes it (a request context, the variables of a URI template); leave it out for none

# Returns
- `Any`: What the function returned
"""
function call_author_function(f, args...; optional = NoOptionalArgument())
    if !(optional isa NoOptionalArgument) && Base.invokelatest(applicable, f, args..., optional)
        return Base.invokelatest(f, args..., optional)
    end
    Base.invokelatest(f, args...)
end

"""
    convert_to_content_type(result::Any) -> Any

Apply the documented convenience conversions for tool handler return values:
a `Dict` becomes JSON wrapped in `TextContent`, a `String` becomes `TextContent`,
and a `Tuple{Vector{UInt8},String}` becomes `ImageContent`.

These conversions are independent of the tool's declared `return_type` (the
caller validates the converted result against `return_type` afterwards), so the
documented behavior holds for the default `return_type = Vector{Content}` too.

# Arguments
- `result::Any`: The raw value returned by a tool handler

# Returns
- `Any`: A `Content` object for the convenience cases above; otherwise `result` unchanged
"""
function convert_to_content_type(result::Any)
    # Dict -> JSON string wrapped in TextContent
    if result isa AbstractDict
        return TextContent(type = "text", text = wire_json(result))
    end

    # String -> TextContent
    if result isa AbstractString
        return TextContent(type = "text", text = wire_text(result))
    end

    # (raw bytes, mime type) -> ImageContent
    if result isa Tuple{Vector{UInt8}, String}
        data, mime_type = result
        return ImageContent(type = "image", data = data, mime_type = mime_type)
    end

    # Not a convenience type; leave as-is for the caller to validate against return_type
    return result
end

"""
    handle_initialize(ctx::RequestContext, params::InitializeParams) -> HandlerResult

Handle MCP protocol initialization requests by setting up the server and returning capabilities.

# Arguments
- `ctx::RequestContext`: The current request context
- `params::InitializeParams`: The initialization parameters from the client

# Returns
- `HandlerResult`: Contains the server's capabilities and configuration
"""
function handle_initialize(ctx::RequestContext, params::InitializeParams)::HandlerResult
    # Negotiate the protocol version per the MCP spec: if the client requests a
    # version we support, echo it back; otherwise respond with our latest version
    # and let the client decide whether it can proceed. See `negotiate_version`.
    client_version = params.protocolVersion
    negotiated_version = negotiate_version(client_version)

    # Persist the negotiated version so later handlers can feature-gate via supports(...)
    ctx.state.protocol_version = negotiated_version

    if !isnothing(client_version) && client_version != negotiated_version
        @debug "Version negotiation" client_requested=client_version negotiated=negotiated_version
    end

    # One catalog for both answers: whether the Skills extension is advertised,
    # and the resources capability that follows from it
    catalog = skill_catalog(ctx.server)
    skills_on = !isempty(catalog.skills)

    # Get full capabilities including available tools and resources
    current_capabilities = capabilities_to_protocol(
        server_capabilities(ctx.server, catalog),
        ctx.server
    )

    # Tasks (experimental) are a 2025-11-25 feature: withhold the capability from
    # clients that negotiated an earlier version (their task metadata is then
    # ignored and tools/call always runs synchronously, per spec)
    supports(negotiated_version, :tasks) || delete!(current_capabilities, "tasks")

    # Extensions are negotiated in `initialize` on legacy sessions too (the
    # extension lifecycle's documented practice): advertise Skills once a skill
    # is registered, for hosts that use skills over the legacy handshake. Every
    # legacy revision gets it: an extension does not depend on the revision, and
    # the skill files are ordinary resources on all of them
    if skills_on
        extensions = get!(() -> LittleDict{String,Any}(), current_capabilities, "extensions")
        extensions[SKILLS_EXTENSION_ID] = skills_extension_settings()
    end

    # Create initialization result with the negotiated version
    server_info = Dict{String,Any}(
        "name" => ctx.server.config.name,
        "version" => ctx.server.config.version
    )
    !isempty(ctx.server.config.description) && (server_info["description"] = ctx.server.config.description)
    !isnothing(ctx.server.config.title) && (server_info["title"] = ctx.server.config.title)
    !isnothing(ctx.server.config.icons) && (server_info["icons"] = [icon_to_dict(i) for i in ctx.server.config.icons])

    result = InitializeResult(
        serverInfo=server_info,
        capabilities=current_capabilities,
        protocolVersion=negotiated_version,
        instructions=ctx.server.config.instructions
    )

    # The client is initializing: from here on, log records may be delivered to it
    # as notifications/message over the transport (never before initialization).
    # Activate only when the global logger belongs to THIS server's transport — with
    # two servers in one process, server A's initialize must not switch on delivery
    # for a logger wired to server B's client.
    let lg = Logging.global_logger()
        if lg isa MCPLogger && lg.transport === ctx.server.transport
            lg.transport_active[] = true
        end
    end

    HandlerResult(
        response=JSONRPCResponse(
            id=ctx.request_id,
            result=result
        )
    )
end

"""
    handle_ping(ctx::RequestContext, params::Nothing) -> HandlerResult

Handle MCP protocol ping requests.

# Arguments
- `ctx::RequestContext`: The current request context
- `params::Nothing`: The ping parameters does not contain any data

# Returns
- `HandlerResult`: Ping returns an empty response payload
"""
function handle_ping(ctx::RequestContext, ::Nothing)::HandlerResult
    HandlerResult(
        response=JSONRPCResponse(
            id=ctx.request_id,
            result=LittleDict{String,Any}()
        )
    )
end

"""
    handle_set_level(ctx::RequestContext, params::SetLevelParams) -> HandlerResult

Handle `logging/setLevel` requests by adjusting the installed `MCPLogger`'s minimum level.

Accepts the MCP/RFC-5424 levels (`MCP_LOG_LEVELS`) and maps them to Julia `LogLevel`s.
Setting `"debug"` also enables the per-request lifecycle log lines emitted by
`handle_request`. When the global logger is not an `MCPLogger` the request still
succeeds (the preference simply has nothing to apply to).

# Arguments
- `ctx::RequestContext`: The current request context
- `params::SetLevelParams`: The requested minimum level

# Returns
- `HandlerResult`: Empty result on success; `INVALID_PARAMS` error for unknown levels
"""
function handle_set_level(ctx::RequestContext, params::SetLevelParams)::HandlerResult
    if !(params.level in MCP_LOG_LEVELS)
        return HandlerResult(
            error=ErrorInfo(
                code=ErrorCodes.INVALID_PARAMS,
                message="Invalid log level: $(params.level). Valid levels: $(join(MCP_LOG_LEVELS, ", "))"
            )
        )
    end

    ctx.state.log_level = mcp_level_to_julia(params.level)
    logger = Logging.global_logger()
    if logger isa MCPLogger
        # The logger serves every session, so it lets through what the most verbose of
        # them asked for; each session's own level is applied where a record is sent
        logger.min_level = minimum(something(s.log_level, Logging.Info)
                                   for s in [ctx.state; legacy_session_states(ctx.server)])
        # Re-install: global_logger caches min_enabled_level in the LogState at install
        # time, so a field mutation alone never reaches the @debug/@info early-out check
        Logging.global_logger(logger)
    else
        @debug "logging/setLevel: global logger is not an MCPLogger; level not applied" requested=params.level
    end

    HandlerResult(
        response=JSONRPCResponse(
            id=ctx.request_id,
            result=LittleDict{String,Any}()
        )
    )
end

"""
    handle_list_prompts(ctx::RequestContext, params::ListPromptsParams) -> HandlerResult

Handle requests to list available prompts on the MCP server.

# Arguments
- `ctx::RequestContext`: The current request context
- `params::ListPromptsParams`: Parameters for the list request (including optional cursor)

# Returns
- `HandlerResult`: Contains information about all available prompts
"""
function handle_list_prompts(ctx::RequestContext, params::ListPromptsParams)::HandlerResult
    try
        prompts = map(ctx.server.prompts) do prompt::MCPPrompt
            d = LittleDict{String,Any}(
                "name" => prompt.name,
                "description" => prompt.description,
                "arguments" => begin
                    map(prompt.arguments) do arg
                        ad = LittleDict{String,Any}(
                            "name" => arg.name,
                            "description" => arg.description,
                            "required" => arg.required
                        )
                        !isnothing(arg.title) && (ad["title"] = arg.title)
                        ad
                    end
                end
            )
            !isnothing(prompt.title) && (d["title"] = prompt.title)
            !isnothing(prompt.icons) && (d["icons"] = [icon_to_dict(i) for i in prompt.icons])
            !isnothing(prompt._meta) && (d["_meta"] = prompt._meta)
            d
        end

        result = LittleDict{String,Any}(
            "prompts" => prompts
        )

        # Only add nextCursor if provided
        if !isnothing(params.cursor) && params.cursor != ""
            result["nextCursor"] = params.cursor
        end

        HandlerResult(
            response=JSONRPCResponse(
                id=ctx.request_id,
                result=result
            )
        )
    catch e
        HandlerResult(
            error=ErrorInfo(
                code=ErrorCodes.INTERNAL_ERROR,
                message=failure_message("Failed to list prompts", e)
            )
        )
    end
end

"""
    process_template(text::AbstractString, arguments::AbstractDict{String,String}) -> String

Fill a prompt template with argument values in one pass over the template.

`{name}` becomes the value of the argument `name`; a placeholder with no such argument
stays as written. `{?name?content}` becomes `content` (filled the same way, nested
blocks included) when the argument `name` was given, and nothing otherwise. Only the
template is scanned: an argument's value is copied to the output and never read as
template text, so a value that itself holds braces cannot add placeholders or blocks.

# Arguments
- `text::AbstractString`: The template
- `arguments::AbstractDict{String,String}`: The argument values by name

# Returns
- `String`: The filled template
"""
function process_template(text::AbstractString, arguments::AbstractDict{String,String})
    out = IOBuffer()
    # Names that hold a closing brace cannot be found by reading a placeholder up to
    # its first closing brace; they are listed once and tried one by one
    braced_names = String[name for name in keys(arguments) if occursin('}', name)]
    render_template!(out, text, arguments, braced_names)
    return String(take!(out))
end

"""
    render_template!(out::IO, text::AbstractString, arguments::AbstractDict{String,String},
                     braced_names::Vector{String}) -> Nothing

Write `text` to `out` with its placeholders and conditional blocks filled from `arguments`.

# Arguments
- `out::IO`: Where the filled text goes
- `text::AbstractString`: The template, or the content of one of its conditional blocks
- `arguments::AbstractDict{String,String}`: The argument values by name
- `braced_names::Vector{String}`: The argument names that hold a closing brace

# Returns
- `Nothing`
"""
function render_template!(out::IO, text::AbstractString, arguments::AbstractDict{String,String},
                          braced_names::Vector{String})
    i = firstindex(text)
    stop = lastindex(text)
    while i <= stop
        c = text[i]
        if c == '{'
            block = template_block_at(text, i)
            if block !== nothing
                name, content, after = block
                haskey(arguments, name) && render_template!(out, content, arguments, braced_names)
                i = after
                continue
            end
            placeholder = template_placeholder_at(text, i, arguments, braced_names)
            if placeholder !== nothing
                value, after = placeholder
                print(out, value)
                i = after
                continue
            end
        end
        print(out, c)
        i = nextind(text, i)
    end
    return nothing
end

"""
    template_block_at(text::AbstractString, i::Int) -> Union{Nothing,Tuple{SubString,SubString,Int}}

Read the conditional block `{?name?content}` that opens at index `i` of `text`.

# Arguments
- `text::AbstractString`: The template
- `i::Int`: The index of an opening brace

# Returns
- `nothing` when no complete block opens there (no `?` after the brace, no second `?`,
  or no matching closing brace), else the name, the content, and the index after the
  block's closing brace
"""
function template_block_at(text::AbstractString, i::Int)
    stop = lastindex(text)
    q = nextind(text, i)
    (q <= stop && text[q] == '?') || return nothing
    name_start = nextind(text, q)
    name_end = findnext('?', text, name_start)
    name_end === nothing && return nothing
    content_start = nextind(text, name_end)
    depth = 1
    k = content_start
    while k <= stop
        c = text[k]
        if c == '{'
            depth += 1
        elseif c == '}'
            depth -= 1
            if depth == 0
                name = SubString(text, name_start, prevind(text, name_end))
                content = SubString(text, content_start, prevind(text, k))
                return (name, content, nextind(text, k))
            end
        end
        k = nextind(text, k)
    end
    return nothing
end

"""
    template_placeholder_at(text::AbstractString, i::Int, arguments::AbstractDict{String,String},
                            braced_names::Vector{String}) -> Union{Nothing,Tuple{String,Int}}

Read the placeholder `{name}` at index `i` of `text` for an argument that was given.

The name is read from the template, up to the next closing brace, and looked up, so
the cost does not grow with the number of arguments a client sends.

# Arguments
- `text::AbstractString`: The template
- `i::Int`: The index of an opening brace
- `arguments::AbstractDict{String,String}`: The argument values by name
- `braced_names::Vector{String}`: The argument names that hold a closing brace

# Returns
- `nothing` when the text there is not `{name}` for a given argument, else the
  argument's value and the index after the closing brace. When two argument names both
  fit, the longer one is taken
"""
function template_placeholder_at(text::AbstractString, i::Int, arguments::AbstractDict{String,String},
                                 braced_names::Vector{String})
    if !isempty(braced_names)
        rest = SubString(text, i)
        best = nothing
        for name in braced_names
            token = "{" * name * "}"
            if startswith(rest, token) && (best === nothing || ncodeunits(token) > best[2])
                best = (arguments[name], ncodeunits(token))
            end
        end
        best === nothing || return (best[1], i + best[2])
    end
    closing = findnext('}', text, i)
    closing === nothing && return nothing
    name = SubString(text, nextind(text, i), prevind(text, closing))
    value = get(arguments, name, nothing)
    value === nothing && return nothing
    return (value, nextind(text, closing))
end

"""
    handle_get_prompt(ctx::RequestContext, params::GetPromptParams) -> HandlerResult

Handle `prompts/get`: check the prompt's required arguments, then produce its
messages, from the prompt's `handler` when it has one and from its `messages`
templates otherwise. A handler may return `InputRequired` to ask the client for
input first (2026-07-28 requests only).

# Arguments
- `ctx::RequestContext`: The current request context
- `params::GetPromptParams`: The prompt name and its arguments

# Returns
- `HandlerResult`: The prompt's description and messages, an `InputRequired` for
  the modern layer to convert, or an error (unknown prompt, missing required
  arguments, a handler failure)
"""
function handle_get_prompt(ctx::RequestContext, params::GetPromptParams)::HandlerResult
    try
        # Find the prompt
        prompt_idx = findfirst(p -> p.name == params.name, ctx.server.prompts)

        if isnothing(prompt_idx)
            return HandlerResult(
                error=ErrorInfo(
                    code=ErrorCodes.PROMPT_NOT_FOUND,
                    message="Prompt not found: $(params.name)"
                )
            )
        end

        prompt = ctx.server.prompts[prompt_idx]

        # One argument dictionary for validation and for the template or handler:
        # an omitted `arguments` is the same as an empty one
        args = params.arguments isa Nothing ? Dict{String,String}() :
               Dict{String,String}(params.arguments)

        # Validate required arguments
        missing_args = filter(arg -> arg.required && !haskey(args, arg.name), prompt.arguments)
        if !isempty(missing_args)
            return HandlerResult(
                error=ErrorInfo(
                    code=ErrorCodes.INVALID_PARAMS,
                    message="Missing required arguments: $(join(map(a -> a.name, missing_args), ", "))"
                )
            )
        end

        processed_messages = if prompt.handler !== nothing
            # A prompt handler builds the messages itself. Like tool handlers it may
            # take `(args, ctx)`, dispatched by applicability, and may ask for client
            # input by returning InputRequired (MRTR), which re-runs it on the retry
            produced = call_author_function(prompt.handler, args; optional = ctx)
            if produced isa InputRequired
                # Legacy sessions have no wire shape for input_required; the modern
                # layer converts the value
                ctx.protocol_version === nothing && return HandlerResult(
                    error=ErrorInfo(
                        code=ErrorCodes.INVALID_REQUEST,
                        message="Prompt requires additional client input (input_required), which needs protocol 2026-07-28 or later"
                    )
                )
                return HandlerResult(
                    response=JSONRPCResponse(id=ctx.request_id, result=produced)
                )
            end
            prompt_messages(produced)
        else
            # Process messages with template processor
            map(prompt.messages) do msg
                if msg.content isa TextContent
                    # Create new message with processed text
                    PromptMessage(
                        role = msg.role,
                        content = TextContent(
                            type = "text",
                            text = process_template(msg.content.text, args)
                        )
                    )
                else
                    # Pass through non-text messages unchanged
                    msg
                end
            end
        end

        # Serialize messages through content2dict so media content uses the spec
        # wire format (base64 `data`, `mimeType`) rather than raw struct fields
        result = LittleDict{String,Any}(
            "description" => prompt.description,
            "messages" => [
                LittleDict{String,Any}(
                    "role" => string(msg.role),
                    "content" => content2dict(msg.content)
                ) for msg in processed_messages
            ]
        )

        HandlerResult(
            response = JSONRPCResponse(
                id = ctx.request_id,
                result = result
            )
        )
    catch e
        HandlerResult(
            error=ErrorInfo(
                code=ErrorCodes.INTERNAL_ERROR,
                message=failure_message("Failed to get prompt", e)
            )
        )
    end
end

"""
    prompt_messages(produced) -> Vector{PromptMessage}

Normalize what a prompt handler returned into the prompt's messages: a
`PromptMessage`, a content value or a string (each becomes one user message), or a
vector of any of these.

# Arguments
- `produced`: The handler's return value

# Returns
- `Vector{PromptMessage}`: The messages for the `prompts/get` result
"""
prompt_messages(m::PromptMessage)::Vector{PromptMessage} = [m]
prompt_messages(text::AbstractString)::Vector{PromptMessage} =
    [PromptMessage(content = TextContent(text = wire_text(text)))]
prompt_messages(c::Union{TextContent,ImageContent,AudioContent,ResourceLink,EmbeddedResource})::Vector{PromptMessage} =
    [PromptMessage(content = c)]
prompt_messages(items::AbstractVector)::Vector{PromptMessage} =
    PromptMessage[m for item in items for m in prompt_messages(item)]
prompt_messages(::InputRequired) = throw(ArgumentError(
    "a prompt handler returns InputRequired on its own, not inside a vector of messages"))
prompt_messages(other) = throw(ArgumentError(
    "a prompt handler must return PromptMessage(s), content, a string or InputRequired (got $(typeof(other)))"))

# The spec caps completion suggestions at 100 per response
const COMPLETION_MAX_VALUES = 100

"""
    completion_values(sources, arg_name::String, value::String,
                      context_args::Union{Nothing,Dict{String,String}}) -> Vector{String}

Resolve the suggestion list for one completion request from a component's
`completions` sources: a `Vector` source is served filtered by prefix against the
partial `value`; a `Function` source is called as `f(value)` — or
`f(value, context_args)` when applicable, where `context_args` is the request
context's validated `arguments` map (already-resolved argument values) or
`nothing`. Missing sources (or a component without any) resolve to no
suggestions. Source misconfiguration — a non-Vector/non-Function source, a
non-string element, or a function returning a lone string or non-strings —
throws `ArgumentError` (surfaced by the handler as an internal error naming the
cause) rather than silently coercing.

# Arguments
- `sources`: The component's `completions` field (a Dict or `nothing`)
- `arg_name::String`: The argument (or template variable) being completed
- `value::String`: The partial value typed so far
- `context_args`: The request context's validated `arguments`, or `nothing`

# Returns
- `Vector{String}`: The full (uncapped) suggestion list
"""
function completion_values(sources, arg_name::String, value::String,
                           context_args::Union{Nothing,Dict{String,String}})::Vector{String}
    _completion_string(v) = v isa AbstractString ? wire_text(v) : throw(ArgumentError(
        "completion source for '$(arg_name)' must produce strings; got $(typeof(v))"))
    sources isa AbstractDict || return String[]
    # Presence-aware: only an ABSENT entry means "no suggestions" — an explicitly
    # configured non-Vector/non-Function value (incl. nothing) is a
    # misconfiguration and fails loudly via the Vector check below
    haskey(sources, arg_name) || return String[]
    source = sources[arg_name]
    if source isa Function
        raw = call_author_function(source, value; optional = context_args)
        # A lone string is almost certainly a bug (it would iterate as characters)
        raw isa AbstractString && throw(ArgumentError(
            "completion source for '$(arg_name)' returned a single string; return a collection of strings"))
        applicable(iterate, raw) || throw(ArgumentError(
            "completion source for '$(arg_name)' returned a non-collection: $(typeof(raw))"))
        return String[_completion_string(v) for v in raw]
    end
    source isa AbstractVector || throw(ArgumentError(
        "completion source for '$(arg_name)' must be a Vector of strings or a function; got $(typeof(source))"))
    values = String[]
    for v in source
        s = _completion_string(v)
        startswith(s, value) && push!(values, s)
    end
    values
end

"""
    handle_complete(ctx::RequestContext, params::CompleteParams) -> HandlerResult

Handle a `completion/complete` request: suggest values for a prompt argument
(`ref/prompt`, resolved by prompt name) or a resource-template variable
(`ref/resource`, resolved by URI template). Suggestions come from the matched
component's `completions` sources (see `completion_values`); the response caps
`values` at the spec's 100, reporting the full count as `total` and `hasMore`
accordingly. An unknown ref type, prompt name, or template URI is -32602, as is
a `context.arguments` that is not an object of strings (the schema's shape).
"""
function handle_complete(ctx::RequestContext, params::CompleteParams)::HandlerResult
    invalid(msg) = HandlerResult(error=ErrorInfo(code=ErrorCodes.INVALID_PARAMS, message=msg))
    sources = if params.ref.type == "ref/prompt"
        params.ref.name === nothing && return invalid("ref/prompt requires a name")
        idx = findfirst(p -> p.name == params.ref.name, ctx.server.prompts)
        idx === nothing && return invalid("Prompt not found: $(params.ref.name)")
        ctx.server.prompts[idx].completions
    elseif params.ref.type == "ref/resource"
        params.ref.uri === nothing && return invalid("ref/resource requires a uri")
        idx = findfirst(t -> t.uri_template == params.ref.uri, ctx.server.resource_templates)
        idx === nothing && return invalid("Resource template not found: $(params.ref.uri)")
        ctx.server.resource_templates[idx].completions
    else
        return invalid("Unknown completion ref type: $(params.ref.type)")
    end
    # context.arguments is schema-typed as an object of STRINGS (the already-
    # resolved argument values): validate and normalize before source dispatch,
    # so typed `(value, context::Dict{String,String})` sources are applicable
    # and a mistyped context is the client's error, not a source failure
    context_args = nothing
    if params.context !== nothing && haskey(params.context, "arguments")
        # Presence-aware: an explicit JSON null is a mistyped value (-32602),
        # never treated as absent
        raw_args = params.context["arguments"]
        raw_args isa AbstractDict ||
            return invalid("context.arguments must be an object of strings")
        args = Dict{String,String}()
        for (k, v) in pairs(raw_args)
            v isa AbstractString ||
                return invalid("context.arguments must be an object of strings")
            args[String(k)] = String(v)
        end
        context_args = args
    end
    all_values = try
        completion_values(sources, params.argument.name, params.argument.value, context_args)
    catch e
        return HandlerResult(error=ErrorInfo(
            code=ErrorCodes.INTERNAL_ERROR,
            message=failure_message("Completion source failed", e)))
    end
    capped = length(all_values) > COMPLETION_MAX_VALUES ?
             all_values[1:COMPLETION_MAX_VALUES] : all_values
    HandlerResult(response=JSONRPCResponse(
        id=ctx.request_id,
        result=LittleDict{String,Any}(
            "completion" => LittleDict{String,Any}(
                "values" => capped,
                "total" => length(all_values),
                "hasMore" => length(all_values) > COMPLETION_MAX_VALUES
            )
        )
    ))
end


"""
    handle_list_resources(ctx::RequestContext, params::ListResourcesParams) -> HandlerResult

Handle requests to list all available resources on the MCP server.

# Arguments
- `ctx::RequestContext`: The current request context
- `params::ListResourcesParams`: Parameters for the list request (including optional cursor)

# Returns
- `HandlerResult`: Contains information about all registered resources
"""
function handle_list_resources(ctx::RequestContext, params::ListResourcesParams)::HandlerResult
    try
        resources = map(ctx.server.resources) do resource::MCPResource
            d = LittleDict{String,Any}(
                "uri" => string(resource.uri),
                "name" => resource.name,
                "mimeType" => resource.mime_type,
                "description" => resource.description,
                "annotations" => LittleDict{String,Any}(
                    "audience" => get(resource.annotations, "audience", ["assistant"]),
                    "priority" => get(resource.annotations, "priority", 0.0)
                )
            )
            !isnothing(resource.title) && (d["title"] = resource.title)
            !isnothing(resource.icons) && (d["icons"] = [icon_to_dict(i) for i in resource.icons])
            !isnothing(resource._meta) && (d["_meta"] = resource._meta)
            d
        end

        # Each skill's SKILL.md is listed as an ordinary resource, named and
        # described from its frontmatter; supporting files are readable but
        # left out of the listing (skills/list carries the full manifest)
        listed_skills = skill_catalog(ctx.server).skills
        if !isempty(listed_skills)
            resources = vcat(Any[r for r in resources],
                             Any[skill_file_resource(s, s.files[1]) for s in listed_skills])
        end

        # Create the result dictionary explicitly
        result_dict = LittleDict{String,Any}(
            "resources" => resources
        )

        # Only add nextCursor if it's provided and not null
        if !isnothing(params.cursor) && params.cursor != ""
            result_dict["nextCursor"] = params.cursor
        end

        HandlerResult(
            response=JSONRPCResponse(
                id=ctx.request_id,
                result=result_dict
            )
        )
    catch e
        HandlerResult(
            error=ErrorInfo(
                code=ErrorCodes.INTERNAL_ERROR,
                message=failure_message("Failed to list resources", e)
            )
        )
    end
end

"""
    handle_read_resource(ctx::RequestContext, params::ReadResourceParams) -> HandlerResult

Handle requests to read content from a specific resource by URI.

# Arguments
- `ctx::RequestContext`: The current request context
- `params::ReadResourceParams`: Parameters containing the URI of the resource to read

# Returns
- `HandlerResult`: Contains either the resource contents or an error if the resource 
  is not found or cannot be read
"""
function handle_read_resource(ctx::RequestContext, params::ReadResourceParams)::HandlerResult
    # Convert the requested URI string to a URI object for comparison
    request_uri = try
        URI(params.uri)
    catch e
        return HandlerResult(
            error=ErrorInfo(
                code=ErrorCodes.INVALID_URI,
                message="Invalid URI format: $(params.uri)"
            )
        )
    end

    # A file of a registered skill: served byte-for-byte as its manifest
    # describes, under the URI its manifest lists, for every spelling of that
    # URI. This comes before everything else, so nothing registered beside the
    # skill can answer for its files
    catalog = skill_catalog(ctx.server)
    if !isempty(catalog.skills) && skill_scheme(params.uri)
        # The URI in the one form skill URIs are compared in, computed once
        key = skill_uri_key(params.uri)
        skill_contents = key === nothing ? nothing : read_skill_file(catalog, key)
        skill_contents === nothing || return HandlerResult(
            response = JSONRPCResponse(
                id = ctx.request_id,
                result = ReadResourceResult(contents = skill_contents)
            )
        )
        # Everything under a skill's root is that skill's snapshot: a URI there
        # that is not one of its files does not exist, whatever resource or
        # template might otherwise match it (a host would have to treat such a
        # read as a failed verification, since the skill's manifest does not list
        # it). A `skill` URI with no comparison form cannot be shown to lie
        # outside every skill, so it is not served either
        (key === nothing || skill_root_containing(catalog, key) !== nothing) && return HandlerResult(
            error=ErrorInfo(
                code=ErrorCodes.RESOURCE_NOT_FOUND,
                message="Resource not found: $(params.uri)",
                data=Dict{String,Any}("uri" => params.uri)
            )
        )
    end

    # Find the resource with matching URI
    resource = nothing
    for r in ctx.server.resources
        if string(r.uri) == string(request_uri)
            resource = r
            break
        end
    end

    if isnothing(resource)
        # No exact match: route through resource templates (RFC 6570 level-1
        # {var} segments). First matching template with a provider serves the read.
        for tmpl in ctx.server.resource_templates
            tmpl.data_provider === nothing && continue
            vars = match_uri_template(tmpl.uri_template, params.uri)
            vars === nothing && continue
            return try
                provider = tmpl.data_provider
                # Providers may opt into a two-arg form to receive the extracted
                # template variables (dispatch by applicability, like tool handlers)
                data = call_author_function(provider, params.uri; optional = vars)
                contents = normalize_read_contents(
                    data, params.uri, something(tmpl.mime_type, "application/json"))
                HandlerResult(
                    response = JSONRPCResponse(
                        id = ctx.request_id,
                        result = ReadResourceResult(contents = contents)
                    )
                )
            catch e
                HandlerResult(
                    error=ErrorInfo(
                        code=ErrorCodes.INTERNAL_ERROR,
                        message=failure_message("Error reading resource", e)
                    )
                )
            end
        end
        return HandlerResult(
            error=ErrorInfo(
                code=ErrorCodes.RESOURCE_NOT_FOUND,
                message="Resource not found: $(params.uri)",
                # SEP-2164: name the URI that was not found (SHOULD)
                data=Dict{String,Any}("uri" => params.uri)
            )
        )
    end

    try
        data = call_author_function(resource.data_provider)
        contents = normalize_read_contents(data, string(resource.uri), resource.mime_type)

        # Use the proper ReadResourceResult struct
        HandlerResult(
            response = JSONRPCResponse(
                id = ctx.request_id,
                result = ReadResourceResult(contents = contents)  # Wrap in proper struct
            )
        )

    catch e
        return HandlerResult(
            error=ErrorInfo(
                code=ErrorCodes.INTERNAL_ERROR,
                message=failure_message("Error reading resource", e)
            )
        )
    end
end

"""
    handle_list_resource_templates(ctx::RequestContext, params::ListResourceTemplatesParams)
        -> HandlerResult

Handle a `resources/templates/list` request: advertise the server's resource templates
in the spec wire shape (`resourceTemplates` entries with `uriTemplate`, `name`, and
optional `description`/`mimeType`/`title`/`icons`/`_meta`).
"""
function handle_list_resource_templates(ctx::RequestContext,
                                        params::ListResourceTemplatesParams)::HandlerResult
    templates = map(ctx.server.resource_templates) do t
        d = LittleDict{String,Any}(
            "uriTemplate" => t.uri_template,
            "name" => t.name
        )
        isempty(t.description) || (d["description"] = t.description)
        t.mime_type !== nothing && (d["mimeType"] = t.mime_type)
        t.title !== nothing && (d["title"] = t.title)
        t.icons !== nothing && (d["icons"] = [icon_to_dict(i) for i in t.icons])
        t._meta !== nothing && (d["_meta"] = t._meta)
        d
    end
    HandlerResult(
        response = JSONRPCResponse(
            id = ctx.request_id,
            result = LittleDict{String,Any}("resourceTemplates" => templates)
        )
    )
end

# Resources one legacy session may subscribe to: a client chooses the URIs, and the server
# keeps them for as long as the session lasts
const MAX_SESSION_SUBSCRIPTIONS = 10_000

"""
    handle_subscribe_resource(ctx::RequestContext, params::SubscribeParams) -> HandlerResult

Handle `resources/subscribe` requests by recording the URI in the session's
wire-subscription set. Returns an empty result per spec. Idempotent: repeat
subscriptions to the same URI are accepted.

# Arguments
- `ctx::RequestContext`: The current request context
- `params::SubscribeParams`: Parameters containing the resource URI

# Returns
- `HandlerResult`: An empty result acknowledging the subscription
"""
function handle_subscribe_resource(ctx::RequestContext, params::SubscribeParams)::HandlerResult
    # Copy-on-write: notify_resource_updated may read this set from an off-loop
    # task, so replace the Set rather than mutating it in place — a field swap
    # always leaves readers with a consistent snapshot
    if length(ctx.state.wire_subscriptions) >= MAX_SESSION_SUBSCRIPTIONS &&
       !(params.uri in ctx.state.wire_subscriptions)
        return HandlerResult(error = ErrorInfo(code = ErrorCodes.INTERNAL_ERROR,
            message = "resources/subscribe: limit of $(MAX_SESSION_SUBSCRIPTIONS) subscriptions reached"))
    end
    ctx.state.wire_subscriptions = union(ctx.state.wire_subscriptions, (params.uri,))
    HandlerResult(
        response = JSONRPCResponse(
            id = ctx.request_id,
            result = LittleDict{String,Any}()
        )
    )
end

"""
    handle_unsubscribe_resource(ctx::RequestContext, params::UnsubscribeParams) -> HandlerResult

Handle `resources/unsubscribe` requests by removing the URI from the session's
wire-subscription set. Returns an empty result per spec. Idempotent: unsubscribing
a URI that was never subscribed is accepted.

# Arguments
- `ctx::RequestContext`: The current request context
- `params::UnsubscribeParams`: Parameters containing the resource URI

# Returns
- `HandlerResult`: An empty result acknowledging the unsubscription
"""
function handle_unsubscribe_resource(ctx::RequestContext, params::UnsubscribeParams)::HandlerResult
    # Copy-on-write for the same reason as handle_subscribe_resource
    ctx.state.wire_subscriptions = setdiff(ctx.state.wire_subscriptions, (params.uri,))
    HandlerResult(
        response = JSONRPCResponse(
            id = ctx.request_id,
            result = LittleDict{String,Any}()
        )
    )
end

# Bound schema-derived names inside violation messages: the -32020 response
# must stay well under the transport's small-error-envelope sniff cap, whatever
# the schema author put in property names
_bounded_name(s::AbstractString, cap::Int=120) =
    ncodeunits(s) <= cap ? String(s) : String(first(s, cap)) * "…"

# RFC 9110 token characters — the only bytes valid in a header-name suffix.
# \A/\z anchors, not ^/$: PCRE's $ matches BEFORE a trailing newline, which
# would let "Route\n" register
const _HEADER_TOKEN_RE = r"\A[!#$%&'*+\-.^_`|~A-Za-z0-9]+\z"

function _check_header_suffix(tool_name::String, where_desc::String, suffix,
                              seen::Dict{String,String})
    suffix isa AbstractString || throw(ArgumentError(
        "tool '$(tool_name)': x-mcp-header for $(where_desc) must be a string; got $(typeof(suffix))"))
    occursin(_HEADER_TOKEN_RE, suffix) || throw(ArgumentError(
        "tool '$(tool_name)': x-mcp-header suffix $(repr(suffix)) for $(where_desc) " *
        "is not a valid HTTP token"))
    key = lowercase(suffix)
    if haskey(seen, key)
        throw(ArgumentError(
            "tool '$(tool_name)': x-mcp-header suffix $(repr(suffix)) collides " *
            "case-insensitively with $(repr(seen[key])) (header names are case-insensitive)"))
    end
    seen[key] = String(suffix)
    nothing
end

# The JSON Schema types a mirrored parameter may declare (SEP-2243): scalar
# values with an unambiguous single-header representation. `number` is
# deliberately excluded by the spec, as are objects and arrays.
const _HEADER_ANNOTATABLE_TYPES = ("string", "integer", "boolean")

# Keyword classification is DIALECT-SPECIFIC: MCP schemas follow their declared
# `\$schema` dialect (2020-12 by default). A keyword only carries subschemas in
# the dialects that define it — in any other dialect it is an unrecognized
# keyword, i.e. DATA per the JSON Schema core rules (2020-12 removed
# `additionalItems` and `definitions`/`dependencies`; draft-07 predates
# `prefixItems`, `unevaluated*`, `contentSchema`, `\$defs`, and
# `dependentSchemas`).
const _SUBSCHEMA_KEYWORDS_2020 = ("items", "prefixItems", "contains",
    "additionalProperties", "unevaluatedProperties", "unevaluatedItems",
    "propertyNames", "if", "then", "else", "not", "allOf", "anyOf", "oneOf",
    "contentSchema")
const _NAME_MAP_KEYWORDS_2020 = ("patternProperties", "\$defs", "dependentSchemas")
const _SUBSCHEMA_KEYWORDS_D7 = ("items", "additionalItems", "contains",
    "additionalProperties", "propertyNames", "if", "then", "else", "not",
    "allOf", "anyOf", "oneOf")
const _NAME_MAP_KEYWORDS_D7 = ("patternProperties", "definitions", "dependencies")

# Context-aware walk of a NORMALIZED (JSON round-tripped, hence Symbol-keyed,
# tree-shaped) schema, collecting the mirror table as it validates. `path` is
# the property path when this node was reached through a pure `properties`
# chain (the spec's reachability definition), else `nothing`. A node's own
# annotation is checked at visit time; `properties` descends as a name-map
# extending the path; name-map keywords descend their dict values unreachable;
# the known subschema keywords descend unreachable; EVERYTHING ELSE — instance
# keywords (default/const/examples/...) and unrecognized keywords, which JSON
# Schema 2020-12 defines as annotations whose value is DATA — is skipped, so
# plain data containing an "x-mcp-header" key can never false-trip validation.
function _walk_schema_annotations(tool_name::String, node,
                                  path::Union{Nothing,Vector{String}},
                                  reachable::Bool, seen::Dict{String,String},
                                  out::Vector{Tuple{Vector{String},String}},
                                  subkw::Tuple, mapkw::Tuple)
    if node isa AbstractVector
        for v in node
            _walk_schema_annotations(tool_name, v, nothing, false, seen, out, subkw, mapkw)
        end
        return nothing
    end
    node isa AbstractDict || return nothing
    if haskey(node, Symbol("x-mcp-header"))
        h = node[Symbol("x-mcp-header")]
        (reachable && path !== nothing) || throw(ArgumentError(
            "tool '$(tool_name)': an x-mcp-header annotation is not statically " *
            "reachable — only properties reached through a pure `properties` " *
            "chain may be mirrored (never array items, composition branches, " *
            "conditionals, or definitions)"))
        pname = join(path, ".")
        _check_header_suffix(tool_name, "property '$(pname)'", h, seen)
        t = get(node, :type, nothing)
        t in _HEADER_ANNOTATABLE_TYPES || throw(ArgumentError(
            "tool '$(tool_name)': x-mcp-header on property '$(pname)' requires " *
            "declared type $(join(_HEADER_ANNOTATABLE_TYPES, ", ")); got $(repr(t))"))
        push!(out, (path, String(h)))
    end
    prefix = path === nothing ? String[] : path
    for (k, v) in pairs(node)
        key = String(k)
        if key == "properties" && v isa AbstractDict
            for (pk, pv) in pairs(v)
                _walk_schema_annotations(tool_name, pv, vcat(prefix, String(pk)),
                                         reachable, seen, out, subkw, mapkw)
            end
        elseif key in mapkw && v isa AbstractDict
            for (_, pv) in pairs(v)
                pv isa AbstractDict &&
                    _walk_schema_annotations(tool_name, pv, nothing, false, seen, out, subkw, mapkw)
            end
        elseif key in subkw
            _walk_schema_annotations(tool_name, v, nothing, false, seen, out, subkw, mapkw)
        end
        # everything else: instance data or an unrecognized keyword — data by
        # the JSON Schema core rules, never walked
    end
    nothing
end

"""
    validate_tool_headers(tool::MCPTool) -> Vector{Tuple{Vector{String},String}}

Reject invalid SEP-2243 `x-mcp-header` annotations at registration and return
the tool's MIRROR TABLE — the (property path, header suffix) pairs runtime
enforcement uses. Rules: every annotation value must be a string, every suffix
a nonempty HTTP token (it becomes part of the `Mcp-Param-*` header NAME),
suffixes case-insensitively unique within the tool (header names are
case-insensitive, so `"Route"` and `"route"` would collapse onto one mirrored
header), the annotated property must declare an annotatable type (`string`,
`integer`, or `boolean` — the spec excludes `number`, objects, and arrays),
and annotations are only valid on statically reachable properties (never under
array `items`, composition branches, or definitions). Advertising an invalid
annotation would force conforming clients to discard the tool — better to
refuse it server-side with a clear error. Throws `ArgumentError` on violation.

The table is derived from the NORMALIZED schema — the same JSON tree
`tools/list` advertises — so validation, advertisement, and enforcement can
never diverge (a NamedTuple-shaped raw schema serializes to ordinary JSON
objects and is honored exactly as advertised).
"""
function validate_tool_headers(tool::MCPTool)::Vector{Tuple{Vector{String},String}}
    seen = Dict{String,String}()
    out = Tuple{Vector{String},String}[]
    if !isnothing(tool.input_schema)
        # Validate and collect from the schema AS IT WILL BE ADVERTISED: a JSON
        # round-trip normalizes every serialization-equivalent container
        # (Tuples, Sets, NamedTuples, Chars) and duplicates any aliased
        # subschema into a proper tree, so the context-aware walk sees exactly
        # what tools/list will emit.
        normalized = try
            JSON.parse(wire_json(tool.input_schema))
        catch
            throw(ArgumentError(
                "tool '$(tool.name)': input_schema is not JSON-serializable"))
        end
        # Keyword classification follows the schema's DECLARED dialect
        # (2020-12 is MCP's default when \$schema is absent)
        dialect = get(normalized, Symbol("\$schema"), nothing)
        is_d7 = dialect isa AbstractString && occursin("draft-07", dialect)
        subkw = is_d7 ? _SUBSCHEMA_KEYWORDS_D7 : _SUBSCHEMA_KEYWORDS_2020
        mapkw = is_d7 ? _NAME_MAP_KEYWORDS_D7 : _NAME_MAP_KEYWORDS_2020
        _walk_schema_annotations(tool.name, normalized, nothing, true, seen, out,
                                 subkw, mapkw)
    else
        # Duplicate parameter names collapse in schema generation (last wins);
        # with any header annotation present that would desynchronize the
        # advertised schema from the mirror table — refuse the ambiguity
        if any(tp -> tp.header !== nothing, tool.parameters)
            names = Set{String}()
            for tp in tool.parameters
                tp.name in names && throw(ArgumentError(
                    "tool '$(tool.name)': duplicate parameter name '$(tp.name)' " *
                    "with header mirroring in use — schema generation collapses " *
                    "duplicates, splitting advertisement from enforcement"))
                push!(names, tp.name)
            end
        end
        for tp in tool.parameters
            tp.header === nothing && continue
            _check_header_suffix(tool.name, "parameter '$(tp.name)'", tp.header, seen)
            tp.type in _HEADER_ANNOTATABLE_TYPES || throw(ArgumentError(
                "tool '$(tool.name)': header-mirrored parameter '$(tp.name)' requires " *
                "type $(join(_HEADER_ANNOTATABLE_TYPES, ", ")); got $(repr(tp.type))"))
            push!(out, ([tp.name], String(tp.header)))
        end
    end
    out
end

"""
    _json_integer_value(s::AbstractString) -> Union{BigInt,Nothing}

Evaluate a JSON-number token EXACTLY, returning its value when it denotes an
integer: `"42"`, `"42.0"`, `"4.2e1"`, and `"-0.0"` all evaluate (to 42, 42, 42,
and 0), while non-numbers, non-integral values, and tokens with unreasonably
large exponents (a `"1e999999"` mirror must not allocate a gigadigit BigInt)
return `nothing`. Never goes through Float64, so distinct integers beyond 2^53
stay distinct.
"""
function _json_integer_value(s::AbstractString)::Union{BigInt,Nothing}
    m = match(r"\A(-?)(0|[1-9][0-9]*)(?:\.([0-9]+))?(?:[eE]([+-]?[0-9]+))?\z", s)
    m === nothing && return nothing
    frac = something(m.captures[3], "")
    # tryparse, never parse: an exponent lexeme beyond Int64 must reject as a
    # mismatch, not throw (and the range check uses explicit bounds — abs of
    # typemin(Int) itself throws)
    ex = m.captures[4] === nothing ? 0 :
         something(tryparse(Int, m.captures[4]), typemax(Int))
    (-64 <= ex <= 64) || return nothing
    scale = ex - length(frac)
    n = parse(BigInt, m.captures[2] * frac)
    if scale >= 0
        v = n * BigInt(10)^scale
    else
        d = BigInt(10)^(-scale)
        n % d == 0 || return nothing
        v = n ÷ d
    end
    m.captures[1] == "-" ? -v : v
end

# Resolve a property path in the request arguments; (found, value)
function _resolve_argument_path(arguments, path::Vector{String})
    v = arguments
    for k in path
        v isa AbstractDict || return (false, nothing)
        if haskey(v, k)
            v = v[k]
        elseif haskey(v, Symbol(k))
            v = v[Symbol(k)]
        else
            return (false, nothing)
        end
    end
    (true, v)
end

"""
    param_header_violation(annotated::Vector{Tuple{Vector{String},String}},
                           arguments, headers::Dict{String,Any})
        -> Union{String,Nothing}

Validate a modern-era HTTP `tools/call`'s `Mcp-Param-*` headers against its body
(SEP-2243 custom-header mirroring), driven by the tool's MIRROR TABLE — the
(property path, suffix) pairs `validate_tool_headers` derived from the
NORMALIZED schema at registration, so enforcement matches advertisement
exactly. For every annotated path PRESENT in the request's arguments with a
non-null value, the mirrored header must exist, must not be duplicated or
unsafe, must decode (a `=?base64?...?=` sentinel is validated STRICTLY;
anything else is a literal), and must match the body value — strings compare
exactly, booleans through `true`/`false`, integers exactly through the full
JSON number grammar, and non-integral numbers numerically.

Skipped per spec: absent paths (nothing to mirror), explicit JSON `null` values
(clients omit the header for null, servers must not expect it), headers whose
path is not in the body, and `Mcp-Param-*` headers matching no annotation
(forward compatibility). Returns the violation description, or `nothing`.
"""
function param_header_violation(annotated::Vector{Tuple{Vector{String},String}},
                                arguments,
                                headers::Dict{String,Any})::Union{String,Nothing}
    isempty(annotated) && return nothing
    arguments isa AbstractDict || return nothing
    for (path, suffix) in annotated
        found, value = _resolve_argument_path(arguments, path)
        found || continue          # path not sent: nothing to mirror
        value === nothing && continue  # explicit JSON null: clients omit the header
        pname = _bounded_name(join(path, "."))
        sfx = _bounded_name(suffix)
        raw = get(headers, lowercase(suffix), nothing)
        raw === nothing &&
            return "required header Mcp-Param-$(sfx) is missing for argument '$(pname)'"
        raw isa AbstractString ||
            return "Mcp-Param-$(sfx) header is duplicated or contains unsafe characters"
        decoded = decode_mcp_header_value(raw)
        decoded === nothing &&
            return "Mcp-Param-$(sfx) header carries a malformed Base64 sentinel value"
        # SEP-2243 limits mirrored integers to the JavaScript-safe range — a
        # value JS clients cannot even represent has no faithful mirror. The
        # check covers integral FLOATS too (e.g. 1e30), which would otherwise slide
        # into the approximate float comparison (where 9223372036854775808 and
        # ...809 collapse); JSON.parse yields Int128/BigInt for integer tokens
        # beyond Int64, which the Integer branch range-checks
        is_integral = (value isa Integer && !(value isa Bool)) ||
                      (value isa AbstractFloat && isinteger(value))
        if is_integral && !(-9007199254740991 <= value <= 9007199254740991)
            return "argument '$(pname)' is outside the JavaScript-safe integer range and cannot be mirrored"
        end
        matched = if value isa AbstractString
            decoded == String(value)
        elseif value isa Bool
            decoded == string(value)
        elseif is_integral
            # EXACT integer comparison through the full JSON number grammar:
            # the mirror may legitimately arrive in decimal or exponent form
            # (42.0, 1e3) — but the comparison must stay exact (a Float64 round-trip would
            # collapse distinct values, and tryparse(Float64, "0x10") accepts
            # hex). _json_integer_value evaluates the token exactly.
            # An integral FLOAT takes this branch too: JSON.jl parses a body token written 42.0 as Float64, and comparing it through Float64 would accept a header such as 42.000000000000001 that a gateway reads as another value.
            parsed = _json_integer_value(decoded)
            parsed !== nothing && parsed == BigInt(value)
        elseif value isa AbstractFloat
            # Non-integral floats compare numerically, but only through the
            # JSON number grammar — no hex, Inf, NaN, or other exotica
            occursin(r"\A-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?\z", decoded) &&
                (parsed = tryparse(Float64, decoded); parsed !== nothing && Float64(value) == parsed)
        else
            decoded == string(value)
        end
        matched ||
            return "Mcp-Param-$(sfx) header does not match body argument '$(pname)'"
    end
    nothing
end

"""
    handle_call_tool(ctx::RequestContext, params::CallToolParams) -> HandlerResult

Handle requests to call a specific tool with the provided parameters.

# Arguments
- `ctx::RequestContext`: The current request context
- `params::CallToolParams`: Parameters containing the tool name and arguments

# Returns
- `HandlerResult`: Contains the tool's result, which is marked `is_error` when the call
  failed, or an error if the request is not one the tool can be called with
"""
function handle_call_tool(ctx::RequestContext, params::CallToolParams)::HandlerResult
    # Find the tool by name
    tool_idx = findfirst(t -> t.name == params.name, ctx.server.tools)

    if isnothing(tool_idx)
        return HandlerResult(
            error=ErrorInfo(
                code=ErrorCodes.TOOL_NOT_FOUND,
                message="Tool not found: $(params.name)"
            )
        )
    end

    tool = ctx.server.tools[tool_idx]

    # Per-tool scope enforcement. When a tool declares `required_scopes` and the request
    # carries an authenticated principal (HTTP auth active), every required scope must be
    # present on that principal or the call is refused. With no authenticated user
    # (`authenticated_user === nothing`, i.e. auth not configured) the check is skipped —
    # the server performs no authorization, matching how the global
    # `OAuthConfig.required_scopes` is only enforced when a validator runs. Checked before
    # the task/sync split so both execution paths are gated. The snapshot taken here is
    # the ONE set this request is authorized against — it is also what a detached task
    # records for its per-request re-authorization, so a registry mutation between the
    # check and task creation cannot widen or narrow a task's requirement.
    tool_scopes = copy(tool.required_scopes)
    if !isempty(tool_scopes) && ctx.authenticated_user !== nothing
        missing_scopes = setdiff(tool_scopes, ctx.authenticated_user.scopes)
        if !isempty(missing_scopes)
            return HandlerResult(
                error=ErrorInfo(
                    code=ErrorCodes.INSUFFICIENT_SCOPE,
                    message="Insufficient scope for tool '$(tool.name)': missing $(join(missing_scopes, ", "))"
                )
            )
        end
    end

    # As the client sent them: `execute_tool_call` checks them and adds the defaults
    args = isnothing(params.arguments) ? Dict{String,Any}() : copy(params.arguments)

    # Tasks EXTENSION (SEP-2663, modern era). Server-directed: with the extension
    # declared in this request's _meta clientCapabilities, a task-capable tool runs
    # off-loop and may hand off to a task via task_detach(ctx). Without the
    # declaration, a :required tool is rejected (-32021 with the required extension
    # named) and an :optional tool falls through to ordinary synchronous execution;
    # the legacy `task` request param is ignored in the modern era either way.
    if ctx.protocol_version !== nothing && tool.task_support in (:optional, :required)
        declared = tasks_extension_declared(ctx.client_capabilities)
        if !declared && tool.task_support === :required
            return HandlerResult(error = tasks_extension_required_error())
        end
        if declared && ctx.server.transport !== nothing
            return spawn_detachable_tool_call!(ctx, tool, args, tool_scopes)
        end
        # Declared but transportless (in-process/unit use): there is no route to
        # deliver a deferred response on, so run synchronously — task_detach sees
        # no detach state and returns false
    end

    # Task augmentation (MCP Tasks, experimental). The tool-level rules apply only
    # when the tasks capability was declared to THIS client (negotiated 2025-11-25);
    # when undeclared, the spec requires processing the request normally, ignoring
    # any task metadata.
    if tasks_supported(ctx)
        support = tool.task_support in (:optional, :required) ? tool.task_support : :forbidden
        task_requested = params.task !== nothing
        if task_requested && support === :forbidden
            return HandlerResult(
                error=ErrorInfo(
                    code=ErrorCodes.METHOD_NOT_FOUND,
                    message="Tool does not support task-augmented execution: $(params.name)"
                )
            )
        elseif !task_requested && support === :required
            return HandlerResult(
                error=ErrorInfo(
                    code=ErrorCodes.METHOD_NOT_FOUND,
                    message="Tool requires task-augmented execution: $(params.name)"
                )
            )
        elseif task_requested
            raw_ttl = get(params.task, "ttl", nothing)
            if raw_ttl !== nothing && !(raw_ttl isa Real && !(raw_ttl isa Bool) && raw_ttl >= 0)
                return HandlerResult(
                    error=ErrorInfo(
                        code=ErrorCodes.INVALID_PARAMS,
                        message="Invalid task ttl: must be a non-negative number of milliseconds"
                    )
                )
            end
            requested_ttl = raw_ttl === nothing ? nothing : round(Int, raw_ttl)
            record = create_task!(ctx.server.tasks, "tools/call";
                                  requested_ttl_ms=requested_ttl,
                                  principal=task_principal(ctx),
                                  required_scopes=tool.required_scopes)
            # Snapshot the wire shape before spawning so the CreateTaskResult always
            # reports the creation-time "working" status
            wire = lock(ctx.server.tasks.lock) do
                task_wire(record)
            end
            spawn_task_execution!(ctx, tool, args, record)
            return HandlerResult(
                response=JSONRPCResponse(
                    id=ctx.request_id,
                    result=LittleDict{String,Any}("task" => wire)
                )
            )
        end
    end

    # Synchronous execution (the default path)
    outcome = execute_tool_call(tool, args, ctx)
    if outcome isa ErrorInfo
        HandlerResult(error=outcome)
    elseif outcome isa InputRequired && ctx.protocol_version === nothing
        # Legacy sessions have no wire shape for input_required (MRTR is
        # 2026-07-28); the modern layer converts the value, legacy rejects it
        HandlerResult(
            error=ErrorInfo(
                code=ErrorCodes.INVALID_REQUEST,
                message="Tool requires additional client input (input_required), which needs protocol 2026-07-28 or later"
            )
        )
    else
        HandlerResult(
            response=JSONRPCResponse(
                id=ctx.request_id,
                result=outcome
            )
        )
    end
end

# An entry of a schema an author wrote, whose names may be symbols
schema_field(d::NamedTuple, key::String) = get(d, Symbol(key), nothing)
schema_field(d::AbstractDict, key::String) = get(() -> get(d, Symbol(key), nothing), d, key)
schema_field(_, ::String) = nothing

"""
    add_defaults!(tool::MCPTool, args::AbstractDict) -> AbstractDict

Add the default of each parameter a call leaves out. Each call gets its own copy: a handler
that changes a default (`push!` to a vector) must not change it for the next caller or in
the schema `tools/list` gives.

# Arguments
- `tool::MCPTool`: The tool
- `args::AbstractDict`: The arguments the client sent; the defaults are added to it

# Returns
- `AbstractDict`: `args`
"""
function add_defaults!(tool::MCPTool, args::AbstractDict)
    for param in tool.parameters
        if !isnothing(param.default) && !haskey(args, param.name)
            args[param.name] = deepcopy(param.default)
        end
    end
    args
end

"""
    required_arguments(tool::MCPTool) -> Vector{String}

Name the arguments a tool requires: those of `parameters` declared `required`, or the
top-level `required` list of a tool that gives its own `input_schema`.

# Arguments
- `tool::MCPTool`: The tool

# Returns
- `Vector{String}`: The names
"""
function required_arguments(tool::MCPTool)::Vector{String}
    tool.input_schema === nothing && return String[p.name for p in tool.parameters if p.required]
    listed = schema_field(tool.input_schema, "required")
    listed isa Union{AbstractVector,AbstractSet,Tuple} ? String[string(n) for n in listed] : String[]
end

"""
    missing_arguments(tool::MCPTool, args::AbstractDict) -> Vector{String}

Name the required arguments a call leaves out, defaults already applied.

# Arguments
- `tool::MCPTool`: The tool
- `args::AbstractDict`: The call's arguments

# Returns
- `Vector{String}`: The missing names, empty when the call has them all
"""
missing_arguments(tool::MCPTool, args::AbstractDict)::Vector{String} =
    filter!(name -> !haskey(args, name), required_arguments(tool))

"""
    json_type_name(value) -> Union{String,Nothing}

Name the JSON type of an argument, `nothing` for a value no JSON text gives.

# Arguments
- `value`: The argument

# Returns
- `Union{String,Nothing}`: `null`, `boolean`, `integer`, `number`, `string`, `array` or
  `object`; a whole number is an `integer` however it is written
"""
json_type_name(::Union{Nothing,Missing}) = "null"
json_type_name(::Bool) = "boolean"
json_type_name(x::Real) = isinteger(x) ? "integer" : "number"
json_type_name(::AbstractString) = "string"
json_type_name(::Union{AbstractVector,Tuple}) = "array"
json_type_name(::AbstractDict) = "object"
json_type_name(_) = nothing

const JSON_TYPE_NAMES = ("null", "boolean", "integer", "number", "string", "array", "object")

"""
    declared_types(tool::MCPTool) -> LittleDict{String,Vector{String}}

List the JSON types a tool allows for each argument it describes: the `type` of each of its
`parameters`, or of each entry in the top-level `properties` of a tool that gives its own
`input_schema`. An argument with no `type`, or with one that JSON Schema does not have, is
left out. Of two parameters with one name the last counts, as in the schema `tools/list`
gives.

# Arguments
- `tool::MCPTool`: The tool

# Returns
- `LittleDict{String,Vector{String}}`: The allowed types of each argument, by its name
"""
function declared_types(tool::MCPTool)::LittleDict{String,Vector{String}}
    listed = if tool.input_schema === nothing
        Any[p.name => p.type for p in tool.parameters]
    else
        properties = schema_field(tool.input_schema, "properties")
        properties isa Union{AbstractDict,NamedTuple} ?
            Any[string(k) => schema_field(v, "type") for (k, v) in pairs(properties)] : Any[]
    end
    declared = LittleDict{String,Vector{String}}()
    for (name, type) in listed
        types = type isa Union{AbstractString,Symbol} ? [string(type)] :
                type isa Union{AbstractVector,AbstractSet,Tuple} ? String[string(t) for t in type] : String[]
        if isempty(types) || !all(in(JSON_TYPE_NAMES), types)
            delete!(declared, name)
        else
            declared[name] = types
        end
    end
    declared
end

"""
    mistyped_arguments(tool::MCPTool, args::AbstractDict) -> Vector{String}

Describe the arguments whose JSON type is not the one the tool declares. Only the top-level
type is compared: the entries of a list or an object are the handler's to check. A `null`
for an argument that is not required is let through.

# Arguments
- `tool::MCPTool`: The tool
- `args::AbstractDict`: The arguments the client sent, without the defaults: an author may
  keep one that the declared type does not describe

# Returns
- `Vector{String}`: One text for each, such as ``Argument `n` must be of type integer, got string``
"""
function mistyped_arguments(tool::MCPTool, args::AbstractDict)::Vector{String}
    required = required_arguments(tool)
    problems = String[]
    for (name, types) in declared_types(tool)
        haskey(args, name) || continue
        value = args[name]
        given = json_type_name(value)
        (given === nothing || given in types || (given == "integer" && "number" in types)) && continue
        given == "null" && !(name in required) && continue
        push!(problems, "Argument `$name` must be of type $(join(types, " or ")), got $given")
    end
    problems
end

"""
    execute_tool_call(tool::MCPTool, args::AbstractDict, ctx::RequestContext)
        -> Union{CallToolResult,InputRequired,ErrorInfo}

Run a tool handler and normalize its return value to a `CallToolResult` (applying the
documented convenience conversions and `return_type` validation) or an `InputRequired`
(passed through verbatim for the MRTR layer to convert). Arguments that are missing or of
the wrong type, and a handler that throws, give a `CallToolResult` with `is_error`; only a
[`ProtocolFailure`](@ref) gives an `ErrorInfo`. Shared by the synchronous `tools/call` path and background
task-augmented executions.
"""
function execute_tool_call(tool::MCPTool, args::AbstractDict,
                           ctx::RequestContext)::Union{CallToolResult,InputRequired,ErrorInfo}
    try
        # Reported inside the result, as the specification asks for input errors: that is
        # what the model reads, and it can correct the call
        problems = mistyped_arguments(tool, args)
        args = add_defaults!(tool, args)
        absent = missing_arguments(tool, args)
        isempty(absent) ||
            pushfirst!(problems, "Missing required argument$(length(absent) > 1 ? "s" : ""): $(join(absent, ", "))")
        isempty(problems) || return tool_error_result(join(problems, "\n"))

        # Call the tool handler. Handlers may opt into a context-aware form
        # `handler(args, ctx)` to access the RequestContext — `ctx.authenticated_user`,
        # progress reporting via `send_progress(ctx, ...)`, the request id, etc.; the
        # plain `handler(args)` form keeps working. Dispatch by applicability (not by
        # catching MethodError, which would mask errors thrown inside a handler).
        result = call_author_function(tool.handler, args; optional = ctx)

        # Check if the handler returned a complete CallToolResult
        if result isa CallToolResult
            # Handler returned a complete result, use it directly. Its structured content is
            # written once here: a value JSON does not have, such as NaN, throws while the
            # failure can still be told to the model
            result.structured_content === nothing || wire_json(result.structured_content)
            return result
        end

        # The handler needs client input (MRTR): pass through untouched
        if result isa InputRequired
            return result
        end

        # A handler with nothing to say returns `nothing` or `missing`: an empty
        # content array, whatever the declared return_type
        if result === nothing || result === missing
            return CallToolResult(content=Dict{String,Any}[], is_error=false)
        end

        # Apply the documented convenience conversions (Dict/String/bytes -> Content)
        result = convert_to_content_type(result)

        # Check if result is a vector of content or single content
        is_vector = result isa Vector && all(x -> x isa Content, result)

        # Validate return type matches what's declared
        if is_vector
            # Check if return type accepts vectors of content
            # We need to check if the actual type or Vector{Content} is accepted
            if !(typeof(result) <: tool.return_type) && !(Vector{Content} <: tool.return_type)
                throw(ArgumentError("Tool returned $(typeof(result)), but return_type is $(tool.return_type)"))
            end
        elseif result isa Content
            # Single content - check if it matches declared type or if Vector was expected
            if tool.return_type <: Vector
                # A Vector was expected but a single Content was returned: wrap it,
                # but only if it satisfies the vector's declared element type (so a
                # convenience-converted value can't silently violate e.g. Vector{ImageContent}).
                elt = eltype(tool.return_type)
                if !(result isa elt)
                    throw(ArgumentError("Tool returned $(typeof(result)), expected element of $(tool.return_type)"))
                end
                result = [result]
                is_vector = true
            elseif !(result isa tool.return_type)
                throw(ArgumentError("Tool returned $(typeof(result)), expected $(tool.return_type)"))
            end
        else
            throw(ArgumentError("Tool must return Content or Vector{<:Content}, got $(typeof(result))"))
        end

        # Convert content to protocol format
        content = if is_vector
            # Handle vector of content items
            map(content2dict, result)
        else
            # Handle single content item (backward compatibility)
            [content2dict(result)]
        end

        CallToolResult(
            content=content,
            is_error=false
        )
    catch e
        e isa ProtocolFailure && return e.error
        # Inside the result too: a JSON-RPC error may never reach the model
        tool_error_result(tool_failure_message(e))
    end
end

"""
    call_succeeded(result::HandlerResult) -> Bool

Tell whether a request was answered with neither a JSON-RPC error nor a tool result marked
`is_error`: the `ok` of the request log.

# Arguments
- `result::HandlerResult`: What the request's handler gave

# Returns
- `Bool`: `true` when nothing failed
"""
function call_succeeded(result::HandlerResult)::Bool
    result.error === nothing || return false
    answer = result.response isa JSONRPCResponse ? result.response.result : nothing
    !(answer isa CallToolResult && answer.is_error)
end

"""
    ProtocolFailure(error::ErrorInfo)

Thrown inside a tool's handler by [`task_await_input`](@ref) when the client did not declare
that it can answer the question. A handler may catch it and go on without the answer; when it
does not, the call ends with `error` as its JSON-RPC error, and not with a tool result marked
`isError` as for any other exception.

# Fields
- `error::ErrorInfo`: The JSON-RPC error, with its `code` (-32021), `message` and `data`
"""
struct ProtocolFailure <: Exception
    error::ErrorInfo
end

Base.showerror(io::IO, e::ProtocolFailure) = print(io, e.error.message)

"""
    tool_error_result(text::AbstractString) -> CallToolResult

Report a failed tool call to the model: a result marked `isError` that holds `text`.

# Arguments
- `text::AbstractString`: What went wrong

# Returns
- `CallToolResult`: The result
"""
tool_error_result(text::AbstractString)::CallToolResult = CallToolResult(is_error = true,
    content = Dict{String,Any}[Dict{String,Any}("type" => "text", "text" => String(text))])

"""
    AuthoredError

The exceptions whose text is written to be read: `error("...")`, `ArgumentError` and a
failed `@assert`. Only these are quoted to a client; any other exception can hold the
server's own values (a `MethodError` holds every argument of the failed call, an HTTP
client's error holds the request with its keys).
"""
const AuthoredError = Union{ErrorException,ArgumentError,AssertionError}

"""
    failure_message(prefix::AbstractString, e) -> String

Write the message a client gets when a caller's function, or a step of the server, threw
`e`. Call it from the `catch` block: an exception whose text is withheld from the client
is written to the operator's log in full, with its stack trace.

# Arguments
- `prefix::AbstractString`: What failed, such as `Tool execution failed`
- `e`: The exception

# Returns
- `String`: The prefix, a colon, and the exception as Julia shows it for an
  [`AuthoredError`](@ref), or the name of its type for any other. A message is always
  returned, so the request is answered and a background task ends
"""
function failure_message(prefix::AbstractString, e)::String
    if e isa AuthoredError
        try
            return "$(prefix): $(e)"
        catch  # a message that cannot be shown
        end
    end
    trace = try
        sprint(showerror, e, catch_backtrace())
    catch  # an exception that cannot be shown
        string(typeof(e))
    end
    # `exception` keeps the record from the client (see `client_may_see`). Best effort: a
    # logger that throws must not lose the reply
    try
        @error "$(prefix)" exception=e trace
    catch
    end
    "$(prefix): $(nameof(typeof(e)))"
end

"""
    tool_failure_message(e) -> String

Write the error message for a tool handler that threw `e`.

# Arguments
- `e`: The exception

# Returns
- `String`: `Tool execution failed: ` followed by what `failure_message` tells a client
"""
tool_failure_message(e)::String = failure_message("Tool execution failed", e)

#= MCP Tasks (SEP-1686, experimental) — task-augmented tools/call + tasks/* methods =#

"""
    tasks_supported(ctx::RequestContext) -> Bool

Whether the tasks capability is in effect for THIS session: the server is configured
with a `TaskCapability` AND the client negotiated a protocol version with task support
(2025-11-25+). When false, task metadata on requests is ignored (per spec) and the
`tasks/*` methods do not exist.
"""
function tasks_supported(ctx::RequestContext)::Bool
    v = request_protocol_version(ctx)
    # Modern-era (2026-07-28+) requests have no core tasks: they use the
    # io.modelcontextprotocol/tasks EXTENSION (protocol/tasks_ext.jl), gated on
    # the request's declared extension capability — never on this predicate.
    v !== nothing &&
        !(v in MODERN_PROTOCOL_VERSIONS) &&
        supports(v, :tasks) &&
        any(c -> c isa TaskCapability, ctx.server.config.capabilities)
end

"""
    task_principal(ctx::RequestContext) -> Union{String,Nothing}

The authorization principal tasks are bound to: the provider and subject of the
request's user, in the form [`principal_identity`](@ref) writes (two providers can
issue the same subject, so the subject alone names no one), or `nothing` when the
request carries no user (single-user transports like stdio).
"""
task_principal(ctx::RequestContext) =
    ctx.authenticated_user === nothing ? nothing : principal_identity(ctx.authenticated_user)

"""
    tasks_list_offered(server::Server) -> Bool

Whether `tasks/list` is offered: requires a `TaskCapability` with `list=true`, and is
withheld on an HTTP transport without authentication (the server cannot identify
requestors there, so listing would expose task metadata across clients).
"""
function tasks_list_offered(server::Server)::Bool
    cap_idx = findfirst(c -> c isa TaskCapability, server.config.capabilities)
    cap_idx === nothing && return false
    server.config.capabilities[cap_idx].list || return false
    # is_auth_enabled, not `auth === nothing`: disable_auth() installs an auth
    # object under which every caller is the same anonymous requestor
    !(server.transport isa HttpTransport && !is_auth_enabled(server.transport))
end

"""
    tasks_cancel_offered(server::Server) -> Bool

Whether `tasks/cancel` is offered (a `TaskCapability` with `cancel=true`), matching
what the capability advertises.
"""
function tasks_cancel_offered(server::Server)::Bool
    cap_idx = findfirst(c -> c isa TaskCapability, server.config.capabilities)
    cap_idx === nothing && return false
    server.config.capabilities[cap_idx].cancel
end

"""
    with_background_task_logs(f, server::Server)

Run `f`, the handler of a legacy background task, so that its log records go where
the transport allows. Where [`task_pushes_allowed`](@ref) is `false` they are written
to the server's own log stream and never sent to a client. The rule is installed as
the logger and not as a task-local flag, so it also holds in the tasks the handler
starts: those inherit the logger, not the flag.

# Arguments
- `f`: The function to run, called with no arguments
- `server::Server`: The server whose transport decides

# Returns
- What `f` returns
"""
function with_background_task_logs(f, server::Server)
    transport = server.transport
    logger = Logging.current_logger()
    # A logger that is not the package's own never sends to a client
    (transport === nothing || task_pushes_allowed(transport) || !(logger isa MCPLogger)) && return f()
    # No route and no level: a scope that delivers nothing
    with_logger(f, ModernRequestLogger(logger, transport, nothing, nothing))
end

"""
    with_legacy_request_logs(f, server::Server, state::ServerState)

Run `f`, the handling of a legacy request over HTTP, so that its log records travel on
that request's own reply stream, at the level its session chose, and on no other. The
rule is installed as the logger, which the tasks a handler starts inherit: a record one
of them writes after the reply goes to the server's log, not to whichever client listens.

# Arguments
- `f`: The function to run, called with no arguments
- `server::Server`: The server
- `state::ServerState`: The state of the request's session

# Returns
- What `f` returns
"""
function with_legacy_request_logs(f, server::Server, state::ServerState)
    route = get(task_local_storage(), :mcp_notification_route, nothing)
    logger = Logging.current_logger()
    # Without a route (stdio) there is one client, and everything may go to it
    (route === nothing || !(logger isa MCPLogger) || logger.transport !== server.transport ||
     !logger.transport_active[]) && return f()
    level = julia_level_to_mcp(something(state.log_level, Logging.Info))
    with_logger(f, ModernRequestLogger(logger, server.transport, route, level))
end

"""
    spawn_task_execution!(ctx::RequestContext, tool::MCPTool, args::AbstractDict,
                          record::TaskRecord) -> Nothing

Run a tool call in a background Julia task, recording the outcome into `record` and
emitting a `notifications/tasks/status` on the terminal transition. The execution
context carries the original request's progress token (valid for the task lifetime
per spec) and the task record (for `task_cancelled(ctx)`). If the task was cancelled
while running, the outcome is discarded.
"""
function spawn_task_execution!(ctx::RequestContext, tool::MCPTool, args::AbstractDict,
                               record::TaskRecord)::Nothing
    server = ctx.server
    task_ctx = RequestContext(
        server=server,
        state=ctx.state,
        request_id=ctx.request_id,
        progress_token=ctx.progress_token,
        authenticated_user=ctx.authenticated_user,
        task=record
    )
    Threads.@spawn begin
        outcome = try
            with_background_task_logs(server) do
                execute_tool_call(tool, args, task_ctx)
            end
        catch e
            # execute_tool_call catches handler errors itself; this guards the glue
            ErrorInfo(code=ErrorCodes.INTERNAL_ERROR, message=tool_failure_message(e))
        end
        # Legacy SEP-1686 tasks have no wire shape for input_required — mid-task
        # input is a modern tasks-extension flow (task_await_input / tasks/update)
        # and never applies to legacy-era executions — so fail the task rather
        # than storing an unrepresentable outcome
        outcome isa InputRequired && (outcome = ErrorInfo(
            code=ErrorCodes.INVALID_REQUEST,
            message="input_required is not supported in task-augmented executions"))
        if finish_task!(server.tasks, record, outcome)
            notify_task_status(server, record)
        end
    end
    nothing
end

"""
    notify_task_status(server::Server, record::TaskRecord) -> Nothing

Send an optional `notifications/tasks/status` with the task's full wire state.
Best-effort: failures are logged at debug level and never propagate (requestors must
not rely on these notifications per spec).
"""
function notify_task_status(server::Server, record::TaskRecord)::Nothing
    transport = server.transport
    transport === nothing && return nothing
    task_pushes_allowed(transport) || return nothing
    params = lock(server.tasks.lock) do
        Dict{String,Any}(task_wire(record))
    end
    try
        send_notification(
            transport,
            serialize_message(JSONRPCNotification(method="notifications/tasks/status", params=params))
        )
    catch e
        @debug "Failed to send task status notification" error=e
    end
    nothing
end

# Spec-mandated -32601 for tasks/* methods that are not in effect for this session
tasks_unsupported_result(method::String) = HandlerResult(
    error=ErrorInfo(
        code=ErrorCodes.METHOD_NOT_FOUND,
        message="Unknown method: $method"
    )
)

# Spec-mandated -32602 for unknown/expired/forbidden task ids; deliberately identical
# for "never existed", "expired and purged", and "bound to another principal" so task
# existence is not leaked across authorization contexts
task_not_found_result() = HandlerResult(
    error=ErrorInfo(
        code=ErrorCodes.INVALID_PARAMS,
        message="Failed to retrieve task: Task not found"
    )
)

"""
    with_related_task_meta(result::CallToolResult, task_id::String) -> CallToolResult

Return a copy of `result` whose `_meta` carries the spec-required
`io.modelcontextprotocol/related-task` association for `tasks/result` responses.
"""
function with_related_task_meta(result::CallToolResult, task_id::String)::CallToolResult
    meta = result._meta === nothing ? LittleDict{String,Any}() :
           LittleDict{String,Any}(wire_entries(result._meta))
    meta[RELATED_TASK_META_KEY] = LittleDict{String,Any}("taskId" => task_id)
    CallToolResult(
        content=result.content,
        is_error=result.is_error,
        structured_content=result.structured_content,
        _meta=meta
    )
end

"""
    task_terminal_response(request_id, record::TaskRecord) -> Response

Build the `tasks/result` response for a terminal task: exactly what the underlying
request would have returned — its `CallToolResult` (with the related-task `_meta`
added) or its JSON-RPC error. A task cancelled before completion has no underlying
result, so it answers with an error. Caller must hold the store lock.
"""
function task_terminal_response(request_id, record::TaskRecord)::Response
    if record.error !== nothing
        JSONRPCError(id=request_id, error=record.error)
    elseif record.result !== nothing
        JSONRPCResponse(
            id=request_id,
            result=with_related_task_meta(record.result, record.task_id)
        )
    else
        JSONRPCError(
            id=request_id,
            error=ErrorInfo(
                code=ErrorCodes.INVALID_PARAMS,
                message="Task was cancelled before completion: $(record.task_id)"
            )
        )
    end
end

"""
    handle_get_task(ctx::RequestContext, params::GetTaskParams) -> HandlerResult

Handle a `tasks/get` poll: return the task's current state, flattened into the result
per the spec (`GetTaskResult = Result & Task`).
"""
function handle_get_task(ctx::RequestContext, params::GetTaskParams)::HandlerResult
    tasks_supported(ctx) || return tasks_unsupported_result("tasks/get")
    store = ctx.server.tasks
    record = get_task(store, params.taskId, task_principal(ctx))
    # The token of this request may hold fewer scopes than the one that made the call
    (record === nothing || !ext_task_authorized(ctx, record)) && return task_not_found_result()
    wire = lock(store.lock) do
        task_wire(record)
    end
    HandlerResult(response=JSONRPCResponse(id=ctx.request_id, result=wire))
end

"""
    handle_task_result(ctx::RequestContext, params::TaskResultParams) -> HandlerResult

Handle a `tasks/result` retrieval. For a terminal task, respond immediately with the
underlying call's result or error. For a non-terminal task the spec requires blocking
until terminal — the response route is detached from the (serial) server loop and a
waiter task delivers the response when the task finishes, so the loop stays free to
process `tasks/get` polls and the `tasks/cancel` that may be what unblocks this very
request.
"""
function handle_task_result(ctx::RequestContext, params::TaskResultParams)::HandlerResult
    tasks_supported(ctx) || return tasks_unsupported_result("tasks/result")
    store = ctx.server.tasks
    record = get_task(store, params.taskId, task_principal(ctx))
    # The token of this request may hold fewer scopes than the one that made the call
    (record === nothing || !ext_task_authorized(ctx, record)) && return task_not_found_result()

    immediate = lock(store.lock) do
        task_is_terminal(record) ? task_terminal_response(ctx.request_id, record) : nothing
    end
    immediate !== nothing && return HandlerResult(response=immediate)

    # Non-terminal: block off-loop. (If the task turns terminal between the check
    # above and the wait below, the event is already set and the waiter returns
    # immediately — no missed wakeup.)
    transport = ctx.server.transport
    route = capture_response_route(transport)
    request_id = ctx.request_id
    Threads.@spawn begin
        wait(record.done)
        try
            payload = try
                serialize_message(lock(() -> task_terminal_response(request_id, record), store.lock))
            catch e
                # The client waits for this answer: a result that cannot be written is an error
                serialize_message(JSONRPCError(id = request_id, error = ErrorInfo(
                    code = ErrorCodes.INTERNAL_ERROR, message = failure_message("Internal error", e))))
            end
            deliver_response(transport, route, payload)
        catch e
            @debug "Failed to deliver deferred tasks/result response" error=e
        end
    end
    HandlerResult(deferred=true)
end

"""
    handle_cancel_task(ctx::RequestContext, params::CancelTaskParams) -> HandlerResult

Handle a `tasks/cancel`: transition a non-terminal task to "cancelled" (waking any
blocked `tasks/result` requests) and return the task state. Cancelling a task already
in a terminal status is rejected with -32602 per spec.
"""
function handle_cancel_task(ctx::RequestContext, params::CancelTaskParams)::HandlerResult
    tasks_supported(ctx) || return tasks_unsupported_result("tasks/cancel")
    tasks_cancel_offered(ctx.server) || return tasks_unsupported_result("tasks/cancel")
    store = ctx.server.tasks
    record = get_task(store, params.taskId, task_principal(ctx))
    # The token of this request may hold fewer scopes than the one that made the call
    (record === nothing || !ext_task_authorized(ctx, record)) && return task_not_found_result()

    if cancel_task!(store, record)
        notify_task_status(ctx.server, record)
        wire = lock(store.lock) do
            task_wire(record)
        end
        HandlerResult(response=JSONRPCResponse(id=ctx.request_id, result=wire))
    else
        status = lock(store.lock) do
            record.status
        end
        HandlerResult(
            error=ErrorInfo(
                code=ErrorCodes.INVALID_PARAMS,
                message="Cannot cancel task: already in terminal status '$(status)'"
            )
        )
    end
end

"""
    handle_list_tasks(ctx::RequestContext, params::ListTasksParams) -> HandlerResult

Handle a paginated `tasks/list`, restricted to the requestor's authorization context.
Not offered (-32601) when the server cannot identify requestors (HTTP without auth).
"""
function handle_list_tasks(ctx::RequestContext, params::ListTasksParams)::HandlerResult
    tasks_supported(ctx) || return tasks_unsupported_result("tasks/list")
    tasks_list_offered(ctx.server) || return tasks_unsupported_result("tasks/list")
    store = ctx.server.tasks
    page, next = try
        list_tasks(store, task_principal(ctx), params.cursor)
    catch e
        e isa ArgumentError || rethrow(e)
        return HandlerResult(
            error=ErrorInfo(code=ErrorCodes.INVALID_PARAMS, message="Invalid cursor")
        )
    end
    result = lock(store.lock) do
        d = LittleDict{String,Any}("tasks" => [task_wire(r) for r in page])
        next !== nothing && (d["nextCursor"] = next)
        d
    end
    HandlerResult(response=JSONRPCResponse(id=ctx.request_id, result=result))
end

"""
    handle_list_tools(ctx::RequestContext, params::ListToolsParams) -> HandlerResult

Handle requests to list all available tools on the MCP server.

# Arguments
- `ctx::RequestContext`: The current request context
- `params::ListToolsParams`: Parameters for the list request (including optional cursor)

# Returns
- `HandlerResult`: Contains information about all registered tools
"""
function handle_list_tools(ctx::RequestContext, params::ListToolsParams)::HandlerResult
    try
        tools = map(ctx.server.tools) do tool
            # Use input_schema if provided, otherwise build from parameters
            schema = if !isnothing(tool.input_schema)
                # Use the raw input_schema directly
                tool.input_schema
            else
                # Build schema from parameters (original behavior). Declare the
                # JSON Schema dialect the MCP spec defaults to (2020-12); a raw
                # input_schema above is passed through verbatim, dialect included.
                LittleDict{String,Any}(
                    "\$schema" => "https://json-schema.org/draft/2020-12/schema",
                    "type" => "object",
                    "properties" => Dict(
                        param.name => begin
                            param_schema = LittleDict{String,Any}(
                                "type" => param.type,
                                "description" => param.description
                            )
                            # Add default value to schema if it exists
                            if !isnothing(param.default)
                                param_schema["default"] = param.default
                            end
                            # SEP-2243 header mirroring annotation
                            if !isnothing(param.header)
                                param_schema["x-mcp-header"] = param.header
                            end
                            param_schema
                        end for param in tool.parameters
                    ),
                    "required" => [p.name for p in tool.parameters if p.required]
                )
            end

            d = LittleDict{String,Any}(
                "name" => tool.name,
                "description" => tool.description,
                "inputSchema" => schema
            )
            !isnothing(tool.title) && (d["title"] = tool.title)
            !isnothing(tool.icons) && (d["icons"] = [icon_to_dict(i) for i in tool.icons])
            !isnothing(tool.annotations) && (d["annotations"] = tool.annotations)
            !isnothing(tool.output_schema) && (d["outputSchema"] = tool.output_schema)
            !isnothing(tool._meta) && (d["_meta"] = tool._meta)
            # Tool-level task negotiation (MCP Tasks): only meaningful — and only
            # emitted — for sessions where the tasks capability is in effect
            if tasks_supported(ctx) && tool.task_support in (:optional, :required)
                d["execution"] = LittleDict{String,Any}("taskSupport" => String(tool.task_support))
            end
            d
        end

        result = LittleDict{String,Any}(
            "tools" => tools
        )

        HandlerResult(
            response=JSONRPCResponse(
                id=ctx.request_id,
                result=result
            )
        )
    catch e
        HandlerResult(
            error=ErrorInfo(
                code=ErrorCodes.INTERNAL_ERROR,
                message=failure_message("Failed to list tools", e)
            )
        )
    end
end

"""
    handle_notification(ctx::RequestContext, notification::JSONRPCNotification) -> Nothing

Process notification messages from clients that don't require responses.

# Arguments
- `ctx::RequestContext`: The current request context
- `notification::JSONRPCNotification`: The notification to process

# Returns
- `Nothing`: Notifications don't generate responses
"""
function handle_notification(ctx::RequestContext, notification::JSONRPCNotification)::Nothing
    method = notification.method

    if method == "notifications/initialized"
        # Session-lifecycle state, NOT server.active: active is the loop-run flag
        # owned by start!/stop!, and flipping it here would let a late initialized
        # notification reactivate a server that stop! is shutting down
        ctx.state.initialized = true
    elseif method == "notifications/cancelled"
        # An active subscriptions/listen stream is cancelled by its requestId — the
        # stdio cancellation path (an HTTP client cancels by closing the response
        # stream instead). Per JSON-RPC, the cancelled request gets no response.
        params = notification.params
        if params isa AbstractDict
            cancel_subscription!(ctx.server, get(params, "requestId", nothing))
        end
    elseif method == "notifications/progress"
        # Handle progress updates
    end

    return nothing
end

"""
    handle_request(server::Server, state::ServerState, request::Request) -> Response

Process an MCP protocol request and route it to the appropriate handler based on the request method.

# Arguments
- `server::Server`: The MCP server instance handling the request
- `state::ServerState`: The persistent server state, threaded into the request context (carries the negotiated protocol version)
- `request::Request`: The parsed JSON-RPC request to process

# Behavior
This function creates a request context, then dispatches the request to the appropriate
handler based on the request method. Supported methods include:
- `initialize`: Server initialization
- `resources/list`: List available resources
- `resources/read`: Read a specific resource
- `tools/list`: List available tools
- `tools/call`: Invoke a specific tool
- `prompts/list`: List available prompts
- `prompts/get`: Get a specific prompt

If an unknown method is received, a METHOD_NOT_FOUND error is returned.
Any exceptions thrown during processing are caught and converted to INTERNAL_ERROR responses.

# Returns
- `Response`: Either a successful response or an error response depending on the handler result
"""
function handle_request(server::Server, state::ServerState, request::Request;
                        authenticated_user::Union{AuthenticatedUser,Nothing}=nothing,
                        param_headers::Union{Nothing,Dict{String,Any}}=nothing)::Union{Response,Nothing}
    # Era dispatch: a request carrying io.modelcontextprotocol/protocolVersion in its
    # params _meta is modern-era (2026-07-28+) and served statelessly; everything
    # below this branch is the legacy (initialize-handshake) era. server/discover is
    # modern-only, so it always routes modern — a discover missing its required _meta
    # fields must get the modern validation error (-32602), not fall through to the
    # legacy era's "unknown method". A version that is present but not a string
    # goes there too, to be refused: it is not a legacy request.
    if request.meta.protocol_version !== nothing || request.meta.has_protocol_version ||
       request.method == "server/discover"
        return handle_modern_request(server, state, request; authenticated_user=authenticated_user,
                                     param_headers=param_headers)
    end

    ctx = RequestContext(
        server=server,
        state=state,
        request_id=request.id,
        progress_token=request.meta.progress_token,
        authenticated_user=authenticated_user,
        route=get(task_local_storage(), :mcp_notification_route, nothing)
    )

    request_start = time()
    try
        # Handle request with already typed parameters
        result =
            if request.method == "initialize"
                handle_initialize(ctx, request.params::InitializeParams)
            elseif request.method == "ping"
                handle_ping(ctx, request.params::Nothing)
            elseif request.method == "resources/list"
                # Handle null params from clients like Cursor
                params = isnothing(request.params) ? ListResourcesParams() : request.params::ListResourcesParams
                handle_list_resources(ctx, params)
            elseif request.method == "resources/read"
                handle_read_resource(ctx, request.params::ReadResourceParams)
            elseif request.method == "resources/templates/list"
                # Handle null params (cursor is optional)
                params = isnothing(request.params) ? ListResourceTemplatesParams() : request.params::ListResourceTemplatesParams
                handle_list_resource_templates(ctx, params)
            elseif request.method == "resources/subscribe"
                handle_subscribe_resource(ctx, request.params::SubscribeParams)
            elseif request.method == "resources/unsubscribe"
                handle_unsubscribe_resource(ctx, request.params::UnsubscribeParams)
            elseif request.method == "tools/call"
                handle_call_tool(ctx, request.params::CallToolParams)
            elseif request.method == "tools/list"
                # Handle null params from clients like Cursor
                params = isnothing(request.params) ? ListToolsParams() : request.params::ListToolsParams
                handle_list_tools(ctx, params)
            elseif request.method == "prompts/list"
                # Handle null params from clients like Cursor
                params = isnothing(request.params) ? ListPromptsParams() : request.params::ListPromptsParams
                handle_list_prompts(ctx, params)
            elseif request.method == "prompts/get"
                handle_get_prompt(ctx, request.params::GetPromptParams)
            elseif request.method == "completion/complete"
                # isa guard, not a hard assert: malformed params are the CLIENT's
                # error (-32602), never an internal one
                if request.params isa CompleteParams
                    handle_complete(ctx, request.params)
                else
                    HandlerResult(error=ErrorInfo(
                        code=ErrorCodes.INVALID_PARAMS,
                        message="Invalid params for completion/complete"))
                end
            elseif request.method == "logging/setLevel"
                handle_set_level(ctx, request.params::SetLevelParams)
            elseif request.method == "tasks/get"
                handle_get_task(ctx, request.params::GetTaskParams)
            elseif request.method == "tasks/result"
                handle_task_result(ctx, request.params::TaskResultParams)
            elseif request.method == "tasks/cancel"
                handle_cancel_task(ctx, request.params::CancelTaskParams)
            elseif request.method == "tasks/list"
                # Handle null params (cursor is optional)
                params = isnothing(request.params) ? ListTasksParams() : request.params::ListTasksParams
                handle_list_tasks(ctx, params)
            elseif request.method in SKILLS_METHODS && skills_enabled(ctx.server) &&
                   ctx.state.protocol_version !== nothing
                # Skills extension on a legacy session that has negotiated a
                # revision through `initialize` (where the extension is
                # advertised); isa guards, since malformed params are the client's
                # error (-32602). Absent params mean the first page; params that
                # were sent but could not be read do not
                if request.method == "skills/list" && !request.meta.params_invalid
                    handle_list_skills(ctx, request.params isa ListSkillsParams ?
                                            request.params : ListSkillsParams())
                elseif request.method == "skills/get" && request.params isa GetSkillParams
                    handle_get_skill(ctx, request.params)
                elseif request.method == "resources/directory/read" &&
                       request.params isa ReadResourceDirectoryParams
                    handle_read_resource_directory(ctx, request.params)
                else
                    HandlerResult(error=ErrorInfo(
                        code=ErrorCodes.INVALID_PARAMS,
                        message="Invalid params for $(request.method)"))
                end
            else
                HandlerResult(
                    error=ErrorInfo(
                        code=ErrorCodes.METHOD_NOT_FOUND,
                        message="Unknown method: $(request.method)"
                    )
                )
            end

        # Request-lifecycle log line: quiet by default (Debug); enable at runtime with
        # logging/setLevel "debug" to see method/id/duration/outcome per request
        @debug REQUEST_LOG_MESSAGE method=request.method id=request.id duration_ms=round((time() - request_start) * 1000; digits=2) ok=call_succeeded(result)

        # Return response or error. A deferred result (e.g. a blocking tasks/result)
        # returns nothing: the response will be delivered later via deliver_response.
        if !isnothing(result.error)
            JSONRPCError(id=ctx.request_id, error=result.error)
        elseif result.deferred
            nothing
        else
            result.response
        end
    catch e
        logger = MCPLogger(stderr)
        Logging.handle_message(logger, Error, Dict("exception" => e), @__MODULE__, nothing, nothing, @__FILE__, @__LINE__)
        return JSONRPCError(
            id=ctx.request_id,
            error=ErrorInfo(
                code=ErrorCodes.INTERNAL_ERROR,
                message=failure_message("Internal error", e)
            )
        )
    end
end