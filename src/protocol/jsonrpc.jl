# src/protocol/jsonrpc.jl

const REQUEST_PARAMS_MAP = Dict{String,Type}(
    "initialize" => InitializeParams,
    "resources/list" => ListResourcesParams,
    "resources/read" => ReadResourceParams,
    "resources/templates/list" => ListResourceTemplatesParams,
    "resources/directory/read" => ReadResourceDirectoryParams,
    "skills/list" => ListSkillsParams,
    "skills/get" => GetSkillParams,
    "resources/subscribe" => SubscribeParams,
    "resources/unsubscribe" => UnsubscribeParams,
    "subscriptions/listen" => SubscriptionsListenParams,
    "tools/call" => CallToolParams,
    "tools/list" => ListToolsParams,
    "prompts/list" => ListPromptsParams,
    "prompts/get" => GetPromptParams,
    "completion/complete" => CompleteParams,
    "logging/setLevel" => SetLevelParams,
    "tasks/get" => GetTaskParams,
    "tasks/result" => TaskResultParams,
    "tasks/cancel" => CancelTaskParams,
    "tasks/update" => UpdateTaskParams,
    "tasks/list" => ListTasksParams,
    "notifications/progress" => ProgressParams
)

"""
    get_params_type(method::String) -> Union{Type,Nothing}

Get the appropriate parameter type for a given JSON-RPC method name.

# Arguments
- `method::String`: The JSON-RPC method name

# Returns
- `Union{Type,Nothing}`: The Julia type to use for parsing parameters, or `nothing` if no specific type is defined
"""
function get_params_type(method::String)::Union{Type,Nothing}
    get(REQUEST_PARAMS_MAP, method, nothing)
end

"""
    json_kind(x) -> String

Name the JSON kind of a parsed value, for error messages.

# Arguments
- `x`: A value produced by `JSON.parse`

# Returns
- `String`: "object", "array", "string", "boolean", "number" or "null"
"""
json_kind(x)::String = x isa AbstractDict ? "object" : x isa AbstractVector ? "array" :
                       x isa AbstractString ? "string" : x isa Bool ? "boolean" :
                       x isa Number ? "number" : x === nothing ? "null" : string(typeof(x))

"""
    json_shape_error(T::Type, x, path::String) -> Union{String,Nothing}

Check that the parsed JSON value `x` has the shape the field type `T` needs: an object for a dictionary or a struct, an array for a vector, a string, a number or a boolean, recursing into nested values.
A struct field whose type does not admit `nothing` is required: it must be present and not null.
JSON.jl's typed construction is lenient where StructTypes was strict (it builds an empty `Dict` from `[]`, and fills an absent field from the constructor's default), so a request is checked before it is constructed, and a malformed one is refused instead of running a handler.
The constructor defaults remain for Julia callers.

# Arguments
- `T::Type`: The type the value will be constructed as
- `x`: The parsed JSON value
- `path::String`: Where the value sits in the request, for the message

# Returns
- `Union{String,Nothing}`: A description of the mismatch, or `nothing` when the shape fits
"""
function json_shape_error(@nospecialize(T::Type), @nospecialize(x), path::String)::Union{String,Nothing}
    problem = json_shape_problem(T, x)
    problem === nothing ? nothing : describe(problem, path)
end

function json_shape_problem(@nospecialize(T::Type), @nospecialize(x))::Union{JSONProblem,Nothing}
    T === Any && return nothing
    if T isa Union
        x === nothing && Nothing <: T && return nothing
        alternatives = [S for S in Base.uniontypes(T) if S !== Nothing]
        problems = [json_shape_problem(S, x) for S in alternatives]
        any(isnothing, problems) && return nothing
        # An optional field has one alternative besides null: its own message is the precise one
        return length(problems) == 1 ? problems[1] : JSONProblem("has the wrong type ($(json_kind(x)))")
    end
    must_be(what) = JSONProblem("must be $what, got $(json_kind(x))")
    if T === Nothing
        x === nothing || return must_be("null")
    elseif T <: AbstractString
        x isa AbstractString || return must_be("a string")
    elseif T <: Bool
        x isa Bool || return must_be("a boolean")
    elseif T <: Number
        (x isa Number && !(x isa Bool)) || return must_be("a number")
    elseif T <: AbstractDict
        x isa AbstractDict || return must_be("an object")
        V = valtype(T)
        for (k, v) in pairs(x)
            problem = json_shape_problem(V, v)
            problem === nothing || return inside(problem, String(k))
        end
    elseif T <: AbstractVector
        x isa AbstractVector || return must_be("an array")
        E = eltype(T)
        for (i, v) in enumerate(x)
            problem = json_shape_problem(E, v)
            problem === nothing || return inside(problem, i)
        end
    elseif isstructtype(T) && isconcretetype(T)
        x isa AbstractDict || return must_be("an object")
        for i in 1:fieldcount(T)
            key = String(fieldname(T, i))
            FT = fieldtype(T, i)
            value = get(x, key, nothing)
            if value === nothing
                # Absent or null: allowed only where the field may hold nothing, as StructTypes required
                Nothing <: FT || return inside(JSONProblem("is required"), key)
                continue
            end
            problem = json_shape_problem(FT, value)
            problem === nothing || return inside(problem, key)
        end
    end
    nothing
end

"""
    json_id(x) -> Any

Normalize a JSON-RPC id or progress token: an integral number in the `Int64` range becomes an `Int`, however it was spelled.
JSON3 parsed `1.0` as `Int64` and JSON.jl parses it as `Float64`, so without this an id written `1.0` could not be correlated and its reply lost the id.
Any other value is returned unchanged.

# Arguments
- `x`: An id or progress token as parsed

# Returns
- `Any`: An `Int` for an integral number in range, otherwise `x`
"""
function json_id(@nospecialize(x))
    if x isa Integer && !(x isa Bool)
        return typemin(Int) <= x <= typemax(Int) ? Int(x) : x
    elseif x isa AbstractFloat && isfinite(x) && isinteger(x) && -2.0^63 <= x < 2.0^63
        return Int(x)
    end
    return x
end

"""
    error_reply_id(x) -> Union{RequestId,Nothing}

The id to put on an error reply: the normalized id when it is a usable request id, otherwise `nothing`, so that building the reply cannot itself fail on an id of an unusable type.

# Arguments
- `x`: The id as parsed, or `nothing` when absent

# Returns
- `Union{RequestId,Nothing}`: The id for the error reply
"""
function error_reply_id(@nospecialize(x))::Union{RequestId,Nothing}
    id = json_id(x)
    return (id isa Int || (id isa String && isvalid(id))) ? id : nothing
end

"""
    construct_params(T::Type, params) -> T

Construct request params of type `T` from the parsed JSON object `params`, after checking its shape.

# Arguments
- `T::Type`: The params type for the request's method
- `params`: The parsed `params` object

# Returns
- `T`: The constructed params

# Throws
- `ArgumentError`: When `params` does not have the shape `T` needs
"""
function construct_params(@nospecialize(T::Type), params)
    err = json_shape_error(T, params, "params")
    err === nothing || throw(ArgumentError(err))
    return JSON.StructUtils.make(T, params)
end

"""
    get_result_type(id::RequestId) -> Union{Type{<:ResponseResult},Nothing}

Get the expected result type for a response based on the request ID.

# Arguments
- `id::RequestId`: The request ID to look up

# Returns
- `Union{Type{<:ResponseResult},Nothing}`: The expected response result type, or `nothing` if not known

Note: This is a placeholder that needs to be implemented with request tracking.
"""
function get_result_type(id::RequestId)::Union{Type{<:ResponseResult},Nothing}
    # This would need to track request types to know what response type to expect
    nothing
end

"""
    parse_message(json::String) -> MCPMessage

Parse a JSON-RPC message string into the appropriate typed message object.

# Arguments
- `json::String`: The raw JSON-RPC message string

# Returns
- `MCPMessage`: A typed MCPMessage subtype (JSONRPCRequest, JSONRPCResponse, JSONRPCNotification, or JSONRPCError)
"""
function parse_message(json::String)::MCPMessage
    raw = try
        JSON.parse(json)
    catch e
        return JSONRPCError(
            id = nothing,
            error = ErrorInfo(
                code = ErrorCodes.PARSE_ERROR,
                message = "Invalid JSON"
            )
        )
    end
    
    # MCP protocol 2025-06-18 removes support for JSON-RPC batching
    if raw isa AbstractVector
        return JSONRPCError(
            id = nothing,
            error = ErrorInfo(
                code = ErrorCodes.INVALID_REQUEST,
                message = "JSON-RPC batching not supported in MCP protocol 2025-06-18"
            )
        )
    end
    
    # Ensure we have an object, not array
    if !(raw isa JSON.Object)
        return JSONRPCError(
            id = nothing,
            error = ErrorInfo(
                code = ErrorCodes.INVALID_REQUEST,
                message = "JSON-RPC batching not supported in MCP protocol 2025-06-18"
            )
        )
    end
    
    # Text that is not UTF-8 and numbers out of range are refused before any handler sees
    # them, with the id kept when the id itself is usable
    plain = plain_json(raw)
    if plain isa JSONProblem
        id = error_reply_id(get(raw, "id", nothing))
        return JSONRPCError(id = id, error = endswith(plain.what, "UTF-8") ?
            ErrorInfo(code = ErrorCodes.INTERNAL_ERROR, message = "Error parsing message: " * describe(plain)) :
            ErrorInfo(code = ErrorCodes.PARSE_ERROR, message = "Invalid JSON: " * describe(plain)))
    end
    raw = plain

    # Validate basic JSON-RPC structure
    if !haskey(raw, :jsonrpc) || raw.jsonrpc != "2.0"
        return JSONRPCError(
            id = error_reply_id(get(raw, :id, nothing)),
            error = ErrorInfo(
                code = ErrorCodes.INVALID_REQUEST,
                message = "Invalid JSON-RPC: missing or invalid jsonrpc version"
            )
        )
    end
    
    # Parse based on message type
    try
        if haskey(raw, :method)
            # Request or notification
            if haskey(raw, :id)
                parse_request(raw)
            else
                parse_notification(raw)
            end
        elseif haskey(raw, :result)
            parse_success_response(raw)
        elseif haskey(raw, :error)
            parse_error_response(raw)
        else
            JSONRPCError(
                id = error_reply_id(get(raw, :id, nothing)),
                error = ErrorInfo(
                    code = ErrorCodes.INVALID_REQUEST,
                    message = "Invalid JSON-RPC message structure"
                )
            )
        end
    catch e
        JSONRPCError(
            id = error_reply_id(get(raw, :id, nothing)),
            error = ErrorInfo(
                code = ErrorCodes.INTERNAL_ERROR,
                message = failure_message("Error parsing message", e)
            )
        )
    end
end

"""
    parse_request(raw::JSON.Object) -> Request

Parse a JSON-RPC request object into a typed Request struct.

# Arguments
- `raw::JSON.Object`: The parsed JSON object representing a request

# Returns
- `Request`: A JSONRPCRequest with properly typed parameters based on the method
"""
function parse_request(raw::JSON.Object)::Request
    method = raw.method

    # Extract from params._meta: the optional progress token (see RequestContext /
    # send_progress) and the modern-era (2026-07-28+) per-request protocol fields.
    # A present io.modelcontextprotocol/protocolVersion STRING marks the request as
    # modern-era and routes it through handle_modern_request. All _meta values are
    # attacker-controlled: a non-object _meta is ignored, a version that is present
    # but not a string is recorded as such (dispatch answers -32602), and the
    # capability/info objects are kept as raw parsed views (no re-encoding copy).
    progress_token = nothing
    protocol_version = nothing
    has_protocol_version = false
    client_capabilities = nothing
    client_info = nothing
    log_level = nothing
    has_log_level = false
    if haskey(raw, :params) && raw.params isa JSON.Object && haskey(raw.params, :_meta)
        meta = raw.params._meta
        if meta isa JSON.Object
            if haskey(meta, :progressToken)
                progress_token = meta.progressToken
            end
            if haskey(meta, Symbol(META_PROTOCOL_VERSION))
                has_protocol_version = true
                v = meta[Symbol(META_PROTOCOL_VERSION)]
                v isa AbstractString && (protocol_version = String(v))
            end
            if haskey(meta, Symbol(META_CLIENT_CAPABILITIES))
                caps = meta[Symbol(META_CLIENT_CAPABILITIES)]
                caps isa JSON.Object && (client_capabilities = caps)
            end
            if haskey(meta, Symbol(META_CLIENT_INFO))
                info = meta[Symbol(META_CLIENT_INFO)]
                info isa JSON.Object && (client_info = info)
            end
            if haskey(meta, Symbol(META_LOG_LEVEL))
                has_log_level = true
                lv = meta[Symbol(META_LOG_LEVEL)]
                lv isa AbstractString && (log_level = String(lv))
            end
        end
    end

    # MRTR (2026-07-28): on modern requests to the three methods that may answer
    # input_required, harvest the retry fields and compute the canonical digest of
    # the ORIGINAL params (everything except _meta and the retry fields) — the
    # digest is what binds an issued requestState to the exact request it resumes.
    input_responses = nothing
    request_state = nothing
    has_input_responses = false
    has_request_state = false
    params_digest = nothing
    if protocol_version !== nothing && method in MRTR_METHODS &&
       haskey(raw, :params) && raw.params isa JSON.Object
        has_input_responses = haskey(raw.params, :inputResponses)
        ir = get(raw.params, :inputResponses, nothing)
        if ir isa JSON.Object
            input_responses = Dict{String,Any}(String(k) => v for (k, v) in pairs(ir))
        end
        has_request_state = haskey(raw.params, :requestState)
        rs = get(raw.params, :requestState, nothing)
        rs isa AbstractString && (request_state = String(rs))
        params_digest = canonical_json_digest(OrderedDict{String,Any}(
            String(k) => v for (k, v) in pairs(raw.params)
            if !(k in ("_meta", "inputResponses", "requestState"))))
    end

    params_type = get_params_type(method)
    params_invalid = false
    typed_params = if !isnothing(params_type) && haskey(raw, :params) && raw.params isa JSON.Object
        if isempty(raw.params)
            # Construct default instance instead of nothing. A type with required
            # fields (e.g. UpdateTaskParams) has no zero-arg constructor — fall to
            # nothing so era dispatch answers (-32601 on legacy, -32602 on modern)
            # instead of the construction error aborting the parse
            try
                params_type()
            catch
                nothing
            end
        elseif protocol_version !== nothing || has_protocol_version ||
               method == "completion/complete" ||
               method in ("skills/list", "skills/get", "resources/directory/read")
            # Modern-era requests — and completion/complete and the Skills
            # extension methods in EITHER era, whose
            # legacy dispatch has an isa guard answering -32602: typed-param
            # failures must not abort parsing with a raw exception, the era
            # handler owns validation. Other legacy methods deliberately keep the
            # throwing path: their dispatchers treat nothing-params as ABSENT
            # (defaulting cursors etc.), so swallowing failures there would turn
            # malformed params into silent success
            try
                construct_params(params_type, raw.params)
            catch
                params_invalid = true
                nothing
            end
        else
            construct_params(params_type, raw.params)
        end
    else
        nothing
    end
    # The Skills extension's methods: params that are present must be an object,
    # and a present cursor a string (the wire type is an optional string, so an
    # explicit null is not "no cursor"). Recorded so that dispatch answers -32602
    # instead of treating unreadable params as absent
    if method in ("skills/list", "skills/get", "resources/directory/read") && haskey(raw, :params)
        if !(raw.params isa JSON.Object) ||
           (haskey(raw.params, :cursor) && !(raw.params[:cursor] isa AbstractString))
            typed_params = nothing
            params_invalid = true
        end
    end

    JSONRPCRequest(
        id = raw.id,
        method = method,
        params = typed_params,
        meta = RequestMeta(
            progress_token = progress_token,
            protocol_version = protocol_version,
            has_protocol_version = has_protocol_version,
            client_capabilities = client_capabilities,
            client_info = client_info,
            log_level = log_level,
            has_log_level = has_log_level,
            input_responses = input_responses,
            request_state = request_state,
            has_input_responses = has_input_responses,
            has_request_state = has_request_state,
            params_digest = params_digest,
            params_invalid = params_invalid
        )
    )
end

"""
    parse_notification(raw::JSON.Object) -> Notification

Parse a JSON-RPC notification object into a typed Notification struct.

# Arguments
- `raw::JSON.Object`: The parsed JSON object representing a notification

# Returns
- `Notification`: A JSONRPCNotification with properly typed parameters if possible
"""
function parse_notification(raw::JSON.Object)::Notification
    method = raw.method
    params = if haskey(raw, :params)
        # Handle empty params object case
        if isempty(raw.params)
            Dict{String,Any}()
        else
            Dict{String,Any}(string(k) => v for (k, v) in pairs(raw.params))
        end
    else
        Dict{String,Any}() 
    end
    
    # Parse method-specific parameters
    typed_params = try
        params_type = get_params_type(method)
        if params_type === nothing || isempty(params)
            params
        else
            JSON.parse(JSON.json(params), params_type)
        end
    catch e
        # Notifications can't return errors, so just use raw params
        params
    end
    
    JSONRPCNotification(
        method = method,
        params = typed_params
    )
end

"""
    parse_success_response(raw::JSON.Object) -> Response

Parse a successful JSON-RPC response object into a typed Response struct.

# Arguments
- `raw::JSON.Object`: The parsed JSON object representing a successful response

# Returns
- `Response`: A JSONRPCResponse with properly typed result if possible, or JSONRPCError if parsing fails
"""
function parse_success_response(raw::JSON.Object)::Response
    result_type = get_result_type(raw.id)
    
    typed_result = if result_type !== nothing
        try
            JSON.parse(JSON.json(raw.result), result_type)
        catch e
            return JSONRPCError(
                id = raw.id,
                error = ErrorInfo(
                    code = ErrorCodes.INTERNAL_ERROR,
                    message = failure_message("Failed to parse result", e)
                )
            )
        end
    else
        raw.result
    end
    
    JSONRPCResponse(
        id = raw.id,
        result = typed_result
    )
end

"""
    parse_error_response(raw::JSON.Object) -> Response

Parse a JSON-RPC error response object into a typed Response struct.

# Arguments
- `raw::JSON.Object`: The parsed JSON object representing an error response

# Returns
- `Response`: A JSONRPCError with properly typed error information
"""
function parse_error_response(raw::JSON.Object)::Response
    JSONRPCError(
        id = raw.id,
        error = JSON.parse(JSON.json(raw.error), ErrorInfo)
    )
end

"""
    serialize_message(msg::MCPMessage) -> String

Serialize an MCP message object into a JSON-RPC compliant string.

# Arguments
- `msg::MCPMessage`: The message object to serialize (Request, Response, Notification, or Error)

# Returns
- `String`: A JSON string representation of the message following the JSON-RPC 2.0
  specification, in valid UTF-8 (see `valid_utf8`)
"""
serialize_message(msg::MCPMessage)::String = valid_utf8(message_json(msg))

function message_json(msg::MCPMessage)::String
    if msg isa JSONRPCRequest
        dict = LittleDict{String,Any}(
            "jsonrpc" => "2.0",
            "id" => msg.id,
            "method" => msg.method
        )
        
        # Add params if present
        if !isnothing(msg.params)
            dict["params"] = msg.params
        end
        
        # Add metadata if present
        if !isnothing(msg.meta.progress_token)
            if !haskey(dict, "params")
                dict["params"] = LittleDict{String,Any}()
            end
            if dict["params"] isa Dict
                dict["params"]["_meta"] = LittleDict{String,Any}(
                    "progressToken" => msg.meta.progress_token
                )
            end
        end
        
        return wire_json(dict)
        
    elseif msg isa JSONRPCResponse
        return wire_json(LittleDict{String,Any}(
            "jsonrpc" => "2.0",
            "id" => msg.id,
            "result" => msg.result
        ))
        
    elseif msg isa JSONRPCError
        return wire_json(LittleDict{String,Any}(
            "jsonrpc" => "2.0",
            "id" => msg.id,
            "error" => msg.error
        ))
        
    elseif msg isa JSONRPCNotification
        dict = LittleDict{String,Any}(
            "jsonrpc" => "2.0",
            "method" => msg.method
        )
        
        if !isnothing(msg.params)
            dict["params"] = msg.params
        end
        
        return wire_json(dict)
    else
        throw(ArgumentError("Unknown message type: $(typeof(msg))"))
    end
end
