# src/core/server.jl


"""
    register!(server::Server, component::Union{Tool,Resource,ResourceTemplate,MCPPrompt,MCPSkill}) -> Server

Register a tool, resource, resource template, prompt or skill with the MCP server.

A skill is checked again and copied: the server serves its own snapshot, and
registration either publishes the whole skill or changes nothing. Everything under
a skill's root URI belongs to that snapshot, so a resource or template there is
refused (as is a skill whose root already holds one), and skills cannot be nested.

# Arguments
- `server::Server`: The server to register the component with
- `component`: The component to register

# Returns
- `Server`: The server instance for method chaining
"""
function register! end

function register!(server::Server, tool::Tool)
    # SEP-2243: annotations are validated against the NORMALIZED schema (what
    # tools/list will advertise) — invalid ones are rejected at registration
    # instead of being advertised to clients that would have to discard the
    # tool — and the resulting mirror table is persisted for the
    # handle_modern_request preflight. For register!-managed tools the three
    # artifacts (advertised schema, validation, enforcement) cannot diverge;
    # direct mutation of server fields bypasses this like any raw mutation.
    if tool isa MCPTool
        note_component_module!(tool.handler)
        server.tool_header_paths[tool.name] = validate_tool_headers(tool)
        # Same-name re-registration REPLACES the tool: dispatch resolves by
        # first match, so appending would leave the OLD handler active while
        # the persisted mirror table already described the new tool
        idx = findfirst(t -> t isa MCPTool && t.name == tool.name, server.tools)
        if idx !== nothing
            server.tools[idx] = tool
            return server
        end
    end
    push!(server.tools, tool)
    server
end

function register!(server::Server, resource::Resource)
    hasproperty(resource, :data_provider) && note_component_module!(resource.data_provider)
    lock(server.skills_lock) do
        # Everything under a registered skill's root is that skill's snapshot: a
        # resource there would be readable without being in the skill's manifest
        if hasproperty(resource, :uri)
            conflict = skill_space_conflict(skill_catalog(server).skills, string(resource.uri))
            conflict === nothing || throw(ArgumentError(conflict))
        end
        push!(server.resources, resource)
    end
    server
end

function register!(server::Server, prompt::MCPPrompt)
    note_component_module!(prompt.handler)
    push!(server.prompts, prompt)
    server
end

function register!(server::Server, template::ResourceTemplate)
    note_component_module!(template.data_provider)
    lock(server.skills_lock) do
        conflict = skill_space_conflict(skill_catalog(server).skills, template.uri_template; template = true)
        conflict === nothing || throw(ArgumentError(conflict))
        push!(server.resource_templates, template)
    end
    server
end

function register!(server::Server, skill::MCPSkill)
    # Everything that can fail happens before anything is published: the skill is
    # checked and copied, and its entry serialized once
    owned = owned_skill(skill)
    entry_bytes = sizeof(JSON3.write(skill_entry(owned)))

    # Advice about limits some hosts apply, from the catalog as it is now. It is
    # given before the registration proper, outside the lock: whatever a logger
    # does with it (raise, or register something itself) happens before anything
    # is published and cannot lose or half-finish this registration
    given = skill_registration_advice(skill_catalog(server), owned, entry_bytes)
    foreach(message -> (@warn message), given)

    late = lock(server.skills_lock) do
        catalog = skill_catalog(server)
        any(s -> s.uri == owned.uri, catalog.skills) &&
            throw(ArgumentError("a skill is already registered at $(owned.uri)"))
        # Nested skills are not served: an enclosing skill's manifest would have to
        # list the nested skill's files exactly as the nested skill serves them,
        # and two independently built snapshots cannot guarantee that
        for other in catalog.skills
            (startswith(owned.root, other.root * "/") || startswith(other.root, owned.root * "/")) &&
                throw(ArgumentError(
                    "skill $(owned.uri) and the registered skill $(other.uri) are nested; nested skills are not supported"))
        end
        # The skill's root must be free: a resource or template already serving a
        # URI inside it would be readable there without being in the manifest
        # ...and comparable: a `skill` URI that has no comparison form cannot be
        # shown to lie outside the skill, so the skill is not served beside it
        for resource in server.resources
            hasproperty(resource, :uri) || continue
            conflict = skill_space_conflict((owned,), string(resource.uri))
            conflict === nothing || throw(ArgumentError("already registered: " * conflict))
        end
        for template in server.resource_templates
            conflict = skill_space_conflict((owned,), template.uri_template; template = true)
            conflict === nothing || throw(ArgumentError("already registered: " * conflict))
        end
        files = copy(catalog.files)
        for f in owned.files
            files[f.uri] = f
        end
        published = SkillCatalog(MCPSkill[catalog.skills..., owned], files,
                                 catalog.listing_bytes + entry_bytes)

        # The extension depends on Resources: a server declaring it must declare
        # the resources capability too. That follows from the catalog (see
        # `server_capabilities`), so this one assignment publishes the skill and
        # the capability together and the configuration is left as it was
        @atomic server.skill_catalog = published
        # Advice that only became true because another registration got in
        # between (two that cross a limit together)
        setdiff(skill_registration_advice(catalog, owned, entry_bytes), given)
    end
    # The skill is registered by now: a logger that fails here must not make a
    # finished registration look failed
    for message in late
        try
            @warn message
        catch
        end
    end
    server
end

# What a registration should tell the author about limits some hosts apply, given
# the catalog the skill is added to
function skill_registration_advice(catalog::SkillCatalog, skill::MCPSkill,
                                   entry_bytes::Int)::Vector{String}
    advice = String[]
    any(s -> s.name == skill.name && s.uri != skill.uri, catalog.skills) && push!(advice,
        "Two registered skills are named '$(skill.name)'; hosts must tell them apart by their paths")
    length(catalog.skills) >= SKILLS_PER_SERVER_SOFT_MAX && push!(advice,
        "More than $SKILLS_PER_SERVER_SOFT_MAX skills are registered; some hosts show only the first $SKILLS_PER_SERVER_SOFT_MAX")
    catalog.listing_bytes + entry_bytes > SKILLS_LISTING_SOFT_MAX_BYTES && push!(advice,
        "The skill listing is over 512 KiB in total; some hosts keep only the skills that fit in that budget")
    advice
end

"""
    process_message(server::Server, state::ServerState, message::String) -> Union{String,Nothing}

Process an incoming JSON-RPC message and generate an appropriate response.

# Arguments
- `server::Server`: The MCP server instance
- `state::ServerState`: Current server state
- `message::String`: Raw JSON-RPC message to process

# Returns
- `Union{String,Nothing}`: A serialized response string or nothing for notifications
"""
function process_message(server::Server, state::ServerState, message::String;
                         authenticated_user=nothing,
                         param_headers=nothing)::Union{String,Nothing}
    # Parse the incoming message
    parsed = try
        @debug "Parsing message"
        parse_message(message)
    catch e
        error_info = ErrorInfo(
            code = ErrorCodes.PARSE_ERROR,
            message = failure_message("Failed to parse message", e)
        )
        # Log the error
        @error "JSON-RPC error" error_code=ErrorCodes.PARSE_ERROR error_message=error_info.message

        # Return JSON-RPC error response
        return serialize_message(JSONRPCError(
            id = nothing,
            error = error_info
        ))
    end
  
    if parsed isa JSONRPCError
        return serialize_message(parsed)
    end

    # Era resolved: everything except a modern-era request (notifications, legacy
    # requests) may deliver log records to the client again. Modern requests keep
    # the suppression the loop armed; handle_modern_request re-asserts it for
    # callers that don't go through the loop.
    if !(parsed isa JSONRPCRequest &&
         (parsed.meta.protocol_version !== nothing || parsed.meta.has_protocol_version))
        task_local_storage(:mcp_suppress_log_notifications, false)
    end

    try
        if parsed isa JSONRPCRequest
            # Handle request. A nothing response means the handler deferred it
            # (e.g. a blocking tasks/result) — a background task will deliver the
            # response via deliver_response when ready, so the loop sends nothing.
            handle() = handle_request(server, state, parsed; authenticated_user=authenticated_user,
                                      param_headers=param_headers)
            response = parsed.meta.protocol_version !== nothing || parsed.meta.has_protocol_version ?
                handle() : with_legacy_request_logs(handle, server, state)
            return isnothing(response) ? nothing : serialize_message(response)
        elseif parsed isa JSONRPCNotification
            handle_notification(RequestContext(server=server, state=state, authenticated_user=authenticated_user), parsed)
            return nothing
        end
    catch e
        # Only return error responses for requests, not notifications
        if parsed isa JSONRPCRequest
            error_info = ErrorInfo(
                code = ErrorCodes.INTERNAL_ERROR,
                message = failure_message("Internal server error", e)
            )
            # Log the error
            @error "JSON-RPC error" error_code=ErrorCodes.INTERNAL_ERROR error_message=error_info.message
            # Return JSON-RPC error response
            return serialize_message(JSONRPCError(
                id = parsed.id,
                error = error_info
            ))
        else
            # For notifications, just log the error and return nothing
            @error "Notification processing error" error=e
            return nothing
        end
    end
end

"""
    run_server_loop(server::Server, state::ServerState) -> Nothing

Execute the main server loop that reads JSON-RPC messages from the transport and writes responses back.
Implements optimized CPU usage by blocking on input rather than active polling.

# Arguments
- `server::Server`: The MCP server instance with configured transport
- `state::ServerState`: The server state object to track running status

# Returns
- `Nothing`: The function runs until interrupted or state.running becomes false
"""
function run_server_loop(server::Server, state::ServerState)
    state.running = true
    
    # Ensure transport is available
    if isnothing(server.transport)
        throw(ServerError("No transport configured"))
    end
    
    transport = server.transport
    
    @debug "Server loop starting"
    flush(transport)
    
    # Pre-allocate common error responses to reduce allocations
    error_templates = Dict{Int, ErrorInfo}(
        ErrorCodes.PARSE_ERROR => ErrorInfo(
            code = ErrorCodes.PARSE_ERROR,
            message = "Failed to parse message"
        ),
        ErrorCodes.INTERNAL_ERROR => ErrorInfo(
            code = ErrorCodes.INTERNAL_ERROR,
            message = "Internal server error"
        )
    )
    
    # server.active is part of the run condition so that stop! ends the loop while
    # the transport is STILL OPEN — the shutdown path must deliver each
    # subscriptions/listen stream's graceful closing result before the transport
    # (and its channels) are torn down. HTTP's read_message returns nothing after a
    # bounded wait precisely so this condition is re-checked regularly.
    while server.active && state.running && is_connected(transport)
        try
            message = read_message(transport)

            # Handle different message conditions
            if isnothing(message)
                # For HTTP transport, keep running even without messages (the
                # bounded wait inside read_message already paced the loop)
                if isa(transport, HttpTransport)
                    continue
                else
                    # For stdio transport, null message means EOF
                    break
                end
            elseif isempty(message)
                # Skip empty messages (e.g., blank lines between requests)
                continue
            end
            
            # Process the message. The task-local notification route lets
            # send_notification deliver request-scoped notifications (progress, log
            # messages) onto this request's response stream; background tasks never
            # inherit it, so their notifications stay on the out-of-band channel.
            # The route must cover this loop's own @debug lines too — at setLevel
            # "debug" they become notifications, and routed to a per-request channel
            # they can never block the loop, whereas the out-of-band queue has no
            # guaranteed consumer.
            # Log-notification suppression is re-armed per message and defaults ON:
            # the era of a message is unknown until it is parsed, and a modern
            # request must never receive notifications/message (its client set no
            # logLevel). process_message flips the flag OFF once the message
            # resolves as legacy; a modern request keeps it on through the whole
            # iteration, covering pre-parse and post-dispatch @debug lines alike.
            # (Cost: the pre-parse "Processing message" debug line is stderr-only
            # even for legacy debug sessions — era is genuinely unknown there.)
            task_local_storage(:mcp_suppress_log_notifications, true)
            task_local_storage(:mcp_notification_route, notification_route(transport))
            try
                # Over HTTP each client that initialized has its own session
                session_state = request_session_state(transport, state)
                task_local_storage(:mcp_session_state, session_state)
                @debug "Processing message" raw=message
                response = process_message(server, session_state, message; authenticated_user=pending_auth_context(transport),
                                           param_headers=pending_param_headers(transport))

                # Keep the transport's advertised version in sync with the negotiated one
                # (set by handle_initialize) so e.g. HTTP response headers echo it
                isnothing(session_state.protocol_version) ||
                    set_negotiated_version!(transport, session_state.protocol_version)

                if !isnothing(response)
                    @debug "Sending response" response=response
                    write_message(transport, response)
                end
            finally
                task_local_storage(:mcp_notification_route, nothing)
                task_local_storage(:mcp_session_state, nothing)
            end
        catch e
            if e isa InterruptException
                @info "Server shutting down..."
                break
            elseif e isa TransportError
                @error "Transport error" exception=e
                break
            end
            
            @error "Error processing message" exception=e
            
            # Try to send error response with pre-allocated template
            try
                error_info = get(error_templates, ErrorCodes.INTERNAL_ERROR, 
                    ErrorInfo(
                        code = ErrorCodes.INTERNAL_ERROR,
                        message = failure_message("Internal server error", e)
                    )
                )
                
                error_response = serialize_message(JSONRPCError(
                    id = nothing,
                    error = error_info
                ))
                write_message(transport, error_response)
            catch response_error
                @error "Failed to send error response" exception=response_error
            end
        end
    end
    
    @debug "Server loop ended"
end

"""
    warn_unenforced_scopes(server::Server) -> Nothing

Warn about tools that declare `required_scopes` on an HTTP transport that checks no
token, saying what happens to calls to them: with no `auth` the scopes are not checked
and the tools run for every caller; with `disable_auth()` every caller is anonymous and
holds no scopes, so the tools are refused. Called once by `start!`.

# Arguments
- `server::Server`: The server about to start

# Returns
- `Nothing`
"""
function warn_unenforced_scopes(server::Server)::Nothing
    transport = server.transport
    (transport isa HttpTransport && !is_auth_enabled(transport)) || return nothing
    names = [tool.name for tool in server.tools if !isempty(tool.required_scopes)]
    isempty(names) && return nothing
    if transport.auth === nothing
        @warn "Tools declare required_scopes, but this HTTP transport has no auth: the scopes are not checked and these tools run for every caller" tools=join(names, ", ")
    else
        @warn "Tools declare required_scopes, but auth is switched off (disable_auth()): every caller is anonymous and holds no scopes, so calls to these tools are refused" tools=join(names, ", ")
    end
    nothing
end

"""
    reserve_stdout(transport) -> Function

Keep standard output for the protocol while a stdio server runs. The transport goes on
writing to the stream it holds; whatever else prints (a tool's `println`, a library, a
subprocess) reaches standard error instead of landing between two messages.

# Arguments
- `transport`: The transport the server is about to use

# Returns
- `Function`: Call it without arguments to give standard output back. It does nothing
  when the transport does not write to the process's standard output
"""
reserve_stdout(::Any) = () -> nothing

function reserve_stdout(transport::StdioTransport)
    before = Base.stdout
    # With --color, NO_COLOR and the like, Julia wraps the stream in an IOContext
    out = before isa IOContext ? before.io : before
    (transport.output === before && out isa Union{Base.LibuvStream,IOStream}) || return () -> nothing
    # `out` keeps a descriptor of its own, so it still reaches the client afterwards
    redirect_stdout(Base.stderr isa IOContext ? Base.stderr.io : Base.stderr)
    function ()
        # What C code printed waits in C's own buffer: it must not come out afterwards
        Base.Libc.flush_cstdio()
        redirect_stdout(before)
        nothing
    end
end

"""
    start!(server::Server; transport::Union{Transport,Nothing}=nothing) -> Nothing

Start the MCP server, setting up logging and entering the main server loop.

# Arguments
- `server::Server`: The server instance to start
- `transport::Union{Transport,Nothing}`: Optional transport to use. If not provided, uses StdioTransport

# Returns
- `Nothing`: The function returns after the server stops

# Throws
- `ServerError`: If the server is already running
"""
function start!(server::Server; transport::Union{Transport,Nothing}=nothing)::Nothing
    if server.active
        # Use MCPLogger format for errors
        @error "Server already running"
        throw(ServerError("Server already running"))
    end
    
    # Set transport - use provided transport, server's existing transport, or default to stdio
    if !isnothing(transport)
        server.transport = transport
    elseif isnothing(server.transport)
        server.transport = StdioTransport()
    end
    # else: use server's existing transport
    
    state = ServerState()
    # Expose the loop's session state on the server so the exported notify_*
    # helpers (called with only `server`) can reach wire_subscriptions
    server.legacy_state = state

    # Set up MCP-compliant logging. The logger delivers notifications/message to the
    # client over the transport once the session initializes (handle_initialize flips
    # transport_active); until then — and after shutdown — records fall back to stderr.
    logger = MCPLogger(stderr, Logging.Info)
    logger.transport = server.transport
    global_logger(logger)

    @info "Starting MCP server: $(server.config.name)"
    warn_unenforced_scopes(server)

    task_queue = nothing
    restore_stdout = () -> nothing
    try
        server.active = true
        # On stdio, standard output carries the protocol and nothing else may be written there
        restore_stdout = reserve_stdout(server.transport)
        # A restart after stop! (or a previous loop exit) needs a fresh
        # notifications/tasks dispatcher — its queue was closed on shutdown.
        # THIS run's queue is captured locally: the finally must close its own
        # generation only, never a fresh queue an overlapping restart installed.
        ensure_task_notifications!(server)
        task_queue = server.task_notification_queue
        # The loop runs in the newest world: a component loaded from a file while
        # the function that calls start! was already running (auto_register_dir,
        # or any include or eval) defines its handler in a world newer than that
        # function's, and called from the older world it is a MethodError
        Base.invokelatest(run_server_loop, server, state)
    catch e
        server.active = false
        @error "Server error" exception=e
        rethrow(e)
    finally
        server.active = false
        # Retire the session state on EVERY loop exit: notify_* called after
        # shutdown must see no legacy session, not a stale one whose transport
        # is being torn down. Generation-owned like task_queue below — an
        # overlapping restart may have installed a FRESH state already, which
        # this run's teardown must not erase
        server.legacy_state === state && (server.legacy_state = nothing)
        logger.transport_active[] = false
        # End subscriptions/listen streams gracefully (an empty result on each
        # listen request) BEFORE the transport goes away, so clients can tell an
        # orderly shutdown from an abrupt drop
        try
            close_subscriptions!(server)
        catch e
            @debug "Error closing subscription streams" error=e
        end
        # End THIS run's notifications/tasks dispatcher on EVERY loop exit (EOF
        # included, where stop! never runs): a parked dispatcher would otherwise
        # retain the server past its lifetime. Generation-local on purpose — an
        # overlapping stop!/start! may already run a fresh queue, which this
        # run's teardown must not touch.
        task_queue === nothing || Base.close(task_queue)
        try
            close(server.transport)
        finally
            restore_stdout()
        end
        @info "Server stopped"
    end

    nothing
end

"""
    stop!(server::Server) -> Nothing

Stop a running MCP server: the server loop observes `active == false` on its next
iteration and exits with the transport still open, so shutdown can deliver each
`subscriptions/listen` stream's graceful closing result before the transport closes.

On HTTP this takes effect within the loop's bounded read wait. On stdio the loop
blocks in `readline`, so `stop!` only takes effect when the next message — or EOF —
arrives; the normal stdio lifecycle ends via stdin EOF, which runs the same
graceful-closure path.

Stopping a server that is not running does nothing, so a shutdown path may call
`stop!` without asking first, and more than once.

# Arguments
- `server::Server`: The server instance to stop

# Returns
- `Nothing`: The function returns after setting the server to inactive
"""
function stop!(server::Server)
    server.active || return nothing

    server.active = false
    # End the notifications/tasks dispatcher (its FIFO drains, then the consumer
    # exits); post-stop transitions simply stop pushing (the enqueue hook's
    # put! on a closed channel is swallowed by _fire_status_change)
    if server.task_notification_queue !== nothing
        Base.close(server.task_notification_queue)
    end
    nothing
end

"""
    subscribe!(server::Server, uri::String, callback::Function) -> Server

Subscribe to updates for a specific resource identified by URI.

The callback is an in-process observer: [`notify_resource_updated`](@ref) invokes
it as `callback(uri)` whenever that URI is announced as changed. It runs on the
announcing task, its errors are logged and swallowed, and it sends nothing to
clients on its own (client delivery is `notify_resource_updated`'s job).

# Arguments
- `server::Server`: The server instance
- `uri::String`: The resource URI to subscribe to
- `callback::Function`: Called as `callback(uri::String)` on each announced update

# Returns
- `Server`: The server instance for method chaining
"""
function subscribe!(server::Server, uri::String, callback::Function)
    subscription = Subscription(uri, callback, now())
    lock(server.subscriptions_lock) do
        push!(server.subscriptions[uri], subscription)
    end
    server
end

"""
    unsubscribe!(server::Server, uri::String, callback::Function) -> Server

Remove a subscription for a specific resource URI and callback function.

# Arguments
- `server::Server`: The server instance
- `uri::String`: The resource URI to unsubscribe from
- `callback::Function`: The callback function to remove

# Returns
- `Server`: The server instance for method chaining
"""
function unsubscribe!(server::Server, uri::String, callback::Function)
    lock(server.subscriptions_lock) do
        filter!(s -> s.callback !== callback, server.subscriptions[uri])
    end
    server
end



