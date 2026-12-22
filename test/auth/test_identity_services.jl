# Who gets in, and what happens when the service that knows does not answer.
# The services here are local stand-ins; nothing outside this computer is asked.
# No `using` here by convention: runtests.jl provides the imports.

using Sockets: Sockets

# Serve `answer(request)` on a free local port while `f(base_url)` runs
function with_service(f, answer)
    port, listener = Sockets.listenany(Sockets.localhost, rand(20000:40000))
    Base.close(listener)
    server = HTTP.serve!(answer, "127.0.0.1", Int(port))
    try
        f("http://127.0.0.1:$(Int(port))")
    finally
        HTTP.forceclose(server)
    end
end

@testset "A display name does not satisfy the allowlist" begin
    b64(s) = replace(base64encode(s), "+" => "-", "/" => "_", "=" => "")
    token(claims) = b64("""{"alg":"RS256"}""") * "." * b64(JSON3.write(merge(Dict{String,Any}(
        "iss" => "https://issuer.example", "aud" => "my-mcp",
        "exp" => round(Int, datetime2unix(now(UTC))) + 3600), claims))) * ".sig"
    auth = create_auth_middleware(OAuthConfig(issuer = "https://issuer.example", audience = "my-mcp");
        validator = JWTValidator(insecure_skip_signature_verification = true),
        allowlist = Set(["alice", "subject-7"]))
    enter(claims) = authenticate_request(auth, "Bearer " * token(claims))

    named = enter(Dict("sub" => "attacker", "name" => "alice"))
    @test !named.success
    @test named.error_code === :forbidden
    @test enter(Dict("sub" => "u", "preferred_username" => "alice")).success
    @test enter(Dict("sub" => "subject-7", "name" => "Someone Else")).success
    # A login beats the display name, as before
    @test !enter(Dict("sub" => "u", "preferred_username" => "mallory", "name" => "alice")).success

    # Without an allowlist the display name is still what a handler is given
    open_auth = create_auth_middleware(auth.config; validator = auth.validator)
    user = authenticate_request(open_auth, "Bearer " * token(Dict("sub" => "u", "name" => "Alice A."))).user
    @test user.username == "Alice A."
    @test user.username_is_display_name
end

@testset "GitHub: a token issued to another application" begin
    # Two applications hold a token of the same user
    issued_to = Dict("own-token" => "own-app", "other-token" => "other-app")
    asked = String[]
    limited = Ref(:no)
    answer = function (request)
        push!(asked, request.target)
        limited[] === :primary && return HTTP.Response(403, ["X-RateLimit-Remaining" => "0"], "{}")
        limited[] === :secondary && return HTTP.Response(403, ["Retry-After" => "30"], "{}")
        limited[] === :attempts && return HTTP.Response(403, """{"message":"Maximum number of login attempts exceeded"}""")
        limited[] === :unprocessed && return HTTP.Response(422, "{}")
        limited[] === :unreadable && return HTTP.Response(200, "<html>")
        limited[] === :other_app && return HTTP.Response(200, JSON3.write(Dict(
            "app" => Dict("client_id" => "other-app"), "user" => Dict("login" => "alice", "id" => 7))))
        user = Dict("login" => "alice", "id" => 7)
        if request.target == "/user"
            token = replace(HTTP.header(request, "Authorization"), "Bearer " => "")
            return haskey(issued_to, token) ? HTTP.Response(200, JSON3.write(user)) : HTTP.Response(401, "{}")
        elseif request.target == "/applications/own-app/token"
            HTTP.header(request, "Authorization") == "Basic " * base64encode("own-app:s3cret") ||
                return HTTP.Response(401, "{}")
            token = JSON3.read(String(request.body)).access_token
            return get(issued_to, token, "") == "own-app" ?
                HTTP.Response(200, JSON3.write(Dict("app" => Dict("client_id" => "own-app"), "user" => user))) :
                HTTP.Response(404, "{}")
        end
        HTTP.Response(404, "{}")
    end
    with_service(answer) do url
        config = OAuthConfig(issuer = "https://github.com", audience = "github")
        bound = GitHubOAuthValidator(client_id = "own-app", client_secret = "s3cret", api_url = url)
        ok = validate_token(bound, "own-token", config)
        @test ok.success
        @test ok.user.username == "alice"
        @test ok.user.subject == "7"
        other = validate_token(bound, "other-token", config)
        @test !other.success
        @test other.error_code === :invalid_token

        # Without the application's credentials, as before: any application's token
        unbound = GitHubOAuthValidator(api_url = url)
        @test validate_token(unbound, "other-token", config).success
        @test validate_token(unbound, "no-such-token", config).error_code === :invalid_token

        # An answer that is about another application's token is a refusal
        limited[] = :other_app
        fresh() = GitHubOAuthValidator(client_id = "own-app", client_secret = "s3cret", api_url = url)
        @test validate_token(fresh(), "own-token", config).error_code === :invalid_token
        # A limit, or an answer that cannot be read, says nothing about a token
        for reason in (:secondary, :attempts, :unprocessed, :unreadable, :primary)
            limited[] = reason
            @test validate_token(GitHubOAuthValidator(api_url = url), "own-token", config).error_code === :unavailable
            @test validate_token(fresh(), "own-token", config).error_code === :unavailable
        end
        member = ModelContextProtocol.GitHubOAuthValidatorWithOrg(base_validator = unbound, required_org = "Lab")
        @test validate_token(member, "other-token", config).error_code === :unavailable
    end
    @test !any(occursin("token=", target) for target in asked)

    @test_logs (:warn, r"any GitHub application") create_github_auth()
    @test_logs create_github_auth(client_id = "own-app", client_secret = "s3cret")
    @test_throws ArgumentError GitHubOAuthValidator(client_id = "own-app")
    @test_throws ArgumentError GitHubOAuthValidator(client_id = "own-app", client_secret = "")
    @test !occursin("s3cret", sprint(show, GitHubOAuthValidator(client_id = "own-app", client_secret = "s3cret")))
end

@testset "An identity service that stops answering" begin
    silent = Ref(true)
    released = Base.Event()
    answer = function (request)
        silent[] && wait(released)
        HTTP.Response(200, JSON3.write(Dict("active" => true, "iss" => "https://issuer.example",
                                            "aud" => "my-mcp", "sub" => "u1")))
    end
    with_service(answer) do url
        config = OAuthConfig(issuer = "https://issuer.example", audience = "my-mcp",
                             introspection_endpoint = url)
        validator = IntrospectionValidator(client_id = "rs", client_secret = "s3cret")
        try
            # More calls than there are connections for them
            calls = [@async validate_token(validator, "token-$i", config) for i in 1:80]
            # A tool's own web request in the same process is not held up
            sleep(1.0)
            other = @async HTTP.get(url * "/other"; readtimeout = 2, retry = false)
            @test timedwait(() -> all(istaskdone, calls), 45.0; pollint = 0.1) === :ok
            if all(istaskdone, calls)
                @test all(r -> !r.success && r.error_code === :unavailable, fetch.(calls))
            end
            @test timedwait(() -> istaskdone(other), 10.0) === :ok

            # And once it answers again, users get in
            silent[] = false
            again = @async validate_token(validator, "good", config)
            @test timedwait(() -> istaskdone(again), 10.0) === :ok
            istaskdone(again) && @test fetch(again).success
        finally
            silent[] = false
            notify(released)
        end
    end

    @testset "the signing keys cannot be read" begin
        b64(s) = replace(base64encode(s), "+" => "-", "/" => "_", "=" => "")
        token(kid) = b64("""{"alg":"RS256","kid":"$kid"}""") * "." * b64("{}") * "." * b64("sig")
        config = OAuthConfig(issuer = "https://issuer.example", audience = "my-mcp")
        up = Ref(false)
        keys = read(joinpath(@__DIR__, "fixtures", "jwks_test.json"), String)
        with_service(_ -> up[] ? HTTP.Response(200, keys) : HTTP.Response(503, "")) do url
            validator = JWKSValidator(url * "/jwks.json"; allow_insecure_http = true)
            for _ in 1:2   # the download, and the wait before the next
                @test validate_token(validator, token("test-key-1"), config).error_code === :unavailable
            end
            # Back up: the keys are read soon, not after the refresh interval (300 s)
            up[] = true
            validator.last_refresh_attempt -= ModelContextProtocol.JWKS_RETRY_SECONDS
            @test validate_token(validator, token("test-key-1"), config).error_code === :invalid_token
            @test !isempty(validator.keyset.keys)
            # With the key set in hand, a key it lacks makes the token invalid
            @test validate_token(validator, token("no-such-key"), config).error_code === :invalid_token
        end
    end

    @testset "requests that come during the first download of the keys" begin
        b64(s) = replace(base64encode(s), "+" => "-", "/" => "_", "=" => "")
        token = b64("""{"alg":"RS256","kid":"test-key-1"}""") * "." * b64("{}") * "." * b64("sig")
        config = OAuthConfig(issuer = "https://issuer.example", audience = "my-mcp")
        keys = read(joinpath(@__DIR__, "fixtures", "jwks_test.json"), String)
        downloads = Threads.Atomic{Int}(0)
        with_service(_ -> (Threads.atomic_add!(downloads, 1); sleep(1.0); HTTP.Response(200, keys))) do url
            validator = JWKSValidator(url * "/jwks.json"; allow_insecure_http = true)
            answers = asyncmap(_ -> validate_token(validator, token, config).error, 1:4; ntasks = 4)
            @test all(==("Invalid token signature"), answers)   # each was judged with the key
            @test downloads[] == 1
        end
    end

    @testset "the server's own credentials are refused" begin
        with_service(_ -> HTTP.Response(401, "{}")) do url
            config = OAuthConfig(issuer = "https://github.com", audience = "github",
                                 introspection_endpoint = url * "/introspect")
            for validator in (GitHubOAuthValidator(client_id = "a", client_secret = "wrong", api_url = url),
                              IntrospectionValidator(client_id = "a", client_secret = "wrong"))
                ModelContextProtocol.IDENTITY_WARNED_AT[] = 0.0
                result = Ref{Any}(nothing)
                @test_logs (:warn, r"client_id") match_mode = :any begin
                    result[] = validate_token(validator, "good", config)
                end
                @test result[].error_code in (:configuration_error, :introspection_error)
            end
        end
    end

    @testset "the client is not told its token is bad" begin
        config = OAuthConfig(issuer = "https://issuer.example", audience = "my-mcp",
                             introspection_endpoint = "http://127.0.0.1:1/none")
        ModelContextProtocol.IDENTITY_WARNED_AT[] = 0.0
        result = @test_logs (:warn, r"identity service") validate_token(IntrospectionValidator(), "secret-token", config)
        @test result.error_code === :unavailable
        status, body, headers = auth_error_response(result.error_code, result.error)
        @test status == 503
        @test !haskey(headers, "WWW-Authenticate")
        @test haskey(headers, "Retry-After")
        @test !occursin("invalid_token", body)
        with_service(_ -> HTTP.Response(200, "not json")) do url
            bad = OAuthConfig(issuer = "", audience = "", introspection_endpoint = url)
            @test validate_token(IntrospectionValidator(), "t", bad).error_code === :introspection_error
        end
        # The log names the service and never the token
        log = IOBuffer()
        ModelContextProtocol.IDENTITY_WARNED_AT[] = 0.0
        with_logger(ConsoleLogger(log)) do
            validate_token(IntrospectionValidator(), "secret-token", config)
            validate_token(IntrospectionValidator(), "secret-token", config)
        end
        written = String(take!(log))
        @test count("identity service", written) == 1   # not one line for each request
        @test !occursin("secret-token", written)
    end
end
