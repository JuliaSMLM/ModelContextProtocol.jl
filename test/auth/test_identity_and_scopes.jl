# Who a caller is, and what happens to scopes no token check enforces: start! warns
# about tools that declare required_scopes on an HTTP transport that checks no
# token; a legacy task belongs to a token's provider and subject together; and
# OAuthConfig(require_subject = true) refuses a token that names no subject.

@testset "Who a caller is, and the scopes nothing checks" begin

    init_2025 = """{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"""

    @testset "start! warns about required_scopes that no token check enforces" begin
        scoped = MCPTool(name = "scoped", description = "d", parameters = ToolParameter[],
                         handler = args -> TextContent(text = "ran"), required_scopes = ["admin"])
        plain = MCPTool(name = "plain", description = "d", parameters = ToolParameter[],
                        handler = args -> TextContent(text = "ran"))
        warnings(transport, tools) = begin
            server = mcp_server(name = "scopes", version = "0.0.1", tools = tools)
            server.transport = transport
            logs, _ = Test.collect_test_logs() do
                ModelContextProtocol.warn_unenforced_scopes(server)
            end
            logs
        end

        # no auth at all: the scopes are not checked
        logs = warnings(HttpTransport(port = 18941), [scoped, plain])
        @test length(logs) == 1
        @test logs[1].level == Logging.Warn
        @test occursin("not checked", logs[1].message)
        @test logs[1].kwargs[:tools] == "scoped"

        # auth switched off: the anonymous user holds no scopes, the tool is refused
        logs = warnings(HttpTransport(port = 18941, auth = disable_auth()), [scoped, plain])
        @test length(logs) == 1
        @test occursin("refused", logs[1].message)
        @test logs[1].kwargs[:tools] == "scoped"

        # nothing to say: a token check is on, no tool declares scopes, or stdio
        @test isempty(warnings(HttpTransport(port = 18941, auth = create_simple_auth(Dict("k" => "u"))), [scoped]))
        @test isempty(warnings(HttpTransport(port = 18941), [plain]))
        @test isempty(warnings(StdioTransport(input = IOBuffer(), output = IOBuffer()), [scoped]))
    end

    @testset "a legacy task belongs to a provider and a subject, not to a subject alone" begin
        slow = MCPTool(name = "slow", description = "d", parameters = ToolParameter[],
                       handler = args -> TextContent(text = "the owner's result"), task_support = :optional)
        make = """{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"slow","arguments":{},"task":{"ttl":60000}}}"""
        user(subject, provider) = ModelContextProtocol.AuthenticatedUser(subject = subject, provider = provider)
        # A task made by `owner`, then asked for by `asker`
        function ask(owner, asker, method)
            server = mcp_server(name = "owner", version = "0.0.1", tools = [slow])
            server.transport = StdioTransport(input = IOBuffer(), output = IOBuffer())
            state = ServerState()
            process_message(server, state, init_2025)
            created = JSON3.read(codeunits(process_message(server, state, make; authenticated_user = owner)))
            tid = String(created.result.task.taskId)
            deadline = time() + 10
            while time() < deadline
                record = get_task(server.tasks, tid, ModelContextProtocol.principal_identity(owner))
                record !== nothing && task_is_terminal(record) && break
                sleep(0.05)
            end
            JSON3.read(codeunits(process_message(server, state,
                """{"jsonrpc":"2.0","id":4,"method":"$method","params":{"taskId":"$tid"}}""";
                authenticated_user = asker)))
        end

        site_a = user("1001", "https://login.site-a.example")
        same_subject_elsewhere = user("1001", "https://login.site-b.example")
        other_subject = user("2002", "https://login.site-a.example")

        @test ask(site_a, site_a, "tasks/result").result.content[1].text == "the owner's result"
        for method in ("tasks/get", "tasks/result", "tasks/cancel")
            @test ask(site_a, same_subject_elsewhere, method).error.code == -32602
            @test ask(site_a, other_subject, method).error.code == -32602
        end
        listed = ask(site_a, same_subject_elsewhere, "tasks/list")
        @test isempty(listed.result.tasks)
    end

    @testset "OAuthConfig(require_subject = true) refuses a token that names no subject" begin
        b64(x) = replace(base64encode(x), "+" => "-", "/" => "_", "=" => "")
        jwt(claims) = join((b64("""{"alg":"RS256","typ":"JWT"}"""), b64(JSON3.write(claims)), "sig"), ".")
        expires = round(Int, time()) + 3600
        claims(extra...) = Dict{String,Any}("iss" => "https://login.site-a.example", "aud" => "srv",
                                            "exp" => expires, extra...)
        validator = JWTValidator(insecure_skip_signature_verification = true)
        lenient = ModelContextProtocol.OAuthConfig(issuer = "https://login.site-a.example", audience = "srv")
        strict = ModelContextProtocol.OAuthConfig(issuer = "https://login.site-a.example", audience = "srv",
                                                  require_subject = true)
        @test lenient.require_subject == false
        # The five-field positional form of 0.7.1 still builds, with the default
        @test ModelContextProtocol.OAuthConfig("i", "a", String[], nothing, nothing).require_subject == false

        named = jwt(claims("sub" => "1001"))
        for token in (jwt(claims("client_id" => "job-a")), jwt(claims("sub" => "")))
            # Default: accepted as before, under the subject every such token shares
            ModelContextProtocol.NO_SUBJECT_WARNED[] = false
            logs, accepted = Test.collect_test_logs() do
                ModelContextProtocol.validate_token(validator, token, lenient)
            end
            @test accepted.success
            @test accepted.user.subject == "unknown"
            @test length(logs) == 1 && logs[1].level == Logging.Warn
            @test occursin("require_subject", logs[1].message)
            # ...and the warning is written once per process
            logs, _ = Test.collect_test_logs() do
                ModelContextProtocol.validate_token(validator, token, lenient)
            end
            @test isempty(logs)

            refused = ModelContextProtocol.validate_token(validator, token, strict)
            @test !refused.success
            @test refused.error_code == :invalid_token
            @test refused.error == "Token has no subject"
        end
        # The subject comes back as a String or nothing, and nothing wider
        @test (@inferred Union{String,Nothing} ModelContextProtocol.token_subject("1001", strict)) == "1001"
        @test (@inferred Union{String,Nothing} ModelContextProtocol.token_subject(nothing, strict)) === nothing
        # A token that names its subject passes both
        @test ModelContextProtocol.validate_token(validator, named, lenient).user.subject == "1001"
        @test ModelContextProtocol.validate_token(validator, named, strict).user.subject == "1001"
    end
end
