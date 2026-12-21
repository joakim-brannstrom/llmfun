# MCP Client (stdio)

llmfun can connect to user-configured MCP (Model Context Protocol) servers over
stdio. A server is a child process; its tools are registered in the global tool
registry under server-namespaced names, and a model tool call becomes a JSON-RPC
2.0 `tools/call` request to the owning server. Registry changes are pushed to
every live `AgentActor`.

This document covers the MCP **client**. `llmfun mcp` is the opposite direction
- llmfun running as an MCP server - documented in `doc/mcp.md`.

## Configuration

`mcpServers` maps a server key to a server entry. This block is adapted from
the commented example in `config/example.yaml`:

```yaml
mcpServers:
  github:
    command: npx
    args: ["-y", "@modelcontextprotocol/server-github"]
    env: { GITHUB_TOKEN: "..." }   # added to the inherited environment
    cwd: ""                        # empty = inherit the parent's cwd
    tags: [mcp]                    # runtime tags -> broker group membership
    enabled: true                  # false = not spawned
    timeout: "60 seconds"          # initialize, tools/list and tools/call (parseDuration form)
```

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `command` | string | (required) | Program to run |
| `args` | string[] | `[]` | Program arguments |
| `env` | map | `{}` | Extra environment variables, added to the inherited environment |
| `cwd` | string | `""` | Working directory; empty inherits the parent's cwd |
| `tags` | string[] | `[]` | Runtime tags carried by every tool this server registers |
| `enabled` | bool | `true` | `false` = the server is not spawned |
| `timeout` | Duration | `60 seconds` | Per-call deadline and total handshake budget |

- `timeout` is a `Duration` field. Its YAML value is a
  `my.parse.parseDuration` string, for example `"60 seconds"` or
  `"1 minutes 20 seconds"`. A malformed value logs a warning and leaves the
  60-second default; a non-positive value logs a warning and falls back to the
  default.
- Validation at load: a server key that fails the name policy (below) or an
  empty `command` skips the entry with a warning.
- Values are used verbatim - there is no magic-word substitution.
- The entry's `tags` become the registered tools' runtime tags: a tag that
  names a configured broker group puts the tool in that group (a tag naming no
  configured group contributes nothing, and the group is not created
  automatically). The recommended setup is a hidden group, for example
  `hiddenTags: [mcp]`, so MCP tools are discoverable but activated
  deliberately. A group's `tools` list may also name the prefixed tool names
  directly.

## Trust

`mcpServers` starts processes, so it is honoured from trusted config layers
only:

- the base config (`LLMFUN_SYSTEM_CONFIG`, or the XDG config file when the
  variable is unset), and
- a layer loaded through an explicit `--config` path.

The CWD `.llmfun.yaml` overlay contributes no `mcpServers` unless
`--trusted-config` is given. When the overlay is loaded without the flag, its
`mcpServers` block is dropped before apply with a warning naming the file and
the skipped servers (the same gate skips the whole file when the workarea
equals the CWD). Any future layer source not attributable to a trusted class
must go through the same strip helper (there is no such source). Every
other config key is data; `mcpServers` is the one that executes a program. See
`doc/threat_model.md`.

## Name policy

Names are constructed and validated, never truncated:

- Server key (the `mcpServers` map key): 1-32 chars of `[a-z0-9_-]`, and it
  must not contain `__`.
- Remote tool name: non-empty, `[A-Za-z0-9_-]` only.
- Prefixed name: `<serverKey>__<remoteToolName>`, at most 64 chars.
- Model-facing name: the snake-cased prefixed name; because the server key is
  lowercase, only the remote part can be transformed.

A tool that violates the policy (bad remote name, or a prefixed name over 64
chars) is skipped with a warning. Two remote names of one server that alias
after snake-casing (`doThing` and `do_thing`) collide, and the later one is
skipped. A prefixed name can also collide across servers at the `_` boundary:
a server key may end with `_` and a remote name may start with `_`, so key `a`
with remote `_b` and key `a_` with remote `b` both form `a___b`.

A name collision with an already registered tool skips the server's tool with
a warning that names the server key, the colliding name and the existing
entry; the first owner keeps the name and its route. Collisions are always
resolved by this first-owner `addFunction` check: a refused tool gets no route
and is not owned. Removal is owner-only and idempotent: a connection removes
only the names it registered.

## Tools and tool calls

Each listed tool is registered in the global tool registry with:

- name `<serverKey>__<remoteToolName>` (model-facing: snake-cased),
- the server's description and `inputSchema` passed through verbatim
  (server-provided text is data and is never interpreted; a missing description
  is empty and a missing `inputSchema` is the empty object schema),
- the server entry's `tags`,
- the shared named MCP callback.

A model call becomes JSON-RPC `tools/call` with the remote tool name and the
arguments (a non-object `arguments` value is normalised to `{}`). The result's
`content` blocks of type `text` are concatenated with a newline in order; other
block types are ignored. `isError: true` and JSON-RPC error responses become a
failed tool result (`error: <code> <message>`).

Failures are ordinary failed tool results:

| Situation | Result text |
|-----------|-------------|
| route lookup miss | `error: unknown MCP tool <name>` |
| in-flight cap reached | `error: too many in-flight MCP calls` |
| client not ready | `error: MCP client is not connected` |
| call timeout | `Timed out after <timeout> ms` |
| pending call at disconnect | `connection closed` |
| callback wait failed | `error: MCP tool call failed: <message>` |
| callback initial value (no result delivered) | `error: MCP call aborted` |
| malformed `tools/call` response | `error: invalid tools/call response` |
| `tools/call` response without a result | `error: missing tools/call result` |
| non-object `tools/call` result | `error: invalid tools/call result` |

## Lifecycle

Both agent entries spawn one detached `McpClientActor` per enabled server at
startup, without waiting for anything. The actor runs on its own thread:

1. **Handshake** - `initialize` (protocol version `2024-11-05`, `clientInfo`
   `{name: "llmfun", version: <appVersion>}`), then
   `notifications/initialized`.
2. **Listing** - `tools/list`, following `nextCursor` pages while the cursor is
   new (bounded, below).
3. **Ready** - the collected tools are registered (name, schema, tags), their
   routes recorded, the registry change announced, state `ready`. Only `ready`
   accepts `tools/call`.

States: `starting` -> `handshaking` -> `listing` -> `ready` -> `stopping` ->
`stopped`; a failure ends in `failed`.

- A connection that fails (spawn error, handshake or `tools/list` error or
  timeout, protocol violation, inbound line over the cap) logs a warning, has
  no registry entries, kills and reaps the child, and stops its actor.
- A child exit or EOF while connected fails all pending calls
  (`connection closed`), removes that server's tools, announces the removal,
  logs a warning (the exit status when the child exited, otherwise the
  connection-closed reason) and stops the actor. There is no reconnect: the
  tools stay absent until the next process start.
- The tick runs every 10 ms while a request (handshake or call) is
  outstanding, and every 250 ms while connected and idle. Each tick drains
  inbound messages, drains the child's stderr (logged with the server name),
  expires call deadlines and checks for child exit.

The child is spawned as `proc.sandbox(proc.pipeProcess([command] ~ args, ...))`:
it inherits llmfun's environment plus the entry's `env`, and `cwd` is optional.
The child runs in its own process group.

## Shutdown

On shutdown the owner sends `stop` to every client actor without waiting per
client; `System.shutdown()` joins them. All clients stop in parallel, so the
worst case is one budget rather than one budget per server.

`stop` closes the child's stdin (EOF to the server), fails the pending calls,
and waits in 10 ms slices up to the 2000 ms shutdown budget for the child to
exit; on expiry it kills the child's process group and reaps it. The same
guarded finish path removes the owned tools, announces the removal once and
closes the transport. It is shared by the child-exit path and the actor's exit
hook, so removal and announce happen exactly once.

## Timeouts and caps

| Limit | Value |
|-------|-------|
| `timeout` | per server, default 60 seconds (YAML `timeout`) |
| Handshake budget | one `timeout` for `initialize` plus every `tools/list` page |
| `tools/call` deadline | one `timeout` per call |
| Callback wait limit | `timeout + 2000 ms` (the route's wait limit) |
| `maxToolListPages` | 10 pages |
| `maxServerTools` | 256 tools |
| Inbound line | 4 MiB; a longer line fails the connection |
| Tool result text | 1 MiB; truncated with a suffix and a warning |
| Shutdown budget | 2000 ms before the process-group kill |
| Busy / idle tick | 10 ms / 250 ms |
| In-flight cap | `max(1, runtimePoolSize() / 2)` |

- A repeated `tools/list` cursor, the page cap or the tool cap ends paging with
  a warning and registers what was collected so far (never a silent loop).
- The in-flight cap counts synchronous MCP waits: over the cap a tool call
  fails immediately with `error: too many in-flight MCP calls`. This bounds how
  many pool workers a convoy of MCP waits can hold; the pool capacity is
  `max(4, totalCPUs)` (`runtimePoolSize()` in `app_agent/runtime_config.d`).
- The callback wait limit exceeds the client's own deadline, so the normal
  timeout is the client's structured result and the wait limit is the backstop
  for a dead or stalled actor.
- A tool result text over 1 MiB is truncated at a UTF-8 boundary and gets the
  suffix `\n[truncated: result exceeded 1048576 bytes]`.

## First-request readiness

Startup is never delayed: the client actor spawns the child and runs the
handshake on its own detached thread while the app keeps starting. A run whose
first model request is built before a handshake completes does not see that
server's tools. An interactive run picks them up at the next run step after the
registry-change notice is dispatched; a one-shot run (`-p`) can finish without
ever seeing them. No bounded wait is inserted before the first request.

## Limits

- No `notifications/tools/list_changed` handling: the tool list is read once
  per connection; a notification is logged and ignored.
- No reconnect or backoff after child exit: the server's tools are removed and
  announced and the client stops.
- No HTTP or streamable HTTP transport; stdio only.
- No MCP resources, prompts, sampling or roots; no streaming of tool results,
  progress notifications or request cancellation.
- One thread and one child process per server.
- Process-group kill: the child runs in its own process group and the kill
  reaches its grandchildren, but a server that daemonises outside the process
  group is not reached.
- Server-to-client requests are answered with JSON-RPC error `-32601` (method
  not found); the client declares no sampling or roots capability.
- Registry-change notices reach `AgentActor`s only; pipeline agents
  (`AgentExecutionPool` builds plain `Agent` objects) keep their construction
  snapshot.
- No retries; the per-call deadline is the server `timeout` (there is no
  separate per-call timeout).

## Security

An MCP server is a user-configured program running with the user's privileges -
there is no sandbox claim. It inherits llmfun's environment plus the entry's
`env`, and `env` values are never logged. Server-provided descriptions,
schemas and result text are treated as data, never interpreted. Bounded input
caps the inbound line, paging and tool count, and result text. Server-to-client
requests are refused (`-32601`). See `doc/threat_model.md`.
