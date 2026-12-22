# src/auth/providers/github.jl
# GitHub OAuth provider for MCP authentication

using Dates: DateTime, now, UTC, Second

"""
    GITHUB_API_URL

Base URL for GitHub API.
"""
const GITHUB_API_URL::String = "https://api.github.com"

"""
    GitHubOAuthValidator(; cache_ttl_seconds::Int=300, client_id=nothing,
                         client_secret=nothing, api_url::String=GITHUB_API_URL)

Token validator for GitHub OAuth access tokens. Asks GitHub's API whose token it is.

!!! warning "Give it the application's credentials"
    Without `client_id` and `client_secret`, a token issued to ANY GitHub application is
    accepted: the operator of another site where one of your users signed in with GitHub
    holds a token this server takes for that user. With them, GitHub is asked whether the
    token was issued to your application, and others are refused.

# Fields
- `cache_ttl_seconds::Int`: How long to cache user info (default: 5 minutes)
- `user_cache::Dict{String,Tuple{AuthenticatedUser,DateTime}}`: Cache of validated tokens
- `cache_lock::ReentrantLock`: Lock for thread-safe cache access
- `client_id::Union{String,Nothing}`: Client id of the GitHub application your clients
  sign in to
- `client_secret::Union{String,Nothing}`: Its client secret
- `api_url::String`: The API's base address (another one for GitHub Enterprise Server)
"""
struct GitHubOAuthValidator <: TokenValidator
    cache_ttl_seconds::Int
    user_cache::Dict{String,Tuple{AuthenticatedUser,DateTime}}
    cache_lock::ReentrantLock
    client_id::Union{String,Nothing}
    client_secret::Union{String,Nothing}
    api_url::String
end

function GitHubOAuthValidator(; cache_ttl_seconds::Int=300,
                              client_id::Union{String,Nothing}=nothing,
                              client_secret::Union{String,Nothing}=nothing,
                              api_url::String=GITHUB_API_URL)
    # Half a pair would silently fall back to accepting every application's tokens
    given = (client_id, client_secret)
    (all(isnothing, given) || !any(x -> x === nothing || isempty(x), given)) || throw(ArgumentError(
        "client_id and client_secret must be given together, and neither may be empty"))
    GitHubOAuthValidator(
        cache_ttl_seconds,
        Dict{String,Tuple{AuthenticatedUser,DateTime}}(),
        ReentrantLock(),
        client_id,
        client_secret,
        api_url
    )
end

function Base.show(io::IO, v::GitHubOAuthValidator)
    cached = lock(v.cache_lock) do
        length(v.user_cache)
    end
    print(io, "GitHubOAuthValidator(ttl=", v.cache_ttl_seconds, "s, cached=", cached, ")")
end

"""
    github_request(validator, method, path, authorization, body="") -> Union{HTTP.Response,Nothing}

Ask GitHub's API. Returns `nothing` when it gave no answer about the token: it could not be
asked, a rate limit was reached (a 403 with no requests left, or with `Retry-After`), or
it refused the call itself (422).
"""
function github_request(validator::GitHubOAuthValidator, method::String, path::String,
                        authorization::String, body="")
    response = identity_request(method, validator.api_url * path, [
        "Authorization" => authorization,
        "Accept" => "application/vnd.github+json",
        "X-GitHub-Api-Version" => "2022-11-28"
    ], body)
    if response !== nothing && (response.status == 422 || response.status == 403 &&
       (HTTP.header(response, "X-RateLimit-Remaining", "") == "0" || HTTP.hasheader(response, "Retry-After")))
        identity_warning_due() &&
            @warn "GitHub refused to answer (its rate limit, or a call it would not process); requests cannot be authenticated" status=response.status
        return nothing
    end
    response
end

github_object(response::HTTP.Response) = try
    read_json(String(response.body), Dict{String,Any})
catch
    nothing
end

"""
    fetch_github_user(validator::GitHubOAuthValidator, token::String)
        -> Union{AbstractDict,Nothing,Missing,Symbol}

Fetch the user a token belongs to, from the check of the application's own tokens when
the validator has the application's credentials.

# Returns
- `Union{AbstractDict,Nothing,Missing,Symbol}`: The user's fields; `nothing` when GitHub
  refuses the token (or it was issued to another application); `:refused` when it refuses
  the application's own credentials; `missing` for any other answer, or none: GitHub has
  several limits, and says nothing about the token when one is reached
"""
function fetch_github_user(validator::GitHubOAuthValidator, token::String)
    response = if validator.client_id === nothing
        github_request(validator, "GET", "/user", "Bearer $token")
    else
        github_request(validator, "POST", "/applications/$(HTTP.URIs.escapeuri(validator.client_id))/token",
                       "Basic " * base64encode("$(validator.client_id):$(validator.client_secret)"),
                       JSON3.write(Dict("access_token" => token)))
    end
    response === nothing && return missing
    if response.status == 401 && validator.client_id !== nothing
        identity_warning_due() &&
            @warn "GitHub refused this server's client_id and client_secret; requests cannot be authenticated"
        return :refused
    end
    response.status == (validator.client_id === nothing ? 401 : 404) && return nothing
    if response.status != 200
        identity_warning_due() &&
            @warn "GitHub gave no answer about a token; requests cannot be authenticated" status=response.status
        return missing
    end
    data = github_object(response)
    data === nothing && return missing  # an answer that cannot be read
    validator.client_id === nothing && return data
    app = get(data, "app", nothing)
    issued_to = app isa AbstractDict ? get(app, "client_id", nothing) : nothing
    issued_to === nothing || issued_to == validator.client_id || return nothing
    user = get(data, "user", nothing)
    user isa AbstractDict ? Dict{String,Any}(String(k) => v for (k, v) in pairs(user)) : nothing
end

"""
    check_github_org_membership(validator::GitHubOAuthValidator, token::String, org::String)
        -> Union{Bool,Missing}

Check if the token's user is an active member of the GitHub organization; `missing` when
GitHub could not be asked.
"""
function check_github_org_membership(validator::GitHubOAuthValidator, token::String, org::String)
    response = github_request(validator, "GET", "/user/memberships/orgs/$org", "Bearer $token")
    response === nothing && return missing
    # 404 = not a member, 403 = org not found or no permission
    response.status == 200 || return false
    # A 200 can still be a *pending* invitation; only "active" membership grants access.
    membership = github_object(response)
    membership !== nothing && get(membership, "state", "") == "active"
end

"""
    validate_token(validator::GitHubOAuthValidator, token::AbstractString, config::OAuthConfig) -> AuthResult

Validate a GitHub OAuth access token by calling GitHub's API.
"""
function validate_token(validator::GitHubOAuthValidator, token::AbstractString, config::OAuthConfig)
    token_str = String(token)

    # Check cache first (thread-safe)
    cached_result = lock(validator.cache_lock) do
        if haskey(validator.user_cache, token_str)
            user, cached_at = validator.user_cache[token_str]
            if now(UTC) - cached_at < Second(validator.cache_ttl_seconds)
                return AuthResult(user)
            else
                delete!(validator.user_cache, token_str)
            end
        end
        return nothing
    end

    if !isnothing(cached_result)
        return cached_result
    end

    # Fetch user from GitHub
    user_data = fetch_github_user(validator, token_str)

    if ismissing(user_data)
        return AuthResult("GitHub could not be asked about the token", :unavailable)
    elseif user_data === :refused
        return AuthResult("GitHub refused this server's application credentials", :configuration_error)
    elseif isnothing(user_data)
        return AuthResult("Invalid GitHub token", :invalid_token)
    end

    # Extract username
    username = get(user_data, "login", nothing)
    if isnothing(username)
        return AuthResult("GitHub user has no login", :invalid_token)
    end

    # Build authenticated user
    user = AuthenticatedUser(
        subject = string(get(user_data, "id", username)),
        provider = "github",
        username = username,
        scopes = String[],  # GitHub doesn't expose scopes in /user response
        claims = Dict{String,Any}(
            "login" => username,
            "id" => get(user_data, "id", nothing),
            "name" => get(user_data, "name", nothing),
            "email" => get(user_data, "email", nothing),
            "avatar_url" => get(user_data, "avatar_url", nothing),
            "html_url" => get(user_data, "html_url", nothing)
        )
    )

    # Cache the result (thread-safe)
    lock(validator.cache_lock) do
        # Tokens that are not used again leave the cache too
        expired(entry) = now(UTC) - entry[2] >= Second(validator.cache_ttl_seconds)
        filter!(((_, entry),) -> !expired(entry), validator.user_cache)
        validator.user_cache[token_str] = (user, now(UTC))
    end

    return AuthResult(user)
end

"""
    create_github_auth(; allowed_users::Union{Vector{String},Set{String}}=String[],
                        required_org::Union{String,Nothing}=nothing,
                        cache_ttl_seconds::Int=300,
                        client_id=nothing, client_secret=nothing) -> AuthMiddleware

Create an authentication middleware configured for GitHub OAuth.

# Arguments
- `allowed_users`: List of GitHub usernames allowed to access the server
- `required_org`: Optionally require membership in a GitHub organization
- `cache_ttl_seconds`: How long to cache validated tokens (default: 5 minutes)
- `client_id`, `client_secret`: The credentials of the GitHub application your clients
  sign in to. With them, only tokens issued to that application are accepted; without
  them, a token issued to any GitHub application is (see [`GitHubOAuthValidator`](@ref)),
  and a warning says so

# Returns
`AuthMiddleware` configured for GitHub OAuth validation.

# Example
```julia
# Allow specific users, signed in to your own GitHub application
auth = create_github_auth(
    allowed_users = ["user1", "user2", "user3"],
    client_id = ENV["GITHUB_CLIENT_ID"],
    client_secret = ENV["GITHUB_CLIENT_SECRET"]
)

# Require organization membership
auth = create_github_auth(
    required_org = "JuliaSMLM"
)

# Both user allowlist and org requirement
auth = create_github_auth(
    allowed_users = ["user1", "user2"],
    required_org = "LidkeLab"
)
```
"""
function create_github_auth(;
    allowed_users::Union{Vector{String},Set{String}} = String[],
    required_org::Union{String,Nothing} = nothing,
    cache_ttl_seconds::Int = 300,
    case_insensitive_allowlist::Bool = true,
    client_id::Union{String,Nothing} = nothing,
    client_secret::Union{String,Nothing} = nothing
)
    client_id === nothing && client_secret === nothing &&
        @warn "GitHub sign-in accepts a token issued to any GitHub application. Pass client_id and client_secret to accept only your own application's tokens"

    # Convert to Set if needed
    allowlist = if allowed_users isa Set
        allowed_users
    elseif isempty(allowed_users)
        nothing  # No allowlist = allow all authenticated users
    else
        Set(allowed_users)
    end

    validator = GitHubOAuthValidatorWithOrg(
        base_validator = GitHubOAuthValidator(; cache_ttl_seconds, client_id, client_secret),
        required_org = required_org
    )

    config = OAuthConfig(
        issuer = "https://github.com",
        audience = "github"
    )

    return AuthMiddleware(
        config = config,
        validator = validator,
        allowlist = allowlist,
        case_insensitive_allowlist = case_insensitive_allowlist,
        enabled = true
    )
end

"""
    GitHubOAuthValidatorWithOrg <: TokenValidator

Wrapper validator that adds organization membership checking.

# Fields
- `base_validator::GitHubOAuthValidator`: The underlying GitHub token validator
- `required_org::Union{String,Nothing}`: Required organization membership
"""
struct GitHubOAuthValidatorWithOrg <: TokenValidator
    base_validator::GitHubOAuthValidator
    required_org::Union{String,Nothing}
end

function GitHubOAuthValidatorWithOrg(; base_validator::GitHubOAuthValidator, required_org=nothing)
    GitHubOAuthValidatorWithOrg(base_validator, required_org)
end

function Base.show(io::IO, v::GitHubOAuthValidatorWithOrg)
    org_info = isnothing(v.required_org) ? "" : ", org=$(v.required_org)"
    print(io, "GitHubOAuthValidatorWithOrg(", v.base_validator, org_info, ")")
end

function validate_token(validator::GitHubOAuthValidatorWithOrg, token::AbstractString, config::OAuthConfig)
    # First validate the token with base validator
    result = validate_token(validator.base_validator, token, config)

    if !result.success
        return result
    end

    # Check org membership if required
    if !isnothing(validator.required_org)
        member = check_github_org_membership(validator.base_validator, String(token), validator.required_org)
        ismissing(member) &&
            return AuthResult("GitHub could not be asked about the organization", :unavailable)
        if !member
            return AuthResult(
                "User is not a member of required organization: $(validator.required_org)",
                :forbidden
            )
        end
    end

    return result
end

"""
    clear_cache!(validator::GitHubOAuthValidator)

Clear the token validation cache.
"""
function clear_cache!(validator::GitHubOAuthValidator)
    lock(validator.cache_lock) do
        empty!(validator.user_cache)
    end
end

function clear_cache!(validator::GitHubOAuthValidatorWithOrg)
    clear_cache!(validator.base_validator)
end
