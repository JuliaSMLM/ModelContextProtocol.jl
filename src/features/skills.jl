# src/features/skills.jl
# Skills extension (`io.modelcontextprotocol/skills`, SEP-2640, Beta): a server
# publishes Agent Skills (a directory of files, minimally a SKILL.md) over the
# Resources primitive. Each file is a `skill://<skill-path>/<file-path>` resource;
# `skills/list` and `skills/get` return an entry per skill carrying its frontmatter
# and a complete manifest of its files with SHA-256 digests and sizes.
#
# A host verifies every file it reads against that manifest, and compares the
# SKILL.md's YAML frontmatter with the entry's `frontmatter`; a mismatch means the
# skill is not loaded. So an `MCPSkill` is a snapshot built once: the bytes served
# are exactly the bytes digested (held as immutable strings), and the SKILL.md
# header is written by this package from the same values the entry reports, in a
# form YAML 1.1 and 1.2 parsers both read back unchanged.

using SHA: sha256

"The extension identifier, as it appears under `capabilities.extensions`."
const SKILLS_EXTENSION_ID = "io.modelcontextprotocol/skills"

# Per-skill limits fixed by the extension: every conforming host accepts a skill
# within them, and none is required to accept one beyond them.
const SKILL_MAX_RESOURCES = 512
const SKILL_MAX_TOTAL_BYTES = 16 * 1024 * 1024

# Limits of the Agent Skills format
const SKILL_DESCRIPTION_MAX_CHARS = 1024
const SKILL_COMPATIBILITY_MAX_CHARS = 500

# Limits no specification sets but shipping hosts apply (Claude Code declines a
# skill beyond them); crossing one is a warning, not an error.
const SKILL_MD_SOFT_MAX_BYTES = 1_000_000
const SKILL_URI_SOFT_MAX_BYTES = 2048
const SKILL_HEADER_SOFT_MAX_BYTES = 64 * 1024
const SKILL_HEADER_SOFT_MAX_COLLECTIONS = 256
const SKILL_FRONTMATTER_SOFT_MAX_DEPTH = 64
const SKILLS_PER_SERVER_SOFT_MAX = 100
const SKILLS_LISTING_SOFT_MAX_BYTES = 512 * 1024

# A frontmatter key is written as a YAML simple key, which parsers cap at 1024
# characters; escaping can expand a character sixfold
const SKILL_KEY_MAX_CHARS = 128

# The naming rule applied here: 1-64 characters, lowercase ASCII letters, digits
# and single hyphens, not starting or ending with a hyphen. The Agent Skills
# format also admits non-ASCII lowercase letters; this package keeps to ASCII,
# which every host accepts and which needs no encoding in a URI.
const SKILL_NAME_PATTERN = r"\A(?=.{1,64}\z)[a-z0-9]+(?:-[a-z0-9]+)*\z"

# Organizational prefix segments. The first one sits in the URI's authority
# position, so all are kept to characters every URI parser reads the same way.
const SKILL_PREFIX_SEGMENT_PATTERN = r"\A[a-z0-9](?:[a-z0-9._-]*[a-z0-9])?\z"

# Top-level frontmatter keys are plain words
const SKILL_KEY_PATTERN = r"\A[A-Za-z_][A-Za-z0-9_-]*\z"

# The fields the Agent Skills format defines. As header keys they are written
# bare (none of them reads as anything but a string in any YAML version); every
# other key is quoted, since a plain key such as `yes`, `null` or `e1` is a
# boolean, a null or a number to one YAML parser or another
const SKILL_STANDARD_FIELDS = ("name", "description", "license", "compatibility",
                               "metadata", "allowed-tools")

const SKILL_DIRECTORY_MIME = "inode/directory"

const SKILL_MIME_TYPES = Dict{String,String}(
    ".md" => "text/markdown", ".markdown" => "text/markdown", ".txt" => "text/plain",
    ".json" => "application/json", ".yaml" => "application/yaml", ".yml" => "application/yaml",
    ".toml" => "application/toml", ".csv" => "text/csv", ".xml" => "application/xml",
    ".html" => "text/html", ".css" => "text/css", ".js" => "text/javascript",
    ".py" => "text/x-python", ".jl" => "text/x-julia", ".sh" => "application/x-sh",
    ".png" => "image/png", ".jpg" => "image/jpeg", ".jpeg" => "image/jpeg",
    ".gif" => "image/gif", ".svg" => "image/svg+xml", ".pdf" => "application/pdf",
)

"""
    SkillFile

One file of a skill, as served: its resource URI, its path inside the skill, and
the exact bytes a `resources/read` returns, with their digest.

# Fields
- `uri::String`: Resource URI (`skill://<skill-path>/<file-path>`)
- `path::String`: Path relative to the skill root, `/`-separated
- `mime_type::String`: MIME type of the content
- `content::String`: The file's bytes, held as an immutable string (for a binary
  file it is not valid UTF-8; use `codeunits(content)` for the bytes)
- `digest::String`: `sha256:` followed by 64 lowercase hexadecimal characters
- `text::Bool`: Whether the content is served as `text` (valid UTF-8) or as a base64 `blob`
"""
struct SkillFile
    uri::String
    path::String
    mime_type::String
    content::String
    digest::String
    text::Bool
end

"""
    MCPSkill(; description::String,
              path::Union{String,Nothing}=nothing,
              name::Union{String,Nothing}=nothing,
              body::Union{String,Nothing}=nothing,
              files::AbstractDict=Dict{String,Any}(),
              prefix::String="",
              frontmatter::AbstractDict=Dict{String,Any}(),
              _meta::Union{Nothing,AbstractDict}=nothing)

An Agent Skill served over MCP (Skills extension, `io.modelcontextprotocol/skills`):
a `SKILL.md` of instructions plus any supporting files, published at
`skill://[<prefix>/]<name>/...`. Register it with `mcp_server(skills = ...)` or
`register!`.

Build it from a directory (`path`, holding `SKILL.md` and supporting files) or in
memory (`body`, the instructions, with optional `files`). Either way the skill is a
snapshot taken at construction: every file is read once, and its digest and size
are computed from the bytes that will be served. Construct a new `MCPSkill` to pick
up changed files.

The served `SKILL.md` starts with a frontmatter header that this package writes
from `name`, `description` and `frontmatter`. A header already present in the
directory's `SKILL.md` is replaced, not parsed: pass its fields by keyword.

# Arguments
- `description::String`: What the skill does and when to use it, at most 1024
  characters (hosts show this to the model to decide when to load the skill)
- `path`: Directory containing `SKILL.md`. Every regular file under it is served;
  dotfiles, dot-directories and symbolic links are skipped
- `name`: The skill name: 1-64 lowercase ASCII letters, digits and single hyphens.
  Defaults to the directory name when `path` is given; required with `body`
- `body`: The instructions (the `SKILL.md` content after the header), for a skill
  built without a directory
- `files`: With `body`, supporting files as relative path => content (`String` or
  bytes)
- `prefix`: Optional organizational path before the name, such as `"acme/billing"`
  (lowercase letters, digits, `.`, `_` and `-` per segment)
- `frontmatter`: Further frontmatter fields as JSON-compatible values. The Agent
  Skills fields are checked: `license`, `compatibility` (at most 500 characters)
  and `allowed-tools` are strings; `metadata` maps strings to strings
- `_meta`: Optional `_meta` for the skill entry. Its keys must be valid MCP `_meta`
  keys (a name of letters, digits, `-`, `_` and `.`, optionally after a prefix such
  as `com.example/`); keys defined for skills use the
  `io.modelcontextprotocol.skills/` prefix

# Fields
- `name::String`, `description::String`: As given
- `uri::String`: URI of the skill's `SKILL.md`, which identifies the skill
- `root::String`: URI of the skill's root directory
- `frontmatter::LittleDict{String,Any}`: The complete frontmatter, as listed and as
  written to the served `SKILL.md`
- `_meta`: As given

Internal, not part of the interface: `files` (every file of the skill, `SKILL.md`
first), `directories` (every directory inside the skill, relative to its root,
including empty ones) and `seal` (a digest of all of the above, checked at
registration).

The fields describe the snapshot; a skill changed after construction is refused at
registration, and the server serves its own copy.
"""
struct MCPSkill
    name::String
    description::String
    uri::String
    root::String
    frontmatter::LittleDict{String,Any}
    files::Vector{SkillFile}
    directories::Vector{String}
    _meta::Union{Nothing,Dict{String,Any}}
    seal::String
end

"""
    skill_seal(name, description, uri, root, frontmatter, files, directories, _meta) -> String

A digest of everything a skill publishes: its identity, frontmatter, every file's
URI, path, type, digest and size, its directories, and `_meta`. The constructor
stores it; registration computes it again, so any change made to a skill's fields
after construction is seen, whatever was changed.

# Returns
- `String`: The hexadecimal SHA-256 of the canonical description
"""
function skill_seal(name, description, uri, root, frontmatter, files, directories, _meta)::String
    io = IOBuffer()
    for part in (name, description, uri, root)
        print(io, sizeof(part), ':', part, '\n')
    end
    JSON3.write(io, frontmatter); print(io, '\n')
    for f in files
        for part in (f.uri, f.path, f.mime_type, f.digest)
            print(io, sizeof(part), ':', part, '\n')
        end
        print(io, f.text, ' ', sizeof(f.content), '\n')
    end
    for d in directories
        print(io, sizeof(d), ':', d, '\n')
    end
    JSON3.write(io, _meta)
    bytes2hex(sha256(take!(io)))
end

function MCPSkill(; description::AbstractString,
                  path::Union{AbstractString,Nothing}=nothing,
                  name::Union{AbstractString,Nothing}=nothing,
                  body::Union{AbstractString,Nothing}=nothing,
                  files::AbstractDict=Dict{String,Any}(),
                  prefix::AbstractString="",
                  frontmatter::AbstractDict=Dict{String,Any}(),
                  _meta::Union{Nothing,AbstractDict}=nothing)
    (path === nothing) == (body === nothing) &&
        throw(ArgumentError("MCPSkill needs exactly one of `path` (a skill directory) or `body` (the instructions)"))

    raw_files = Dict{String,String}()
    directories = Set{String}()
    if path !== nothing
        isempty(files) || throw(ArgumentError("`files` goes with `body`; a skill built from `path` takes its files from the directory"))
        # Normalize first, so "skills/refunds/" and "skills/refunds/." name the
        # folder too. Only a trailing path separator is dropped (on POSIX a
        # backslash is an ordinary file-name character)
        dir = normpath(abspath(String(path)))
        isdirpath(dir) && dirname(dir) != dir && (dir = dirname(dir))
        isdir(dir) || throw(ArgumentError("skill directory not found: $dir"))
        skill_md = joinpath(dir, "SKILL.md")
        islink(skill_md) && throw(ArgumentError(
            "SKILL.md in $dir is a symbolic link; symbolic links are not published, so the skill would have no SKILL.md"))
        isfile(skill_md) || throw(ArgumentError("skill directory has no SKILL.md: $dir"))
        name === nothing && (name = basename(dir))
        raw_files, directories = read_skill_directory(dir)
        skill_body = strip_frontmatter_header(raw_files["SKILL.md"])
    else
        name === nothing && throw(ArgumentError("MCPSkill built from `body` needs a `name`"))
        # The limits are checked on what was given, before anything is copied
        length(files) >= SKILL_MAX_RESOURCES && throw(ArgumentError(
            "`files` has $(length(files)) entries; with SKILL.md the extension's limit is $SKILL_MAX_RESOURCES files per skill"))
        given = sizeof(body)
        given > SKILL_MAX_TOTAL_BYTES && throw(ArgumentError(
            "`body` is more than $SKILL_MAX_TOTAL_BYTES bytes (16 MiB), the extension's limit per skill"))
        for (rel, content) in files
            (content isa AbstractString || content isa AbstractVector{UInt8}) || throw(ArgumentError(
                "skill file content must be a String or bytes (file $(repr(rel)))"))
            given += content isa AbstractString ? sizeof(content) : length(content)
            given > SKILL_MAX_TOTAL_BYTES && throw(ArgumentError(
                "`body` and `files` total more than $SKILL_MAX_TOTAL_BYTES bytes (16 MiB), the extension's limit per skill"))
        end
        for (rel, content) in files
            key = normalize_skill_path(String(rel))
            haskey(raw_files, key) && throw(ArgumentError("`files` names $(repr(key)) twice"))
            raw_files[key] = content isa AbstractString ? String(content) : String(copy(content))
        end
        haskey(raw_files, "SKILL.md") &&
            throw(ArgumentError("`files` must not contain SKILL.md: pass its content as `body`"))
        skill_body = String(body)
    end
    name = String(name)
    occursin(SKILL_NAME_PATTERN, name) || throw(ArgumentError(
        "invalid skill name $(repr(name)): use 1-64 lowercase ASCII letters, digits and single hyphens"))
    (isvalid(skill_body) && !occursin('\0', skill_body)) || throw(ArgumentError(
        "skill '$name': SKILL.md is not valid UTF-8 text"))

    segments = isempty(prefix) ? String[] : String.(split(prefix, '/'))
    for seg in segments
        occursin(SKILL_PREFIX_SEGMENT_PATTERN, seg) || throw(ArgumentError(
            "invalid skill prefix segment $(repr(seg)) in $(repr(prefix)): use lowercase letters, digits, '.', '_' and '-'"))
    end
    root = "skill://" * join(vcat(segments, [name]), "/")

    # Every ancestor directory of a file exists; a path cannot be both a file and
    # a directory
    for rel in keys(raw_files)
        isvalid(rel) && !any(iscntrl, rel) || throw(ArgumentError(
            "skill '$name': a file name is not valid UTF-8 text: $(repr(rel))"))
        # Its ancestors, from the nearest up, stopping at one already known (whose
        # own ancestors are then known too)
        parent = rel
        while (cut = findlast('/', parent)) !== nothing
            parent = parent[1:prevind(parent, cut)]
            parent in directories && break
            push!(directories, parent)
        end
    end
    for rel in vcat(collect(keys(raw_files)), ["SKILL.md"])
        rel in directories && throw(ArgumentError(
            "skill '$name': $(repr(rel)) is both a file and a directory"))
    end
    # Directory names reach the wire too (an empty directory has no file to carry
    # the check above)
    for d in directories
        isvalid(d) && !any(iscntrl, d) || throw(ArgumentError(
            "skill '$name': a directory name is not valid UTF-8 text: $(repr(d))"))
    end

    fm = skill_frontmatter(name, String(description), frontmatter)
    # The header holds every frontmatter string at least once: a frontmatter that
    # cannot fit is refused before a header of that size is written
    frontmatter_text_bytes(fm) + sizeof(skill_body) > SKILL_MAX_TOTAL_BYTES && throw(ArgumentError(
        "skill '$name': the frontmatter and SKILL.md total more than $SKILL_MAX_TOTAL_BYTES bytes (16 MiB), the extension's limit per skill"))
    header = skill_frontmatter_header(fm)
    raw_files["SKILL.md"] = header * lstrip(skill_body, ['\r', '\n'])

    length(raw_files) > SKILL_MAX_RESOURCES && throw(ArgumentError(
        "skill '$name' has $(length(raw_files)) files; the extension's limit is $SKILL_MAX_RESOURCES per skill"))
    total = sum(sizeof, values(raw_files))
    total > SKILL_MAX_TOTAL_BYTES && throw(ArgumentError(
        "skill '$name' totals $total bytes; the extension's limit is $SKILL_MAX_TOTAL_BYTES (16 MiB) per skill"))

    # SKILL.md first, then the supporting files in a stable order
    ordered = vcat(["SKILL.md"], sort!([p for p in keys(raw_files) if p != "SKILL.md"]))
    skill_files = SkillFile[]
    for rel in ordered
        content = raw_files[rel]
        uri = root * "/" * join((escapeuri(s) for s in split(rel, '/')), "/")
        is_text = isvalid(content) && !occursin('\0', content)
        push!(skill_files, SkillFile(
            uri, rel, skill_mime_type(rel, is_text), content,
            "sha256:" * bytes2hex(sha256(codeunits(content))), is_text))
    end
    allunique(f.uri for f in skill_files) || throw(ArgumentError(
        "skill '$name' has two files whose URIs coincide"))

    any(k -> startswith(k, "io.modelcontextprotocol/"), keys(get(fm, "metadata", LittleDict{String,Any}()))) &&
        @warn "Skill '$name': metadata keys starting with io.modelcontextprotocol/ are reserved for MCP extensions"
    sizeof(header) > SKILL_HEADER_SOFT_MAX_BYTES &&
        @warn "Skill '$name': the frontmatter is over 64 KiB; some hosts decline such a skill"
    count(c -> c == '[' || c == '{', header) > SKILL_HEADER_SOFT_MAX_COLLECTIONS &&
        @warn "Skill '$name': the frontmatter holds more than $SKILL_HEADER_SOFT_MAX_COLLECTIONS lists and maps; some hosts decline such a skill"
    frontmatter_depth(fm) > SKILL_FRONTMATTER_SOFT_MAX_DEPTH &&
        @warn "Skill '$name': the frontmatter nests deeper than $SKILL_FRONTMATTER_SOFT_MAX_DEPTH levels; some hosts decline such a skill"
    sizeof(skill_files[1].content) > SKILL_MD_SOFT_MAX_BYTES &&
        @warn "Skill '$name': SKILL.md is over 1 MB; some hosts decline such a skill"
    for f in skill_files
        sizeof(f.uri) > SKILL_URI_SOFT_MAX_BYTES &&
            @warn "Skill '$name': the URI of '$(f.path)' is over 2048 bytes; some hosts decline such a skill"
    end

    sorted_directories = sort!(collect(directories))
    meta = skill_entry_meta(_meta)
    built = MCPSkill(name, String(description), root * "/SKILL.md", root, fm, skill_files,
                     sorted_directories, meta,
                     skill_seal(name, String(description), root * "/SKILL.md", root, fm,
                                skill_files, sorted_directories, meta))
    # The check registration applies, applied here: a skill that constructs is a
    # skill that registers
    owned_skill(built)
    built
end

# A `_meta` key as MCP defines it: an optional prefix (labels separated by dots,
# each starting with a letter and ending with a letter or digit, then a slash)
# and a name that is empty or starts and ends with a letter or digit
const META_KEY_PATTERN = r"\A(?:[A-Za-z](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*/)?(?:[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?)?\z"

# The entry's `_meta`: it is sent in every listing, so it must be JSON data now,
# not fail when a client asks, and its keys must be valid MCP `_meta` keys. It
# never reaches the SKILL.md header, so the header's limit on key length does not
# apply to the objects inside it
skill_entry_meta(::Nothing) = nothing
function skill_entry_meta(meta::AbstractDict)::Dict{String,Any}
    checked = Dict{String,Any}(skill_json_value(meta, "_meta"; header_keys = false))
    for key in keys(checked)
        occursin(META_KEY_PATTERN, key) || throw(ArgumentError(
            "_meta key $(repr(key)) is not a valid MCP `_meta` key: use a name of letters, digits, '-', '_' and '.', optionally after a prefix such as \"com.example/\""))
    end
    checked
end

Base.show(io::IO, s::MCPSkill) =
    print(io, "MCPSkill($(s.uri), $(length(s.files)) file$(length(s.files) == 1 ? "" : "s"))")

"""
    SkillCatalog

Everything a server serves for the Skills extension, as one value: the registered
skills, every skill file by resource URI, and the size of the complete listing.
Registration builds a new catalog and publishes it with a single assignment, so a
request reads either the catalog before a registration or the one after it, never
a mixture. A catalog is never changed after it is published.

# Fields
- `skills::Vector{MCPSkill}`: The registered skills, in registration order
- `files::Dict{String,SkillFile}`: Every skill file by resource URI
- `listing_bytes::Int`: The serialized size of all skill entries together
"""
struct SkillCatalog
    skills::Vector{MCPSkill}
    files::Dict{String,SkillFile}
    listing_bytes::Int
end

SkillCatalog() = SkillCatalog(MCPSkill[], Dict{String,SkillFile}(), 0)

"""
    skill_uri_key(uri::AbstractString) -> String

The form in which a URI is compared with skill URIs. Two spellings of one URI
compare equal here: for a `skill://` URI the scheme and authority are lowercased,
percent-escapes of letters, digits, `-`, `.` and `_` are decoded and the rest
written with uppercase hex digits, and `.` and `..` path segments are resolved
(RFC 3986, section 6.2.2). Any other URI is returned unchanged.

The form is the one this package writes: a skill's URI and its files' URIs are
their own keys. That is why `~`, the one unreserved character the package's URIs
escape, is written `%7E` here, where RFC 3986 would decode it; `~` and `%7E`
compare equal either way.

# Arguments
- `uri::AbstractString`: A URI as registered or as requested

# Returns
- `String`: The comparison form
"""
function skill_uri_key(uri::AbstractString)::String
    text = String(uri)
    m = match(r"^([A-Za-z][A-Za-z0-9+.\-]*)://", text)
    (m === nothing || lowercase(m.captures[1]) != "skill") && return text
    rest = text[(1 + ncodeunits(m.match)):end]
    cut = findfirst(in(('?', '#')), rest)
    hier = cut === nothing ? rest : rest[1:prevind(rest, cut)]
    tail = cut === nothing ? "" : rest[cut:end]
    slash = findfirst('/', hier)
    authority = slash === nothing ? hier : hier[1:prevind(hier, slash)]
    path = slash === nothing ? "" : hier[slash:end]
    "skill://" * normalize_percent_escapes(authority, true) *
        resolve_dot_segments(normalize_percent_escapes(path, false)) * tail
end

# The characters this package's URIs leave unescaped: letters, digits, `-`, `.`
# and `_` (RFC 3986's unreserved set without `~`)
uri_written_plain(b::UInt8)::Bool =
    (0x61 <= b <= 0x7a) || (0x41 <= b <= 0x5a) || (0x30 <= b <= 0x39) ||
    b == 0x2d || b == 0x2e || b == 0x5f

# Decode percent-escapes of the characters written plain, write the other escapes
# with uppercase hex digits and `~` as `%7E`; with `fold`, also lowercase ASCII
# letters (the authority)
function normalize_percent_escapes(part::AbstractString, fold::Bool)::String
    bytes = codeunits(part)
    n = length(bytes)
    out = UInt8[]
    sizehint!(out, n)
    hex(b) = (0x30 <= b <= 0x39) ? b - 0x30 : (0x41 <= b <= 0x46) ? b - 0x37 :
             (0x61 <= b <= 0x66) ? b - 0x57 : 0xff
    lower(b) = (fold && 0x41 <= b <= 0x5a) ? b + 0x20 : b
    i = 1
    while i <= n
        b = bytes[i]
        if b == 0x25 && i + 2 <= n && hex(bytes[i + 1]) != 0xff && hex(bytes[i + 2]) != 0xff
            value = (hex(bytes[i + 1]) << 4) | hex(bytes[i + 2])
            if uri_written_plain(value)
                push!(out, lower(value))
            else
                push!(out, 0x25, UInt8(uppercase(Char(bytes[i + 1]))), UInt8(uppercase(Char(bytes[i + 2]))))
            end
            i += 3
        elseif b == 0x7e
            push!(out, 0x25, 0x37, 0x45)
            i += 1
        else
            push!(out, lower(b))
            i += 1
        end
    end
    String(out)
end

# RFC 3986 section 5.2.4, for a path that is empty or starts with `/`
function resolve_dot_segments(path::String)::String
    isempty(path) && return path
    segments = split(path, '/')[2:end]
    out = SubString{String}[]
    for (i, segment) in enumerate(segments)
        last_one = i == length(segments)
        if segment == "."
            last_one && push!(out, SubString(""))
        elseif segment == ".."
            isempty(out) || pop!(out)
            last_one && push!(out, SubString(""))
        else
            push!(out, segment)
        end
    end
    "/" * join(out, "/")
end

"""
    uri_inside_skill_root(root::String, uri::AbstractString) -> Bool

Whether `uri`, in any of its equivalent spellings and whatever query or fragment
it carries, is a skill's root or lies under it.

# Arguments
- `root::String`: A skill's root URI
- `uri::AbstractString`: A resource URI

# Returns
- `Bool`: true when the URI belongs to the skill's part of the URI space
"""
function uri_inside_skill_root(root::String, uri::AbstractString)::Bool
    key = skill_uri_key(uri)
    cut = findfirst(in(('?', '#')), key)
    location = cut === nothing ? key : key[1:prevind(key, cut)]
    location == root || startswith(location, root * "/")
end

"""
    skill_root_containing(catalog::SkillCatalog, uri::AbstractString) -> Union{Nothing,MCPSkill}

The registered skill whose root is `uri` or contains it, if any. Everything under a
skill's root belongs to that skill's snapshot: nothing else may be served there.
URIs are compared as `skill_uri_key` writes them, so another spelling of a URI
inside a skill is inside it too.

# Arguments
- `catalog::SkillCatalog`: The published catalog
- `uri::AbstractString`: A resource URI

# Returns
- The skill, or `nothing`
"""
function skill_root_containing(catalog::SkillCatalog, uri::AbstractString)
    for skill in catalog.skills
        uri_inside_skill_root(skill.root, uri) && return skill
    end
    nothing
end

"""
    template_inside_skill_root(template::AbstractString, root::String) -> Bool

Whether a URI template's own text places it at a skill's root or under it: the
template has at least as many `/`-separated segments as the root, and each of its
leading segments is literal text equal to the root's segment in that place
(compared as `skill_uri_key` compares URIs). `skill://dept/reports/{file}` is
inside `skill://dept/reports`. `skill://dept/reports{year}/index` is not: a
variable stands for one or more characters, so `reports{year}` is never `reports`.

A template that could match into a skill only through a variable
(`skill://{team}/reports/x`) is not inside by this test and may be registered. It
cannot answer for a URI inside a skill either way: `resources/read` serves
everything under a skill's root from the skill's snapshot alone.

# Arguments
- `template::AbstractString`: An RFC 6570 level-1 URI template
- `root::String`: A skill's root URI

# Returns
- `Bool`: true when every URI the template matches belongs to the skill
"""
function template_inside_skill_root(template::AbstractString, root::String)::Bool
    theirs = split(template, '/')
    ours = split(root, '/')
    length(theirs) >= length(ours) || return false
    for (i, (segment, target)) in enumerate(zip(theirs, ours))
        occursin('{', segment) && return false
        # Segments 1 to 3 are the scheme, the empty text between the two slashes
        # and the authority: those compare without regard to case
        normalize_percent_escapes(segment, i <= 3) == target || return false
    end
    true
end

"""
    read_skill_directory(dir::String) -> Tuple{Dict{String,String},Set{String}}

Read every regular file under a skill directory, keyed by its `/`-separated path
relative to `dir`, and collect every directory inside it (empty ones included).
Dotfiles, dot-directories and symbolic links are skipped, so editor and
version-control files are not published.

The extension's limits are applied while walking, from file sizes, before any
content is read: a folder chosen by mistake fails fast instead of being loaded.

# Arguments
- `dir::String`: The skill directory

# Returns
- The files (relative path => bytes, as a string) and the relative directory paths
"""
function read_skill_directory(dir::String)::Tuple{Dict{String,String},Set{String}}
    entries, directories = scan_skill_directory(dir)
    found = Dict{String,String}()
    for entry in entries
        found[entry.rel] = read_scanned_skill_file(dir, entry)
    end
    found, directories
end

# One regular file seen while walking a skill directory: its path relative to the
# directory, its full path, and what `lstat` said about it then
struct ScannedSkillFile
    rel::String
    full::String
    seen::Base.Filesystem.StatStruct
end

"""
    scan_skill_directory(dir::String) -> Tuple{Vector{ScannedSkillFile},Set{String}}

Walk a skill directory without reading any content: collect the regular files to
publish, with what `lstat` reported for each, and every directory inside it. The
extension's limits are applied here, from the measured sizes.

# Arguments
- `dir::String`: The skill directory

# Returns
- The files to read and the relative directory paths
"""
function scan_skill_directory(dir::String)::Tuple{Vector{ScannedSkillFile},Set{String}}
    entries = ScannedSkillFile[]
    directories = Set{String}()
    total = 0
    for (parent, dirs, names) in walkdir(dir; follow_symlinks=false)
        # Pruning `dirs` keeps the walk out of dot-directories and linked ones; the
        # check on every segment below does not depend on that
        filter!(d -> !startswith(d, ".") && !islink(joinpath(parent, d)), dirs)
        hidden(rel) = any(startswith("."), split(rel, '/'))
        for d in dirs
            rel = join(splitpath(relpath(joinpath(parent, d), dir)), "/")
            hidden(rel) || push!(directories, rel)
        end
        for n in names
            full = joinpath(parent, n)
            # One `lstat` answers all three questions (a link? a regular file? how
            # large?) about the same directory entry
            seen = lstat(full)
            (islink(seen) || !isfile(seen)) && continue
            rel = join(splitpath(relpath(full, dir)), "/")
            hidden(rel) && continue
            push!(entries, ScannedSkillFile(rel, full, seen))
            length(entries) > SKILL_MAX_RESOURCES && throw(ArgumentError(
                "skill directory $dir has more than $SKILL_MAX_RESOURCES files, the extension's limit per skill"))
            total += filesize(seen)
            total > SKILL_MAX_TOTAL_BYTES && throw(ArgumentError(
                "skill directory $dir holds more than $SKILL_MAX_TOTAL_BYTES bytes (16 MiB), the extension's limit per skill"))
        end
    end
    entries, directories
end

"""
    read_scanned_skill_file(dir::String, entry::ScannedSkillFile) -> String

Read one file found by `scan_skill_directory`, and only that file. The path is
opened again here, some time after the walk, and by then it may name something
else: the file, or a directory above it, replaced by a symbolic link to a file
outside the skill directory. So the opened file is compared with the one the walk
saw (same device and inode, still a regular file) before a byte is read, and a
difference is refused. The read asks for the measured size plus one byte: a file
that grew since then is refused without reading more of it, and no read allocates
more than its file needs.

# Arguments
- `dir::String`: The skill directory, for the error message
- `entry::ScannedSkillFile`: The file as the walk saw it

# Returns
- `String`: The file's bytes, as a string
"""
function read_scanned_skill_file(dir::String, entry::ScannedSkillFile)::String
    changed() = throw(ArgumentError(
        "skill directory $dir: $(repr(entry.rel)) changed while the skill was being read"))
    measured = filesize(entry.seen)
    content = open(entry.full) do io
        opened = stat(fd(io))
        (isfile(opened) && opened.device == entry.seen.device &&
         opened.inode == entry.seen.inode) || changed()
        read(io, measured + 1)
    end
    length(content) > measured && changed()
    String(content)
end

"""
    normalize_skill_path(rel::String) -> String

Validate a supporting file's path given with `files`: relative, `/`-separated, with
no empty, `.` or `..` segments.

# Arguments
- `rel::String`: The path as given

# Returns
- `String`: The path, unchanged when valid
"""
function normalize_skill_path(rel::String)::String
    parts = split(rel, '/')
    (isempty(rel) || any(p -> isempty(p) || p == "." || p == "..", parts) || occursin('\\', rel)) &&
        throw(ArgumentError("invalid skill file path $(repr(rel)): use a relative path such as \"templates/invoice.md\""))
    rel
end

"""
    skill_mime_type(path::String, is_text::Bool) -> String

Choose a file's MIME type from its extension, falling back to `text/plain` for
valid UTF-8 content and `application/octet-stream` otherwise.

# Arguments
- `path::String`: The file's path within the skill
- `is_text::Bool`: Whether the content is valid UTF-8 text

# Returns
- `String`: The MIME type
"""
function skill_mime_type(path::String, is_text::Bool)::String
    ext = lowercase(splitext(path)[2])
    get(SKILL_MIME_TYPES, ext, is_text ? "text/plain" : "application/octet-stream")
end

"""
    strip_frontmatter_header(text::String) -> String

Return a `SKILL.md`'s content without its leading frontmatter block (an opening
`---` line through the next `---` line, with any of the three line-ending
conventions). Text with no such block is returned unchanged, apart from a leading
byte-order mark.

# Arguments
- `text::String`: The file's content

# Returns
- `String`: The body after the header
"""
function strip_frontmatter_header(text::String)::String
    startswith(text, '\ufeff') && (text = text[nextind(text, 1):end])
    # Scanned line by line, so the time is linear in the header's size whatever
    # it holds (a pattern with a lazy match over the whole header runs into the
    # regex engine's limits on a large one)
    bytes = codeunits(text)
    n = length(bytes)
    pos = delimiter_line_end(bytes, 1, false)
    pos == 0 && return text
    while pos <= n
        stop = delimiter_line_end(bytes, pos, true)
        stop == 0 || return text[stop:end]
        # On to the start of the next line
        while pos <= n && bytes[pos] != 0x0a && bytes[pos] != 0x0d
            pos += 1
        end
        pos > n && break
        pos += (bytes[pos] == 0x0d && pos < n && bytes[pos + 1] == 0x0a) ? 2 : 1
    end
    text
end

# When a frontmatter delimiter line (`---`, then spaces or tabs) starts at byte `i`:
# the index just past its line ending (`\r\n`, `\n` or `\r`), or past the end of
# the text when `allow_end` and the text ends there. 0 when no such line starts at `i`
function delimiter_line_end(bytes::AbstractVector{UInt8}, i::Int, allow_end::Bool)::Int
    n = length(bytes)
    (i + 2 <= n && bytes[i] == 0x2d && bytes[i + 1] == 0x2d && bytes[i + 2] == 0x2d) || return 0
    j = i + 3
    while j <= n && (bytes[j] == 0x20 || bytes[j] == 0x09)
        j += 1
    end
    j > n && return allow_end ? n + 1 : 0
    bytes[j] == 0x0a && return j + 1
    bytes[j] == 0x0d && return (j < n && bytes[j + 1] == 0x0a) ? j + 2 : j + 1
    0
end

"""
    skill_frontmatter(name::String, description::String, extra::AbstractDict)
        -> LittleDict{String,Any}

Assemble a skill's complete frontmatter: `name` and `description` first, then the
author's further fields in sorted key order, each checked to be a JSON value and,
for the fields the Agent Skills format defines, to have the defined type.

# Arguments
- `name::String`: The skill name
- `description::String`: The skill description
- `extra::AbstractDict`: Further frontmatter fields

# Returns
- `LittleDict{String,Any}`: The frontmatter object
"""
function skill_frontmatter(name::String, description::String,
                           extra::AbstractDict)::LittleDict{String,Any}
    isvalid(description) || throw(ArgumentError("the skill description is not valid UTF-8"))
    isempty(strip(description)) && throw(ArgumentError("a skill needs a non-empty description"))
    length(description) > SKILL_DESCRIPTION_MAX_CHARS && throw(ArgumentError(
        "the skill description has $(length(description)) characters; the Agent Skills format allows $SKILL_DESCRIPTION_MAX_CHARS"))
    fm = LittleDict{String,Any}("name" => name, "description" => description)
    for key in skill_string_keys(extra, "frontmatter")
        key in ("name", "description") && throw(ArgumentError(
            "pass `$key` by its own keyword, not inside `frontmatter`"))
        # Keys are plain words; no "--", which could complete a "---" line
        (occursin(SKILL_KEY_PATTERN, key) && !occursin("--", key) &&
         length(key) <= SKILL_KEY_MAX_CHARS) || throw(ArgumentError(
            "invalid frontmatter key $(repr(key)): use at most $SKILL_KEY_MAX_CHARS letters, digits, '_' and single '-'"))
        refuse_misread_key(key, "frontmatter")
        value = skill_json_value(skill_keyed_value(extra, key), "frontmatter.$key")
        if key in ("license", "compatibility", "allowed-tools")
            value isa String || throw(ArgumentError("frontmatter.$key must be a string"))
            key == "compatibility" && !(1 <= length(value) <= SKILL_COMPATIBILITY_MAX_CHARS) &&
                throw(ArgumentError("frontmatter.compatibility must have 1 to $SKILL_COMPATIBILITY_MAX_CHARS characters"))
        elseif key == "metadata"
            (value isa AbstractDict && all(v -> v isa String, values(value))) ||
                throw(ArgumentError("frontmatter.metadata must map strings to strings"))
        end
        fm[key] = value
    end
    fm
end

# Two keys that a host's YAML reader may take for something other than a key,
# however they are quoted in the header: `<<` (YAML's merge key, which pulls
# another map's members into this one) and `__proto__` (which sets a JavaScript
# object's prototype where a host builds objects from the parsed header). Either
# would make the parsed header differ from the listed frontmatter, and a host
# refuses a skill where the two differ. They are refused at every depth
function refuse_misread_key(key::String, where::String)
    key in ("<<", "__proto__") && throw(ArgumentError(
        "$where has the key $(repr(key)), which YAML readers in some hosts do not read as an ordinary key; use another name"))
    nothing
end

# The keys of a dictionary given by an author, as sorted strings. Keys are strings
# or symbols; a string and a symbol of the same name would be one JSON member and
# are refused
function skill_string_keys(dict::AbstractDict, where::String)::Vector{String}
    all(k -> k isa AbstractString || k isa Symbol, keys(dict)) ||
        throw(ArgumentError("$where keys must be strings or symbols"))
    names = sort!([String(k) for k in keys(dict)])
    allunique(names) || throw(ArgumentError("$where names a key twice (as a string and as a symbol)"))
    names
end

skill_keyed_value(dict::AbstractDict, key::String) =
    haskey(dict, key) ? dict[key] : dict[Symbol(key)]

"""
    skill_json_value(value, where::String; header_keys::Bool=true) -> Any

Check that a frontmatter or `_meta` value is JSON-compatible and return it in a
plain form (valid-UTF-8 strings, booleans, 64-bit integers, finite floats,
`nothing`, vectors, and string-keyed ordered dictionaries with sorted keys).

# Arguments
- `value`: The value to check
- `where::String`: Its location, for the error message
- `header_keys::Bool`: Whether dictionary keys must also fit the length a YAML
  parser accepts for a key in the `SKILL.md` header (frontmatter: yes; `_meta`,
  which is never written there: no)

# Returns
- The normalized value
"""
function skill_json_value(value, where::String; header_keys::Bool = true)
    if value isa AbstractString
        isvalid(String(value)) || throw(ArgumentError("$where is not valid UTF-8"))
        String(value)
    elseif value isa Bool || value === nothing
        value
    elseif value isa Integer
        typemin(Int64) <= value <= typemax(Int64) ||
            throw(ArgumentError("$where is outside the 64-bit integer range"))
        Int64(value)
    elseif value isa AbstractFloat
        # Check the value that will be written, not the one that was given
        converted = Float64(value)
        isfinite(converted) || throw(ArgumentError("$where is not a finite 64-bit number"))
        converted
    elseif value isa AbstractVector
        Any[skill_json_value(v, "$where[$i]"; header_keys) for (i, v) in enumerate(value)]
    elseif value isa AbstractDict
        out = LittleDict{String,Any}()
        for key in skill_string_keys(value, where)
            (isvalid(key) && (!header_keys || length(key) <= SKILL_KEY_MAX_CHARS)) || throw(ArgumentError(
                "$where has a key that is not valid UTF-8 or is over $SKILL_KEY_MAX_CHARS characters"))
            header_keys && refuse_misread_key(key, where)
            out[key] = skill_json_value(skill_keyed_value(value, key), "$where.$key"; header_keys)
        end
        out
    else
        throw(ArgumentError("$where must be a JSON value (string, number, boolean, nothing, vector or dictionary), got $(typeof(value))"))
    end
end

# The bytes of every string in a frontmatter value, keys included: a lower bound
# on the size of the header written from it
frontmatter_text_bytes(value)::Int =
    value isa AbstractString ? sizeof(value) :
    value isa AbstractDict ? sum(sizeof(k) + frontmatter_text_bytes(v) for (k, v) in value; init = 0) :
    value isa AbstractVector ? sum(frontmatter_text_bytes, value; init = 0) : 0

# How deeply a frontmatter value nests lists and maps (a scalar is 0)
frontmatter_depth(value)::Int =
    value isa AbstractDict ? 1 + maximum(frontmatter_depth, values(value); init = 0) :
    value isa AbstractVector ? 1 + maximum(frontmatter_depth, value; init = 0) : 0

"""
    skill_frontmatter_header(frontmatter::AbstractDict) -> String

Write a `SKILL.md` frontmatter block for `frontmatter`: one `key: value` line per
field between `---` lines. Values are written in the part of YAML's flow syntax
that YAML 1.1 and 1.2 parsers read alike, so parsing the header gives back exactly
the object that `skills/list` reports, which is what hosts compare:

- strings always double-quoted;
- floats with a decimal point and a signed exponent;
- lists and maps in flow form with quoted keys;
- the Agent Skills fields (`name`, `description`, `license`, ...) as bare keys, and
  every other top-level key quoted.

Strings are escaped beyond what YAML requires, so that no value can be taken for
YAML or frontmatter syntax by a host that screens the header text before parsing
it: `&` (anchor), `[` and `{` (flow collections) always; `-` and `?` where they
could read as a block indicator or complete a `---` line; and control and
line-separator characters. Other characters, including non-ASCII ones, are written
as they are.

# Arguments
- `frontmatter::AbstractDict`: The frontmatter object (see `skill_frontmatter`)

# Returns
- `String`: The header, ending with the closing `---` line and a blank line
"""
function skill_frontmatter_header(frontmatter::AbstractDict)::String
    io = IOBuffer()
    println(io, "---")
    for (key, value) in frontmatter
        if key in SKILL_STANDARD_FIELDS
            print(io, key)
        else
            write_header_string(io, key)
        end
        print(io, ": ")
        write_header_value(io, value)
        println(io)
    end
    println(io, "---")
    println(io)
    String(take!(io))
end

function write_header_value(io::IO, value)
    if value isa AbstractString
        write_header_string(io, value)
    elseif value === nothing
        print(io, "null")
    elseif value isa Bool
        print(io, value ? "true" : "false")
    elseif value isa Integer
        print(io, value)
    elseif value isa AbstractFloat
        # Shortest round-trip form, with the exponent sign YAML 1.1 requires
        # ("1.0e+20": without the sign a 1.1 parser reads a string)
        print(io, replace(repr(Float64(value)), r"e(?=\d)" => "e+"))
    elseif value isa AbstractVector
        print(io, "[")
        for (i, v) in enumerate(value)
            i > 1 && print(io, ", ")
            write_header_value(io, v)
        end
        print(io, "]")
    elseif value isa AbstractDict
        print(io, "{")
        for (i, (k, v)) in enumerate(value)
            i > 1 && print(io, ", ")
            write_header_string(io, String(k))
            print(io, ": ")
            write_header_value(io, v)
        end
        print(io, "}")
    else
        throw(ArgumentError("not a JSON value: $(typeof(value))"))
    end
end

# Characters YAML does not allow literally in a document, or that a parser may
# take for a line break: C0 and C1 controls, DEL, NEL, the Unicode line and
# paragraph separators, the byte-order mark and the two noncharacters
_header_must_escape(c::Char)::Bool =
    iscntrl(c) || c == '\u7f' || '\u80' <= c <= '\u9f' ||
    c in (' ', ' ', '﻿', '￾', '￿')

function write_header_string(io::IO, s::AbstractString)
    print(io, '"')
    prev = ' '  # the opening quote counts as a boundary
    for c in s
        risky = c in ('&', '[', '{') ||
                ((c == '-' || c == '?') && (prev == '-' || isspace(prev)))
        if c == '"'
            print(io, "\\\"")
        elseif c == '\\'
            print(io, "\\\\")
        elseif c == '\n'
            print(io, "\\n")
        elseif c == '\t'
            print(io, "\\t")
        elseif c == '\r'
            print(io, "\\r")
        elseif risky || _header_must_escape(c)
            # Every character escaped here is in the Basic Multilingual Plane
            print(io, "\\u", string(UInt32(c); base=16, pad=4))
        else
            print(io, c)
        end
        prev = c
    end
    print(io, '"')
end

"""
    owned_skill(skill::MCPSkill) -> MCPSkill

Check that a skill still is the snapshot its constructor built, and return the
server's own copy of it, sharing no mutable state with the caller's value.

Everything a client will be sent is checked again, from the values as they are
now: the name and URIs, the frontmatter (rebuilt and compared), the header at the
top of `SKILL.md`, every file's path, URI, digest and text flag, the directory
list (every ancestor present, nothing both file and directory), the limits, and
`_meta`. A skill whose fields were changed after construction is refused, instead
of being served with a manifest that does not describe it.

# Arguments
- `skill::MCPSkill`: The caller's skill

# Returns
- `MCPSkill`: The validated copy
"""
function owned_skill(skill::MCPSkill)::MCPSkill
    changed() = throw(ArgumentError(
        "skill $(skill.uri) was changed after it was constructed; build a new MCPSkill instead"))
    sealed = try
        skill_seal(skill.name, skill.description, skill.uri, skill.root, skill.frontmatter,
                   skill.files, skill.directories, skill._meta)
    catch
        changed()   # a value that can no longer be written as JSON
    end
    sealed == skill.seal || changed()
    occursin(SKILL_NAME_PATTERN, skill.name) || changed()
    segments = split(chopprefix(skill.root, "skill://"), '/')
    (startswith(skill.root, "skill://") && last(segments) == skill.name &&
     all(s -> occursin(SKILL_PREFIX_SEGMENT_PATTERN, s), segments[1:end-1]) &&
     skill.uri == skill.root * "/SKILL.md") || changed()

    # Frontmatter: rebuilt from its own values, it must come out the same
    frontmatter = try
        skill_frontmatter(skill.name, skill.description, LittleDict{String,Any}(
            k => v for (k, v) in skill.frontmatter if k != "name" && k != "description"))
    catch e
        e isa ArgumentError ? changed() : rethrow()
    end
    (get(skill.frontmatter, "name", nothing) == skill.name &&
     get(skill.frontmatter, "description", nothing) == skill.description &&
     JSON3.write(frontmatter) == JSON3.write(skill.frontmatter)) || changed()
    meta = try
        skill_entry_meta(skill._meta)
    catch e
        e isa ArgumentError ? changed() : rethrow()
    end

    # Files
    files = copy(skill.files)
    (!isempty(files) && length(files) <= SKILL_MAX_RESOURCES &&
     files[1].path == "SKILL.md" && files[1].uri == skill.uri && files[1].text &&
     startswith(files[1].content, skill_frontmatter_header(frontmatter)) &&
     sum(f -> sizeof(f.content), files) <= SKILL_MAX_TOTAL_BYTES) || changed()
    for f in files
        valid_path = isvalid(f.path) && !any(iscntrl, f.path) &&
                     !any(p -> isempty(p) || p == "." || p == "..", split(f.path, '/'))
        (valid_path && f.uri == skill_directory_uri(skill, f.path) &&
         f.digest == "sha256:" * bytes2hex(sha256(codeunits(f.content))) &&
         f.text == (isvalid(f.content) && !occursin('\0', f.content)) &&
         isvalid(f.mime_type) && !isempty(f.mime_type)) || changed()
    end
    allunique(f.path for f in files) || changed()

    # Directories: valid names, each ancestor present, none also a file
    directories = sort(skill.directories)
    known = Set(directories)
    (length(known) == length(directories) &&
     all(d -> isvalid(d) && !any(iscntrl, d) &&
              !any(p -> isempty(p) || p == "." || p == "..", split(d, '/')), directories)) || changed()
    # The parent of every directory and file is present; every ancestor follows
    for path in Iterators.flatten((directories, (f.path for f in files)))
        cut = findlast('/', path)
        (cut === nothing || SubString(path, 1, prevind(path, cut)) in known) || changed()
    end
    any(f -> f.path in known, files) && changed()

    MCPSkill(skill.name, skill.description, skill.uri, skill.root, frontmatter,
             files, directories, meta,
             skill_seal(skill.name, skill.description, skill.uri, skill.root, frontmatter,
                        files, directories, meta))
end

"""
    skill_entry(skill::MCPSkill) -> LittleDict{String,Any}

The `Skill` entry for `skills/list` and `skills/get`: the skill's URI, its
frontmatter, and the complete manifest of its files with digest and size.

# Arguments
- `skill::MCPSkill`: The skill

# Returns
- `LittleDict{String,Any}`: The wire entry
"""
function skill_entry(skill::MCPSkill)::LittleDict{String,Any}
    entry = LittleDict{String,Any}(
        "uri" => skill.uri,
        "frontmatter" => skill.frontmatter,
        "resources" => [LittleDict{String,Any}(
            "uri" => f.uri, "digest" => f.digest, "size" => sizeof(f.content))
            for f in skill.files],
    )
    skill._meta === nothing || (entry["_meta"] = skill._meta)
    entry
end

"""
    skill_file_resource(skill::MCPSkill, file::SkillFile) -> LittleDict{String,Any}

The `Resource` metadata of one skill file. For `SKILL.md` the name and description
come from the frontmatter; other files are named by their file name.

# Arguments
- `skill::MCPSkill`: The skill the file belongs to
- `file::SkillFile`: The file

# Returns
- `LittleDict{String,Any}`: The wire `Resource`
"""
function skill_file_resource(skill::MCPSkill, file::SkillFile)::LittleDict{String,Any}
    d = LittleDict{String,Any}("uri" => file.uri)
    if file.uri == skill.uri
        d["name"] = skill.name
        d["description"] = skill.description
    else
        d["name"] = String(last(split(file.path, '/')))
    end
    d["mimeType"] = file.mime_type
    d["size"] = sizeof(file.content)
    d
end

# The URI of a directory inside a skill, from its relative path
skill_directory_uri(skill::MCPSkill, rel::AbstractString)::String =
    skill.root * "/" * join((escapeuri(s) for s in split(rel, '/')), "/")

"""
    skill_directory_children(skill::MCPSkill, directory_uri::String)
        -> Union{Nothing,Vector{LittleDict{String,Any}}}

The direct children of a directory within a skill, as `Resource` metadata: files
with their own metadata, subdirectories with `mimeType: "inode/directory"`. An
empty directory gives an empty vector. `nothing` when `directory_uri` is not a
directory of this skill.

# Arguments
- `skill::MCPSkill`: The skill
- `directory_uri::String`: The skill root or a subdirectory URI, without a trailing slash

# Returns
- The children, sorted by URI, or `nothing`
"""
function skill_directory_children(skill::MCPSkill, directory_uri::String)
    # The relative path of the requested directory ("" for the root)
    rel = if directory_uri == skill.root
        ""
    else
        index = findfirst(d -> skill_directory_uri(skill, d) == directory_uri, skill.directories)
        index === nothing && return nothing
        skill.directories[index]
    end
    parent_of(path) = (i = findlast('/', path); i === nothing ? "" : path[1:prevind(path, i)])
    children = LittleDict{String,LittleDict{String,Any}}()
    for d in skill.directories
        parent_of(d) == rel || continue
        uri = skill_directory_uri(skill, d)
        children[uri] = LittleDict{String,Any}(
            "uri" => uri,
            "name" => String(last(split(d, '/'))),
            "mimeType" => SKILL_DIRECTORY_MIME)
    end
    for f in skill.files
        parent_of(f.path) == rel || continue
        children[f.uri] = skill_file_resource(skill, f)
    end
    [children[k] for k in sort!(collect(keys(children)))]
end
