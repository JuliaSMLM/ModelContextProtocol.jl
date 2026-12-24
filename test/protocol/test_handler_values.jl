# What a handler receives from a client's JSON, and how what it returns is written.
# No `using` here by convention: runtests.jl provides the imports.

struct _Account
    name::String
    password::String
end
StructTypes.StructType(::Type{_Account}) = StructTypes.Struct()
StructTypes.excludes(::Type{_Account}) = (:password,)
StructTypes.names(::Type{_Account}) = ((:name, :accountName),)

struct _Team   # a type without a mapping, which holds one that has
    lead::_Account
    members::Vector{_Account}
end

struct _Celsius
    degrees::Float64
end
StructTypes.StructType(::Type{_Celsius}) = StructTypes.CustomStruct()
StructTypes.lower(x::_Celsius) = x.degrees

# The other mappings, on types that hold something not to be sent
struct _Masked <: AbstractString; text::String; end
Base.ncodeunits(x::_Masked) = ncodeunits(x.text)
Base.codeunit(x::_Masked) = codeunit(x.text)
Base.codeunit(x::_Masked, i::Integer) = codeunit(x.text, i)
Base.isvalid(x::_Masked, i::Integer) = isvalid(x.text, i)
Base.iterate(x::_Masked, i::Integer = 1) = iterate(x.text, i)
StructTypes.StructType(::Type{_Masked}) = StructTypes.CustomStruct()
StructTypes.lower(::_Masked) = "***"

struct _Nulled; secret::String; end
StructTypes.StructType(::Type{_Nulled}) = StructTypes.NullType()

struct _Flag; on::Bool; secret::String; end
StructTypes.StructType(::Type{_Flag}) = StructTypes.BoolType()
Base.Bool(x::_Flag) = x.on

struct _Money <: Real; cents::Int; end
StructTypes.StructType(::Type{_Money}) = StructTypes.CustomStruct()
StructTypes.lower(x::_Money) = "money"

struct _UnknownMapping <: StructTypes.StructType end
struct _Odd; secret::String; end
StructTypes.StructType(::Type{_Odd}) = _UnknownMapping()

struct _Dated; at::Union{Nothing,Date}; days::Vector{Date}; end
StructTypes.StructType(::Type{_Dated}) = StructTypes.Struct()
StructTypes.keywordargs(::Type{_Dated}) =
    (at = (dateformat = dateformat"dd/mm/yyyy",), days = (dateformat = dateformat"dd/mm/yyyy",))

# Mapped for JSON.jl, and not for StructTypes
JSON.@kwarg struct _Tagged
    name::String &(json=(name="userName",),)
    password::String &(json=(ignore=true,),)
    note::Union{Nothing,String} = nothing
    held::Any = nothing
end
JSON.omit_null(::Type{_Tagged}) = true
struct _Lowered; name::String; password::String; end
JSON.lower(x::_Lowered) = (name = x.name,)
struct _Masking; name::String; pw::String; account::_Account; end
JSON.lower(x::_Masking) = _Masking(x.name, "***", x.account)
struct _Settings <: AbstractDict{String,Any}; d::Dict{String,Any}; end
Base.length(x::_Settings) = length(x.d)
Base.iterate(x::_Settings, s...) = iterate(x.d, s...)
JSON.lower(x::_Settings) = filter(kv -> kv.first != "secret", x.d)
struct _Once; io::IOBuffer; end
JSON.lower(x::_Once) = read(x.io, String)
struct _Both; name::String; password::String; end
StructTypes.StructType(::Type{_Both}) = StructTypes.Struct()
StructTypes.names(::Type{_Both}) = ((:name, :other),)
JSON.lower(x::_Both) = (user = x.name,)
struct _RawBoth; secret::String; end
StructTypes.StructType(::Type{_RawBoth}) = _UnknownMapping()
JSON.lower(x::_RawBoth) = JSON.JSONText("[1]")
struct _DatedAny; at::Any; end
StructTypes.StructType(::Type{_DatedAny}) = StructTypes.Struct()
StructTypes.keywordargs(::Type{_DatedAny}) = (at = (dateformat = dateformat"yyyy",),)
# Mapped values that come out of a JSON.lower or a field's `lower`
struct _Led; lead::_Account; end
JSON.lower(x::_Led) = x.lead
JSON.@kwarg struct _LedField; who::Any &(json=(lower=identity,),); end
struct _Profile <: AbstractDict{String,Any}; d::Dict{String,Any}; end
Base.length(x::_Profile) = length(x.d)
Base.iterate(x::_Profile, s...) = iterate(x.d, s...)
StructTypes.StructType(::Type{_Profile}) = StructTypes.CustomStruct()
StructTypes.lower(x::_Profile) = filter(kv -> kv.first != "secret", x.d)
struct _Op <: Function; name::String; key::String; end
StructTypes.StructType(::Type{_Op}) = StructTypes.Struct()
StructTypes.excludes(::Type{_Op}) = (:key,)
struct _Mask <: AbstractString; text::String; end
Base.ncodeunits(x::_Mask) = ncodeunits(x.text)
Base.codeunit(x::_Mask) = codeunit(x.text)
Base.codeunit(x::_Mask, i::Integer) = codeunit(x.text, i)
Base.isvalid(x::_Mask, i::Integer) = isvalid(x.text, i)
Base.iterate(x::_Mask, i::Integer = 1) = iterate(x.text, i)
JSON.lower(::_Mask) = "***"
# A list and an enum: JSON.jl asks the first form of `lower` for neither, the second for both
struct _List <: AbstractVector{String}; v::Vector{String}; end
Base.size(x::_List) = size(x.v)
Base.getindex(x::_List, i::Int) = x.v[i]
StructTypes.StructType(::Type{_List}) = StructTypes.CustomStruct()
StructTypes.lower(x::_List) = filter(!=("hunter2"), x.v)
JSON.lower(x::_List) = filter(!=("hunter2"), x.v)
struct _StyleList <: AbstractVector{String}; v::Vector{String}; end
Base.size(x::_StyleList) = size(x.v)
Base.getindex(x::_StyleList, i::Int) = x.v[i]
JSON.StructUtils.lower(::JSON.JSONStyle, x::_StyleList) = filter(!=("hunter2"), x.v)
@enum _Color _red = 1
StructTypes.StructType(::Type{_Color}) = StructTypes.NumberType()
StructTypes.numbertype(::Type{_Color}) = Int
JSON.lower(x::_Color) = Int(x)
struct _BothHidden; name::String; password::String; end
StructTypes.StructType(::Type{_BothHidden}) = StructTypes.Struct()
StructTypes.excludes(::Type{_BothHidden}) = (:password,)
JSON.lower(x::_BothHidden) = (name = x.name,)
JSON.@kwarg struct _CountedField; f::Any &(json=(lower=f -> f(),),); end
struct _OwnReal <: Real; x::Float64; end
Base.Float64(x::_OwnReal) = x.x
JSON.lower(x::_OwnReal) = x.x

@testset "A field its type hides is sent from nowhere" begin
    ann = _Account("ann", "hunter2")
    values = [
        "alone" => ann, "in a list" => [ann, ann], "in a dictionary" => Dict("user" => ann),
        "in a dictionary of Any" => Dict{String,Any}("user" => ann), "in a tuple" => (ann, 1),
        "in a named tuple" => (user = ann,), "in a set" => Set([ann]), "in a pair" => ("user" => ann),
        "in lists in a dictionary" => Dict("users" => [ann]), "in a struct" => _Team(ann, [ann])]
    for (where_, value) in values
        text = ModelContextProtocol.wire_json(value)
        @test !occursin("hunter2", text)
        @test occursin("\"accountName\":\"ann\"", text)
    end
    @test ModelContextProtocol.wire_json(Dict("t" => [_Celsius(1.5)])) == "{\"t\":[1.5]}"

    # Every kind of mapping, alone and in a list
    wire = ModelContextProtocol.wire_json
    for (value, text) in (_Masked("hunter2") => "\"***\"", _Nulled("hunter2") => "null",
                          _Flag(true, "hunter2") => "true", _Money(5) => "\"money\"")
        @test wire(Dict("v" => value)) == "{\"v\":$text}"
        @test wire([value]) == wire((value,)) == "[$text]"
        @test wire(Dict{String,Any}("v" => [value value])) == "{\"v\":[[$text],[$text]]}"
    end
    # One this package does not know is an error, and not the fields
    @test_throws ArgumentError wire(Dict("v" => _Odd("hunter2")))
    # A date format reaches the dates of a list, and nothing stays null
    day = Date(2026, 3, 1)
    @test wire(_Dated(nothing, [day])) == "{\"at\":null,\"days\":[\"01/03/2026\"]}"
    @test wire(_Dated(day, [])) == "{\"at\":\"01/03/2026\",\"days\":[]}"

    # A type mapped for JSON.jl is written by that mapping, with StructTypes loaded too
    @test wire([_Tagged(name = "ann", password = "hunter2")]) == "[{\"userName\":\"ann\"}]"
    @test wire(_Tagged(name = "ann", password = "hunter2", held = [ann])) ==
          "{\"userName\":\"ann\",\"held\":[{\"accountName\":\"ann\"}]}"
    @test wire(Dict("u" => _Lowered("ann", "hunter2"))) == "{\"u\":{\"name\":\"ann\"}}"
    @test wire([_OwnReal(0.5)]) == "[0.5]"
    # What holds no mapped value is what JSON.jl writes
    for x in ([1 2; 3 4], ["a" => 1, "b" => 2], 3//4, Dict("b" => 1, "a" => [nothing, 'c', :s]), (a = 1, b = v"1.2"),
              DateTime(2026, 1, 2, 3), Some(1), r"a+"i, Set([1]), fill(7), 1:3, Dict(1 => 2), [1.5f0], _Lowered("a", "b"))
        @test wire(x) == JSON.json(x)
        @test !ModelContextProtocol.mapped_wire_value(x)[2]
    end

    # Both kinds of mapping in one value: JSON.jl's is applied, once, and first
    @test wire(_Masking("ann", "hunter2", ann)) == "{\"name\":\"ann\",\"pw\":\"***\",\"account\":{\"accountName\":\"ann\"}}"
    @test wire([_Settings(Dict{String,Any}("secret" => "hunter2", "user" => ann))]) == "[{\"user\":{\"accountName\":\"ann\"}}]"
    @test wire(Dict("text" => _Once(IOBuffer("read once")))) == "{\"text\":\"read once\"}"
    @test wire([_Once(IOBuffer("read once")), ann]) == "[\"read once\",{\"accountName\":\"ann\"}]"
    # A JSON.lower for the type comes before its StructTypes mapping, whatever that is
    @test wire([_Both("ann", "hunter2")]) == "[{\"user\":\"ann\"}]"
    @test wire(_RawBoth("hunter2")) == "[1]"
    # The date format reaches named tuples
    @test wire(_DatedAny((z = day, w = [day]))) == "{\"at\":{\"z\":\"2026\",\"w\":[\"2026\"]}}"
    # A value inside itself is null there, and what it hides stays hidden
    node = Dict{String,Any}("user" => ann); node["self"] = node
    @test !occursin("hunter2", wire(node)) && occursin("\"self\":null", wire(node))
    # A question to the client: an image keeps the form clients read
    image = ImageContent(data = UInt8[1, 2, 3], mime_type = "image/png", _meta = Dict{String,Any}("by" => ann))
    asked = sampling_request(Dict("messages" => Any[Dict("role" => "user", "content" => image)], "maxTokens" => 5))
    text = wire(ModelContextProtocol._frozen_input_request(asked).params)
    @test occursin("\"data\":\"AQID\"", text) && occursin("\"mimeType\":\"image/png\"", text)
    @test occursin("accountName", text) && !occursin("hunter2", text)

    # A log record shows a client the mapped form
    for shown in (ann, [ann], Dict("user" => ann), (ann, 1), _Masked("hunter2"))
        _, record = ModelContextProtocol.client_log_notification(Logging.Info, "login", Main, "f", 1, (; user = shown))
        @test !occursin("hunter2", record)
        _, record = ModelContextProtocol.client_log_notification(Logging.Info, shown, Main, "f", 1, (;))
        @test !occursin("hunter2", record)
    end
    # A record whose value cannot be written is still sent, and shows nothing of it
    _, record = ModelContextProtocol.client_log_notification(Logging.Info, "login", Main, "f", 1, (; user = (ann, NaN)))
    @test occursin("login", record) && !occursin("hunter2", record)
    # One without a mapping is shown as before, also when it refers to itself
    loop = Any[1]; push!(loop, loop)
    for shown in (loop, _Lowered("a", "b"), 3//4)
        _, record = ModelContextProtocol.client_log_notification(Logging.Info, "x", Main, "f", 1, (; v = shown))
        @test JSON.parse(record).params.data.metadata.context.v == string(shown)
    end
    # The state a handler carries over is signed, not secret
    server = mcp_server(name = "state", version = "1")
    token = ModelContextProtocol.issue_request_state(server, "tools/call", "d", "p",
        Dict{String,Any}("user" => ann, "list" => [_Masked("hunter2")]))
    @test !occursin("hunter2", String(base64decode(first(split(token, '.')))))
    @test ModelContextProtocol.verify_request_state(server, token, "tools/call", "d", "p")[1]

    # Through a server: a tool's text and structured results, and a resource, in both eras
    tool(name, f) = MCPTool(name = name, description = "d", parameters = ToolParameter[], handler = f)
    server = mcp_server(name = "values", version = "1",
        tools = [tool("dict", _ -> Dict("user" => ann)), tool("list", _ -> Dict("teams" => [_Team(ann, [ann])])),
                 tool("structured", _ -> CallToolResult(content = [Dict{String,Any}("type" => "text", "text" => "t")],
                                                        structured_content = Dict{String,Any}("users" => [ann])))],
        resources = [MCPResource(uri = "v://1", name = "r", description = "d", mime_type = "application/json",
                                 data_provider = () -> [ann])])
    state = ServerState(); state.protocol_version = "2025-11-25"; state.initialized = true
    meta = Dict("io.modelcontextprotocol/protocolVersion" => "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities" => Dict())
    calls = Any[("tools/call", Dict{String,Any}("name" => n, "arguments" => Dict())) for n in ("dict", "list", "structured")]
    push!(calls, ("resources/read", Dict{String,Any}("uri" => "v://1")))
    for (method, params) in calls, modern in (false, true)
        reply = process_message(server, state, JSON.json(Dict("jsonrpc" => "2.0", "id" => 1, "method" => method,
            "params" => modern ? merge(params, Dict("_meta" => meta)) : params)))
        @test occursin("ann", reply)
        @test !occursin("hunter2", reply)
    end

    # The message that tells a subscriber of a finished task holds the same result
    pushed = ModelContextProtocol.subscription_notification("notifications/tasks",
        Dict("result" => Dict("structuredContent" => Dict("users" => [ann]))), 1)
    @test occursin("accountName", pushed) && !occursin("hunter2", pushed)
    # So does a question to the client
    asked = sampling_request(Dict("messages" => Any[], "maxTokens" => 5, "metadata" => Dict("by" => ann)))
    @test !occursin("hunter2", ModelContextProtocol.wire_json(ModelContextProtocol._frozen_input_request(asked).params))
end

@testset "Nothing a type hides leaves by any way out" begin
    M = ModelContextProtocol
    ann = _Account("ann", "hunter2")
    held = Dict{String,Any}("secret" => "hunter2", "user" => "ann")
    # Each kind of type that hides something, by either mapping
    mapped = ["StructTypes excludes" => ann, "dictionary" => _Profile(held), "function" => _Op("ann", "hunter2"),
              "string" => _Masked("hunter2"), "out of JSON.lower" => _Led(ann), "out of a field" => _LedField(who = ann),
              "list" => _List(["ok", "hunter2"]), "both, excluding" => _BothHidden("ann", "hunter2")]
    lowered = ["JSON.lower" => _Lowered("ann", "hunter2"), "own dictionary" => _Settings(held),
               "own string" => _Mask("hunter2"), "both" => _Masking("ann", "hunter2", ann),
               "tag" => _Tagged(name = "ann", password = "hunter2"), "own list" => _StyleList(["ok", "hunter2"])]
    holders = [identity, x -> [x], x -> Dict("v" => x), x -> Dict{String,Any}("v" => Any[x]), x -> (v = x,),
               x -> (x, 1), x -> _Tagged(name = "n", password = "p", held = x)]
    server = mcp_server(name = "ways", version = "1")
    result = Ref{Any}()
    register!(server, MCPTool(name = "t", description = "d", parameters = ToolParameter[], handler = _ -> result[]))
    meta = Dict("io.modelcontextprotocol/protocolVersion" => "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities" => Dict())
    state = ServerState(); state.protocol_version = "2025-11-25"; state.initialized = true
    call(modern) = process_message(server, state, JSON.json(Dict("jsonrpc" => "2.0", "id" => 1, "method" => "tools/call",
        "params" => merge(Dict{String,Any}("name" => "t"), modern ? Dict("_meta" => meta) : Dict()))))
    function ways_out(x)
        out = String[M.wire_json(x)]
        token = M.issue_request_state(server, "tools/call", "d", "p", x)
        push!(out, String(base64decode(first(split(token, '.')))))
        ask = sampling_request(Dict("messages" => Any[], "maxTokens" => 5, "metadata" => Dict("x" => x)))
        push!(out, M.wire_json(M._frozen_input_request(ask).params))
        object = x isa AbstractDict ? x : Dict{String,Any}("x" => x)
        for modern in (false, true)
            result[] = Dict("x" => x); push!(out, call(modern))
            result[] = CallToolResult(content = Dict{String,Any}[], structured_content = object, _meta = object)
            push!(out, call(modern))
        end
        out
    end
    for loaded in (true, false)
        hook = M.USER_WIRE_LOWER; installed = hook[]
        loaded || (hook[] = (x, look) -> (x, false))    # as when StructTypes is not loaded
        try
            for (kind, x) in (loaded ? vcat(mapped, lowered) : filter(p -> p.first != "both", lowered)), hold in holders
                # A bare function is refused as state: it is not data
                x isa Function && hold === identity && continue
                out = try ways_out(hold(x)) catch e; x isa Function && e isa ArgumentError ? String[] : rethrow() end
                @test !any(contains("hunter2"), out)
            end
        finally
            hook[] = installed
        end
    end
    for (kind, x) in mapped, hold in holders
        for (message, values) in (("m", (; v = hold(x))), (hold(x), (;)))
            _, record = M.client_log_notification(Logging.Info, message, Main, "f", 1, values)
            @test !occursin("hunter2", record)
        end
    end
    @test M.wire_json([_red]) == "[1]"
    @test M.wire_json(_List(["ok", "hunter2"])) == "[\"ok\"]"
    # As the key of a dictionary
    @test M.wire_json(Dict(ann => 1)) == "{\"{\\\"accountName\\\":\\\"ann\\\"}\":1}"
    @test M.wire_json(Dict(_Masked("hunter2") => 1)) == "{\"***\":1}"
    # A string type by itself: as a tool's text, a resource, a prompt, a suggestion, a question
    for mask in (_Masked("hunter2"), _Mask("hunter2"))
        ways = mcp_server(name = "strings", version = "1",
            tools = [MCPTool(name = "t", description = "d", parameters = ToolParameter[], handler = _ -> mask)],
            resources = [MCPResource(uri = "v://1", name = "r", description = "d", data_provider = () -> mask)],
            prompts = [MCPPrompt(name = "p", description = "d", handler = _ -> mask,
                arguments = [PromptArgument(name = "a", description = "a")], completions = Dict("a" => (_ -> [mask])))])
        for (method, params) in (("tools/call", Dict("name" => "t")), ("resources/read", Dict("uri" => "v://1")),
                                 ("prompts/get", Dict("name" => "p")),
                                 ("completion/complete", Dict("ref" => Dict("type" => "ref/prompt", "name" => "p"),
                                                              "argument" => Dict("name" => "a", "value" => ""))))
            reply = process_message(ways, state, JSON.json(Dict("jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params)))
            @test occursin("***", reply) && !occursin("hunter2", reply)
        end
        @test elicit_request(mask).params["message"] == "***"
    end
    # To log a value does not use it up
    numbers = (i for i in Iterators.Stateful([1, 2, 3])); once = _Once(IOBuffer("read once"))
    for shown in (numbers, once, (numbers, ann), [once, ann])
        M.client_log_notification(Logging.Info, "x", Main, "f", 1, (; v = shown))
    end
    @test sum(numbers) == 6 && read(once.io, String) == "read once"
    # A field's `lower` runs once
    runs = Ref(0); counted = _CountedField(() -> (runs[] += 1; Dict("a" => 1)))
    @test M.wire_json(counted) == "{\"f\":{\"a\":1}}" && runs[] == 1
end

@testset "A mapping defined while a server runs is applied" begin
    # A server loop stays in the world it started in; this function is such a loop
    hook = ModelContextProtocol.USER_WIRE_LOWER
    function running_server()
        installed = hook[]
        late = @eval begin
            struct _Late; name::String; password::String; end
            StructTypes.StructType(::Type{_Late}) = StructTypes.Struct()
            StructTypes.excludes(::Type{_Late}) = (:password,)
            _Late("ann", "hunter2")
        end
        first_reply = ModelContextProtocol.wire_json([late])
        try    # as when StructTypes is loaded only now
            hook[] = @eval (x, look) -> x isa _Late ? ("late", true) : (x, false)
            (first_reply, ModelContextProtocol.wire_json(late))
        finally
            hook[] = installed
        end
    end
    @test running_server() == ("[{\"name\":\"ann\"}]", "\"late\"")
end

@testset "Numbers a client writes" begin
    seen = Ref{Any}(nothing)
    keep(args) = (seen[] = args; "ok")
    server = mcp_server(name = "numbers", version = "1", tools = [
        MCPTool(name = "n", description = "d", handler = keep,
            parameters = [ToolParameter(name = "n", type = "integer", description = "n"),
                          ToolParameter(name = "x", type = "number", description = "x")]),
        MCPTool(name = "raw", description = "d", handler = keep,
            input_schema = Dict{String,Any}("type" => "object"))])
    call(text; tool = "n") = JSON.parse(process_message(server, ServerState(),
        """{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"$tool","arguments":$text}}"""))
    # 10.0 is an integer to JSON Schema, wherever it stands
    for tool in ("n", "raw"), spelled in ("10", "10.0", "1e1")
        call("""{"n":$spelled,"list":[$spelled,2.0],"o":{"n":$spelled}}"""; tool)
        @test seen[]["n"] === 10
        @test seen[]["list"][1] === 10 && seen[]["list"][2] === 2
        @test seen[]["o"]["n"] === 10
    end
    call("""{"n":10.5}"""; tool = "raw"); @test seen[]["n"] === 10.5
    call("""{"x":-0.0}"""); @test seen[]["x"] === 0
    call("""{"x":[1.5,2,3.0]}"""; tool = "raw"); @test all(v -> v isa Float64, seen[]["x"])
    call("""{"x":[2,1.5]}"""; tool = "raw"); @test seen[]["x"][1] === 2 && seen[]["x"][2] === 1.5
    call("""{"n":1180591620717411303425}"""); @test seen[]["n"] === Float64(big(2)^70)
    # Outside the range of a Float64: refused, and the handler does not run
    for huge in ("1e400", "-1e400", "1" * "0"^400), text in ("""{"x":$huge}""", """{"x":[{"a":$huge}]}""")
        seen[] = nothing
        reply = call(text)
        @test reply.error.code == -32700 && reply.id == 1
        @test occursin("params.arguments.x", reply.error.message)
        @test seen[] === nothing
    end
    # An error's id, too
    @test ModelContextProtocol.parse_message("""{"jsonrpc":"2.0","id":1.0,"error":{"code":1,"message":"x"}}""").id === 1
end

@testset "A large message is read in time that grows with its size" begin
    parse_ = ModelContextProtocol.parse_message
    key = "k"^100_000
    call(arguments; meta = "") = """{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"n",$meta"arguments":$arguments}}"""
    modern = """"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"},"""
    parse_(call("{}")); parse_(call("{}"; meta = modern))
    # Bad text after many values under a long key: 1 s and more when each value's place was written out
    text = call("{\"$key\":[" * "1,"^100_000 * "\"\\ud800\"]}")
    seconds = @elapsed (reply = parse_(text))
    @test seconds < 1
    @test reply isa JSONRPCError && ncodeunits(reply.error.message) < 1000
    # The same for a value of the wrong kind
    text = """{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","clientInfo":{"name":"a","version":"1"},"capabilities":{"experimental":{"$key":{""" *
        join(("\"$i\":1" for i in 1:50_000), ",") * "}}}}}"
    @test (@elapsed try parse_(text) catch end) < 2
    # Many keys kept as a handler's state, or sent in a question
    many = Dict{String,Any}(string(i) => i for i in 1:50_000)
    @test (@elapsed ModelContextProtocol._frozen_json(many)) < 2
    # Many keys in a modern request, whose digest is made of sorted keys
    text = call("{" * join(("\"$i\":1.0" for i in 1:50_000), ",") * "}"; meta = modern)
    @test (@elapsed parse_(text)) < 2
end

@testset "Tokens and identity answers are checked like messages" begin
    read_ = ModelContextProtocol.read_json_object
    @test read_("""{"sub":"a","exp":10.0}""") == Dict{String,Any}("sub" => "a", "exp" => 10)
    for text in ("""{"sub":"\\ud800"}""", "[]", "1", "", """{"a":1e400}""")
        @test_throws Exception read_(replace(text, "\\\\" => "\\"))
    end
end
