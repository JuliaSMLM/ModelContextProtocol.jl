# test/e2e/test_wire_conformance.jl
#
# Wire-format conformance against a REAL server subprocess (the fixture in
# fixtures/wire_demo_server.jl), over both transports. In-process handler tests
# can't see what a client actually receives — serialized bodies and HTTP
# headers — so spec-shape regressions (e.g. ResourceLink once emitting
# non-spec {"type":"link","href":...}, or prompts/get leaking raw struct
# fields) only show up here. Gated by RUN_E2E like the other e2e tests; no
# `using` here by convention (runtests.jl provides Test, ModelContextProtocol,
# JSON3, HTTP, Base64).

const _WIRE_FIXTURE = joinpath(_E2E_REPO, "test", "e2e", "fixtures", "wire_demo_server.jl")

const _WIRE_REQUESTS = [
    """{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"wire-e2e","version":"1.0"}},"id":1}""",
    """{"jsonrpc":"2.0","method":"tools/list","params":{},"id":2}""",
    """{"jsonrpc":"2.0","method":"tools/call","params":{"name":"analyze_image","arguments":{"dataset":"run42"}},"id":3}""",
    """{"jsonrpc":"2.0","method":"tools/call","params":{"name":"get_stats","arguments":{}},"id":4}""",
    """{"jsonrpc":"2.0","method":"prompts/get","params":{"name":"media_demo"},"id":5}""",
    """{"jsonrpc":"2.0","method":"resources/list","params":{},"id":6}""",
    """{"jsonrpc":"2.0","method":"resources/read","params":{"uri":"demo://logo"},"id":7}""",
    """{"jsonrpc":"2.0","method":"resources/read","params":{"uri":"demo://readme"},"id":8}""",
    """{"jsonrpc":"2.0","method":"resources/templates/list","params":{},"id":9}""",
    """{"jsonrpc":"2.0","method":"resources/read","params":{"uri":"demo://artifact/ab12"},"id":10}""",
]

# Shared assertions on the ten responses (Dict id => parsed JSON3 object),
# used by both the stdio and HTTP passes.
function _wire_assert(resp)
    # 1: initialize — negotiated version + serverInfo.description
    @test resp[1].result.protocolVersion == "2025-06-18"
    @test resp[1].result.serverInfo.description == "Wire conformance demo server"

    # 2: tools/list — generated schema declares 2020-12; _meta and outputSchema emitted
    tools = Dict(String(t.name) => t for t in resp[2].result.tools)
    @test tools["analyze_image"].inputSchema["\$schema"] == "https://json-schema.org/draft/2020-12/schema"
    @test tools["analyze_image"]._meta["lab/origin"] == "wire-demo"
    @test tools["get_stats"].outputSchema["type"] == "object"
    # this session negotiated 2025-06-18, so tasks metadata must be withheld
    @test !haskey(tools["count_slow"], :execution)
    @test !haskey(resp[1].result.capabilities, :tasks)

    # 3: multi-content call — spec audio + resource_link shapes
    content = resp[3].result.content
    @test [String(c.type) for c in content] == ["text", "audio", "resource_link"]
    @test content[2].mimeType == "audio/wav"
    @test content[2].data == base64encode(UInt8[0x52, 0x49, 0x46, 0x46])
    @test content[3].uri == "file:///results/run42/overlay.png"
    @test content[3].name == "overlay.png"
    @test content[3].size == 123456
    @test !haskey(content[3], :href)             # the old non-spec key
    @test resp[3].result.isError == false        # spec key, not is_error
    @test !haskey(resp[3].result, :is_error)

    # 4: structured output — structuredContent + result _meta
    @test resp[4].result.structuredContent.count == 42
    @test resp[4].result._meta.trace == "abc123"

    # 5: prompts/get — works WITHOUT arguments; media in spec wire format
    msgs = resp[5].result.messages
    @test [String(m.role) for m in msgs] == ["user", "user", "user", "user"]
    @test [String(m.content.type) for m in msgs] == ["text", "image", "audio", "resource_link"]
    for m in msgs
        @test !haskey(m.content, :mime_type)     # no raw Julia field names on the wire
    end
    @test msgs[3].content.mimeType == "audio/wav"
    @test msgs[3].content.data == base64encode(UInt8[0x52, 0x49, 0x46, 0x46])
    @test msgs[4].content.uri == "file:///d/raw.tif"

    # 6: resources/list — _meta emitted
    @test resp[6].result.resources[1]._meta["lab/resource"] == 1

    # 7: binary resource served as base64 blob contents (BlobResourceContents return)
    blob_c = resp[7].result.contents[1]
    @test blob_c.uri == "demo://logo"
    @test blob_c.blob == base64encode(UInt8[0x89, 0x50, 0x4E, 0x47])
    @test blob_c.mimeType == "image/png"
    @test !haskey(blob_c, :text)

    # 8: String provider data is the text verbatim (not JSON-quoted)
    @test resp[8].result.contents[1].text == "plain, not JSON-quoted"
    @test resp[8].result.contents[1].mimeType == "text/plain"

    # 9: resources/templates/list — spec wire keys
    t = only(resp[9].result.resourceTemplates)
    @test t.uriTemplate == "demo://artifact/{id}"
    @test t.name == "artifact"
    @test t.mimeType == "image/png"

    # 10: templated read — provider received the uri + extracted {id}
    art = resp[10].result.contents[1]
    @test art.uri == "demo://artifact/ab12"
    @test art.blob == base64encode(vcat(UInt8[0x89, 0x50, 0x4E, 0x47], Vector{UInt8}("ab12")))
    @test art.mimeType == "image/png"
end

@testset "E2E wire conformance (real subprocesses)" begin

    @testset "stdio" begin
        @test isfile(_WIRE_FIXTURE)
        out = read(pipeline(`$(_E2E_JULIA) --project=$(_E2E_REPO) $(_WIRE_FIXTURE)`;
                            stdin = IOBuffer(join(_WIRE_REQUESTS, "\n") * "\n"),
                            stderr = devnull), String)
        resp = Dict{Int,Any}()
        for line in split(out, '\n')
            startswith(line, "{") || continue
            msg = JSON3.read(line)
            haskey(msg, :id) && (resp[msg.id] = msg)
        end
        @test length(resp) == 10
        length(resp) == 10 && _wire_assert(resp)
    end

    @testset "stdio modern era (2026-07-28)" begin
        # Modern-era requests are stateless: no initialize is sent at all. Each
        # request carries its protocol fields in _meta, results carry the modern
        # envelope (resultType + serverInfo), and server/discover works up front.
        mmeta = """{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/clientInfo":{"name":"modern-e2e","version":"1"}}"""
        reqs = [
            """{"jsonrpc":"2.0","method":"server/discover","params":{"_meta":$mmeta},"id":1}""",
            """{"jsonrpc":"2.0","method":"tools/list","params":{"_meta":$mmeta},"id":2}""",
            """{"jsonrpc":"2.0","method":"tools/call","params":{"name":"get_stats","arguments":{},"_meta":$mmeta},"id":3}""",
            """{"jsonrpc":"2.0","method":"ping","params":{"_meta":$mmeta},"id":4}""",
            """{"jsonrpc":"2.0","method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"1999-01-01","io.modelcontextprotocol/clientCapabilities":{}}},"id":5}""",
        ]
        out = read(pipeline(`$(_E2E_JULIA) --project=$(_E2E_REPO) $(_WIRE_FIXTURE)`;
                            stdin = IOBuffer(join(reqs, "\n") * "\n"),
                            stderr = devnull), String)
        resp = Dict{Int,Any}()
        for line in split(out, '\n')
            startswith(line, "{") || continue
            msg = JSON3.read(line)
            haskey(msg, :id) && (resp[msg.id] = msg)
        end
        @test length(resp) == 5

        # server/discover: versions of both eras, caching hints, envelope
        d = resp[1].result
        @test d.resultType == "complete"
        @test "2026-07-28" in d.supportedVersions
        @test "2025-11-25" in d.supportedVersions
        @test d.ttlMs >= 0
        @test d.cacheScope in ("public", "private")
        @test d._meta[Symbol("io.modelcontextprotocol/serverInfo")][:name] == "wire-demo"

        # Shared handlers wear the modern envelope
        @test resp[2].result.resultType == "complete"
        @test any(t -> t.name == "get_stats", resp[2].result.tools)
        @test resp[3].result.resultType == "complete"
        @test resp[3].result.structuredContent.count == 42
        # The envelope MERGES into an existing result _meta rather than replacing it
        @test resp[3].result._meta.trace == "abc123"
        @test haskey(resp[3].result._meta, Symbol("io.modelcontextprotocol/serverInfo"))

        # ping is removed from the modern era
        @test resp[4].error.code == -32601

        # Unsupported version -> -32022 with supported/requested
        @test resp[5].error.code == -32022
        @test resp[5].error.data.requested == "1999-01-01"
        @test "2026-07-28" in resp[5].error.data.supported
    end

    @testset "stdio logging/setLevel takes effect live" begin
        # setLevel "debug" must actually enable the request-lifecycle @debug lines on a
        # REAL server (the global-logger LogState caches min_enabled_level at install
        # time — an in-process field mutation can pass unit tests while doing nothing
        # live, which is exactly what happened the first time)
        reqs = [
            """{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"lvl","version":"1"}},"id":1}""",
            """{"jsonrpc":"2.0","method":"logging/setLevel","params":{"level":"debug"},"id":2}""",
            """{"jsonrpc":"2.0","method":"ping","id":3}""",
            """{"jsonrpc":"2.0","method":"logging/setLevel","params":{"level":"bogus"},"id":4}""",
        ]
        errbuf = IOBuffer()
        out = read(pipeline(`$(_E2E_JULIA) --project=$(_E2E_REPO) $(_WIRE_FIXTURE)`;
                            stdin = IOBuffer(join(reqs, "\n") * "\n"),
                            stderr = errbuf), String)
        resp = Dict{Int,Any}()
        notifications = Any[]
        for line in split(out, '\n')
            startswith(line, "{") || continue
            msg = JSON3.read(line)
            if haskey(msg, :id)
                resp[msg.id] = msg
            elseif haskey(msg, :method)
                push!(notifications, msg)
            end
        end
        @test haskey(resp[2], :result)                       # setLevel accepted
        @test resp[4].error.code == -32602                   # invalid level rejected
        # Once the client has initialized, log records are DELIVERED TO THE CLIENT as
        # notifications/message on stdout (interleaved with responses per stdio spec) —
        # not printed to stderr. The lifecycle @debug lines enabled by setLevel must
        # therefore show up as real wire notifications.
        lifecycle = filter(n -> n.method == "notifications/message" &&
                                occursin("request completed", JSON3.write(n)), notifications)
        @test !isempty(lifecycle)
        @test !occursin("request completed", String(take!(errbuf)))  # no longer on stderr
    end

    @testset "stdio modern per-request logLevel (2026-07-28)" begin
        # A pure modern stateless session (NO initialize ever): the per-request
        # io.modelcontextprotocol/logLevel opt-in is the only path to log delivery
        # — it must work without the legacy transport-activation handshake, filter
        # by RFC-5424 severity, and stay silent for requests that did not opt in.
        mmeta(extra = "") = """{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}$(extra)}"""
        lvlmeta(l) = mmeta(",\"io.modelcontextprotocol/logLevel\":\"$(l)\"")
        run_stdio(reqs) = begin
            out = read(pipeline(`$(_E2E_JULIA) --project=$(_E2E_REPO) $(_WIRE_FIXTURE)`;
                                stdin = IOBuffer(join(reqs, "\n") * "\n"),
                                stderr = devnull), String)
            resp = Dict{Int,Any}()
            notifications = Any[]
            for line in split(out, '\n')
                startswith(line, "{") || continue
                msg = JSON3.read(line)
                if haskey(msg, :id)
                    resp[msg.id] = msg
                elseif haskey(msg, :method)
                    push!(notifications, msg)
                end
            end
            (resp, notifications)
        end

        # Run 1 — severity filter + no-opt-in silence + invalid value:
        # "warning" admits the @warn probe but filters the @info one; the second
        # call (no logLevel) must emit nothing; a bogus level is -32602.
        resp, notifications = run_stdio([
            """{"jsonrpc":"2.0","method":"tools/call","params":{"name":"log_emitter","arguments":{},"_meta":$(lvlmeta("warning"))},"id":1}""",
            """{"jsonrpc":"2.0","method":"tools/call","params":{"name":"log_emitter","arguments":{},"_meta":$(mmeta())},"id":2}""",
            """{"jsonrpc":"2.0","method":"tools/call","params":{"name":"log_emitter","arguments":{},"_meta":$(lvlmeta("bogus"))},"id":3}""",
        ])
        @test resp[1].result.resultType == "complete"
        @test resp[2].result.resultType == "complete"
        @test resp[3].error.code == -32602
        wire = JSON3.write(notifications)
        @test occursin("wire-log-warn", wire)
        @test !occursin("wire-log-info", wire)   # below the requested level
        # exactly one delivery: the no-opt-in call contributed nothing
        @test count(n -> n.method == "notifications/message" &&
                         occursin("wire-log-warn", JSON3.write(n)), notifications) == 1

        # Run 2 — "debug" opt-in on a server whose operator level is Info: the
        # LogState re-scope must let per-request debug records through, including
        # the request-lifecycle line, delivered as wire notifications.
        resp, notifications = run_stdio([
            """{"jsonrpc":"2.0","method":"tools/call","params":{"name":"log_emitter","arguments":{},"_meta":$(lvlmeta("debug"))},"id":1}""",
        ])
        @test resp[1].result.resultType == "complete"
        wire = JSON3.write(notifications)
        @test occursin("wire-log-info", wire)
        @test occursin("wire-log-warn", wire)
        @test occursin("request completed", wire)
    end

    @testset "Streamable HTTP" begin
        port = 8772
        url = "http://127.0.0.1:$(port)/"
        if _e2e_http_alive(url)
            @warn "Port $(port) is already serving HTTP; skipping HTTP wire-conformance test"
        else
            proc = run(pipeline(addenv(`$(_E2E_JULIA) --project=$(_E2E_REPO) $(_WIRE_FIXTURE) http`,
                                       "DEMO_PORT" => string(port));
                                stdout = devnull, stderr = devnull); wait = false)
            try
                ready = false
                for _ in 1:90
                    _e2e_http_alive(url) && (ready = true; break)
                    sleep(1)
                end
                @test ready
                if ready
                    hdrs = ["Content-Type" => "application/json",
                            "Accept" => "application/json, text/event-stream"]
                    resp = Dict{Int,Any}()
                    session = ""
                    versions = String[]
                    for req in _WIRE_REQUESTS
                        h = isempty(session) ? hdrs : vcat(hdrs, ["Mcp-Session-Id" => session])
                        r = HTTP.post(url, h, req; status_exception = false)
                        @test r.status == 200
                        push!(versions, HTTP.header(r, "MCP-Protocol-Version", ""))
                        isempty(session) && (session = HTTP.header(r, "Mcp-Session-Id", ""))
                        msg = JSON3.read(String(r.body))
                        haskey(msg, :id) && (resp[msg.id] = msg)
                    end
                    # The response HEADER echoes the NEGOTIATED version on every
                    # response (client asked 2025-06-18; transport default is latest)
                    @test all(==("2025-06-18"), versions)
                    @test length(resp) == 10
                    length(resp) == 10 && _wire_assert(resp)

                    # Modern era (2026-07-28) on the SAME live server, interleaved
                    # after the legacy session above: stateless requests carry the
                    # SEP-2243 standard headers, responses echo the request's own
                    # version, never a session header, and protocol errors map to
                    # HTTP statuses.
                    mmeta = """{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"""
                    mhdrs(method) = ["Content-Type" => "application/json",
                                     "Accept" => "application/json, text/event-stream",
                                     "MCP-Protocol-Version" => "2026-07-28",
                                     "Mcp-Method" => method]

                    r = HTTP.post(url, mhdrs("tools/list"),
                        """{"jsonrpc":"2.0","method":"tools/list","params":{"_meta":$mmeta},"id":101}""";
                        status_exception = false)
                    @test r.status == 200
                    @test HTTP.header(r, "MCP-Protocol-Version", "") == "2026-07-28"
                    @test HTTP.header(r, "Mcp-Session-Id", "") == ""  # no session on modern
                    m = JSON3.read(String(r.body))
                    @test m.result.resultType == "complete"
                    @test m.result.ttlMs >= 0

                    # Mcp-Name mirrors params.name on tools/call (with matching value)
                    r = HTTP.post(url, vcat(mhdrs("tools/call"), ["Mcp-Name" => "get_stats"]),
                        """{"jsonrpc":"2.0","method":"tools/call","params":{"name":"get_stats","arguments":{},"_meta":$mmeta},"id":102}""";
                        status_exception = false)
                    @test r.status == 200
                    @test JSON3.read(String(r.body)).result.resultType == "complete"

                    # Header/body mismatch -> 400 + -32020 HeaderMismatch
                    r = HTTP.post(url, mhdrs("tools/call"),
                        """{"jsonrpc":"2.0","method":"tools/list","params":{"_meta":$mmeta},"id":103}""";
                        status_exception = false)
                    @test r.status == 400
                    @test JSON3.read(String(r.body)).error.code == -32020

                    # Removed method -> 404 + -32601
                    r = HTTP.post(url, mhdrs("ping"),
                        """{"jsonrpc":"2.0","method":"ping","params":{"_meta":$mmeta},"id":104}""";
                        status_exception = false)
                    @test r.status == 404
                    @test JSON3.read(String(r.body)).error.code == -32601

                    # Unsupported version (header matches body) -> 400 + -32022
                    bad_meta = """{"io.modelcontextprotocol/protocolVersion":"1999-01-01","io.modelcontextprotocol/clientCapabilities":{}}"""
                    r = HTTP.post(url, ["Content-Type" => "application/json",
                                        "Accept" => "application/json, text/event-stream",
                                        "MCP-Protocol-Version" => "1999-01-01",
                                        "Mcp-Method" => "tools/list"],
                        """{"jsonrpc":"2.0","method":"tools/list","params":{"_meta":$bad_meta},"id":105}""";
                        status_exception = false)
                    @test r.status == 400
                    @test JSON3.read(String(r.body)).error.code == -32022

                    # Per-request logLevel: log records ride THIS request's SSE
                    # response stream (never the GET notification stream), before
                    # the final response
                    log_meta = """{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/logLevel":"info"}"""
                    r = HTTP.post(url, vcat(mhdrs("tools/call"), ["Mcp-Name" => "log_emitter"]),
                        """{"jsonrpc":"2.0","method":"tools/call","params":{"name":"log_emitter","arguments":{},"_meta":$log_meta},"id":107}""";
                        status_exception = false)
                    @test r.status == 200
                    @test startswith(HTTP.header(r, "Content-Type", ""), "text/event-stream")
                    sse_body = String(r.body)
                    events = [JSON3.read(line[6:end]) for line in split(sse_body, '\n')
                              if startswith(line, "data: ")]
                    logs = filter(e -> get(e, :method, "") == "notifications/message", events)
                    @test any(e -> occursin("wire-log-info", JSON3.write(e)), logs)
                    @test any(e -> occursin("wire-log-warn", JSON3.write(e)), logs)
                    finals = filter(e -> haskey(e, :id), events)
                    @test length(finals) == 1
                    @test finals[1].result.resultType == "complete"
                    # notifications precede the final response on the stream
                    @test findlast(e -> haskey(e, :id), events) == length(events)

                    # Same call WITHOUT the opt-in: plain JSON, no notifications
                    r = HTTP.post(url, vcat(mhdrs("tools/call"), ["Mcp-Name" => "log_emitter"]),
                        """{"jsonrpc":"2.0","method":"tools/call","params":{"name":"log_emitter","arguments":{},"_meta":$mmeta},"id":108}""";
                        status_exception = false)
                    @test r.status == 200
                    @test !startswith(HTTP.header(r, "Content-Type", ""), "text/event-stream")
                    @test JSON3.read(String(r.body)).result.resultType == "complete"

                    # Legacy still works after the modern interleaving (dual-era)
                    r = HTTP.post(url, vcat(hdrs, ["Mcp-Session-Id" => session]),
                        """{"jsonrpc":"2.0","method":"tools/list","params":{},"id":106}""";
                        status_exception = false)
                    @test r.status == 200
                    @test !haskey(JSON3.read(String(r.body)).result, :resultType)
                end
            finally
                kill(proc)
                try
                    wait(proc)
                catch
                end
            end
        end
    end

    # MCP Tasks (SEP-1686, experimental). The task flow is inherently interactive —
    # the taskId comes from the create response — so it can't ride the static
    # request list above. stdio pass drives the fixture through pipes; the response
    # to a blocking tasks/result arrives out-of-loop, interleaved with the optional
    # status notifications, so frames are read until the awaited id shows up.
    @testset "tasks over stdio (interactive)" begin
        proc = open(pipeline(`$(_E2E_JULIA) --project=$(_E2E_REPO) $(_WIRE_FIXTURE)`;
                             stderr = devnull), "r+")
        notes = Any[]
        function _task_rpc(req, id)
            write(proc, req * "\n")
            Base.flush(proc)  # Base-qualified: the package exports flush(::Transport)
            while true
                line = readline(proc)
                isempty(line) && eof(proc) && error("the server exited before it answered request $id")
                startswith(line, "{") || continue
                msg = JSON3.read(line)
                haskey(msg, :id) && msg.id == id && return msg
                push!(notes, msg)
            end
        end
        try
            init = _task_rpc("""{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"tasks-e2e","version":"1.0"}},"id":1}""", 1)
            tasks_cap = init.result.capabilities.tasks
            @test haskey(tasks_cap.requests.tools, :call)
            @test haskey(tasks_cap, :list)               # stdio is single-user: list offered
            @test haskey(tasks_cap, :cancel)

            list = _task_rpc("""{"jsonrpc":"2.0","method":"tools/list","params":{},"id":2}""", 2)
            tools = Dict(String(t.name) => t for t in list.result.tools)
            @test tools["count_slow"].execution.taskSupport == "optional"

            create = _task_rpc("""{"jsonrpc":"2.0","method":"tools/call","params":{"name":"count_slow","arguments":{},"task":{"ttl":120000}},"id":3}""", 3)
            task = create.result.task
            @test task.status == "working"
            @test task.ttl == 120000
            @test occursin(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$", String(task.createdAt))
            @test haskey(task, :pollInterval)
            @test !haskey(create.result, :content)       # CreateTaskResult carries no tool output
            tid = String(task.taskId)

            # blocks until the task completes, then returns exactly the CallToolResult
            res = _task_rpc("""{"jsonrpc":"2.0","method":"tasks/result","params":{"taskId":"$tid"},"id":4}""", 4)
            @test res.result.content[1].text == "counted"
            @test res.result.isError == false
            @test res.result._meta["io.modelcontextprotocol/related-task"]["taskId"] == tid

            got = _task_rpc("""{"jsonrpc":"2.0","method":"tasks/get","params":{"taskId":"$tid"},"id":5}""", 5)
            @test got.result.taskId == tid               # Task flattened into the result
            @test got.result.status == "completed"

            lst = _task_rpc("""{"jsonrpc":"2.0","method":"tasks/list","params":{},"id":6}""", 6)
            @test any(t -> t.taskId == tid, lst.result.tasks)

            # cancellation: the status notification is written before the response
            create2 = _task_rpc("""{"jsonrpc":"2.0","method":"tools/call","params":{"name":"count_slow","arguments":{},"task":{}},"id":7}""", 7)
            tid2 = String(create2.result.task.taskId)
            cancel = _task_rpc("""{"jsonrpc":"2.0","method":"tasks/cancel","params":{"taskId":"$tid2"},"id":8}""", 8)
            @test cancel.result.status == "cancelled"
            @test any(n -> haskey(n, :method) && n.method == "notifications/tasks/status" &&
                           n.params.taskId == tid2 && n.params.status == "cancelled", notes)

            again = _task_rpc("""{"jsonrpc":"2.0","method":"tasks/cancel","params":{"taskId":"$tid2"},"id":9}""", 9)
            @test again.error.code == -32602
        finally
            kill(proc)
            try
                wait(proc)
            catch
            end
        end
    end

    @testset "tasks over Streamable HTTP" begin
        port = 8773
        url = "http://127.0.0.1:$(port)/"
        if _e2e_http_alive(url)
            @warn "Port $(port) is already serving HTTP; skipping HTTP tasks e2e test"
        else
            proc = run(pipeline(addenv(`$(_E2E_JULIA) --project=$(_E2E_REPO) $(_WIRE_FIXTURE) http`,
                                       "DEMO_PORT" => string(port));
                                stdout = devnull, stderr = devnull); wait = false)
            try
                ready = false
                for _ in 1:90
                    _e2e_http_alive(url) && (ready = true; break)
                    sleep(1)
                end
                @test ready
                if ready
                    hdrs = ["Content-Type" => "application/json",
                            "Accept" => "application/json, text/event-stream"]
                    session = ""
                    function post(req)
                        h = isempty(session) ? hdrs : vcat(hdrs, ["Mcp-Session-Id" => session])
                        r = HTTP.post(url, h, req; status_exception = false)
                        @test r.status == 200
                        isempty(session) && (session = HTTP.header(r, "Mcp-Session-Id", ""))
                        (JSON3.read(String(r.body)), HTTP.header(r, "MCP-Protocol-Version", ""))
                    end

                    init, ver = post("""{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"tasks-e2e","version":"1.0"}},"id":1}""")
                    @test ver == "2025-11-25"
                    tasks_cap = init.result.capabilities.tasks
                    @test haskey(tasks_cap.requests.tools, :call)
                    # unauthenticated HTTP cannot identify requestors: list withheld
                    @test !haskey(tasks_cap, :list)
                    @test haskey(tasks_cap, :cancel)

                    create, _ = post("""{"jsonrpc":"2.0","method":"tools/call","params":{"name":"count_slow","arguments":{},"task":{"ttl":120000}},"id":2}""")
                    @test create.result.task.status == "working"
                    tid = String(create.result.task.taskId)

                    # the POST stays open until the task turns terminal (blocking semantics)
                    res, _ = post("""{"jsonrpc":"2.0","method":"tasks/result","params":{"taskId":"$tid"},"id":3}""")
                    @test res.result.content[1].text == "counted"
                    @test res.result._meta["io.modelcontextprotocol/related-task"]["taskId"] == tid

                    got, _ = post("""{"jsonrpc":"2.0","method":"tasks/get","params":{"taskId":"$tid"},"id":4}""")
                    @test got.result.status == "completed"

                    # tasks/list is not offered on unauthenticated HTTP
                    lst, _ = post("""{"jsonrpc":"2.0","method":"tasks/list","params":{},"id":5}""")
                    @test lst.error.code == -32601
                end
            finally
                kill(proc)
                try
                    wait(proc)
                catch
                end
            end
        end
    end

end
