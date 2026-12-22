# src/auth/token.jl
# Token validation implementations

using Base64
using Dates: datetime2unix
using HTTP
import JWTs

# A call to an identity service gives up after this many seconds without an answer
const IDENTITY_CALL_SECONDS = 5

# These calls have their own connections. A service that accepts a call and never
# answers holds its connection until the limit above, and in the process-wide pool it
# would hold up every other web request, a tool's own included.
const IDENTITY_CALLS = 64
@static if HTTP_V2
    const IDENTITY_CLIENT = Ref{Union{Nothing,HTTP.Client}}(nothing)
    const IDENTITY_CLIENT_LOCK = ReentrantLock()
    # Made at the first call: an open client cannot be part of a precompiled package
    identity_client() = lock(IDENTITY_CLIENT_LOCK) do
        IDENTITY_CLIENT[] === nothing && (IDENTITY_CLIENT[] = HTTP.Client())
        IDENTITY_CLIENT[]::HTTP.Client
    end
    identity_options() = (; client = identity_client(), connect_timeout = IDENTITY_CALL_SECONDS,
        response_header_timeout = IDENTITY_CALL_SECONDS, read_idle_timeout = IDENTITY_CALL_SECONDS,
        request_timeout = 3 * IDENTITY_CALL_SECONDS)
else
    const IDENTITY_POOL = HTTP.Pool(IDENTITY_CALLS)
    identity_options() = (; connect_timeout = IDENTITY_CALL_SECONDS,
        readtimeout = IDENTITY_CALL_SECONDS, pool = IDENTITY_POOL)
end

# Calls under way. One more than the pool holds would wait for a connection with no time
# limit, so it is answered at once: the service is overloaded or not answering
const IDENTITY_CALLS_ACTIVE = Threads.Atomic{Int}(0)

# When the last warning about an identity service was written: during an outage every
# request fails, and one line in this many seconds says so
const IDENTITY_WARNING_SECONDS = 30
const IDENTITY_WARNED_AT = Threads.Atomic{Float64}(0.0)

function identity_warning_due()::Bool
    last = IDENTITY_WARNED_AT[]
    t = time()
    t - last >= IDENTITY_WARNING_SECONDS &&
        Threads.atomic_cas!(IDENTITY_WARNED_AT, last, t) === last
end

"""
    identity_request(method::String, url::String, headers, body="") -> Union{HTTP.Response,Nothing}

Call an identity service (token introspection, GitHub) on behalf of an incoming request,
within a time limit.

# Arguments
- `method::String`: The HTTP method
- `url::String`: The address
- `headers`: The request headers
- `body`: The request body

# Returns
- `Union{HTTP.Response,Nothing}`: The answer, whatever its status; or `nothing` when the
  service could not be asked (no connection, no answer in time, a 5xx or 429 answer), so
  that nothing is known about the token. The reason goes to the server's log, without
  the token or the credentials the call carried
"""
function identity_request(method::String, url::String, headers, body = "")::Union{HTTP.Response,Nothing}
    if Threads.atomic_add!(IDENTITY_CALLS_ACTIVE, 1) >= IDENTITY_CALLS
        Threads.atomic_sub!(IDENTITY_CALLS_ACTIVE, 1)
        identity_warning_due() &&
            @warn "Too many calls to identity services are waiting for an answer; requests cannot be authenticated" url
        return nothing
    end
    response = try
        HTTP.request(method, url, headers, body; status_exception = false, retry = false,
                     identity_options()...)
    catch e
        e isa InterruptException && rethrow()
        # Only the type: the exception holds the request, and with it the token
        identity_warning_due() &&
            @warn "An identity service could not be reached; requests cannot be authenticated" url reason=nameof(typeof(e))
        return nothing
    finally
        Threads.atomic_sub!(IDENTITY_CALLS_ACTIVE, 1)
    end
    if response.status == 429 || response.status >= 500
        identity_warning_due() &&
            @warn "An identity service answered with an error; requests cannot be authenticated" url status=response.status
        return nothing
    end
    response
end

"""
    SimpleTokenValidator(; tokens::Dict{String,AuthenticatedUser})

Simple token validator using a static mapping of tokens to users.
Useful for API keys and development/testing.

!!! note "Development use"
    Lookups are plain dictionary comparisons (not constant-time) and tokens are held
    in memory in plaintext. Intended for development and trusted static API keys, not
    as a general-purpose production token store.

# Fields
- `tokens::Dict{String,AuthenticatedUser}`: Map of valid tokens to user info
"""
struct SimpleTokenValidator <: TokenValidator
    tokens::Dict{String,AuthenticatedUser}
end

SimpleTokenValidator() = SimpleTokenValidator(Dict{String,AuthenticatedUser}())

function Base.show(io::IO, v::SimpleTokenValidator)
    print(io, "SimpleTokenValidator(", length(v.tokens), " tokens)")
end

"""
    add_token!(validator::SimpleTokenValidator, token::String, user::AuthenticatedUser)

Add a valid token to the validator.
"""
function add_token!(validator::SimpleTokenValidator, token::String, user::AuthenticatedUser)
    validator.tokens[token] = user
end

function validate_token(validator::SimpleTokenValidator, token::AbstractString, config::OAuthConfig)
    if haskey(validator.tokens, token)
        return AuthResult(validator.tokens[token])
    end
    return AuthResult("Invalid token", :invalid_token)
end

"""
    JWTValidator(; insecure_skip_signature_verification::Bool, clock_skew_seconds::Int=60)

JWT validator that checks claims (iss, aud, exp, nbf, scope) but does **not** verify the
token's cryptographic signature.

!!! danger "No signature verification — explicit opt-in required"
    This validator decodes and validates JWT claims but does **not** verify the token's
    cryptographic signature, so any caller can forge the issuer, audience, and scopes. It
    therefore refuses to construct unless you pass
    `insecure_skip_signature_verification = true`.

    For tokens from an authorization server, use [`JWKSValidator`](@ref) (signature
    verification via JWKS — the recommended path) or [`IntrospectionValidator`](@ref)
    (RFC 7662). Choose `JWTValidator` only when this server sits behind a gateway that has
    already verified the signature.

# Fields
- `jwks_cache::Dict{String,Any}`: Unused (retained for struct-layout compatibility)
- `clock_skew_seconds::Int`: Allowed clock skew for exp/nbf validation
"""
struct JWTValidator <: TokenValidator
    jwks_cache::Dict{String,Any}
    clock_skew_seconds::Int
end

function JWTValidator(; insecure_skip_signature_verification::Bool=false,
                       clock_skew_seconds::Int=60)
    if !insecure_skip_signature_verification
        throw(ArgumentError(
            "JWTValidator does NOT verify token signatures — an attacker can forge any " *
            "issuer/audience/scopes. Use `JWKSValidator(jwks_uri)` for tokens from an " *
            "authorization server (recommended), or `IntrospectionValidator` (RFC 7662). " *
            "Only if this server sits behind a gateway that already verifies signatures, " *
            "construct it explicitly: `JWTValidator(insecure_skip_signature_verification = true)`."))
    end
    return JWTValidator(Dict{String,Any}(), clock_skew_seconds)
end

function Base.show(io::IO, v::JWTValidator)
    print(io, "JWTValidator(skew=", v.clock_skew_seconds, "s)")
end

"""
    decode_jwt_payload(token::String) -> Union{Dict{String,Any},Nothing}

Decode JWT payload without verification (for claim inspection).
Returns `nothing` if token format is invalid.
"""
function decode_jwt_payload(token::String)
    parts = split(token, '.')
    if length(parts) != 3
        return nothing
    end

    try
        # JWT uses base64url encoding
        payload_b64 = parts[2]
        # Add padding if needed
        padding = mod(4 - mod(length(payload_b64), 4), 4)
        payload_b64 = payload_b64 * repeat("=", padding)
        # Replace URL-safe characters
        payload_b64 = replace(payload_b64, "-" => "+", "_" => "/")

        payload_json = String(base64decode(payload_b64))
        return read_json(payload_json, Dict{String,Any})
    catch
        return nothing
    end
end

"""
    claim_scopes(claims::AbstractDict) -> Vector{String}

Read the scopes a token carries from its `scope` claim, or from `scp` when it has no `scope`.

Issuers write the claim two ways: one string of names separated by spaces (RFC 8693
`scope`, and `scp` from Microsoft Entra) or an array of names (`scp` from Okta and
others). Both are read. A claim of any other shape grants no scope, and so does
an array that holds anything but strings.

# Arguments
- `claims::AbstractDict`: The token's claims, or an introspection response

# Returns
- `Vector{String}`: The scope names, empty when the token carries none
"""
function claim_scopes(claims::AbstractDict)::Vector{String}
    key = haskey(claims, "scope") ? "scope" : haskey(claims, "scp") ? "scp" : nothing
    key === nothing && return String[]
    value = claims[key]
    value isa AbstractString && return String[String(s) for s in split(value)]
    value isa AbstractVector && all(s -> s isa AbstractString, value) &&
        return String[String(s) for s in value]
    return String[]
end

"""
    claim_text(claims::AbstractDict, key::String) -> Union{String,Nothing}

Read a claim that is a string.

# Arguments
- `claims::AbstractDict`: The token's claims, or an introspection response
- `key::String`: The claim's name

# Returns
- `Union{String,Nothing}`: The claim, or `nothing` when it is absent, null or not a string
"""
function claim_text(claims::AbstractDict, key::String)::Union{String,Nothing}
    value = get(claims, key, nothing)
    value isa AbstractString ? String(value) : nothing
end

# Set once a token without a subject has been accepted, so the warning is written once
const NO_SUBJECT_WARNED = Threads.Atomic{Bool}(false)

"""
    token_subject(subject::Union{String,Nothing}, config::OAuthConfig) -> Union{String,Nothing}

Decide the subject of a validated token. A token that names one keeps it. One that
names none (absent or empty) is refused when `config.require_subject` is set, and is
otherwise given the subject `"unknown"`, with one warning per process: every such
token then shares that subject, so their callers are one owner for tasks.

# Arguments
- `subject::Union{String,Nothing}`: The subject the token or introspection response names, or `nothing`
- `config::OAuthConfig`: The validation settings

# Returns
- `Union{String,Nothing}`: The subject to use, or `nothing` when the token is refused
"""
function token_subject(subject::Union{String,Nothing}, config::OAuthConfig)::Union{String,Nothing}
    (subject === nothing || isempty(subject)) || return subject
    config.require_subject && return nothing
    if !Threads.atomic_xchg!(NO_SUBJECT_WARNED, true)
        @warn "Accepted a token that names no subject. Every such token gets the subject \"unknown\", so their callers share one identity for tasks. Set OAuthConfig(require_subject = true) to refuse these tokens."
    end
    "unknown"
end

"""
    malformed_text_claim(claims::AbstractDict, keys) -> Union{String,Nothing}

Find a claim that should be a string and is something else.

# Arguments
- `claims::AbstractDict`: The token's claims, or an introspection response
- `keys`: The names of the claims to check

# Returns
- `Union{String,Nothing}`: The name of the first claim that is present, not null and not a string, or `nothing`
"""
function malformed_text_claim(claims::AbstractDict, keys)::Union{String,Nothing}
    for key in keys
        value = get(claims, key, nothing)
        (value === nothing || value isa AbstractString) || return key
    end
    nothing
end

"""
    validate_jwt_claims(claims::Dict{String,Any}, config::OAuthConfig, clock_skew::Int) -> AuthResult

Validate JWT claims (iss, aud, exp, nbf).
"""
function validate_jwt_claims(claims::Dict{String,Any}, config::OAuthConfig, clock_skew::Int)
    now_ts = round(Int, datetime2unix(now(UTC)))

    # Issuer: when an issuer is configured the token MUST carry a matching `iss`.
    # Fail closed if it is absent (a forged unsigned token must not pass by omission).
    if !isempty(config.issuer)
        iss = get(claims, "iss", nothing)
        if iss === nothing || iss != config.issuer
            return AuthResult("Invalid issuer", :invalid_issuer)
        end
    end

    # Audience: when an audience is configured the token MUST carry a matching `aud`.
    if !isempty(config.audience)
        aud = get(claims, "aud", nothing)
        valid_aud = if aud isa AbstractString
            aud == config.audience
        elseif aud isa AbstractVector
            config.audience in aud
        else
            false
        end
        if !valid_aud
            return AuthResult("Invalid audience", :invalid_audience)
        end
    end

    # Expiration is REQUIRED and must be in the future (no non-expiring tokens).
    exp = get(claims, "exp", nothing)
    if !(exp isa Number)
        return AuthResult("Token missing expiration", :invalid_token)
    end
    if now_ts > exp + clock_skew
        return AuthResult("Token expired", :expired)
    end

    # Check not-before. A present `nbf` MUST be numeric (RFC 7519 NumericDate); a
    # non-numeric value is malformed and rejected rather than silently ignored (which
    # would let a string nbf bypass the not-before gate).
    if haskey(claims, "nbf")
        nbf = claims["nbf"]
        nbf isa Number || return AuthResult("Token has malformed nbf", :invalid_token)
        if now_ts < nbf - clock_skew
            return AuthResult("Token not yet valid", :not_yet_valid)
        end
    end

    # Check required scopes
    if !isempty(config.required_scopes)
        token_scopes = claim_scopes(claims)

        for required in config.required_scopes
            if !(required in token_scopes)
                return AuthResult("Missing required scope: $required", :insufficient_scope)
            end
        end
    end

    # A claim that names the user must be a string. One of another type is the
    # token's fault and is refused; it used to make this function throw.
    malformed = malformed_text_claim(claims, ("sub", "iss", "preferred_username", "name"))
    malformed === nothing || return AuthResult("Token has malformed $malformed", :invalid_token)

    subject = token_subject(claim_text(claims, "sub"), config)
    subject === nothing && return AuthResult("Token has no subject", :invalid_token)

    # Build authenticated user
    login = claim_text(claims, "preferred_username")
    display_name = claim_text(claims, "name")
    user = AuthenticatedUser(
        subject = subject,
        provider = something(claim_text(claims, "iss"), "unknown"),
        username = something(login, display_name, Some(nothing)),
        scopes = claim_scopes(claims),
        claims = claims,
        username_is_display_name = login === nothing && display_name !== nothing
    )

    return AuthResult(user)
end

"""
    decode_jwt_header(token::String) -> Union{Dict{String,Any},Nothing}

Decode the JWT header (first segment) without verification. Returns `nothing` if
the token format is invalid.
"""
function decode_jwt_header(token::String)
    parts = split(token, '.')
    length(parts) == 3 || return nothing
    try
        header_b64 = parts[1]
        padding = mod(4 - mod(length(header_b64), 4), 4)
        header_b64 = replace(header_b64 * repeat("=", padding), "-" => "+", "_" => "/")
        return read_json(String(base64decode(header_b64)), Dict{String,Any})
    catch
        return nothing
    end
end

function validate_token(validator::JWTValidator, token::AbstractString, config::OAuthConfig)
    # WARNING: Decodes payload WITHOUT cryptographic signature verification.
    # Do not use with untrusted issuers. See JWTValidator docstring.
    tok = String(token)

    # Reject "alg: none" (unsigned) tokens outright. Even though we don't verify
    # signatures yet, accepting alg=none is a classic JWT authentication bypass.
    header = decode_jwt_header(tok)
    if isnothing(header)
        return AuthResult("Invalid JWT format", :invalid_format)
    end
    alg = get(header, "alg", nothing)
    if !(alg isa AbstractString) || isempty(alg) || lowercase(String(alg)) == "none"
        return AuthResult("Unsupported or missing JWT algorithm", :invalid_token)
    end

    claims = decode_jwt_payload(tok)
    if isnothing(claims)
        return AuthResult("Invalid JWT format", :invalid_format)
    end

    # Validate claims
    return validate_jwt_claims(claims, config, validator.clock_skew_seconds)
end

# Upper bound on a JWKS document we will read into memory. Real JWKS documents are
# a few KB; 1 MB is generous headroom while bounding a compromised/misrouted endpoint.
const MAX_JWKS_BYTES = 1_000_000

"""
    JWKSValidator(jwks_uri::String; allowed_algs=["RS256", "RS384", "RS512"],
                  clock_skew_seconds=60, refresh_interval_seconds=300,
                  allow_insecure_http=false)
    JWKSValidator(keyset::JWTs.JWKSet; ...)

JWT validator with cryptographic signature verification against a JSON Web Key Set
(RFC 7517), plus the same claims validation as `JWTValidator` (iss, aud, exp, nbf,
scopes — all fail-closed). This is the recommended validator for JWTs from external
authorization servers (Keycloak, Auth0, GitHub Apps, etc.).

Keys are fetched lazily: construction never touches the network, so a server can
start while its authorization server is down (requests fail closed until keys load).
An unknown `kid` triggers a JWKS re-fetch (key rotation) at most once per
`refresh_interval_seconds` — rate-limited so attacker-supplied `kid` values cannot
hammer the JWKS endpoint. Fetches use bounded HTTP timeouts and a response size cap
(`MAX_JWKS_BYTES`), and never hold the validator lock during network I/O.

`file://` URIs are supported for local key sets. An `http://` URL is rejected at
construction unless `allow_insecure_http=true` (a plaintext JWKS lets an on-path
attacker swap in their own signing key — use only for localhost/testing). The second
constructor accepts a pre-built `JWTs.JWKSet` (e.g. static keys) directly; with no URL
it never refreshes.

!!! note "Algorithm allowlist"
    Tokens whose header `alg` is not in `allowed_algs` are rejected before any
    cryptography runs (this also rejects `alg=none`). The default allows the RSA
    family only; do not add HMAC algorithms (`HS*`) for keys published in a public
    JWKS document.

# Fields
- `keyset::JWTs.JWKSet`: Key set (url-backed or static) holding keys by `kid`
- `allowed_algs::Vector{String}`: Permitted JWT signature algorithms
- `clock_skew_seconds::Int`: Allowed clock skew for exp/nbf validation
- `refresh_interval_seconds::Float64`: Minimum seconds between JWKS fetch attempts (>= 0)
"""
mutable struct JWKSValidator <: TokenValidator
    keyset::JWTs.JWKSet
    allowed_algs::Vector{String}
    clock_skew_seconds::Int
    refresh_interval_seconds::Float64
    last_refresh_attempt::Float64  # time() of the last fetch attempt; -Inf = never
    lock::ReentrantLock
    keys_current::Bool  # whether the last fetch succeeded, so that a key it lacks is unknown
    fetching::Union{Nothing,Base.Event}  # set at the end of the fetch under way, if one is
end

# After a failed key download, seconds before the next: the identity service may be back
const JWKS_RETRY_SECONDS = 5

function JWKSValidator(keyset::JWTs.JWKSet;
                       allowed_algs::Vector{String}=["RS256", "RS384", "RS512"],
                       clock_skew_seconds::Int=60,
                       refresh_interval_seconds::Real=300,
                       allow_insecure_http::Bool=false)
    if startswith(keyset.url, "http://") && !allow_insecure_http
        throw(ArgumentError(
            "Refusing plaintext http:// JWKS URL '$(keyset.url)': an on-path attacker " *
            "could substitute signing keys. Use https://, or pass allow_insecure_http=true " *
            "for localhost/testing."))
    end
    # A negative interval is a configuration error; clamp to 0 (no throttle).
    JWKSValidator(keyset, allowed_algs, clock_skew_seconds,
                  max(0.0, Float64(refresh_interval_seconds)), -Inf, ReentrantLock(), !isempty(keyset.keys), nothing)
end

JWKSValidator(jwks_uri::String; kwargs...) = JWKSValidator(JWTs.JWKSet(jwks_uri); kwargs...)

function Base.show(io::IO, v::JWKSValidator)
    nkeys = length(v.keyset.keys)
    src = isempty(v.keyset.url) ? "static" : v.keyset.url
    print(io, "JWKSValidator(", src, ", ", nkeys, " keys)")
end

"""
    fetch_jwks_keys(url::String) -> Union{Vector{Dict{String,Any}},Nothing}

Fetch and parse the `keys` array of a JWKS document from an `http(s)://` or `file://`
URL. Network fetches use bounded connect/read timeouts and reject responses larger than
`MAX_JWKS_BYTES` (read is aborted once the cap is exceeded, so an oversized or unbounded
body cannot exhaust memory). Returns `nothing` on any failure (fetch, oversize, parse,
or missing `keys` field) — callers fail closed.
"""
function fetch_jwks_keys(url::String)
    try
        body = if startswith(url, "file://")
            path = url[8:end]
            (isfile(path) && filesize(path) <= MAX_JWKS_BYTES) || return nothing
            read(path, String)
        else
            captured = fetch_jwks_http_body(url)
            captured === nothing && return nothing
            captured
        end
        parsed = read_json(body)
        haskey(parsed, "keys") || return nothing
        # Keep signature keys only: real-world JWKS documents (e.g. Keycloak) also
        # publish encryption keys (use="enc", alg=RSA-OAEP) that can never verify a
        # token and make JWTs.refresh! warn on every fetch.
        # JWTs.refresh! expects plain Dicts (JSON.parse shape); JWK fields are flat strings
        return [Dict{String,Any}(String(k) => v for (k, v) in pairs(key))
                for key in parsed["keys"] if get(key, "use", "sig") == "sig"]
    catch e
        @debug "JWKS fetch failed" url=url error=e
        return nothing
    end
end

"""
    fetch_jwks_http_body(url::String) -> Union{String,Nothing}

GET a JWKS over HTTP(S) with bounded connect/read timeouts, streaming the body and
aborting once `MAX_JWKS_BYTES` is exceeded. Returns the body string on a 200, or
`nothing` on non-200, oversize, or transport error.
"""
function fetch_jwks_http_body(url::String)
    # HTTP.open returns the Response, not the closure's value, so capture the body
    # into a closed-over variable. It stays `nothing` on non-200 or oversize, both of
    # which leave callers failing closed.
    #
    # Accept-Encoding identity: this raw stream read bypasses HTTP.jl's transparent
    # decompression, so a gzip-encoded body (e.g. any CDN/proxy in front of the AS)
    # would arrive compressed and fail JSON parsing. Ask for the bytes uncompressed.
    body = nothing
    HTTP.open("GET", url, ["Accept-Encoding" => "identity", "Accept" => "application/json"];
              retry=false, decompress=false, identity_options()...) do io
        r = HTTP.startread(io)
        r.status == 200 || return
        buf = IOBuffer()
        over = false
        while !eof(io)
            write(buf, readavailable(io))
            if buf.size > MAX_JWKS_BYTES  # over cap: abort the read, fail closed
                over = true
                break
            end
        end
        over || (body = String(take!(buf)))
    end
    return body
end

"""
    lookup_jwks_key!(validator::JWKSValidator, kid::String) -> Union{JWTs.JWK,Nothing,Missing}

Look up a verification key by `kid`, re-fetching the JWKS on a miss (key rotation)
subject to the refresh rate limit. The network fetch happens outside the validator
lock; the key-set swap and re-lookup happen under it.

Returns `nothing` when the published key set does not hold the key, and `missing` when
that is not known because the last download failed. A failed download is tried again
after `JWKS_RETRY_SECONDS`, not after the refresh interval. A request that comes while a
download is under way waits for it.
"""
function lookup_jwks_key!(validator::JWKSValidator, kid::String)
    needs_refresh = lock(validator.lock) do
        key = get(validator.keyset.keys, kid, nothing)
        key !== nothing && return key
        isempty(validator.keyset.url) && return nothing
        validator.fetching === nothing || return validator.fetching
        wait_seconds = validator.keys_current ? validator.refresh_interval_seconds :
            min(JWKS_RETRY_SECONDS, validator.refresh_interval_seconds)
        if time() - validator.last_refresh_attempt >= wait_seconds
            validator.last_refresh_attempt = time()
            validator.fetching = Base.Event()
            return :refresh
        end
        validator.keys_current ? nothing : missing
    end
    known() = get(validator.keyset.keys, kid, validator.keys_current ? nothing : missing)
    if needs_refresh isa Base.Event
        wait(needs_refresh)
        return lock(known, validator.lock)
    end
    needs_refresh === :refresh || return needs_refresh

    rebuilt = nothing
    try
        rebuilt = download_jwks(validator.keyset.url)
    finally
        lock(validator.lock) do
            rebuilt !== nothing && (validator.keyset.keys = rebuilt)
            validator.keys_current = rebuilt !== nothing
            notify(validator.fetching)
            validator.fetching = nothing
        end
    end
    rebuilt === nothing && identity_warning_due() &&
        @warn "The signing keys could not be downloaded; requests signed with a new key cannot be authenticated" url=validator.keyset.url
    lock(known, validator.lock)
end

"""
    download_jwks(url::String) -> Union{Dict{String,JWTs.JWK},Nothing}

Download a key set and build its verification keys; `nothing` when either fails.
"""
function download_jwks(url::String)
    fresh = fetch_jwks_keys(url)
    if fresh === nothing
        nothing
    else
        # JWTs.refresh! can throw on a malformed JWK entry (it reads kid/kty before its
        # own per-key try). Contain that so a bad upstream document fails auth closed
        # rather than 500-ing, and keep the previously cached keys on failure.
        try
            keys = Dict{String,JWTs.JWK}()
            JWTs.refresh!(fresh, keys)  # builds verification keys; skips unsupported entries
            keys
        catch e
            @debug "JWKS key build failed; retaining cached keys" error=e
            nothing
        end
    end
end

function validate_token(validator::JWKSValidator, token::AbstractString, config::OAuthConfig)
    tok = String(token)

    # Header gate before any cryptography: well-formed, allowlisted alg, kid present.
    header = decode_jwt_header(tok)
    isnothing(header) && return AuthResult("Invalid JWT format", :invalid_format)
    alg = get(header, "alg", nothing)
    if !(alg isa AbstractString) || !(String(alg) in validator.allowed_algs)
        return AuthResult("Unsupported or missing JWT algorithm", :invalid_token)
    end
    kid = get(header, "kid", nothing)
    if !(kid isa AbstractString) || isempty(kid)
        return AuthResult("JWT missing key id (kid)", :invalid_token)
    end

    key = lookup_jwks_key!(validator, String(kid))
    ismissing(key) && return AuthResult("The signing keys could not be read", :unavailable)
    key === nothing && return AuthResult("Unknown signing key", :invalid_token)

    # Cryptographic signature verification. JWTs also cross-checks the token's alg
    # against the resolved key's algorithm, so a kid pointing at a key of a different
    # type cannot validate.
    jwt = JWTs.JWT(; jwt=tok)
    JWTs.issigned(jwt) || return AuthResult("Invalid JWT format", :invalid_format)
    verified = try
        JWTs.validate!(jwt, key; algorithms=validator.allowed_algs)
    catch
        false
    end
    verified === true || return AuthResult("Invalid token signature", :invalid_token)

    claims = decode_jwt_payload(tok)
    isnothing(claims) && return AuthResult("Invalid JWT format", :invalid_format)
    return validate_jwt_claims(claims, config, validator.clock_skew_seconds)
end

"""
    IntrospectionValidator(; client_id=nothing, client_secret=nothing)

Token validator using OAuth 2.0 Token Introspection (RFC 7662).
Used for opaque tokens that cannot be validated locally.

# Fields
- `client_id::Union{String,Nothing}`: Client ID for introspection auth
- `client_secret::Union{String,Nothing}`: Client secret for introspection auth
"""
struct IntrospectionValidator <: TokenValidator
    client_id::Union{String,Nothing}
    client_secret::Union{String,Nothing}
end

IntrospectionValidator(; client_id=nothing, client_secret=nothing) =
    IntrospectionValidator(client_id, client_secret)

function Base.show(io::IO, v::IntrospectionValidator)
    has_creds = !isnothing(v.client_id)
    print(io, "IntrospectionValidator(", has_creds ? "with credentials" : "no credentials", ")")
end

function validate_token(validator::IntrospectionValidator, token::AbstractString, config::OAuthConfig)
    if isnothing(config.introspection_endpoint)
        return AuthResult("Introspection endpoint not configured", :configuration_error)
    end

    # Build introspection request
    headers = ["Content-Type" => "application/x-www-form-urlencoded"]

    # Add client credentials if configured
    if !isnothing(validator.client_id) && !isnothing(validator.client_secret)
        auth = base64encode("$(validator.client_id):$(validator.client_secret)")
        push!(headers, "Authorization" => "Basic $auth")
    end

    body = "token=$(HTTP.URIs.escapeuri(String(token)))"

    response = identity_request("POST", config.introspection_endpoint, headers, body)
    response === nothing && return AuthResult("The introspection endpoint could not be reached", :unavailable)

    if response.status != 200
        identity_warning_due() &&
            @warn "The introspection endpoint refused the call (401: this server's client_id or client_secret is wrong); requests cannot be authenticated" url=config.introspection_endpoint status=response.status
        return AuthResult("Introspection request failed: HTTP $(response.status)", :introspection_error)
    end

    result = try
        read_json(String(response.body), Dict{String,Any})
    catch
        return AuthResult("The introspection response is not a JSON object", :introspection_error)
    end

    # Check if token is active
    # Only the JSON value `true` is active (RFC 7662); any other value is not
    if get(result, "active", false) !== true
        return AuthResult("Token is not active", :invalid_token)
    end

    # Audience / issuer binding: a token that is active at the AS but was minted
    # for a different resource must not be accepted here. Enforce when the
    # introspection response carries the claim (RFC 7662 responses vary).
    # When an issuer/audience is configured the introspection response MUST carry a
    # matching claim — fail closed if absent, so a token minted for another resource
    # (active at a shared AS) cannot be replayed here.
    if !isempty(config.issuer)
        iss = get(result, "iss", nothing)
        if iss === nothing || iss != config.issuer
            return AuthResult("Invalid issuer", :invalid_issuer)
        end
    end
    if !isempty(config.audience)
        aud = get(result, "aud", nothing)
        ok = aud isa AbstractString ? aud == config.audience :
             aud isa AbstractVector ? config.audience in aud : false
        ok || return AuthResult("Invalid audience", :invalid_audience)
    end
    if haskey(result, "exp") && result["exp"] isa Number
        if round(Int, datetime2unix(now(UTC))) > result["exp"]
            return AuthResult("Token expired", :expired)
        end
    end

    # A member that names the user must be a string; one of another type is
    # refused. It used to make this function throw.
    malformed = malformed_text_claim(result, ("sub", "iss", "username"))
    malformed === nothing ||
        return AuthResult("Introspection response has malformed $malformed", :invalid_token)

    subject = token_subject(
        something(claim_text(result, "sub"), claim_text(result, "username"), Some(nothing)), config)
    subject === nothing && return AuthResult("Token has no subject", :invalid_token)

    # Build user from introspection response
    user = AuthenticatedUser(
        subject = subject,
        provider = something(claim_text(result, "iss"), config.issuer),
        username = claim_text(result, "username"),
        scopes = claim_scopes(result),
        claims = result
    )

    # Check required scopes
    if !isempty(config.required_scopes)
        for required in config.required_scopes
            if !(required in user.scopes)
                return AuthResult("Missing required scope: $required", :insufficient_scope)
            end
        end
    end

    return AuthResult(user)
end
