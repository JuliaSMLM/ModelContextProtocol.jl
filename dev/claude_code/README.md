# Claude Code interop probe

The conformance suite is a reference client. This folder checks the package against a
shipping one: Claude Code. It is a manual check, not CI, because it needs a signed-in
Claude Code.

`interop_server.jl` is a small server with four tools and one skill:

| Tool | What it shows |
|---|---|
| `era_probe` | The protocol era and version the client used, and the capabilities it declared on the request |
| `ask_name` | A form elicitation through MRTR (`InputRequired`) |
| `slow_job` | A long call handed off as a background task (`task_detach`) |
| `confirm_job` | A background task that pauses to ask the user a question (`task_await_input`) |

The skill, `probe-skill` (in `skills/probe-skill/`), is served through the Skills
extension. A host that supports it lists the skill as `interop:probe-skill`; loading
it makes the model say "probe skill loaded" and read a code word from a supporting
file.

## Run it

Over stdio, with a throwaway MCP config so no project or user settings are touched:

```bash
cat > /tmp/interop-stdio.json <<'EOF'
{"mcpServers":{"interop":{"command":"julia","args":["--project=/path/to/ModelContextProtocol","/path/to/ModelContextProtocol/dev/claude_code/interop_server.jl"]}}}
EOF

MCP_TIMEOUT=120000 claude -p 'Call the era_probe tool and print its output verbatim.' \
  --mcp-config /tmp/interop-stdio.json --strict-mcp-config \
  --allowedTools 'mcp__interop__era_probe'
```

Over HTTP, start the server first:

```bash
julia --project dev/claude_code/interop_server.jl http 8798 &
echo '{"mcpServers":{"interop":{"type":"http","url":"http://127.0.0.1:8798/"}}}' > /tmp/interop-http.json
claude -p 'Call the era_probe tool and print its output verbatim.' \
  --mcp-config /tmp/interop-http.json --strict-mcp-config \
  --allowedTools 'mcp__interop__era_probe'
```

`MCP_TIMEOUT` gives Julia time to start on a cold cache. Add `--debug-file <path>` to
see Claude Code's own log of the connection.

`ask_name`, `slow_job` and `confirm_job` need a person: run `claude` interactively with
the same `--mcp-config` and ask it to call them. A one-shot `claude -p` run has nobody to
answer a form. It also did not declare the tasks extension when tried with 2.1.332, in
plain and `stream-json` output and with `CLAUDE_AUTO_BACKGROUND_TASKS=1`: `slow_job`
then runs to the end as an ordinary call and reports `ran as a task: false`.

## What to expect

With Claude Code 2.1.332, over both stdio and HTTP, `era_probe` reports:

```
era: modern (per-request _meta)
protocol version: 2026-07-28
client capabilities: elicitation, roots
elicitation modes: form, url
extensions:
```

So Claude Code speaks the 2026-07-28 revision to this package with no configuration,
and declares both elicitation modes. The `extensions` line is empty on a one-shot run.
In an interactive session (2.1.341) the capabilities line reads
`elicitation, extensions, roots` and the `extensions` line lists
`io.modelcontextprotocol/tasks`.

## Startup time decides the protocol revision

Claude Code probes a stdio server with `server/discover` when it starts it. If the
answer does not come within Claude Code's bound, it connects with the legacy
`initialize` instead, for that session, even when the answer arrives a moment later.
Its debug log says so ("answered the server/discover probe after its bound"), and
then "skills/list not sent: this connection is not known to use MCP protocol version
2026-07-28 or later".

Seen with 2.1.341 on one workstation, with everything precompiled: a server that
answered 3.9 s after it was started was connected as legacy; one that answered after
2.1 s or 2.4 s was connected as `2026-07-28`. So the bound lies between those. The
package's precompile workload covers the 2026-07-28 requests and the building of a
skill for this reason: before it did, building one skill cost this server 2 s of
compilation at every start, which alone put it past the bound.

Skills and background tasks need the 2026-07-28 connection. So precompile the
server's environment before pointing Claude Code at it, keep the work a server does
before `start!` short, and if `era_probe` reports the legacy era, restart the
session. An HTTP server is already running when Claude Code connects, so it is not
subject to this.

## Checks that need an interactive session

Run these in `claude --mcp-config /tmp/interop-stdio.json --strict-mcp-config` (and
the HTTP config):

1. Ask for `era_probe`. The `extensions` line should list
   `io.modelcontextprotocol/tasks`.
2. Ask it to call `ask_name` (a form appears; the tool returns `Hello, <name>!`),
   `slow_job` (the call goes to the background and reports back
   `ran as a task: true`) and `confirm_job` (a background task asks a question and
   returns `confirm_job: continued`).
3. Type `/` and look for `interop:probe-skill`, or ask it to run the probe skill. It
   should answer "probe skill loaded" and the code word from
   `reference/codeword.md`.

All three passed with Claude Code 2.1.341 over stdio; the skill and `era_probe` also
over HTTP. The debug log shows "Found 1 skill via skills/list" and "Loaded MCP skill
'probe-skill' from skill://probe-skill/SKILL.md": Claude Code read the `SKILL.md`
header this package writes and accepted it against the listing.

In a one-shot `claude -p` run with 2.1.332 the skill was not offered: Claude Code
did not send `skills/list` at all, on a 2026-07-28 connection. Skills from MCP
servers depend on the plan and on a feature Claude Code turns on per account; with
`--debug-file`, the log names the reason when a listed skill is declined.

Re-run this after a Claude Code release that changes its MCP support, and before a
release of this package that changes the modern-era surface.
