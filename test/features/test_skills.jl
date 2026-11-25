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
        # the extension depends on Resources: the capability is declared for the author
        @test any(c -> c isa M.ResourceCapability, server.config.capabilities)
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
        # not refused, but it cannot answer there: the read finds nothing
        register!(server2, ResourceTemplate(name = "wide", uri_template = "skill://{name}/extra.txt"))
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
        @test any(c -> c isa M.ResourceCapability, one.config.capabilities)
        @test !any(c -> c isa M.ResourceCapability, two.config.capabilities)
        @test length(shared) == 1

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
        # No initialize yet, and a _meta whose version is not a string is not a
        # modern request: the skills methods are not served
        r = raw("skills/list", Dict("_meta" => Dict(
            "io.modelcontextprotocol/protocolVersion" => 20260728,
            "io.modelcontextprotocol/clientCapabilities" => Dict())))
        @test haskey(r, "error")
        @test raw("skills/list", Dict())["error"]["code"] == -32601
        task_local_storage(:mcp_suppress_log_notifications, false)
    end
end
