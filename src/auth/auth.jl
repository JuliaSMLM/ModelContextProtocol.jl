# src/auth/auth.jl
# OAuth 2.0 Authorization Framework for MCP
# Implements MCP 2025-11-25 authorization specification

using Dates: DateTime, now, UTC, Second

"""
    AuthProvider

Abstract type for authentication providers (GitHub, Google, custom OAuth servers).
"""
abstract type AuthProvider end

"""
    TokenValidator

Abstract type for token validation strategies (JWT, introspection).

On HTTP.jl 2 the server checks several requests at the same time when Julia has several
threads: a validator that keeps state (a cache, a counter) must protect it with a lock.
"""
abstract type TokenValidator end

"""
    AuthenticatedUser(; subject::String, provider::String,
                      username::Union{String,Nothing}=nothing,
                      scopes::Vector{String}=String[],
                      claims::Dict{String,Any}=Dict{String,Any}(),
                      username_is_display_name::Bool=false)

Represent an authenticated user after successful token validation.

# Fields
- `subject::String`: Unique user identifier (sub claim from token)
- `provider::String`: Authentication provider name (e.g., "github", "google")
- `username::Union{String,Nothing}`: Human-readable username if available
- `scopes::Vector{String}`: Granted OAuth scopes
- `claims::Dict{String,Any}`: Raw claims from the token
- `username_is_display_name::Bool`: Whether `username` is only the token's `name` claim.
  That is free text the account's holder chooses, so an allowlist never matches it
"""
Base.@kwdef struct AuthenticatedUser
    subject::String
    provider::String
    username::Union{String,Nothing} = nothing
    scopes::Vector{String} = String[]
    claims::Dict{String,Any} = Dict{String,Any}()
    username_is_display_name::Bool = false
end

AuthenticatedUser(subject, provider, username, scopes, claims) =
    AuthenticatedUser(subject, provider, username, scopes, claims, false)

function Base.show(io::IO, user::AuthenticatedUser)
    name = isnothing(user.username) ? user.subject : user.username
    print(io, "AuthenticatedUser(", name, "@", user.provider, ")")
end

"""
    OAuthConfig(; issuer::String, audience::String,
                 required_scopes::Vector{String}=String[],
                 jwks_uri::Union{String,Nothing}=nothing,
                 introspection_endpoint::Union{String,Nothing}=nothing,
                 require_subject::Bool=false)

Configure OAuth 2.0 token validation for an MCP server.

# Fields
- `issuer::String`: Expected token issuer (iss claim)
- `audience::String`: Expected audience (aud claim) - typically your server's URL
- `required_scopes::Vector{String}`: Scopes required to access the server
- `jwks_uri::Union{String,Nothing}`: URL to fetch JSON Web Key Set for JWT validation
- `introspection_endpoint::Union{String,Nothing}`: Token introspection endpoint URL
- `require_subject::Bool`: Refuse a token that names no subject (no `sub` claim; for
  introspection, neither `sub` nor `username`). With the default `false` such a token is
  accepted with the subject `"unknown"`, which every such token shares: their callers are
  one owner for tasks and for anything else bound to the caller. Set it to `true` on a
  server that more than one caller reaches with such tokens.
"""
Base.@kwdef struct OAuthConfig
    issuer::String
    audience::String
    required_scopes::Vector{String} = String[]
    jwks_uri::Union{String,Nothing} = nothing
    introspection_endpoint::Union{String,Nothing} = nothing
    require_subject::Bool = false
end

# The five-field positional form of 0.7.1 and earlier. Untyped on purpose: the
# positional constructor Julia generated then also converted its arguments.
OAuthConfig(issuer, audience, required_scopes, jwks_uri, introspection_endpoint) =
    OAuthConfig(issuer, audience, required_scopes, jwks_uri, introspection_endpoint, false)

function Base.show(io::IO, config::OAuthConfig)
    print(io, "OAuthConfig(issuer=", config.issuer, ", audience=", config.audience, ")")
end

"""
    AuthResult

Result of an authentication attempt.
"""
struct AuthResult
    success::Bool
    user::Union{AuthenticatedUser,Nothing}
    error::Union{String,Nothing}
    error_code::Union{Symbol,Nothing}  # :invalid_token, :expired, :insufficient_scope, etc.
end

# Convenience constructors
AuthResult(user::AuthenticatedUser) = AuthResult(true, user, nothing, nothing)
AuthResult(error::String, code::Symbol) = AuthResult(false, nothing, error, code)

function Base.show(io::IO, result::AuthResult)
    if result.success
        print(io, "AuthResult(success, ", result.user, ")")
    else
        print(io, "AuthResult(failed, :", result.error_code, ")")
    end
end

"""
    AuthMiddleware(; config::OAuthConfig,
                    validator::TokenValidator,
                    allowlist::Union{Set{String},Nothing}=nothing,
                    case_insensitive_allowlist::Bool=true,
                    enabled::Bool=true)

Middleware for authenticating HTTP requests to an MCP server.

# Fields
- `config::OAuthConfig`: OAuth configuration
- `validator::TokenValidator`: Token validation strategy
- `allowlist::Union{Set{String},Nothing}`: Optional set of allowed usernames/subjects
- `case_insensitive_allowlist::Bool`: When `true` (default), allowlist **username**
  matching is case-insensitive (identity providers vary/normalize case — e.g. Keycloak
  lowercases GitHub logins); the opaque OAuth `subject` is always matched exactly. Set
  `false` for exact username matching.
- `enabled::Bool`: Whether authentication is enabled (for development/testing)
"""
Base.@kwdef mutable struct AuthMiddleware
    config::OAuthConfig
    validator::TokenValidator
    allowlist::Union{Set{String},Nothing} = nothing
    case_insensitive_allowlist::Bool = true
    enabled::Bool = true
end

function Base.show(io::IO, auth::AuthMiddleware)
    status = auth.enabled ? "enabled" : "disabled"
    allowlist_info = isnothing(auth.allowlist) ? "" : ", $(length(auth.allowlist)) allowed"
    print(io, "AuthMiddleware(", status, allowlist_info, ")")
end

"""
    ProtectedResourceMetadata(; resource::String,
                               authorization_servers::Vector{String},
                               scopes_supported::Vector{String}=String[],
                               bearer_methods_supported::Vector{String}=["header"])

MCP Protected Resource Metadata per RFC 9728.
Served at `.well-known/oauth-protected-resource`.

# Fields
- `resource::String`: The protected resource identifier (your server URL)
- `authorization_servers::Vector{String}`: URLs of authorization servers that can issue tokens
- `scopes_supported::Vector{String}`: OAuth scopes the resource understands
- `bearer_methods_supported::Vector{String}`: How tokens can be sent (header, body, query)
"""
Base.@kwdef struct ProtectedResourceMetadata
    resource::String
    authorization_servers::Vector{String}
    scopes_supported::Vector{String} = String[]
    bearer_methods_supported::Vector{String} = ["header"]
end

function Base.show(io::IO, meta::ProtectedResourceMetadata)
    print(io, "ProtectedResourceMetadata(", meta.resource, ")")
end

"""
    extract_bearer_token(authorization_header::String) -> Union{String,Nothing}

Extract Bearer token from Authorization header.

# Arguments
- `authorization_header::String`: The Authorization header value

# Returns
The token if present and valid format, `nothing` otherwise.
"""
function extract_bearer_token(authorization_header::String)
    if startswith(authorization_header, "Bearer ")
        return strip(authorization_header[8:end])
    end
    return nothing
end

"""
    validate_token(validator::TokenValidator, token::AbstractString, config::OAuthConfig) -> AuthResult

Validate an OAuth token using the specified validator.

# Arguments
- `validator::TokenValidator`: The validation strategy to use
- `token::AbstractString`: The token to validate
- `config::OAuthConfig`: OAuth configuration with expected issuer, audience, etc.

# Returns
- `AuthResult`: Success with user info, or failure with error details
"""
function validate_token end  # To be implemented by concrete validators

"""
    check_allowlist(user::AuthenticatedUser, allowlist::Set{String};
                    case_insensitive::Bool=true) -> Bool

Check whether `user` is in the allowlist, by username then by subject.

Username matching honors `case_insensitive` (default `true`) because identity providers
vary or normalize username case (e.g. Keycloak lowercases GitHub logins). The opaque
OAuth `subject` is ALWAYS matched exactly — case-folding a stable identifier could
collide two distinct principals. A `username` that is only the token's display name
(`username_is_display_name`) matches nothing: whoever holds the account chooses it.

# Arguments
- `user::AuthenticatedUser`: The authenticated user
- `allowlist::Set{String}`: Set of allowed usernames or subjects
- `case_insensitive::Bool=true`: Match usernames case-insensitively

# Returns
`true` if user is allowed.
"""
function check_allowlist(user::AuthenticatedUser, allowlist::Set{String};
                         case_insensitive::Bool=true)
    if !isnothing(user.username) && !user.username_is_display_name
        if case_insensitive
            uname = lowercase(user.username)
            any(entry -> lowercase(entry) == uname, allowlist) && return true
        elseif user.username in allowlist
            return true
        end
    end
    # The opaque subject is always matched exactly.
    return user.subject in allowlist
end

"""
    authenticate_request(middleware::AuthMiddleware, authorization_header::Union{String,Nothing}) -> AuthResult

Authenticate an HTTP request using the auth middleware.

# Arguments
- `middleware::AuthMiddleware`: The authentication middleware
- `authorization_header::Union{String,Nothing}`: The Authorization header value

# Returns
`AuthResult` indicating success with user info, or failure with error details.
"""
function authenticate_request(
    middleware::AuthMiddleware,
    authorization_header::Union{String,Nothing}
)
    # Skip if auth disabled
    if !middleware.enabled
        return AuthResult(AuthenticatedUser(
            subject = "anonymous",
            provider = "none",
            username = "anonymous"
        ))
    end

    # Check for Authorization header
    if isnothing(authorization_header) || isempty(authorization_header)
        return AuthResult("Missing Authorization header", :missing_token)
    end

    # Extract Bearer token
    token = extract_bearer_token(authorization_header)
    if isnothing(token)
        return AuthResult("Invalid Authorization header format. Expected: Bearer <token>", :invalid_format)
    end

    # Validate the token
    result = validate_token(middleware.validator, token, middleware.config)
    if !result.success
        return result
    end

    # Check allowlist if configured
    if !isnothing(middleware.allowlist)
        if !check_allowlist(result.user, middleware.allowlist;
                            case_insensitive = middleware.case_insensitive_allowlist)
            return AuthResult("User not in allowlist", :forbidden)
        end
    end

    return result
end

# Include sub-modules
include("token.jl")
include("middleware.jl")
include("metadata.jl")
include("providers/github.jl")
