# src/protocol/skills.jl
# Request handlers of the Skills extension (`io.modelcontextprotocol/skills`):
# `skills/list`, `skills/get` and `resources/directory/read`. Skill files
# themselves are read through the ordinary `resources/read` (see
# `read_skill_file`, called from `handle_read_resource`).
#
# The extension is written against 2026-07-28, where the three results are
# CacheableResults (the modern layer adds `ttlMs`/`cacheScope`). The same handlers
# answer legacy sessions, for hosts that use skills over `initialize`; there the
# results carry no cache fields.

"The methods the Skills extension adds; callable only while the server has skills."
const SKILLS_METHODS = ("skills/list", "skills/get", "resources/directory/read")

# Entries per skills/list page, and children per resources/directory/read page
const SKILLS_PAGE_SIZE = 50
const SKILL_DIRECTORY_PAGE_SIZE = 200

"""
    skills_enabled(server::Server) -> Bool

Whether the server serves the Skills extension: it does once a skill is registered,
and the extension is then advertised and its methods callable.

# Arguments
- `server::Server`: The server instance

# Returns
- `Bool`: true when at least one skill is registered
"""
skills_enabled(server::Server)::Bool = !isempty(skill_catalog(server).skills)

"""
    skills_extension_settings() -> LittleDict{String,Any}

The settings object advertised under `capabilities.extensions` for the Skills
extension. `directoryRead` is always true: `resources/directory/read` is served
for every directory of every registered skill.

# Returns
- `LittleDict{String,Any}`: The settings object
"""
skills_extension_settings()::LittleDict{String,Any} =
    LittleDict{String,Any}("directoryRead" => true)

"""
    page_bounds(cursor::Union{String,Nothing}, total::Int, page_size::Int)
        -> Union{Nothing,Tuple{Int,Int,Union{String,Nothing}}}

Resolve an opaque pagination cursor (the index of the first item of the page) into
the item range to return and the next cursor. `nothing` for a cursor this server
never issues: anything but the first index of a later page.

# Arguments
- `cursor`: The request's cursor, or `nothing` for the first page
- `total::Int`: How many items exist
- `page_size::Int`: Items per page

# Returns
- `(first, last, next_cursor)`, or `nothing` when the cursor is invalid
"""
function page_bounds(cursor::Union{String,Nothing}, total::Int, page_size::Int)
    first_index = 1
    if cursor !== nothing
        parsed = tryparse(Int, cursor)
        # Issued cursors are page starts after the first page, in canonical form
        (parsed === nothing || parsed <= 1 || parsed > total ||
         (parsed - 1) % page_size != 0 || string(parsed) != cursor) && return nothing
        first_index = parsed
    end
    last_index = min(first_index + page_size - 1, total)
    next_cursor = last_index < total ? string(last_index + 1) : nothing
    (first_index, last_index, next_cursor)
end

skill_not_found(what::String, uri::String) = HandlerResult(
    error=ErrorInfo(
        code=ErrorCodes.INVALID_PARAMS,
        message="$what: $uri",
        data=Dict{String,Any}("uri" => uri)
    )
)

"""
    handle_list_skills(ctx::RequestContext, params::ListSkillsParams) -> HandlerResult

Handle `skills/list`: return a page of skill entries, each a complete manifest of
one skill (an entry is never split across pages).

# Arguments
- `ctx::RequestContext`: The current request context
- `params::ListSkillsParams`: The optional pagination cursor

# Returns
- `HandlerResult`: The `skills` page, or -32602 for an unknown cursor
"""
function handle_list_skills(ctx::RequestContext, params::ListSkillsParams)::HandlerResult
    skills = skill_catalog(ctx.server).skills  # one snapshot: registration replaces the catalog
    bounds = page_bounds(params.cursor, length(skills), SKILLS_PAGE_SIZE)
    bounds === nothing && return HandlerResult(error=ErrorInfo(
        code=ErrorCodes.INVALID_PARAMS, message="Invalid cursor for skills/list"))
    first_index, last_index, next_cursor = bounds
    result = LittleDict{String,Any}(
        "skills" => [skill_entry(s) for s in skills[first_index:last_index]])
    next_cursor === nothing || (result["nextCursor"] = next_cursor)
    HandlerResult(response=JSONRPCResponse(id=ctx.request_id, result=result))
end

"""
    handle_get_skill(ctx::RequestContext, params::GetSkillParams) -> HandlerResult

Handle `skills/get`: return the entry of the skill whose `SKILL.md` has the given
URI.

# Arguments
- `ctx::RequestContext`: The current request context
- `params::GetSkillParams`: The skill's `SKILL.md` URI

# Returns
- `HandlerResult`: The `skill` entry, or -32602 when no such skill is served
"""
function handle_get_skill(ctx::RequestContext, params::GetSkillParams)::HandlerResult
    skills = skill_catalog(ctx.server).skills  # one snapshot: registration replaces the catalog
    key = skill_uri_key(params.uri)  # any spelling of the skill's URI names the skill
    index = key === nothing ? nothing : findfirst(s -> s.uri == key, skills)
    index === nothing && return skill_not_found("Skill not found", params.uri)
    HandlerResult(response=JSONRPCResponse(
        id=ctx.request_id,
        result=LittleDict{String,Any}("skill" => skill_entry(skills[index]))))
end

"""
    handle_read_resource_directory(ctx::RequestContext,
                                   params::ReadResourceDirectoryParams) -> HandlerResult

Handle `resources/directory/read`: list the direct children of a directory within a
registered skill. Subdirectories are listed as `inode/directory` resources; the
listing is not recursive. Registered skills never nest, so at most one skill has
the directory.

# Arguments
- `ctx::RequestContext`: The current request context
- `params::ReadResourceDirectoryParams`: The directory URI and optional cursor

# Returns
- `HandlerResult`: The `resources` page, or -32602 when the URI is not a directory
  this server serves
"""
function handle_read_resource_directory(ctx::RequestContext,
                                        params::ReadResourceDirectoryParams)::HandlerResult
    children = nothing
    key = skill_uri_key(params.uri)  # computed once; `nothing` names no directory
    if key !== nothing
        for skill in skill_catalog(ctx.server).skills
            children = skill_directory_children(skill, key)
            children === nothing || break
        end
    end
    children === nothing && return skill_not_found("Not a directory resource", params.uri)
    bounds = page_bounds(params.cursor, length(children), SKILL_DIRECTORY_PAGE_SIZE)
    bounds === nothing && return HandlerResult(error=ErrorInfo(
        code=ErrorCodes.INVALID_PARAMS, message="Invalid cursor for resources/directory/read"))
    first_index, last_index, next_cursor = bounds
    result = LittleDict{String,Any}("resources" => children[first_index:last_index])
    next_cursor === nothing || (result["nextCursor"] = next_cursor)
    HandlerResult(response=JSONRPCResponse(id=ctx.request_id, result=result))
end

"""
    read_skill_file(catalog::SkillCatalog, key::String) -> Union{Nothing,Vector{LittleDict{String,Any}}}

The `resources/read` contents for a skill file: exactly one entry, carrying the
file's URI as the skill's manifest lists it and the file's bytes as `text` (valid
UTF-8) or a base64 `blob`. These are the bytes its manifest digest and size
describe. The caller passes the requested URI in the comparison form
(`skill_uri_key`), so a request that spells the URI differently (an uppercase
authority, a percent-escaped letter) reads the same file. `nothing` when no
registered skill has a file there.

# Arguments
- `catalog::SkillCatalog`: The published catalog
- `key::String`: The requested resource URI, in the comparison form

# Returns
- The contents array, or `nothing`
"""
function read_skill_file(catalog::SkillCatalog, key::String)
    file = get(catalog.files, key, nothing)
    file === nothing && return nothing
    entry = LittleDict{String,Any}("uri" => file.uri, "mimeType" => file.mime_type)
    if file.text
        entry["text"] = file.content
    else
        entry["blob"] = base64encode(codeunits(file.content))
    end
    [entry]
end
