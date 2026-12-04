# Skills

A skill is a folder of instructions for a model: a `SKILL.md` that says what to do
and when, plus any supporting files (templates, references, scripts). The format is
the [Agent Skills](https://agentskills.io/) one. With the Skills extension
(`io.modelcontextprotocol/skills`) a server ships skills alongside its tools, so the
instructions for using a server travel with the server and update when it does.

Hosts that support the extension list a server's skills, show their descriptions to
the model, and load a skill's `SKILL.md` when the model decides to use it. In Claude
Code a skill from a server named `docs` appears as `docs:<skill-name>`.

The extension is at the Beta stage of the MCP extension lifecycle: its wire format
may still change.

## Serving a skill

Point [`MCPSkill`](@ref) at a skill folder and give it a description:

```julia
using ModelContextProtocol

refunds = MCPSkill(
    path = joinpath(@__DIR__, "skills", "refunds"),
    description = "Process customer refund requests per company policy. " *
                  "Use when a customer asks for money back.",
)

server = mcp_server(
    name = "billing",
    tools = [lookup_order, issue_refund],
    skills = refunds,
)
start!(server)
```

with the folder

```
skills/refunds/
├── SKILL.md              # the instructions
├── examples/email.md     # supporting files, referenced from SKILL.md by relative path
└── templates/form.md
```

The skill's name is the folder name (`refunds`), and its files are served as
resources under `skill://refunds/...`. The description is what the model sees when
deciding whether to load the skill, so say both what the skill does and when to use
it. Pass a vector to `skills` to serve several, or call `register!(server, skill)`.

A skill can also be built without a folder:

```julia
MCPSkill(
    name = "git-workflow",
    description = "Follow this team's Git conventions for branching and commits",
    body = "# Git workflow\n\nBranch from main, keep commits small, open a pull request.\n",
    files = Dict("references/branch-names.md" => "feature/<topic>, fix/<topic>\n"),
)
```

## What is served

An `MCPSkill` is a snapshot taken when it is constructed. Every file is read once;
its size and SHA-256 digest are computed from the bytes that will be served, and
published in the skill's entry. A host checks each file it reads against that entry
and refuses a skill that does not match, so the snapshot guarantees they agree.
To pick up edited files, construct the `MCPSkill` again (in practice: restart the
server).

From a folder, every regular file is served. Dotfiles, dot-directories (such as
`.git`) and symbolic links are skipped, and so is anything that is neither a file
nor a folder (a pipe, a device).

On Linux, macOS and other POSIX systems the folder is read through open directory
handles, without following any link, so a folder that someone changes while the
skill is being built cannot make the server publish a file from outside it. On
Windows files are opened by path and compared with what the folder listing showed;
there, build skills from a folder that only you can write to. On every system the
path to the folder is taken as you give it (it may be a link to the folder):
whoever can replace the folder itself, or one above it, decides what is read.

### The `SKILL.md` header

A `SKILL.md` starts with a frontmatter header carrying the skill's `name` and
`description`. Hosts compare that header with the entry the server lists, field by
field, and do not load the skill if they differ.

So this package writes the header itself, from the values you pass: `name`,
`description`, and anything in `frontmatter`. If the `SKILL.md` in your folder
already has a header, it is replaced, not read. Write the body in the file and the
metadata in Julia:

```julia
MCPSkill(
    path = "skills/refunds",
    description = "Process customer refund requests per company policy",
    frontmatter = Dict(
        "license" => "Apache-2.0",
        "metadata" => Dict("version" => "2.1", "owner" => "billing-team"),
    ),
)
```

`frontmatter` values must be JSON-compatible: strings, numbers, booleans, `nothing`,
vectors and string-keyed dictionaries. The fields the Agent Skills format defines
are checked: `license`, `compatibility` (at most 500 characters) and `allowed-tools`
are strings, and `metadata` maps strings to strings. The description may have at
most 1024 characters.

### Names and prefixes

A skill name is 1 to 64 lowercase ASCII letters, digits and single hyphens. (The
Agent Skills format also allows non-ASCII lowercase letters; this package keeps to
ASCII, which every host accepts.) An optional `prefix` organizes skills into a
hierarchy; it comes before the name in the URI:

```julia
MCPSkill(path = "skills/refunds", description = "...", prefix = "acme/billing")
# served at skill://acme/billing/refunds/SKILL.md
```

Prefix segments use lowercase letters, digits, `.`, `_` and `-`.

Skills cannot be nested: registering a skill whose folder URI lies inside another
registered skill's (or the reverse) is an error. A `SKILL.md` deeper inside a
skill's folder is served as an ordinary supporting file.

Everything under a skill's URI belongs to the skill. A resource or resource template
registered there is an error, in either order, and a read of a URI under a skill
that is not one of its files finds nothing: a host verifies what it reads against
the skill's file list, so nothing else may be served from inside it. URIs are
compared as equivalent spellings of one URI are: `skill://ACME/billing/refunds/x`
and `skill://acme/billing/refunds/%78` are inside `skill://acme/billing/refunds`,
and a read of either spelling of a skill file returns that file. A template that
could reach into a skill only through a variable (`skill://{team}/refunds/x`) can
be registered, but it never answers for a URI inside a skill.

While a skill is registered, the `skill` scheme is held to the form skill URIs
have: `skill://`, a lowercase authority, a path. A URI in that scheme with
userinfo, a port, a query, a fragment, a malformed percent-escape or a space
before it cannot be compared with a skill's URIs, so it is neither registered as a
resource or template (an error, in either order) nor answered by a read. The same
goes for a template with a `.` or `..` segment, which leads where its variables
say. Other schemes, and a server without skills, are not affected.

Only a skill's root and the folders inside it are directories:
`resources/directory/read` on a prefix level (`skill://acme`, `skill://acme/billing`)
is not served.

Two frontmatter keys are refused at every depth, `<<` and `__proto__`: a host's
YAML reader may take them for a merge instruction or an object prototype instead of
a key, and the skill would then fail the host's comparison of header and listing.

### Limits

The extension fixes two limits per skill, and the constructor enforces them: at most
512 files and 16 MiB in total. From a folder they are applied as it is read, from
each file's size before that file is read, so pointing `path` at the wrong folder
fails at its 513th file or once 16 MiB is passed instead of loading it.

Some hosts apply further limits of their own. Where a skill would exceed one this
package knows about, you get a warning rather than an error: a `SKILL.md` over
1 MB, a URI over 2048 bytes, frontmatter over 64 KiB, holding more than 256 lists
and maps or nesting deeper than 64 levels, more than 100 skills on one server, or
a `skills/list` listing over 512 KiB in total.

Skills meant for chat applications that fetch connectors through a proxy should
hold text files only: such proxies may refuse binary files and archives.

## What the server answers

Once a skill is registered the server advertises the extension (with
`directoryRead: true`) in `server/discover` and in the legacy `initialize` result,
declares the `resources` capability if you had not, and serves:

| Method | Returns |
|---|---|
| `skills/list` | An entry per skill: its `SKILL.md` URI, its frontmatter, and the complete list of its files with digest and size |
| `skills/get` | The entry of one skill, by its `SKILL.md` URI |
| `resources/read` | Any file of a skill, by URI |
| `resources/directory/read` | The direct children of a skill directory; subdirectories have MIME type `inode/directory` |
| `resources/list` | Each skill's `SKILL.md`, as an ordinary resource named and described from its frontmatter |

With no skill registered, the extension is not advertised and the skills methods are
unknown methods.

Register skills before starting the server. A skill registered later is served at
once, but a client that already discovered the server may keep its earlier view of
the server's capabilities for as long as it caches them (the discovery result
carries a one-hour lifetime), and no notification announces a new skill.

## Checking a skill in a host

The official conformance suite covers the wire format; this package's CI runs its
three Skills scenarios. Whether a particular host loads your skill is a separate
question, since hosts add rules of their own. For Claude Code:

- Skills from MCP servers need a connection on protocol revision 2026-07-28. Claude
  Code probes for it when it starts the server; a server that is slow to answer its
  first request may be connected on the earlier revision for that session, without
  skills. Julia's startup time matters here: precompile the server's environment,
  and consider a system image for large ones.
- Availability depends on the plan and on organization settings; see the Claude
  Code documentation on skills from MCP servers.
- `claude --debug` logs why a skill was not loaded.

## API

See [`MCPSkill`](@ref) in the API reference.
