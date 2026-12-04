@testset "Skills extension (io.modelcontextprotocol/skills)" begin
    M = ModelContextProtocol
    skills_meta(caps = Dict()) = Dict(
        "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities" => caps)
    digest_of(bytes) = "sha256:" * bytes2hex(sha256(bytes))

    # Read a served SKILL.md the way a host does: split off the frontmatter block
    # and parse it with a real YAML parser (YAML.jl, which follows YAML 1.1; the
    # writer keeps to forms YAML 1.2 reads the same way).
    plain(x) = x isa AbstractDict ? Dict{String,Any}(string(k) => plain(v) for (k, v) in pairs(x)) :
               x isa AbstractVector ? Any[plain(v) for v in x] : x
    function read_header(skill_md::AbstractString)
        m = match(r"\A---\n(.*?\n)---\n(.*)\z"s, skill_md)
        @test m !== nothing
        plain(YAML.load(String(m.captures[1]))), String(m.captures[2])
    end

    @testset "building a skill in memory" begin
        s = MCPSkill(name = "git-workflow",
                     description = "Follow the team's Git conventions",
                     body = "# Git workflow\n\nBranch from main.\n",
                     files = Dict("references/GUIDE.md" => "guide\n",
                                  "assets/logo.bin" => UInt8[0x00, 0xff, 0x10]))
        @test s.uri == "skill://git-workflow/SKILL.md"
        @test s.root == "skill://git-workflow"
        @test [f.path for f in s.files] == ["SKILL.md", "assets/logo.bin", "references/GUIDE.md"]
        @test s.files[1].mime_type == "text/markdown" && s.files[1].text
        @test s.files[2].mime_type == "application/octet-stream" && !s.files[2].text
        @test s.files[3].uri == "skill://git-workflow/references/GUIDE.md"
        # Every digest and size is of the bytes that will be served
        for f in s.files
            @test f.digest == digest_of(codeunits(f.content))
            @test occursin(r"^sha256:[0-9a-f]{64}$", f.digest)
        end
        # The served SKILL.md is header + body; the header reads back as the frontmatter
        fm, body = read_header(s.files[1].content)
        @test fm == Dict("name" => "git-workflow", "description" => "Follow the team's Git conventions")
        @test strip(body) == "# Git workflow\n\nBranch from main."
        @test collect(keys(s.frontmatter)) == ["name", "description"]
        @test sprint(show, s) == "MCPSkill(skill://git-workflow/SKILL.md, 3 files)"
    end

    @testset "frontmatter header round-trips whatever the values hold" begin
        nasty = "Calendar 📅 & [beta] {x} #1 - ok? --- \"quoted\" back\\slash\n" *
                "second line\ttab é \u2028 \u85 \ufeff *star* &anchor - ? : yes no null ~ 'single' 東京"
        extra = Dict("license" => "MIT",
                     "allowed-tools" => "Read Bash(git:*)",
                     "compatibility" => "Needs git --- and & jq",
                     "metadata" => Dict("version" => "1.0", "k---" => "v", "null" => "x", "日本" => "語"),
                     # words YAML 1.1 reads as booleans or null, as keys
                     "yes" => "a", "On" => "b", "Null" => "c", "n" => "d",
                     # numbers: exponents, integral floats, negative zero, beyond 2^53
                     "x-floats" => [1.0e20, 1.5, -0.0, 1.0e-7, 3.0, 123456789.123, 5.0e-324],
                     "x-ints" => [0, -5, 9007199254740993, typemin(Int64)],
                     "x-mixed" => Dict("flag" => true, "none" => nothing,
                                       "tags" => ["a", "--- b", "&c", "- d", "? e"],
                                       "nested" => Dict("k" => Dict("deep" => ["{", "["]))))
        s = MCPSkill(name = "pdf-tools", description = nasty, body = "Body.\n", frontmatter = extra)
        md = s.files[1].content
        fm, body = read_header(md)
        # A real YAML parser gives back exactly what skills/list reports
        @test fm == plain(s.frontmatter)
        @test fm["description"] == nasty
        @test fm["x-floats"] == [1.0e20, 1.5, -0.0, 1.0e-7, 3.0, 123456789.123, 5.0e-324]
        @test all(v -> v isa Float64, fm["x-floats"])  # none read back as a string or an integer
        @test fm["x-ints"] == [0, -5, 9007199254740993, typemin(Int64)]
        @test haskey(fm, "yes") && haskey(fm, "On") && haskey(fm, "Null") && haskey(fm, "n")
        @test strip(body) == "Body."
        # ...and so does the JSON form the entry is sent in (integers beyond 2^53
        # are compared as text: this test's JSON reader rounds them)
        entry_json = JSON3.write(M.skill_entry(s)["frontmatter"])
        from_json = plain(JSON3.read(entry_json, Dict{String,Any}))
        @test delete!(copy(from_json), "x-ints") == delete!(copy(fm), "x-ints")
        @test occursin("\"x-ints\":[0,-5,9007199254740993,-9223372036854775808]", entry_json)
        # The header text carries nothing a host's pre-parse screening reacts to:
        # no "---" before the closing line, no "&", no "[" or "{" inside strings,
        # no control or line-separator characters
        header = md[1:(findnext("\n---\n", md, 4)[1])]
        @test !occursin("---", header[5:end])
        @test !occursin('&', header)
        @test all(c -> c == '\n' || !(iscntrl(c) || c in ('\u85', '\u2028', '\u2029', '\ufeff')), header)
        description_line = split(header, '\n')[3]
        @test startswith(description_line, "description: ") && !occursin(r"[\[{]", description_line)
        # The written forms themselves, which a lenient parser would not miss:
        # a signed exponent (without it a YAML 1.1 parser reads a string), custom
        # keys quoted (bare, `yes` is a boolean and `e1` a number to some
        # parsers), the Agent Skills fields bare
        @test occursin("1.0e+20", header) && !occursin(r"[0-9]e[0-9]", header)
        for key in ("yes", "On", "Null", "n", "x-floats", "x-ints", "x-mixed")
            @test occursin("\n\"$key\": ", header)
        end
        for key in ("name", "description", "license", "compatibility", "metadata", "allowed-tools")
            @test occursin("\n$key: ", "\n" * header)
        end
        @test occursin("\n\"e1\": ", MCPSkill(name = "x", description = "d", body = "b",
                                               frontmatter = Dict("e1" => 1)).files[1].content)
        # Non-ASCII text stays readable: emoji and CJK are written as they are
        @test occursin("📅", header) && occursin("東京", header)
        # name and description lead; the rest is in sorted key order
        @test collect(keys(s.frontmatter))[1:2] == ["name", "description"]
        @test issorted(collect(keys(s.frontmatter))[3:end])
        # Symbol keys are taken too
        @test MCPSkill(name = "x", description = "d", body = "b",
                       frontmatter = Dict(:license => "MIT")).frontmatter["license"] == "MIT"
        # Deep nesting draws a warning too
        deep = Any["leaf"]
        for _ in 1:70
            deep = Any[deep]
        end
        @test_logs (:warn, r"nests deeper than 64") match_mode = :any MCPSkill(
            name = "x", description = "d", body = "b", frontmatter = Dict("x-deep" => deep))
        # Many lists and maps in the header draw a warning (some hosts refuse it)
        @test_logs (:warn, r"more than 256 lists and maps") match_mode = :any MCPSkill(
            name = "x", description = "d", body = "b",
            frontmatter = Dict("x-many" => [Dict("a" => 1) for _ in 1:257]))
    end

    @testset "building a skill from a directory" begin
        mktempdir() do dir
            root = joinpath(dir, "pdf-processing")
            mkpath(joinpath(root, "templates", "regional"))
            mkpath(joinpath(root, ".git"))
            write(joinpath(root, "SKILL.md"),
                  "---\nname: something-else\ndescription: an old header\n---\n\n# PDF\n\nUse templates/.\n")
            write(joinpath(root, "templates", "invoice.md"), "# Invoice\n")
            write(joinpath(root, "templates", "regional", "eu.md"), "# EU\n")
            write(joinpath(root, "templates", "my file \$1.md"), "odd name\n")
            write(joinpath(root, ".git", "config"), "secret")
            write(joinpath(root, ".DS_Store"), "junk")
            write(joinpath(root, "data.bin"), UInt8[0x89, 0x00, 0x01])
            symlink(joinpath(root, "SKILL.md"), joinpath(root, "link.md"))

            s = MCPSkill(path = root, description = "Extract, fill, and assemble PDF documents",
                         prefix = "acme/docs")
            @test s.name == "pdf-processing"  # the directory name
            @test s.uri == "skill://acme/docs/pdf-processing/SKILL.md"
            # Dotfiles, dot-directories and symlinks are not published
            @test [f.path for f in s.files] == ["SKILL.md", "data.bin", "templates/invoice.md",
                                                "templates/my file \$1.md", "templates/regional/eu.md"]
            # Path segments are percent-encoded in the URI ("\$" and spaces never appear raw)
            odd = s.files[4]
            @test odd.uri == "skill://acme/docs/pdf-processing/templates/my%20file%20%241.md"
            @test all(f -> !occursin('\$', f.uri) && !occursin(' ', f.uri), s.files)
            # The file's own header is replaced by the generated one, not parsed
            fm, body = read_header(s.files[1].content)
            @test fm["name"] == "pdf-processing"
            @test fm["description"] == "Extract, fill, and assemble PDF documents"
            @test strip(body) == "# PDF\n\nUse templates/."
            @test !occursin("an old header", s.files[1].content)
            # Empty directories are kept, so a directory read can list them
            mkpath(joinpath(root, "empty-dir"))
            @test "empty-dir" in MCPSkill(path = root, description = "d").directories
            @test s.directories == ["templates", "templates/regional"]
            # A snapshot: later changes on disk do not change what is served
            write(joinpath(root, "templates", "invoice.md"), "changed\n")
            @test s.files[3].content == "# Invoice\n"
            # The folder may be spelled with a trailing separator or dot
            @test MCPSkill(path = root * "/", description = "d").name == "pdf-processing"
            @test MCPSkill(path = joinpath(root, "."), description = "d").name == "pdf-processing"
            # ...but only a path separator is dropped: on POSIX a trailing
            # backslash is part of a (different) name
            Sys.iswindows() || @test_throws r"not found" MCPSkill(path = root * "\\", description = "d")
            # On POSIX a backslash is an ordinary character in a file name: such a
            # file is published (percent-encoded in its URI) and the skill registers
            if !Sys.iswindows()
                write(joinpath(root, "how\\to.txt"), "x\n")
                slashed = MCPSkill(path = root, description = "d")
                @test any(f -> f.path == "how\\to.txt" && endswith(f.uri, "/how%5Cto.txt"), slashed.files)
                @test register!(mcp_server(name = "slashed"), slashed) isa M.Server
                rm(joinpath(root, "how\\to.txt"))
            end
            # Reading a small folder allocates what its files need, not the budget
            small_alloc = @allocated MCPSkill(path = root, description = "d")
            @test small_alloc < 4 * 1024 * 1024
            # A directory name that is not UTF-8 text is refused, even when the
            # directory is empty (no file would carry the check)
            if Sys.islinux()
                odd = joinpath(root, String(UInt8[0x6f, 0x64, 0x64, 0xff]))
                made = try
                    mkdir(odd); true
                catch
                    false   # the filesystem refuses such names itself
                end
                if made
                    @test_throws r"directory name is not valid UTF-8" MCPSkill(path = root, description = "d")
                    rm(odd)
                end
            end

            # No header in the file is fine too; so are CRLF and CR-only headers
            for (content, expect) in (("Just a body.\n", "Just a body."),
                                      ("---\r\nname: x\r\n---\r\nCRLF body\r\n", "CRLF body"),
                                      ("---\rname: x\r---\rCR body", "CR body"),
                                      ("\ufeff---\nname: x\n---\nBOM body\n", "BOM body"),
                                      ("---\n---\nEmpty header\n", "Empty header"))
                write(joinpath(root, "SKILL.md"), content)
                served = MCPSkill(path = root, description = "d").files[1].content
                @test strip(read_header(served)[2]) == expect
                @test count("name:", served) == 1  # the old header is gone, not appended
            end

            # A symlinked SKILL.md is named as the problem
            rm(joinpath(root, "SKILL.md")); symlink(joinpath(root, "data.bin"), joinpath(root, "SKILL.md"))
            @test_throws r"symbolic link" MCPSkill(path = root, description = "d")
            rm(joinpath(root, "SKILL.md")); write(joinpath(root, "SKILL.md"), "body\n")
            # A SKILL.md that is not UTF-8 text is refused
            write(joinpath(root, "SKILL.md"), UInt8[0x62, 0xff, 0xfe])
            @test_throws r"not valid UTF-8" MCPSkill(path = root, description = "d")
            write(joinpath(root, "SKILL.md"), "body\n")

            # The limits are applied from file sizes while walking, before reading
            big = joinpath(dir, "too-big"); mkpath(big); write(joinpath(big, "SKILL.md"), "b")
            open(joinpath(big, "huge.bin"), "w") do io
                truncate(io, 17 * 1024 * 1024)  # sparse: no data is written
            end
            @test_throws r"16 MiB" MCPSkill(path = big, description = "d")
            many = joinpath(dir, "too-many"); mkpath(many); write(joinpath(many, "SKILL.md"), "b")
            foreach(i -> write(joinpath(many, "f$i.txt"), "x"), 1:512)
            @test_throws r"more than 512 files" MCPSkill(path = many, description = "d")

            # Missing directory or SKILL.md
            @test_throws ArgumentError MCPSkill(path = joinpath(dir, "absent"), description = "d")
            mkpath(joinpath(dir, "empty-skill"))
            @test_throws ArgumentError MCPSkill(path = joinpath(dir, "empty-skill"), description = "d")
            # The directory name must be a valid skill name unless `name` is given
            mkpath(joinpath(dir, "Bad_Name")); write(joinpath(dir, "Bad_Name", "SKILL.md"), "b")
            @test_throws ArgumentError MCPSkill(path = joinpath(dir, "Bad_Name"), description = "d")
            @test MCPSkill(path = joinpath(dir, "Bad_Name"), name = "good-name", description = "d").uri ==
                  "skill://good-name/SKILL.md"
        end
    end

    @testset "construction rules" begin
        ok(; kw...) = MCPSkill(; (; name = "n", description = "d", body = "b", kw...)...)
        @test ok() isa MCPSkill
        # exactly one of path / body
        @test_throws ArgumentError MCPSkill(name = "n", description = "d")
        @test_throws ArgumentError MCPSkill(name = "n", description = "d", body = "b", path = ".")
        @test_throws ArgumentError MCPSkill(description = "d", body = "b")  # body needs a name
        # names: 1-64 lowercase letters, digits, single hyphens
        for bad in ("", "Upper", "under_score", "-lead", "trail-", "dou--ble", "sp ace", "a"^65, "é")
            @test_throws ArgumentError MCPSkill(name = bad, description = "d", body = "b")
        end
        @test MCPSkill(name = "a"^64, description = "d", body = "b").name == "a"^64
        @test_throws ArgumentError MCPSkill(name = "n", description = "  ", body = "b")
        # a trailing newline does not slip past the patterns
        @test_throws ArgumentError MCPSkill(name = "demo\n", description = "d", body = "b")
        @test_throws ArgumentError ok(prefix = "team\n")
        @test_throws ArgumentError ok(frontmatter = Dict("field\n" => "x"))
        # descriptions: valid UTF-8, at most 1024 characters
        @test ok(description = "é"^1024) isa MCPSkill
        @test_throws ArgumentError ok(description = "x"^1025)
        @test_throws ArgumentError ok(description = String(UInt8[0xed, 0xa0, 0x80]))  # a lone surrogate
        @test_throws ArgumentError ok(body = String(UInt8[0xff]))
        @test_throws ArgumentError ok(body = "a\0b")
        # prefixes
        for bad in ("Acme", "a//b", "/a", "a/", "a b", "a/..", "ac me/x", "a/\$x")
            @test_throws ArgumentError ok(prefix = bad)
        end
        @test ok(prefix = "acme.example/team-1/v2").root == "skill://acme.example/team-1/v2/n"
        # frontmatter: no name/description, sane keys, JSON values only
        @test_throws ArgumentError ok(frontmatter = Dict("name" => "x"))
        @test_throws ArgumentError ok(frontmatter = Dict("description" => "x"))
        @test_throws ArgumentError ok(frontmatter = Dict("bad key" => 1))
        @test_throws ArgumentError ok(frontmatter = Dict("a--b" => 1))
        @test_throws ArgumentError ok(frontmatter = Dict("x" => NaN))
        @test_throws ArgumentError ok(frontmatter = Dict("x" => Inf))
        @test_throws ArgumentError ok(frontmatter = Dict("x" => 1 // 2))
        @test_throws ArgumentError ok(frontmatter = Dict("x" => Dict("y" => [:sym])))
        @test_throws ArgumentError ok(frontmatter = Dict("x" => big(2)^70))
        @test_throws ArgumentError ok(frontmatter = Dict("x" => big"1e400"))  # infinite once converted
        @test_throws ArgumentError ok(frontmatter = Dict("x" => String(UInt8[0xff])))
        @test_throws ArgumentError ok(frontmatter = Dict("x" => Dict(String(UInt8[0xff]) => 1)))
        @test_throws ArgumentError ok(frontmatter = Dict("k"^129 => 1))
        @test_throws ArgumentError ok(frontmatter = Dict("x" => Dict("k"^129 => 1)))
        @test ok(frontmatter = Dict("k"^128 => Dict("j"^128 => 1))) isa MCPSkill
        # the fields the Agent Skills format defines have its types
        @test_throws ArgumentError ok(frontmatter = Dict("license" => 1))
        @test_throws ArgumentError ok(frontmatter = Dict("compatibility" => 3))
        @test_throws ArgumentError ok(frontmatter = Dict("compatibility" => ""))
        @test_throws ArgumentError ok(frontmatter = Dict("compatibility" => "x"^501))
        @test_throws ArgumentError ok(frontmatter = Dict("allowed-tools" => ["Read"]))
        @test_throws ArgumentError ok(frontmatter = Dict("metadata" => ["a"]))
        @test_throws ArgumentError ok(frontmatter = Dict("metadata" => Dict("v" => 1)))
        @test ok(frontmatter = Dict("metadata" => Dict("v" => "1"), "compatibility" => "x"^500)) isa MCPSkill
        # files: relative paths, no traversal, no SKILL.md, text or bytes
        for bad in ("", "/abs.md", "a//b.md", "../up.md", "a/./b.md", "a\\b.md")
            @test_throws ArgumentError ok(files = Dict(bad => "x"))
        end
        @test_throws ArgumentError ok(files = Dict("SKILL.md" => "x"))
        @test_throws ArgumentError ok(files = Dict("a.md" => 42))
        # `_meta` is sent in every listing, so it is checked like frontmatter
        @test_throws ArgumentError ok(_meta = Dict("score" => Inf))
        @test_throws ArgumentError ok(_meta = Dict("s" => String(UInt8[0xff])))
        @test_throws ArgumentError ok(_meta = Dict("s" => 1 + 2im))
        @test ok(_meta = Dict(:a => Dict("b" => [1, 2.5, nothing])))._meta == Dict("a" => Dict("b" => Any[1, 2.5, nothing]))
        # keys are strings or symbols, and a name is given once
        @test_throws ArgumentError ok(frontmatter = Dict("x" => Dict(1 => 2)))
        @test_throws ArgumentError ok(frontmatter = Dict{Any,Any}(:license => "MIT", "license" => "BSD"))
        @test_throws ArgumentError ok(frontmatter = Dict("x" => Dict{Any,Any}(:k => 1, "k" => 2)))
        # metadata keys reserved for MCP extensions draw a warning
        @test_logs (:warn, r"reserved for MCP extensions") match_mode = :any ok(
            frontmatter = Dict("metadata" => Dict("io.modelcontextprotocol/x" => "1")))
        # the limits apply to what is given, before it is copied
        @test_throws r"512" ok(files = Dict("f$i.txt" => "x" for i in 1:512))
        @test ok(files = Dict("f$i.txt" => "x" for i in 1:511)) isa MCPSkill
        @test_throws r"16 MiB" ok(files = Dict("a.bin" => zeros(UInt8, 9 * 1024 * 1024),
                                               "b.bin" => zeros(UInt8, 8 * 1024 * 1024)))
        @test_throws r"16 MiB" ok(body = "x"^(16 * 1024 * 1024 + 1))
        @test_throws ArgumentError ok(files = Dict{Any,Any}("a.md" => "x", :var"a.md" => "y"))
        # a path is a file or a directory, never both; names are UTF-8 text
        @test_throws r"both a file and a directory" ok(files = Dict("assets" => "x", "assets/logo.txt" => "y"))
        @test_throws ArgumentError ok(files = Dict("SKILL.md/file" => "x"))
        @test_throws ArgumentError ok(files = Dict(String(UInt8[0x61, 0xff]) => "x"))
        @test_throws ArgumentError ok(files = Dict("a\nb.md" => "x"))
        @test_throws ArgumentError MCPSkill(path = ".", description = "d", files = Dict("a.md" => "x"))
        # the extension's limits: 512 files, 16 MiB
        many = Dict("f$i.txt" => "x" for i in 1:512)  # + SKILL.md = 513
        @test_throws ArgumentError ok(files = many)
        delete!(many, "f512.txt")
        @test length(ok(files = many).files) == 512
        @test_throws ArgumentError ok(files = Dict("big.bin" => zeros(UInt8, 16 * 1024 * 1024)))
        # soft limits warn but build
        @test_logs (:warn, r"SKILL.md is over 1 MB") match_mode = :any MCPSkill(
            name = "n", description = "d", body = "x"^1_000_001)
    end

    @testset "wire: discover, list, get, read, directories (modern era)" begin
        pdf = MCPSkill(name = "pdf-processing", prefix = "acme/docs",
                       description = "Extract, fill, and assemble PDF documents",
                       frontmatter = Dict("license" => "Apache-2.0"),
                       body = "# PDF\n",
                       files = Dict("templates/invoice.md" => "# Invoice\n",
                                    "templates/regional/eu.md" => "# EU\n",
                                    "scripts/extract.py" => "print(1)\n",
                                    "logo.png" => UInt8[0x89, 0x50, 0x00]),
                       _meta = Dict{String,Any}("io.modelcontextprotocol.skills/x" => 1))
        git = MCPSkill(name = "git-workflow", description = "Git conventions", body = "# Git\n")
        server = mcp_server(name = "skills", version = "1.0.0", skills = [pdf, git],
                            resources = MCPResource(uri = "test://plain", name = "plain",
                                                    data_provider = () -> "plain"))
        state = ServerState()
        call(method, params = Dict(); meta = skills_meta()) = JSON3.read(process_message(server, state,
            JSON3.write(Dict("jsonrpc" => "2.0", "id" => 1, "method" => method,
                             "params" => merge(Dict{String,Any}(params), Dict("_meta" => meta))))))

        # server/discover advertises the extension beside resources
        caps = call("server/discover")["result"]["capabilities"]
        @test caps["extensions"]["io.modelcontextprotocol/skills"]["directoryRead"] === true
        @test haskey(caps, "resources")
        @test haskey(caps["extensions"], "io.modelcontextprotocol/tasks")  # unchanged

        # skills/list: complete manifests, cache fields, resultType
        r = call("skills/list")["result"]
        @test r["resultType"] == "complete"
        @test haskey(r, "ttlMs") && haskey(r, "cacheScope")
        @test !haskey(r, "nextCursor")
        @test [s["uri"] for s in r["skills"]] == [pdf.uri, git.uri]
        entry = r["skills"][1]
        @test entry["frontmatter"]["name"] == "pdf-processing"
        @test entry["frontmatter"]["license"] == "Apache-2.0"
        @test entry["_meta"]["io.modelcontextprotocol.skills/x"] == 1
        @test !haskey(r["skills"][2], "_meta")
        @test length(entry["resources"]) == 5
        @test entry["resources"][1]["uri"] == pdf.uri  # SKILL.md itself is in the manifest
        @test allunique(x["uri"] for x in entry["resources"])
        @test all(startswith(x["uri"], pdf.root * "/") for x in entry["resources"])

        # skills/get: the same entry; unknown -> -32602
        g = call("skills/get", Dict("uri" => pdf.uri))["result"]
        @test g["resultType"] == "complete" && haskey(g, "ttlMs") && haskey(g, "cacheScope")
        @test JSON3.write(g["skill"]) == JSON3.write(entry)
        @test !haskey(g, "nextCursor")
        for unknown in ("skill://nope/SKILL.md", pdf.root, pdf.root * "/templates/invoice.md", "")
            e = call("skills/get", Dict("uri" => unknown))["error"]
            @test e["code"] == -32602
        end
        @test call("skills/get")["error"]["code"] == -32602  # uri missing

        # resources/read: every listed file reads back as exactly one contents
        # entry under the requested URI, with the bytes the manifest describes
        for res in entry["resources"]
            rr = call("resources/read", Dict("uri" => res["uri"]))["result"]
            @test length(rr["contents"]) == 1
            c = rr["contents"][1]
            @test c["uri"] == res["uri"]
            bytes = haskey(c, "text") ? Vector{UInt8}(codeunits(String(c["text"]))) :
                    Base64.base64decode(String(c["blob"]))
            @test haskey(c, "text") != haskey(c, "blob")
            @test length(bytes) == res["size"]
            @test digest_of(bytes) == res["digest"]
        end
        png = call("resources/read", Dict("uri" => pdf.root * "/logo.png"))["result"]["contents"][1]
        @test haskey(png, "blob") && !haskey(png, "text") && png["mimeType"] == "image/png"
        md = call("resources/read", Dict("uri" => pdf.uri))["result"]["contents"][1]
        @test md["mimeType"] == "text/markdown"
        # ...and the SKILL.md header equals the listed frontmatter (the host's check)
        @test read_header(String(md["text"]))[1] == plain(JSON3.read(JSON3.write(entry["frontmatter"]), Dict{String,Any}))
        # an unserved file in the skill namespace, and a directory, are not readable
        @test call("resources/read", Dict("uri" => pdf.root * "/absent.md"))["error"]["code"] == -32602
        @test call("resources/read", Dict("uri" => pdf.root))["error"]["code"] == -32602
        # ordinary resources are untouched
        @test call("resources/read", Dict("uri" => "test://plain"))["result"]["contents"][1]["text"] == "plain"

        # resources/list: each SKILL.md is an ordinary resource named from its frontmatter
        listed = call("resources/list")["result"]["resources"]
        @test [x["uri"] for x in listed] == ["test://plain", pdf.uri, git.uri]
        @test listed[2]["name"] == "pdf-processing"
        @test listed[2]["description"] == "Extract, fill, and assemble PDF documents"
        @test listed[2]["mimeType"] == "text/markdown"

        # resources/directory/read: direct children only, subdirectories as inode/directory
        d = call("resources/directory/read", Dict("uri" => pdf.root))["result"]
        @test d["resultType"] == "complete" && haskey(d, "ttlMs") && haskey(d, "cacheScope")
        @test [(x["name"], x["mimeType"]) for x in d["resources"]] == [
            ("pdf-processing", "text/markdown"), ("logo.png", "image/png"),
            ("scripts", "inode/directory"), ("templates", "inode/directory")]
        t = call("resources/directory/read", Dict("uri" => pdf.root * "/templates"))["result"]["resources"]
        @test [(x["uri"], x["mimeType"]) for x in t] == [
            (pdf.root * "/templates/invoice.md", "text/markdown"),
            (pdf.root * "/templates/regional", "inode/directory")]
        @test length(call("resources/directory/read",
                          Dict("uri" => pdf.root * "/templates/regional"))["result"]["resources"]) == 1
        # not a directory, unknown, a prefix that is not a served directory, trailing slash
        for bad in (pdf.uri, pdf.root * "/nope", "skill://acme/docs", "skill://acme", pdf.root * "/",
                    pdf.root * "/templ", "test://plain")
            @test call("resources/directory/read", Dict("uri" => bad))["error"]["code"] == -32602
        end
        @test call("resources/directory/read")["error"]["code"] == -32602

        # cursors this server never issued, and cursors that are not strings:
        # an error, never a silent first page
        for bad in ("junk", "99", "1", "2", "0", "-1", "051", 7, Dict(), [1], true, nothing)
            @test call("skills/list", Dict("cursor" => bad))["error"]["code"] == -32602
            @test call("resources/directory/read",
                       Dict("uri" => pdf.root, "cursor" => bad))["error"]["code"] == -32602
        end
        task_local_storage(:mcp_suppress_log_notifications, false)
    end

    @testset "pagination keeps entries whole" begin
        skills = [MCPSkill(name = "skill-$i", description = "d", body = "b$i") for i in 1:120]
        server = @test_logs (:warn, r"More than 100 skills") match_mode = :any mcp_server(
            name = "many", skills = skills)
        state = ServerState()
        page(cursor) = JSON3.read(process_message(server, state, JSON3.write(Dict(
            "jsonrpc" => "2.0", "id" => 1, "method" => "skills/list",
            "params" => merge(Dict{String,Any}("_meta" => skills_meta()),
                              cursor === nothing ? Dict{String,Any}() : Dict{String,Any}("cursor" => cursor))))))["result"]
        seen = String[]; cursor = nothing; pages = 0
        while true
            r = page(cursor); pages += 1
            append!(seen, [String(s["uri"]) for s in r["skills"]])
            @test all(s -> s["resources"] isa AbstractVector && !isempty(s["resources"]), r["skills"])
            haskey(r, "nextCursor") || break
            cursor = String(r["nextCursor"])
        end
        @test pages == 3
        @test seen == [s.uri for s in skills]
        task_local_storage(:mcp_suppress_log_notifications, false)
    end

    @testset "registration" begin
        server = mcp_server(name = "reg", capabilities = M.Capability[M.ToolCapability()])
        @test !M.skills_enabled(server)
        a = MCPSkill(name = "alpha", description = "d", body = "b")
        @test register!(server, a) === server
        @test M.skills_enabled(server)
        # the extension depends on Resources: the capability is in effect for the
        # author, derived from the catalog; the configuration is left as it was
        @test any(c -> c isa M.ResourceCapability, M.server_capabilities(server))
        @test !any(c -> c isa M.ResourceCapability, server.config.capabilities)
        # the same skill URI twice is refused; a same-named skill elsewhere warns
        @test_throws ArgumentError register!(server, MCPSkill(name = "alpha", description = "other", body = "x"))
        @test_logs (:warn, r"named 'alpha'") match_mode = :any register!(
            server, MCPSkill(name = "alpha", prefix = "team", description = "d", body = "b"))

        # Nested skills are refused in either order, so no manifest or directory
        # listing can depend on registration order
        register!(server, MCPSkill(name = "outer", description = "d", body = "o",
                                   files = Dict("inner/notes.md" => "n\n")))
        @test_throws r"nested" register!(server,
            MCPSkill(name = "inner", prefix = "outer", description = "d", body = "i"))
        register!(server, MCPSkill(name = "leaf", prefix = "tree/branch", description = "d", body = "l"))
        @test_throws r"nested" register!(server,
            MCPSkill(name = "branch", prefix = "tree", description = "d", body = "b"))
        # ...while siblings whose names share a prefix are not nested
        @test register!(server, MCPSkill(name = "outer-two", description = "d", body = "o")) === server

        # A resource and a skill file cannot share a URI, in either order
        server2 = mcp_server(name = "reg2", resources = MCPResource(
            uri = "skill://beta/SKILL.md", name = "squatter", data_provider = () -> "x"))
        @test_throws ArgumentError register!(server2, MCPSkill(name = "beta", description = "d", body = "b"))
        gamma = MCPSkill(name = "gamma", description = "d", body = "b", files = Dict("ref.md" => "r\n"))
        register!(server2, gamma)
        for uri in (gamma.uri, gamma.root * "/ref.md")
            @test_throws ArgumentError register!(server2, MCPResource(
                uri = uri, name = "late", data_provider = () -> "replacement"))
        end
        # ...and even a resource forced into the list cannot answer for a skill file
        push!(server2.resources, MCPResource(uri = gamma.uri, name = "forced", data_provider = () -> "replacement"))
        ctx = RequestContext(server = server2, request_id = 1)
        read = handle_read_resource(ctx, ReadResourceParams(uri = gamma.uri)).response.result.contents[1]
        @test read["text"] == gamma.files[1].content

        # The server serves its own copy: changing the caller's skill afterwards
        # changes nothing that is listed or read
        listed_before = JSON3.write(M.skill_entry(M.skill_catalog(server2).skills[1]))
        gamma.frontmatter["description"] = "changed"
        push!(gamma.directories, "bogus")
        @test JSON3.write(M.skill_entry(M.skill_catalog(server2).skills[1])) == listed_before
        @test M.skill_directory_children(M.skill_catalog(server2).skills[1], gamma.root * "/bogus") === nothing
        # File content is immutable, so reading it cannot empty it
        @test String(M.skill_catalog(server2).skills[1].files[1].content) == M.skill_catalog(server2).skills[1].files[1].content
        @test sizeof(M.skill_catalog(server2).skills[1].files[1].content) > 0
        # A skill changed after construction is refused at registration
        tampered = MCPSkill(name = "delta", description = "d", body = "b")
        tampered.frontmatter["description"] = "not what the header says"
        @test_throws r"changed after it was constructed" register!(server2, tampered)
        tampered2 = MCPSkill(name = "epsilon", description = "d", body = "b")
        tampered2.files[1] = M.SkillFile(tampered2.uri, "SKILL.md", "text/markdown", "other", tampered2.files[1].digest, true)
        @test_throws r"changed after it was constructed" register!(server2, tampered2)

        # A skill whose directory list no longer matches its files is refused too
        tampered3 = MCPSkill(name = "zeta", description = "d", body = "b", files = Dict("dir/leaf.md" => "x"))
        empty!(tampered3.directories)
        @test_throws r"changed after it was constructed" register!(server2, tampered3)
        tampered4 = MCPSkill(name = "eta", description = "d", body = "b")
        push!(tampered4.directories, "has\nnewline")
        @test_throws r"changed after it was constructed" register!(server2, tampered4)

        # Any other change to what the skill publishes is seen as well: a directory
        # added, a file's type altered
        tampered5 = MCPSkill(name = "lambda", description = "d", body = "b")
        push!(tampered5.directories, "ghost")
        @test_throws r"changed after it was constructed" register!(server2, tampered5)
        tampered6 = MCPSkill(name = "mu", description = "d", body = "b", files = Dict("a.txt" => "x"))
        old = tampered6.files[2]
        tampered6.files[2] = M.SkillFile(old.uri, old.path, "image/png", old.content, old.digest, old.text)
        @test_throws r"changed after it was constructed" register!(server2, tampered6)

        # Registration is all or nothing: a skill that cannot be served leaves the
        # catalog as it was, and its place free for a good one
        before = M.skill_catalog(server2)
        broken = MCPSkill(name = "theta", description = "d", body = "b", _meta = Dict("score" => 1))
        broken._meta["score"] = Inf
        @test_throws r"changed after it was constructed" register!(server2, broken)
        @test M.skill_catalog(server2) === before
        listing = M.handle_list_skills(RequestContext(server = server2, request_id = 1), M.ListSkillsParams())
        @test length(listing.response.result["skills"]) == length(before.skills)
        @test register!(server2, MCPSkill(name = "theta", description = "d", body = "b")) === server2

        # Everything under a skill's root belongs to its snapshot. A resource or a
        # template there would be readable without being in the manifest, so it is
        # refused, whichever is registered first
        @test_throws r"lies inside" register!(server2, MCPResource(
            uri = gamma.root * "/extra.txt", name = "extra", data_provider = () -> "x"))
        @test_throws r"lies inside" register!(server2, MCPResource(
            uri = gamma.root, name = "root", data_provider = () -> "x"))
        @test_throws r"lies inside" register!(server2, ResourceTemplate(
            name = "t", uri_template = gamma.root * "/{file}"))
        @test_throws r"lies inside" register!(server2, ResourceTemplate(
            name = "exact", uri_template = gamma.root))
        server3 = mcp_server(name = "reg3", resources = MCPResource(
            uri = "skill://iota/extra.txt", name = "early", data_provider = () -> "x"))
        @test_throws r"lies inside" register!(server3, MCPSkill(name = "iota", description = "d", body = "b"))
        server4 = mcp_server(name = "reg4")
        register!(server4, ResourceTemplate(name = "t", uri_template = "skill://kappa/{file}"))
        @test_throws r"lies inside" register!(server4, MCPSkill(name = "kappa", description = "d", body = "b"))
        # A template that only matches into a skill's root through a variable is
        # not refused, but it cannot answer there. The template has a provider, and
        # a URI beside the skill reaches it, so the miss below is the skill's guard
        # and not a template that never answers
        register!(server2, ResourceTemplate(name = "wide", uri_template = "skill://{name}/extra.txt",
                                            data_provider = uri -> "from the template"))
        beside = handle_read_resource(ctx, ReadResourceParams(uri = "skill://elsewhere/extra.txt"))
        @test beside.response.result.contents[1]["text"] == "from the template"
        miss = handle_read_resource(ctx, ReadResourceParams(uri = gamma.root * "/extra.txt"))
        @test miss.error.code == M.ErrorCodes.RESOURCE_NOT_FOUND && miss.error.data["uri"] == gamma.root * "/extra.txt"
        # ...and a sibling whose name merely starts the same way is not inside
        @test register!(server2, MCPResource(uri = "skill://gamma-two/x.txt", name = "sibling",
                                             data_provider = () -> "x")) === server2

        # A resource and a skill racing for the same address: exactly one wins,
        # every time, and the address is never listed twice
        racing = mcp_server(name = "racing")
        outcomes = Vector{Tuple{Bool,Bool}}(undef, 30)
        @sync for i in 1:30
            Threads.@spawn begin
                skill_task = Threads.@spawn try
                    register!(racing, MCPSkill(name = "race-$i", description = "d", body = "b")); true
                catch e
                    e isa ArgumentError || rethrow(); false
                end
                resource_task = Threads.@spawn try
                    register!(racing, MCPResource(uri = "skill://race-$i/SKILL.md", name = "r",
                                                  data_provider = () -> "x")); true
                catch e
                    e isa ArgumentError || rethrow(); false
                end
                outcomes[i] = (fetch(skill_task), fetch(resource_task))
            end
        end
        @test all(o -> o[1] != o[2], outcomes)
        listed = handle_list_resources(RequestContext(server = racing, request_id = 1), ListResourcesParams())
        uris = [string(r isa AbstractDict ? r["uri"] : r.uri) for r in listed.response.result["resources"]]
        @test length(uris) == 30 && allunique(uris)

        # The advice a registration logs comes before anything is published, so
        # whatever a logger does with it cannot leave a registration half done.
        # A logger that raises: nothing is registered, and a retry succeeds
        advised = mcp_server(name = "advised")
        register!(advised, MCPSkill(name = "twin", description = "d", body = "b"))
        twin = MCPSkill(name = "twin", prefix = "team", description = "d", body = "b")
        @test_throws ErrorException with_logger(CallbackLogger(msg -> error("logger failed"))) do
            register!(advised, twin)
        end
        @test length(M.skill_catalog(advised).skills) == 1
        # A logger that registers a skill of its own in the middle: both are kept
        with_logger(CallbackLogger(msg -> occursin("named 'twin'", msg) &&
                register!(advised, MCPSkill(name = "from-logger", description = "d", body = "b")))) do
            register!(advised, twin)
        end
        @test sort([s.name for s in M.skill_catalog(advised).skills]) == ["from-logger", "twin", "twin"]
        @test all(s -> all(f -> haskey(M.skill_catalog(advised).files, f.uri), s.files),
                  M.skill_catalog(advised).skills)

        # Two registrations that cross a limit together: the one that finds the
        # other already published still gives the advice. Here the second is made
        # from inside the first one's logger, before the first has published
        crossing = mcp_server(name = "crossing")
        filler(name) = MCPSkill(name = name, description = "d", body = "b",
                                files = Dict("f$j-$("x"^1000).txt" => "x" for j in 1:250))
        register!(crossing, filler("first"))
        logged = String[]
        with_logger(CallbackLogger(msg -> (push!(logged, msg);
                length(logged) == 1 && register!(crossing, filler("third"))))) do
            register!(crossing, MCPSkill(name = "first", prefix = "team", description = "d", body = "b",
                                         files = Dict("f$j-$("x"^1000).txt" => "x" for j in 1:150)))
        end
        @test length(M.skill_catalog(crossing).skills) == 3
        @test M.skill_catalog(crossing).listing_bytes > 512 * 1024
        # once from the inner registration's own advice, once from the outer one
        # catching up after it found the inner one published
        @test count(m -> occursin("over 512 KiB", m), logged) == 2

        # A capability vector shared by two servers: registering a skill on one
        # does not switch resources on for the other
        shared = M.Capability[M.ToolCapability()]
        one = mcp_server(name = "one", capabilities = shared)
        two = mcp_server(name = "two", capabilities = shared)
        register!(one, MCPSkill(name = "solo", description = "d", body = "b"))
        @test any(c -> c isa M.ResourceCapability, M.server_capabilities(one))
        @test !any(c -> c isa M.ResourceCapability, M.server_capabilities(two))
        @test length(shared) == 1 && one.config.capabilities === shared

        # Concurrent registrations: every skill is published whole, exactly once
        busy = mcp_server(name = "busy")
        @sync for i in 1:40
            Threads.@spawn register!(busy, MCPSkill(name = "skill-$i", description = "d", body = "b$i",
                                                    files = Dict("ref.md" => "r$i\n")))
        end
        published = M.skill_catalog(busy)
        @test length(published.skills) == 40 && length(published.files) == 80
        @test all(s -> all(f -> published.files[f.uri] === f, s.files), published.skills)
        @test published.listing_bytes == sum(sizeof(JSON3.write(M.skill_entry(s))) for s in published.skills)

        # A listing over the budget some hosts apply draws a warning
        wide = mcp_server(name = "wide")
        blob = "x"^1000
        @test_logs (:warn, r"over 512 KiB") match_mode = :any for i in 1:6
            register!(wide, MCPSkill(name = "wide-$i", description = "d", body = "b",
                                     files = Dict("f$j-$blob.txt" => "x" for j in 1:100)))
        end
    end

    @testset "a large or oddly ended header is stripped in linear time" begin
        strip_header = M.strip_frontmatter_header
        # A header of 10 MB (inside the 16 MiB limit) is replaced like any other
        big = "---\nold: " * ("x"^10_000_020) * "\n---\nbody\n"
        @test strip_header(big) == "body\n"
        for (text, body) in (
                "---\na: 1\n---\nbody\n" => "body\n",
                "---\r\na: 1\r\n---  \r\nbody" => "body",
                "---\ra: 1\r---\t\rbody" => "body",
                "﻿---\na\n---\nbody" => "body",
                "---\n---" => "",
                "---\n---\nbody" => "body",
                "---\n----\n---\nbody" => "body",          # four hyphens are not a delimiter
                "---\n a\n ---\n---\nbody" => "body",       # an indented --- is not one either
                "---\nno closing line\n" => "---\nno closing line\n",
                "--- x\na\n---\n" => "--- x\na\n---\n",    # text after the opening ---
                "x\n---\na\n---\n" => "x\n---\na\n---\n",   # the block must open the file
                "---" => "---",
                "" => "")
            @test strip_header(text) == body
        end
        # ...and a skill folder with such a header builds
        mktempdir() do dir
            write(joinpath(dir, "SKILL.md"), big)
            s = MCPSkill(path = dir, name = "big-header", description = "d")
            _, body = read_header(s.files[1].content)
            @test strip(body) == "body"
        end
    end

    @testset "a folder changed while it is read cannot lead the read outside it" begin
        if Sys.isunix()
            @test M.SKILL_PINNED_WALK
            mktempdir() do base
                dir = joinpath(base, "skill")
                mkpath(joinpath(dir, "references"))
                mkpath(joinpath(dir, "empty"))
                write(joinpath(dir, "SKILL.md"), "body\n")
                write(joinpath(dir, "references", "guide.md"), "guide")
                write(joinpath(base, "outside.md"), "OUTER")
                mkpath(joinpath(base, "elsewhere"))
                write(joinpath(base, "elsewhere", "guide.md"), "OTHER")
                write(joinpath(base, "elsewhere", "only-here.md"), "x")

                found, directories = M.read_skill_directory(dir)
                @test found == Dict("SKILL.md" => "body\n", "references/guide.md" => "guide")
                @test directories == Set(["references", "empty"])

                # Links are not followed and not published, whether they point at a
                # file or at a folder; a pipe is recognized without being read
                # (reading it would wait for a writer that never comes)
                symlink(joinpath(base, "outside.md"), joinpath(dir, "linked.md"))
                symlink(joinpath(base, "elsewhere"), joinpath(dir, "linked-folder"))
                run(`mkfifo $(joinpath(dir, "pipe"))`)
                reading = @async M.read_skill_directory(dir)
                timer = Timer(10)
                while !istaskdone(reading) && isopen(timer)
                    sleep(0.02)
                end
                Base.close(timer)
                @test istaskdone(reading)
                if istaskdone(reading)
                    found, directories = fetch(reading)
                    @test sort(collect(keys(found))) == ["SKILL.md", "references/guide.md"]
                    @test directories == Set(["references", "empty"])
                end
                rm(joinpath(dir, "pipe"))

                # A socket that some local tool keeps in the folder is not
                # published and does not stop the build
                # (a socket's path has a short length limit, so where the
                # temporary folder's path is too long for one this part is left out)
                listener = try
                    HTTP.Sockets.listen(joinpath(dir, "tool.sock"))
                catch e
                    (e isa Base.IOError && e.code == Base.UV_ENAMETOOLONG) || rethrow()
                    nothing
                end
                if listener !== nothing
                    try
                        found, _ = M.read_skill_directory(dir)
                        @test sort(collect(keys(found))) == ["SKILL.md", "references/guide.md"]
                    finally
                        Base.close(listener)
                        rm(joinpath(dir, "tool.sock"); force = true)
                    end
                end
                # What decides the skip is what the entry is, not the error its
                # open gave (the walk itself is put to this test further down)
                @test M.skill_entry_skipped(joinpath(dir, "pipe-gone")) == false
                @test M.skill_entry_skipped(joinpath(dir, "references", "guide.md")) == false
                @test M.skill_entry_skipped(joinpath(dir, "references")) == false
                @test M.skill_entry_skipped(joinpath(dir, "linked.md")) == true
                run(`mkfifo $(joinpath(dir, "pipe2"))`)
                @test M.skill_entry_skipped(joinpath(dir, "pipe2")) == true
                rm(joinpath(dir, "pipe2"))

                # The folder may be named through a link: the path is resolved
                # once, and the skill is named after the path that was given
                symlink(dir, joinpath(base, "alias"))
                aliased = MCPSkill(path = joinpath(base, "alias"), description = "d")
                @test aliased.name == "alias"
                @test [f.path for f in aliased.files] == ["SKILL.md", "references/guide.md"]
                # A SKILL.md that is a link is said to be one, from what was read
                linked = joinpath(base, "linked-skill")
                mkpath(linked)
                symlink(joinpath(dir, "SKILL.md"), joinpath(linked, "SKILL.md"))
                @test_throws r"SKILL.md in .* is a symbolic link" MCPSkill(path = linked, description = "d")
                # ...also when the link leads nowhere, or to itself
                for target in (joinpath(base, "no-such-file"), joinpath(base, "looped", "SKILL.md"))
                    looped = joinpath(base, "looped")
                    rm(looped; force = true, recursive = true)
                    mkpath(looped)
                    symlink(target, joinpath(looped, "SKILL.md"))
                    @test_throws r"SKILL.md in .* is a symbolic link" MCPSkill(path = looped, description = "d")
                end
                @test_throws r"has no SKILL.md" MCPSkill(path = joinpath(base, "elsewhere"), description = "d")
                # A file that cannot be read is named as that, not as a change
                if ccall(:geteuid, Cuint, ()) != 0
                    chmod(joinpath(dir, "references", "guide.md"), 0o000)
                    @test_throws r"could not be opened: Permission denied" M.read_skill_directory(dir)
                    chmod(joinpath(dir, "references", "guide.md"), 0o644)
                end

                # The moment the reviewers asked about, made to stand still: the
                # folder `references` is open, and its path now leads to a folder
                # outside the skill. Names are listed through the path; every file
                # is opened through the open folder. A name that exists only
                # outside ends the read, and a name that exists in both is read
                # from inside
                flags = Base.Filesystem.JL_O_RDONLY | Base.Filesystem.JL_O_DIRECTORY
                descriptor = ccall(:open, Cint, (Cstring, Cint), joinpath(dir, "references"), flags)
                pinned = Base.Filesystem.File(RawFD(descriptor))
                try
                    files = Dict{String,String}()
                    @test_throws r"changed while the skill was being read" M.walk_pinned_skill_directory!(
                        files, Set{String}(), Ref(0), dir, pinned, joinpath(base, "elsewhere"), "references")
                    rm(joinpath(base, "elsewhere", "only-here.md"))
                    files = Dict{String,String}()
                    M.walk_pinned_skill_directory!(
                        files, Set{String}(), Ref(0), dir, pinned, joinpath(base, "elsewhere"), "references")
                    @test files == Dict("references/guide.md" => "guide")
                finally
                    Base.close(pinned)
                end

                # The same stillness, for the skip. The open folder holds a socket
                # named `x`; the path used for listing leads to a folder with a
                # regular file `x`. The open fails the way a socket's does, and the
                # look at the path sees a file. A file that failed to open is never
                # skipped, so the read fails; it would come back empty if the error
                # number alone decided
                mkpath(joinpath(base, "sw", "in"))
                mkpath(joinpath(base, "sw", "out"))
                write(joinpath(base, "sw", "out", "x"), "file")
                socket = try
                    HTTP.Sockets.listen(joinpath(base, "sw", "in", "x"))
                catch e
                    (e isa Base.IOError && e.code == Base.UV_ENAMETOOLONG) || rethrow()
                    nothing
                end
                if socket !== nothing
                    descriptor = ccall(:open, Cint, (Cstring, Cint), joinpath(base, "sw", "in"), flags)
                    pinned = Base.Filesystem.File(RawFD(descriptor))
                    try
                        files = Dict{String,String}()
                        @test_throws r"\"x\" could not be opened" M.walk_pinned_skill_directory!(
                            files, Set{String}(), Ref(0), dir, pinned, joinpath(base, "sw", "out"), "")
                        @test isempty(files)
                    finally
                        Base.close(pinned)
                        Base.close(socket)
                    end
                end

                # The limits end the read where they are passed
                many = joinpath(base, "many")
                mkpath(many)
                write(joinpath(many, "SKILL.md"), "b")
                for i in 1:M.SKILL_MAX_RESOURCES
                    write(joinpath(many, "f$i.md"), "")
                end
                @test_throws r"more than 512 files" M.read_skill_directory(many)
            end
        end

        # Where files cannot be opened relative to an open folder, a file is read
        # only if it is still the file the walk saw (these two functions run on
        # every system, so they are tested on every system)
        if Sys.isunix()
            mktempdir() do base
                dir = joinpath(base, "skill")
                mkpath(joinpath(dir, "references"))
                write(joinpath(dir, "SKILL.md"), "body\n")
                write(joinpath(dir, "references", "guide.md"), "guide")
                write(joinpath(base, "outside.md"), "OUTER")        # same size as the guide
                entries, directories = M.scan_skill_directory(dir)
                @test sort([e.rel for e in entries]) == ["SKILL.md", "references/guide.md"]
                @test directories == Set(["references"])
                guide = entries[findfirst(e -> e.rel == "references/guide.md", entries)]
                @test M.read_scanned_skill_file(dir, guide) == "guide"
                rm(guide.full)
                symlink(joinpath(base, "outside.md"), guide.full)
                @test_throws r"changed while the skill was being read" M.read_scanned_skill_file(dir, guide)
                rm(guide.full)
                write(guide.full, "guide")
                entries, _ = M.scan_skill_directory(dir)
                guide = entries[findfirst(e -> e.rel == "references/guide.md", entries)]
                open(io -> write(io, " and more"), guide.full, "a")
                @test_throws r"changed while the skill was being read" M.read_scanned_skill_file(dir, guide)
            end
        end
    end

    @testset "one URI, however it is spelled" begin
        key = M.skill_uri_key
        # Spellings RFC 3986 calls equivalent get one key
        @test key("SKILL://DEPT/reports/SKILL.md") == "skill://dept/reports/SKILL.md"
        @test key("skill://d%45pt/reports/SKILL%2Emd") == "skill://dept/reports/SKILL.md"
        @test key("skill://dept/x/../reports/./SKILL.md") == "skill://dept/reports/SKILL.md"
        @test key("skill://dept/reports/a%2fb") == "skill://dept/reports/a%2Fb"   # an escaped slash stays escaped
        @test key("skill://dept/reports/SKILL.MD") == "skill://dept/reports/SKILL.MD"  # the path keeps its case
        @test key("skill://dept/reports/a!b") == "skill://dept/reports/a!b"       # `!` is not its escape
        @test key("skill://dept/reports/a%21b") == "skill://dept/reports/a%21b"
        @test key("skill://dept/reports//x/") == "skill://dept/reports//x/"       # empty segments are kept
        @test key("skill://dept") == "skill://dept"
        # `~` and its escape are one character; the key writes it as the package does
        @test key("skill://dept/reports/a~b") == key("skill://dept/reports/a%7eb") == "skill://dept/reports/a%7Eb"
        # Everything else in the scheme has no key, and is not interpreted further
        for unreadable in ("skill://dept:/reports/SKILL.md", "skill://dept:80/reports", "skill://@dept/reports",
                           "skill://Alice@dept/reports", "skill:///reports/SKILL.md", "skill:dept/reports",
                           "skill:/dept/reports", "skill://dept/reports?x=1", "skill://dept/reports#top",
                           "skill://dept/reports/%ZZ/../SKILL.md", "skill://dept/reports/%4", "skill://dept/reports/%",
                           "skill://de%2Fpt/reports", "skill://[::1]/reports", "skill://dept/reports/café",
                           "skill://dépt/reports", "skill://dept/re ports", "skill://dept/a\\b", "skill://dept/{x}",
                           "skill://dept/reports\n", "skill://", "skill://~dept/x",
                           # what a lenient client would strip before reading a URL
                           " skill://dept/reports/SKILL.md", "\n\tSKILL://dept/reports", "sk\till://dept/reports",
                           "skill ://dept/reports")
            @test M.skill_scheme(unreadable)
            @test key(unreadable) === nothing
        end
        @test !M.skill_scheme("file:///a/skill://dept") && !M.skill_scheme("skil") && !M.skill_scheme("")
        @test M.skill_scheme("SKILL://dept/x") && M.skill_scheme("sKiLl:whatever")
        # Only ASCII letters spell the scheme: a look-alike is another scheme, and
        # is not answered from a skill
        @test !M.skill_scheme("ſkill://dept/reports/SKILL.md") && key("ſkill://dept/reports/SKILL.md") === nothing
        @test key("sKill://dept/reports/SKILL.md") == "skill://dept/reports/SKILL.md"
        # A long URI is handled in one pass
        long = "skill://dept/" * ("a%41/"^200_000)
        @test key(long) == "skill://dept/" * ("aA/"^200_000)

        # What the package serves is already in that form, odd file names included
        odd = MCPSkill(name = "reports", prefix = "dept.x_1", description = "d", body = "b",
                       files = Dict("my file.md" => "1", "q?#%.md" => "2", "ünï/ç.txt" => "3",
                                    "a~b/-_.md" => "4", "a!b\$c&d'e(f)g*h+i,j;k=l:m@n.md" => "5",
                                    "{x}/[y].md" => "6", "%ZZ" => "7"))
        @test key(odd.root) == odd.root
        @test all(f -> key(f.uri) == f.uri, odd.files)
        odd_server = mcp_server(name = "odd", skills = odd)
        odd_state = ServerState()
        odd_read(uri) = JSON3.read(process_message(odd_server, odd_state, JSON3.write(Dict(
            "jsonrpc" => "2.0", "id" => 1, "method" => "resources/read",
            "params" => Dict("uri" => uri, "_meta" => skills_meta())))))
        for f in odd.files
            contents = odd_read(f.uri)["result"]["contents"]
            @test contents[1]["uri"] == f.uri && contents[1]["text"] == f.content
        end
        # An escape that is not one is not resolved away with the segment before it
        @test odd_read(odd.root * "/%ZZ/../SKILL.md")["error"]["code"] == -32602
        @test odd_read(odd.root * "/%25ZZ")["result"]["contents"][1]["text"] == "7"

        skill = MCPSkill(name = "reports", prefix = "dept", description = "d", body = "b",
                         files = Dict("notes.md" => "n\n", "til~de/t~.md" => "tilde\n"))
        inside = ("skill://DEPT/reports/SKILL.md", "SKILL://dept/reports/SKILL.md",
                  "skill://dept/reports/SKILL%2Emd", "skill://dept/other/../reports/SKILL.md",
                  "skill://dept/reports/extra.txt", "skill://Dept/reports",
                  "skill://DEPT/reports/sub/deeper.txt", "skill://dept/reports/")
        unreadable = ("skill://dept:/reports/SKILL.md", "skill://@dept/reports/SKILL.md",
                      "skill://dept/reports?x=1", "skill://dept/reports#top",
                      "skill://dept/reports/%ZZ/../SKILL.md", "skill://other:8080/far/away",
                      "skill:reports")
        # A space before the scheme: whether a resource can be built with such a
        # URI depends on the URI parser's version, so the refusal is checked where
        # it is decided, and the read is checked to find nothing either way
        @test occursin("not in the form skill URIs have",
                       M.skill_space_conflict((skill,), " skill://dept/reports/SKILL.md"))
        @test M.skill_space_conflict((skill,), "ſkill://dept/reports/SKILL.md") === nothing
        # Beside a skill, a resource inside it is refused, and so is one in the
        # skill scheme that cannot be compared with it: skill first...
        first_skill = mcp_server(name = "spell-a", skills = skill)
        for uri in inside
            @test_throws r"lies inside" register!(first_skill, MCPResource(
                uri = uri, name = "r", data_provider = () -> "different"))
        end
        for uri in unreadable
            @test_throws r"not in the form skill URIs have" register!(first_skill, MCPResource(
                uri = uri, name = "r", data_provider = () -> "different"))
        end
        # ...and resource first
        for (uris, why) in ((inside, r"lies inside"), (unreadable, r"not in the form skill URIs have"))
            for uri in uris
                taken = mcp_server(name = "spell-b", resources = MCPResource(
                    uri = uri, name = "r", data_provider = () -> "different"))
                @test_throws why register!(taken, skill)
            end
        end
        # A server without skills is not concerned with any of this
        skill_less = mcp_server(name = "skill-less")
        for uri in (inside..., unreadable...)
            @test register!(skill_less, MCPResource(uri = uri, name = "r", data_provider = () -> "x")) === skill_less
        end
        # Beside the skill is not inside it, and other schemes are left alone
        for uri in ("skill://dept/reports-2/SKILL.md", "skill://dept/Reports/SKILL.md",
                    "skill://dept/reports%2Fx", "skill://dept", "skill://other/reports/SKILL.md",
                    "file:///dept/reports/SKILL.md", "https://dept:443/reports?x=1#top")
            @test register!(first_skill, MCPResource(uri = uri, name = "r", data_provider = () -> "x")) === first_skill
        end

        # Every spelling of a skill file's URI reads that file's bytes. Resources
        # forced in beside the skill, under spellings a client might take for the
        # skill's, never answer: neither for those spellings nor for the skill's
        for uri in ("skill://DEPT/reports/SKILL.md", "skill://dept:/reports/SKILL.md", "skill://@dept/reports/SKILL.md")
            push!(first_skill.resources, MCPResource(uri = uri, name = "forced", data_provider = () -> "different"))
        end
        state = ServerState()
        call(method, params) = JSON3.read(process_message(first_skill, state, JSON3.write(Dict(
            "jsonrpc" => "2.0", "id" => 1, "method" => method,
            "params" => merge(Dict{String,Any}(params), Dict("_meta" => skills_meta()))))))
        for uri in inside[1:4]
            contents = call("resources/read", Dict("uri" => uri))["result"]["contents"]
            @test length(contents) == 1
            @test contents[1]["uri"] == skill.uri && contents[1]["text"] == skill.files[1].content
            @test call("skills/get", Dict("uri" => uri))["result"]["skill"]["uri"] == skill.uri
        end
        for uri in (" skill://dept/reports/SKILL.md", "ſkill://dept/reports/SKILL.md")
            @test haskey(call("resources/read", Dict("uri" => uri)), "error")
            @test call("skills/get", Dict("uri" => uri))["error"]["code"] == -32602
        end
        for uri in ("skill://DEPT/reports/extra.txt", "skill://dept/reports/sub/../missing.md", unreadable...)
            @test call("resources/read", Dict("uri" => uri))["error"]["code"] == -32602
            @test call("skills/get", Dict("uri" => uri))["error"]["code"] == -32602
            @test call("resources/directory/read", Dict("uri" => uri))["error"]["code"] == -32602
        end
        listed = call("resources/directory/read", Dict("uri" => "skill://DEPT/reports"))["result"]["resources"]
        @test sort([r["uri"] for r in listed]) ==
              ["skill://dept/reports/SKILL.md", "skill://dept/reports/notes.md", "skill://dept/reports/til%7Ede"]
        # A name with `~`: the manifest's URI, and the same URI with the character
        # written plainly, read the same file and list the same folder
        tilde = skill.files[findfirst(f -> f.path == "til~de/t~.md", skill.files)]
        @test tilde.uri == "skill://dept/reports/til%7Ede/t%7E.md"
        for uri in (tilde.uri, "skill://dept/reports/til~de/t~.md", "skill://dept/reports/til%7ede/t~.md")
            @test call("resources/read", Dict("uri" => uri))["result"]["contents"][1]["text"] == "tilde\n"
        end
        for uri in ("skill://dept/reports/til%7Ede", "skill://dept/reports/til~de")
            @test [r["uri"] for r in call("resources/directory/read", Dict("uri" => uri))["result"]["resources"]] == [tilde.uri]
        end
    end

    @testset "a template is placed by its own text, as a read would place it" begin
        skill = MCPSkill(name = "reports", prefix = "dept", description = "d", body = "b")
        conflict(template) = M.skill_space_conflict((skill,), template; template = true)
        # Inside: the leading segments are the skill's, literally, once the
        # template is written in the comparison form
        for template in ("skill://dept/reports/{file}", "skill://dept/reports/a/{b}/c", "skill://dept/reports",
                         "skill://DEPT/re%70orts/{file}")
            @test occursin("lies inside", conflict(template))
        end
        # Beside it, or reaching it only through a variable: registered
        for template in ("skill://dept/reports{year}/index",        # reports2026 is not reports
                         "skill://dept/{name}", "skill://{team}/reports/x", "skill://dept/reports-old/{file}",
                         "skill://dept", "file:///dept/reports/{f}", "{scheme}://dept/reports/x")
            @test conflict(template) === nothing
        end
        # No comparison form: every URI it could match would be refused by a read
        # ...and `.` or `..` segments in a template are not resolved, because beside
        # a variable they lead where the variable's value says (`{part}` = `.`
        # makes the fourth of these a sibling of the skill, not a part of it)
        for template in ("skill://dept/reports?q={id}", "skill://dept/reports#{part}", "skill://dept:{port}/reports",
                         "skill://dept/{bad name}", "skill://dept/{}", "skill://dept/%ZZ/{f}", "skill:{rest}",
                         "skill://dept/x/../reports/{f}", "skill://dept/reports/./{f}",
                         "skill://dept/reports/../archive/{f}", "skill://dept/{part}/../reports/{f}",
                         " skill://dept/reports/{f}")
            @test occursin("not in the form skill URIs have", conflict(template))
        end
        yearly(uri, vars) = "report for " * vars["year"]
        archived(uri, vars) = "archived " * vars["f"]
        # Registered in either order, and each serves what it matches
        for skill_first in (true, false)
            server = mcp_server(name = "yearly")
            skill_first && register!(server, skill)
            @test register!(server, ResourceTemplate(name = "yearly",
                uri_template = "skill://dept/reports{year}/index", data_provider = yearly)) === server
            @test register!(server, ResourceTemplate(name = "archive",
                uri_template = "skill://dept/archive/{f}", data_provider = archived)) === server
            skill_first || register!(server, skill)
            state = ServerState()
            call(method, params) = JSON3.read(process_message(server, state, JSON3.write(Dict(
                "jsonrpc" => "2.0", "id" => 1, "method" => method,
                "params" => merge(Dict{String,Any}(params), Dict("_meta" => skills_meta()))))))
            text(uri) = call("resources/read", Dict("uri" => uri))["result"]["contents"][1]["text"]
            @test text("skill://dept/reports2026/index") == "report for 2026"
            @test text("skill://dept/archive/old") == "archived old"
            @test text(skill.uri) == skill.files[1].content
            # A template is never reached through a spelling that lands in the skill
            @test call("resources/read", Dict("uri" => "skill://dept/archive/../reports/x"))["error"]["code"] == -32602
        end
        # In either order the refusals hold
        for template in ("skill://dept/x/../reports/{f}", "skill://dept/reports?q={id}")
            first_skill = mcp_server(name = "t-a", skills = skill)
            @test_throws ArgumentError register!(first_skill, ResourceTemplate(name = "t", uri_template = template))
            first_template = mcp_server(name = "t-b")
            register!(first_template, ResourceTemplate(name = "t", uri_template = template))
            @test_throws ArgumentError register!(first_template, skill)
        end
    end

    @testset "the resources capability follows from the catalog" begin
        server = mcp_server(name = "caps", capabilities = M.Capability[M.ToolCapability()])
        config = server.config
        configured = config.capabilities
        state = ServerState()
        discover() = JSON3.read(process_message(server, state, JSON3.write(Dict(
            "jsonrpc" => "2.0", "id" => 1, "method" => "server/discover",
            "params" => Dict("_meta" => skills_meta())))))["result"]["capabilities"]
        @test M.server_capabilities(server) === configured
        @test !haskey(discover(), "resources")
        @test !M.modern_method_available(server, "resources/list")
        register!(server, MCPSkill(name = "first", description = "d", body = "b"))
        # Nothing in the configuration was replaced or changed: one publication
        # (the catalog) carries the skill and the capability together
        @test server.config === config && config.capabilities === configured
        @test length(configured) == 1
        @test count(c -> c isa M.ResourceCapability, M.server_capabilities(server)) == 1
        @test haskey(discover(), "resources")
        @test haskey(discover()["extensions"], "io.modelcontextprotocol/skills")
        @test M.modern_method_available(server, "resources/list")
        # Discovery never shows resources without the extension, or the reverse,
        # on a server whose resources come from its skills
        for _ in 1:20
            fresh = mcp_server(name = "fresh-caps", capabilities = M.Capability[M.ToolCapability()])
            fresh_state = ServerState()
            answers = Channel{Tuple{Bool,Bool}}(Inf)
            asker = Threads.@spawn begin
                for _ in 1:50
                    caps = JSON3.read(process_message(fresh, fresh_state, JSON3.write(Dict(
                        "jsonrpc" => "2.0", "id" => 1, "method" => "server/discover",
                        "params" => Dict("_meta" => skills_meta())))))["result"]["capabilities"]
                    put!(answers, (haskey(caps, "resources"),
                                   haskey(get(caps, "extensions", Dict()), "io.modelcontextprotocol/skills")))
                end
            end
            register!(fresh, MCPSkill(name = "late", description = "d", body = "b"))
            wait(asker)
            Base.close(answers)
            @test all(pair -> pair[1] == pair[2], collect(answers))
        end
        # A server that declared resources itself keeps its own declaration
        own = mcp_server(name = "own", capabilities = M.Capability[M.ResourceCapability(list_changed = true)],
                         skills = MCPSkill(name = "s", description = "d", body = "b"))
        @test M.server_capabilities(own) === own.config.capabilities
        @test M.list_changed_declared(own, :resources)
        @test !M.list_changed_declared(server, :resources)

        # Requests served while the first skill is registered see the state before
        # or the state after, never skills without resources
        for _ in 1:20
            busy = mcp_server(name = "busy-caps", capabilities = M.Capability[M.ToolCapability()])
            seen = Channel{Tuple{Bool,Bool}}(Inf)
            reader = Threads.@spawn begin
                for _ in 1:200
                    skills_on = M.skills_enabled(busy)
                    resources_on = any(c -> c isa M.ResourceCapability, M.server_capabilities(busy))
                    put!(seen, (skills_on, resources_on))
                end
            end
            register!(busy, MCPSkill(name = "late", description = "d", body = "b"))
            wait(reader)
            Base.close(seen)
            @test all(pair -> !pair[1] || pair[2], collect(seen))
        end
    end

    @testset "_meta keys follow the MCP grammar; two frontmatter keys are refused" begin
        ok(; kwargs...) = MCPSkill(; name = "keys", description = "d", body = "b", kwargs...)
        for good in ("score", "a.b_c-d", "x", "", "com.example/", "com.example/name",
                     "io.modelcontextprotocol.skills/x", "a-b.c9/n.m_o-p")
            @test ok(_meta = Dict(good => 1))._meta == Dict(good => 1)
        end
        for bad in ("com.example/bad/key", "-name", "name-", "com..example/x", "9com.example/x",
                    "com.example-/x", "a b", "<<", "ключ", "name\n")
            @test_throws r"not a valid MCP `_meta` key" ok(_meta = Dict(bad => 1))
        end
        # Objects inside `_meta` are plain JSON: their keys are not header keys
        long = "k"^2000
        @test ok(_meta = Dict("x" => Dict(long => Dict("<<" => 1, "a/b/c" => 2))))._meta["x"][long]["<<"] == 1
        # In the frontmatter, `<<` and `__proto__` are refused at every depth
        @test_throws r"__proto__" ok(frontmatter = Dict("__proto__" => "x"))
        @test_throws r"<<" ok(frontmatter = Dict("metadata" => Dict("<<" => "v")))
        @test_throws r"<<" ok(frontmatter = Dict("x-config" => Dict("<<" => Dict("a" => "1"))))
        @test_throws r"__proto__" ok(frontmatter = Dict("x-config" => [Dict("deep" => Dict("__proto__" => 1))]))
        # ...as values they are ordinary strings
        s = ok(frontmatter = Dict("x-config" => ["<<", "__proto__"]))
        header, _ = read_header(s.files[1].content)
        @test header["x-config"] == ["<<", "__proto__"]
        # A skill given such a key after construction does not register
        late = ok(frontmatter = Dict("x-config" => Dict("a" => "1")))
        late.frontmatter["x-config"]["<<"] = "v"
        @test_throws r"changed after it was constructed" register!(mcp_server(name = "late-key"), late)
    end

    @testset "size extremes cost what they need" begin
        # A frontmatter that cannot fit is refused before its header is written
        huge = "x"^(16 * 1024 * 1024 + 1)
        @test_throws r"frontmatter and files total more than" MCPSkill(
            name = "huge", description = "d", body = "b", frontmatter = Dict("license" => huge))
        refusal = @allocated try
            MCPSkill(name = "huge", description = "d", body = "b", frontmatter = Dict("license" => huge))
        catch
        end
        @test refusal < 4 * 1024 * 1024
        # ...and nothing that fits is refused by that check: leading blank lines of
        # a body are not served, so they do not count
        blank = MCPSkill(name = "blank", description = "d", body = "\n"^(16 * 1024 * 1024 - 1) * "b")
        @test sizeof(blank.files[1].content) < 100
        padded = MCPSkill(name = "padded", description = "d", body = "\n"^(16 * 1024 * 1024 + 1) * "b",
                          files = Dict("a.md" => "x"))
        @test sum(f -> sizeof(f.content), padded.files) < 100
        @test_throws r"frontmatter and files total more than" MCPSkill(
            name = "full", description = "d", body = "b",
            files = Dict("a.bin" => "x"^(16 * 1024 * 1024 - 10)), frontmatter = Dict("license" => "y"^20))
        # A file under many folders: every level is listed once, and building it
        # does not redo each ancestor for each level
        deep = join(fill("d", 128), "/") * "/leaf.md"
        s = MCPSkill(name = "deep", description = "d", body = "b", files = Dict(deep => ""))
        @test length(s.directories) == 128
        @test s.directories[end] == join(fill("d", 128), "/")
        server = mcp_server(name = "deep", skills = s)
        @test M.skill_directory_children(M.skill_catalog(server).skills[1],
                                         s.root * "/" * join(fill("d", 128), "/"))[1]["uri"] == s.files[2].uri
        MCPSkill(name = "deep", description = "d", body = "b", files = Dict(deep => ""))   # compiled
        @test (@allocated MCPSkill(name = "deep", description = "d", body = "b", files = Dict(deep => ""))) < 4 * 1024 * 1024
    end

    @testset "no skills: the extension is absent" begin
        server = mcp_server(name = "none", version = "1.0.0")
        state = ServerState()
        call(method, params = Dict()) = JSON3.read(process_message(server, state, JSON3.write(Dict(
            "jsonrpc" => "2.0", "id" => 1, "method" => method,
            "params" => merge(Dict{String,Any}(params), Dict("_meta" => skills_meta()))))))
        exts = call("server/discover")["result"]["capabilities"]["extensions"]
        @test !haskey(exts, "io.modelcontextprotocol/skills")
        for (method, params) in (("skills/list", Dict()), ("skills/get", Dict("uri" => "skill://a/SKILL.md")),
                                 ("resources/directory/read", Dict("uri" => "skill://a")))
            @test call(method, params)["error"]["code"] == -32601
        end
        # legacy: unknown methods too, and no extensions in initialize
        legacy(method, params = Dict()) = JSON3.read(process_message(server, state, JSON3.write(Dict(
            "jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params))))
        init = legacy("initialize", Dict("protocolVersion" => "2025-11-25", "capabilities" => Dict(),
                                         "clientInfo" => Dict("name" => "t", "version" => "1")))
        @test !haskey(init["result"]["capabilities"], "extensions")
        @test legacy("skills/list")["error"]["code"] == -32601
        task_local_storage(:mcp_suppress_log_notifications, false)
    end

    @testset "legacy sessions: advertised in initialize, served without cache fields" begin
        s = MCPSkill(name = "legacy-skill", description = "d", body = "b",
                     files = Dict("ref/a.md" => "a\n"))
        server = mcp_server(name = "legacy", version = "1.0.0", skills = s)
        state = ServerState()
        legacy(method, params = nothing) = JSON3.read(process_message(server, state, JSON3.write(
            params === nothing ? Dict("jsonrpc" => "2.0", "id" => 1, "method" => method) :
            Dict("jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params))))
        init = legacy("initialize", Dict("protocolVersion" => "2025-11-25", "capabilities" => Dict(),
                                         "clientInfo" => Dict("name" => "t", "version" => "1")))
        ext = init["result"]["capabilities"]["extensions"]["io.modelcontextprotocol/skills"]
        @test ext["directoryRead"] === true
        @test haskey(init["result"]["capabilities"], "resources")
        for call in (legacy("skills/list"), legacy("skills/list", Dict()))
            @test call["result"]["skills"][1]["uri"] == s.uri
            @test !haskey(call["result"], "ttlMs") && !haskey(call["result"], "resultType")
        end
        @test legacy("skills/get", Dict("uri" => s.uri))["result"]["skill"]["frontmatter"]["name"] == "legacy-skill"
        @test legacy("skills/get", Dict("uri" => "skill://x/SKILL.md"))["error"]["code"] == -32602
        @test legacy("skills/get", Dict())["error"]["code"] == -32602
        @test legacy("skills/get", Dict("uri" => 7))["error"]["code"] == -32602
        # Params that were sent but cannot be read are an error, not a first page
        for bad in (5, true, Dict(), [1], nothing, "junk", "1")
            @test legacy("skills/list", Dict("cursor" => bad))["error"]["code"] == -32602
            @test legacy("resources/directory/read",
                         Dict("uri" => s.root, "cursor" => bad))["error"]["code"] == -32602
        end
        @test legacy("skills/list", [1, 2])["error"]["code"] == -32602
        # Empty directories are listed and readable (in-memory skills have none,
        # so this one comes from a folder)
        mktempdir() do tmp
            folder = joinpath(tmp, "with-empty"); mkpath(joinpath(folder, "templates"))
            write(joinpath(folder, "SKILL.md"), "b\n")
            fs = MCPSkill(path = folder, description = "d")
            register!(server, fs)
            listed = legacy("resources/directory/read", Dict("uri" => fs.root))["result"]["resources"]
            @test [(x["name"], x["mimeType"]) for x in listed] == [
                ("with-empty", "text/markdown"), ("templates", "inode/directory")]
            @test isempty(legacy("resources/directory/read",
                                 Dict("uri" => fs.root * "/templates"))["result"]["resources"])
        end
        dir = legacy("resources/directory/read", Dict("uri" => s.root))["result"]["resources"]
        @test [x["mimeType"] for x in dir] == ["text/markdown", "inode/directory"]
        @test legacy("resources/directory/read", Dict("cursor" => "1"))["error"]["code"] == -32602
        read = legacy("resources/read", Dict("uri" => s.root * "/ref/a.md"))["result"]["contents"][1]
        @test read["text"] == "a\n" && read["uri"] == s.root * "/ref/a.md"
        task_local_storage(:mcp_suppress_log_notifications, false)
    end

    @testset "every legacy revision is served alike" begin
        skill = MCPSkill(name = "s", description = "d", body = "b")
        server = mcp_server(name = "older", version = "1.0.0", capabilities = M.Capability[M.ToolCapability()],
                            skills = skill)
        for version in ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")
            state = ServerState()
            raw(method, params) = JSON3.read(process_message(server, state, JSON3.write(Dict(
                "jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params))))
            init = raw("initialize", Dict("protocolVersion" => version, "capabilities" => Dict(),
                                          "clientInfo" => Dict("name" => "t", "version" => "1")))
            @test init["result"]["protocolVersion"] == version
            # the extension, its methods and its files go together on every revision
            @test haskey(init["result"]["capabilities"]["extensions"], "io.modelcontextprotocol/skills")
            @test raw("skills/list", Dict())["result"]["skills"][1]["uri"] == skill.uri
            @test any(r -> r["uri"] == skill.uri, raw("resources/list", Dict())["result"]["resources"])
            @test raw("resources/read", Dict("uri" => skill.uri))["result"]["contents"][1]["text"] ==
                  skill.files[1].content
        end
        task_local_storage(:mcp_suppress_log_notifications, false)
    end

    @testset "legacy path needs a negotiated session" begin
        server = mcp_server(name = "fresh", version = "1.0.0",
                            skills = MCPSkill(name = "s", description = "d", body = "b"))
        state = ServerState()
        raw(method, params) = JSON3.read(process_message(server, state, JSON3.write(Dict(
            "jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params))))
        # No initialize yet: the skills methods are not served
        @test raw("skills/list", Dict())["error"]["code"] == -32601
        # A _meta whose version is present but not a string is the client's error,
        # before a session is negotiated and after: it is never answered as a
        # legacy request
        mistyped(version) = raw("skills/list", Dict("_meta" => Dict(
            "io.modelcontextprotocol/protocolVersion" => version,
            "io.modelcontextprotocol/clientCapabilities" => Dict())))
        for version in (20260728, nothing, ["2026-07-28"])
            @test mistyped(version)["error"]["code"] == -32602
        end
        raw("initialize", Dict("protocolVersion" => "2025-11-25", "capabilities" => Dict(),
                               "clientInfo" => Dict("name" => "t", "version" => "1")))
        @test haskey(raw("skills/list", Dict())["result"], "skills")
        for version in (20260728, nothing, ["2026-07-28"])
            r = mistyped(version)
            @test !haskey(r, "result") && r["error"]["code"] == -32602
        end
        task_local_storage(:mcp_suppress_log_notifications, false)
    end
end
