# What a client is told when a component fails, and which log records it can get.
# An exception can hold the server's own values: a MethodError holds every argument
# of the failed call, an HTTP client's error holds the request with its keys.
# No `using` here by convention: runtests.jl provides the imports.

struct _SecretHolder
    host::String
    password::String
end
_ask(::_SecretHolder, ::String) = "ok"

struct _SecretError <: Exception
    key::String
end


@testset "What a client is told when something fails" begin
    holder = _SecretHolder("db.internal", "hunter2")
    tool(name, handler; kw...) = MCPTool(name = name, description = "d",
        parameters = ToolParameter[], handler = handler; kw...)
    MODERN_META = Dict("io.modelcontextprotocol/protocolVersion" => "2026-07-28",
                       "io.modelcontextprotocol/clientCapabilities" => Dict())
    server = mcp_server(name = "secrets", version = "1",
        tools = [tool("method", _ -> _ask(holder, 5)),
                 tool("custom", _ -> throw(_SecretError("hunter2"))),
                 tool("value", _ -> throw("hunter2")),   # Julia can throw any value
                 tool("wrapped", _ -> fetch(@async _ask(holder, 5))),
                 tool("authored", _ -> error("the date must be in the future")),
                 tool("argument", _ -> throw(ArgumentError("limit must be positive"))),
                 tool("asserted", _ -> @assert(false, "no such file")),
                 tool("later", _ -> _ask(holder, 5); task_support = :optional)],
        resources = [MCPResource(uri = "s://r", name = "r", description = "d",
                                 mime_type = "text/plain", data_provider = () -> _ask(holder, 5))],
        resource_templates = [ResourceTemplate(name = "t", uri_template = "s://t/{x}",
                                               data_provider = (uri, vars) -> _ask(holder, 5))],
        prompts = [MCPPrompt(name = "p", description = "d", handler = _ -> _ask(holder, 5))])

    log = IOBuffer()
    ask(state, method, params) = with_logger(MCPLogger(log, Logging.Info)) do
        process_message(server, state, JSON3.write(Dict("jsonrpc" => "2.0", "id" => 1,
                                                        "method" => method, "params" => params)))
    end
    legacy = ServerState()
    ask(legacy, "initialize", Dict("protocolVersion" => "2025-11-25", "capabilities" => Dict(),
                                   "clientInfo" => Dict("name" => "t", "version" => "1")))

    for era in (:legacy, :modern)
        request(method, params) = era === :legacy ? ask(legacy, method, params) :
            ask(ServerState(), method, merge(Dict{String,Any}(params), Dict{String,Any}("_meta" => MODERN_META)))
        call(name) = request("tools/call", Dict("name" => name, "arguments" => Dict()))

        # `logged` is what the operator's log must name
        for (method, params, logged) in (
                ("tools/call", Dict("name" => "method", "arguments" => Dict()), "hunter2"),
                ("tools/call", Dict("name" => "custom", "arguments" => Dict()), "hunter2"),
                ("tools/call", Dict("name" => "value", "arguments" => Dict()), "hunter2"),
                ("tools/call", Dict("name" => "wrapped", "arguments" => Dict()), "no method matching _ask"),
                ("resources/read", Dict("uri" => "s://r"), "hunter2"),
                ("resources/read", Dict("uri" => "s://t/1"), "hunter2"),
                ("prompts/get", Dict("name" => "p"), "hunter2"))
            take!(log)
            reply = request(method, params)
            @test !occursin("hunter2", reply)
            @test !occursin("db.internal", reply)
            # The operator can still find out what happened
            @test occursin(logged, String(take!(log)))
        end
        @test occursin("MethodError", call("method"))
        # What the author wrote to be read still arrives
        @test occursin("the date must be in the future", call("authored"))
        @test occursin("limit must be positive", call("argument"))
        @test occursin("no such file", call("asserted"))
    end

    @testset "a background task's status and result" begin
        created = JSON3.read(ask(legacy, "tools/call",
            Dict("name" => "later", "arguments" => Dict(), "task" => Dict())))
        id = created.result.task.taskId
        status = ""
        @test timedwait(20.0; pollint = 0.05) do
            status = ask(legacy, "tasks/get", Dict("taskId" => id))
            occursin("failed", status)
        end === :ok
        @test !occursin("hunter2", status)
        result = ask(legacy, "tasks/result", Dict("taskId" => id))
        @test result === nothing || !occursin("hunter2", result)
    end
end

@testset "Which log records a client can get" begin
    see = ModelContextProtocol.client_may_see
    author = Base.moduleroot(@__MODULE__)
    @test see(Logging.Debug, "m", author)
    @test see(Logging.Debug, "request completed", ModelContextProtocol)      # the request log
    @test !see(Logging.Warn, "about the server", ModelContextProtocol)
    @test see(Logging.Info, "m", HTTP)
    @test !see(Logging.Debug, "m", HTTP)

    # The module a registered component's function comes from is the author's own code
    # (a module made at top level, as a loaded package is)
    toplevel(name) = Core.eval(Base.__toplevel__, Expr(:module, true, name, Expr(:block)))
    library = toplevel(:_ComponentPackage)
    @test !see(Logging.Debug, "m", library)
    mcp_server(name = "own", version = "1", tools = [MCPTool(name = "x", description = "d",
        parameters = ToolParameter[], handler = Core.eval(library, :(args -> "ok")))])
    @test see(Logging.Debug, "m", library)

    # On the wire, for a legacy session whose client set the level to debug
    out = IOBuffer()
    logger = MCPLogger(IOBuffer(), Logging.Debug)
    logger.transport = StdioTransport(input = IOBuffer(), output = out)
    logger.transport_active[] = true
    quiet = toplevel(:_QuietLibrary)
    Core.eval(quiet, :(using Logging; talk() = @debug "connecting" password = "hunter2"))
    with_logger(logger) do
        Base.invokelatest(quiet.talk)
        @debug "the author's own line"
    end
    sent = String(take!(out))
    @test !occursin("hunter2", sent)
    @test occursin("the author's own line", sent)
end

@testset "An exception in a tool author's log record" begin
    secret = KeyError("hunter2")
    records = [
        () -> (try throw(secret) catch e; @error "failed" exception = (e, catch_backtrace()) end),
        () -> (try throw(secret) catch e; @error "failed" exception = (e, stacktrace(catch_backtrace())) end),
        () -> (try throw(secret) catch; @error "failed" exception = current_exceptions() end),
        () -> (try throw("hunter2") catch e; @error "failed" exception = (e, catch_backtrace()) end),
        () -> @error("failed", secret),
        () -> @error("failed", causes = [secret]),
        () -> @error(secret)]
    for era in (:legacy, :modern), record in records
        client, operator = IOBuffer(), IOBuffer()
        logger = MCPLogger(operator, Logging.Info)
        logger.transport = StdioTransport(input = IOBuffer(), output = client)
        logger.transport_active[] = true
        scope = era === :legacy ? logger :
            ModelContextProtocol.ModernRequestLogger(logger, logger.transport, nothing, "info")
        with_logger(record, scope)
        sent = String(take!(client))
        @test occursin("notifications/message", sent)
        @test !occursin("hunter2", sent)
        # Where the client's copy cannot be sent, the operator has the record in full
        logger.transport_active[] = false
        with_logger(record, logger)
        @test occursin("hunter2", String(take!(operator)))
    end
    # Text written to be read is not withheld
    value = ModelContextProtocol.client_value
    @test occursin("no such cell", value(ErrorException("no such cell")))
    @test value((1, 2)) == (1, 2)
    @test value("text") == "text"
end
