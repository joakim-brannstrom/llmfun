# llmfun

An interactive AI agent with tool calling, RAG (Retrieval-Augmented Generation), and pipeline support.

## Table of Contents

- [Build and Installation](#build-and-installation)
- [CLI Commands](#cli-commands)
- [Examples](#examples)
- [Global CLI Parameters](#global-cli-parameters)
- [Slash Commands](#slash-commands)
- [Chat Sessions](#chat-sessions)
- [Configuration](#configuration)
- [Configuration Directory Structure](#configuration-directory-structure)
- [Security & Configuration](#security--configuration)
- [Tools](#tools)

## Build and Installation

### Quick Start on Ubuntu/Debian (x86_64)

Install the native build tools, then [download LDC 1.43+](https://github.com/ldc-developers/ldc) from the official LDC
release. The official archive includes both `ldc2` and Dub; do not substitute
the distribution's `ldc` and `dub` packages.

```bash
sudo apt update
sudo apt install -y \
  git build-essential cmake pkg-config \
  libncurses-dev libglfw3-dev \
  curl ca-certificates xz-utils

ldc_version=1.43.0
ldc_archive="$(mktemp)"
curl -fL \
  "https://github.com/ldc-developers/ldc/releases/download/v${ldc_version}/ldc2-${ldc_version}-linux-x86_64.tar.xz" \
  -o "$ldc_archive"
mkdir -p "$HOME/.local/opt"
tar -xJf "$ldc_archive" -C "$HOME/.local/opt"
rm "$ldc_archive"
export PATH="$HOME/.local/opt/ldc2-${ldc_version}/bin:$PATH"
export DC=ldc2

git clone https://github.com/joakim-brannstrom/llmfun.git
cd llmfun
dub build --config=application
```

To make the toolchain available in later sessions, add these lines to your
shell startup file:

```bash
export PATH="$HOME/.local/opt/ldc2-1.43.0/bin:$PATH"
export DC=ldc2
```

The executable is written to `./build/llmfun`. The `application` configuration
is the default, so plain `dub build` is equivalent. Dub also builds the bundled
SQLite, sqlite-vec, and C++ TUI components automatically; their makefiles do
not need to be run separately.

### Initial Configuration and First Run

Before starting the agent, create a user configuration from the supplied
example. The following commands do not overwrite an existing configuration:

```bash
config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
mkdir -p "$config_home/llmfun"
cp -n config/example.yaml "$config_home/llmfun/config.yaml"
```

Edit `$config_home/llmfun/config.yaml` in your editor. At minimum, configure
`codeModels` with a reachable chat model. Also adjust `summaryModel`,
`visionModel`, and `embedConfig` when you use those features. The example
points these services at `http://127.0.0.1:1234`; change the URLs, model names,
and credential settings to match your environment. See [Configuration](#configuration)
for the complete format.

Start the agent from the source checkout root:

```bash
./build/llmfun agent --local-setup
```

`--local-setup` creates local data, chat, memory, dialogue, and workarea
directories under the current directory; it does not install the binary or
create a configuration file. Omit `--tui` to select the UI automatically, or
use `--gui` to require the graphical interface. See [CLI Commands](#cli-commands)
for UI behavior.

### Agent Runtime

The `agent` command has one runtime with two invocation shapes. A shell host
(`AppAgentActor`) owns the user interface, the global session metadata and the
shutdown supervisor. A separate execution owner (`AgentActor`) owns the main
agent, its prompt, tools, monitor, skills and stats, and it is the only writer
of the assigned session. A normal invocation attaches the shell's view, and a
prompt (`--prompt`) starts the one-shot entry instead. No runtime selector
exists, so no environment variable changes this composition.

Limits that apply:

- `/plan` and `/code` run synchronous pipelines. The graph runs on the
  invoking shell, so other input is refused with a notice while a pipeline is
  displayed and the parked main view is restored after it closes; an exit
  requested during the display is handled after the invocation returns.
- A stop is cooperative. A model request or tool call that is already running is
  not force killed; it finishes or reaches a safe point before the typed stop
  acknowledgment. Killing the process instead is destructive and leaves that
  owner's resources unconfirmed for the next start.
- One unexpected failure of the execution owner is recovered by starting one
  fresh owner from the configuration, the last acknowledged session and the
  persistent corpus. The failed step is not replayed. A second unexpected
  failure ends the process with a non-zero status instead of trying again.
- The main view is a complete snapshot. View selection, snapshot acceptance and
  pipeline start/fence/close are acknowledged controls: three attempts of 250 ms
  each before a typed recovery state. Ordinary live updates are best effort -
  the TUI mailbox holds 1000 messages and drops new messages from actor senders
  (a non-actor sender waits for a slot) - so a dropped update is repaired by the
  next complete snapshot and ordinary revisions need not be contiguous. When the
  final view cannot be delivered, input stays gated in an explicit recovery
  state while the run's execution and persistence outcomes are reported as they
  happened.
- The required-control retry window is accounting, not an SLA: a paused
  continuation waits up to 750 ms of retries plus the measured snapshot build
  and handoff. Scheduler, acknowledgment processing and UI application time are
  outside that figure.
- `--prompt` is synchronous to the caller: the process exits when the run
  closes. stdout is that closed run's own console output (no recalled history
  replay) and no dialogue/reasoning index worker starts, so a one-shot turn does
  not feed the memory tiers. The assigned session is still recorded in the
  global state file.
- The `llm.agent` library exposes a synchronous `Agent.runToCompletion` API for
  pipelines and `AgentPool`, and `AgentRunDriver` exposes the same run one step
  at a time. The actor uses that driver and remains the only application entry.

### Supported Platforms and Build Prerequisites

The quick start covers Ubuntu/Debian on Linux x86_64. On another distribution,
install the equivalent native packages. For another architecture, choose the
matching archive from the [official LDC releases](https://github.com/ldc-developers/ldc/releases).
The build prerequisites are:

- LDC 1.43.0 or newer and Dub, installed from an official LDC release archive
  rather than the distribution's compiler packages.
- Git, make, and C/C++ compilers. The C++ TUI requires C++17 support.
- CMake 3.20 or newer.
- The wide-character ncurses development library (`libncurses-dev` on
  Ubuntu/Debian).
- The GLFW 3.0 or newer development library (`libglfw3-dev` on
  Ubuntu/Debian).
- `pkg-config`, which is recommended to help CMake locate GLFW. CMake can also
  discover GLFW through its package configuration or a direct library search.

Other operating systems are not covered by this guide.

### Build Configurations

Use `application` for the normal application with remote model support. For an
optimized build, run:

```bash
dub build --config=application --build=release
```

For in-process llama.cpp inference, use the
`application-with-local-model` configuration instead:

```bash
git submodule update --init --recursive vendor/llama.cpp
dub build --config=application-with-local-model
```

The llama.cpp submodule is needed only for this configuration, not for the
default remote-model build. The local-model build places llama shared libraries
in `./build` alongside the executable; keep those files together if you move
the build. Additional native outputs and architecture details are documented
in `doc/build.md`.

### Install Outside the Build Directory

After building, run the installation script from the source checkout root:

```bash
./install.sh
export PATH="$HOME/local/llmfun/bin:$PATH"
```

The default prefix is `$HOME/local/llmfun`. Add the `PATH` export to your shell
startup file to make it persistent. To choose another prefix, pass it as the
first argument:

```bash
./install.sh "$HOME/.local"
export PATH="$HOME/.local/bin:$PATH"
```

The installer requires `rsync`, which can be installed on Ubuntu/Debian with
`sudo apt install rsync`. It locates the source files relative to the script,
so invoking the script by its absolute path also works from another directory.
It installs the following layout:

```text
<prefix>/bin/llmfun
<prefix>/bin/*.so*                 # when built with the local model
<prefix>/llmfun/config/            # prompts and other configuration resources
<prefix>/llmfun/data/skills/
```

The shared libraries must stay beside the executable because the local-model
build uses an executable-relative runtime search path. The config and skills
directories are managed copies synchronized with `rsync --delete`: reinstalling
removes local edits there. Keep user configuration in
`$XDG_CONFIG_HOME/llmfun/config.yaml` (normally `~/.config/llmfun/config.yaml`)
instead of editing the installed resources.

Leave `promptDir` unset or empty (`[]`) to discover the installed prompts.
Configure `skillPathsSystem` explicitly with the executable-relative magic path
so an existing XDG user skill directory cannot hide the packaged skills:

```yaml
skillPathsSystem:
  - '@{llmfun}/../llmfun/data/skills'
```

Other relative paths in your configuration, such as `dataDir` and `workArea`,
still depend on the invocation directory; use `--local-setup` for a per-project
layout or change those paths to absolute paths.

### Runtime Libraries

The executable links GLFW dynamically. Install the `libglfw3` runtime library
and its dependencies on the target machine even if you only use `--tui`;
without them, the process does not start. On Ubuntu/Debian, installing
`libglfw3-dev` for the build also installs the runtime package. See
`doc/tui_design.md` for the GLFW discovery and packaging details.

### Tests and Clean Rebuilds

Run the unit test suite with:

```bash
dub test
```

To force a clean rebuild of the application and its native prerequisites:

```bash
dub clean
make -f sqlite3.mak clean
make -f tui.mak clean
dub build --config=application
```

If you built the embedded local model, also clean its native build with
`make -C local_model -f llamacpp.mak clean` before rebuilding.

### Troubleshooting

- If CMake reports `GLFW not found`, install the GLFW development package and
  rerun `dub build`. On Ubuntu/Debian this is `libglfw3-dev`.
- If linking fails for `ncursesw`, install the ncurses development package
  (`libncurses-dev` on Ubuntu/Debian).
- If the executable cannot load `libglfw` at startup, install the GLFW runtime
  package (`libglfw3` on Ubuntu/Debian). A display is not needed merely to load
  the library; use `--tui` when you do not want a graphical window.
- If the local-model build cannot find llama.cpp sources, initialize the
  submodule with `git submodule update --init --recursive vendor/llama.cpp`.
- To bypass automatic configuration discovery, pass the file explicitly:

```bash
./build/llmfun --config /path/to/config.yaml agent --tui
```

## CLI Commands

llmfun supports four subcommands:

### `agent` (default)

Starts the interactive agent chat mode. The agent can process queries, call tools, and maintain conversation history.

By default the UI attempts to open in a graphical window (GLFW + OpenGL3).
If the GUI cannot start, llmfun falls back to the terminal UI — printing one
line, `GUI unavailable: <reason>; falling back to terminal UI` — provided
stdin and stdout are TTYs (interactive use). In a non-interactive console
(pipes, scripts, CI) there is no fallback: the GUI failure is reported and
llmfun exits non-zero instead of drawing a full-screen TUI into a pipe.
`--tui` forces the terminal UI (no GUI attempt); `--gui` requires the GUI (a
failure prints the reason and exits non-zero, no fallback). The two flags are
mutually exclusive.

`LLMFUN_TUI_BACKEND=auto|gui|tui` selects the backend from the environment when no flag is given
(precedence: CLI flag > environment > Auto); an unknown value warns and falls back to Auto.

The GUI font chain can be customized with the `tui.fonts` configuration key
(GUI mode only; the terminal UI is unaffected). See the configuration
reference.

```bash
llmfun agent [options]
llmfun agent --tui        # terminal UI; no GUI attempt
llmfun agent --gui        # require the GUI; non-zero exit on failure
```

#### Parameters

| Parameter | Short | Description |
|-----------|-------|-------------|
| `--workarea <path>` | `-w` | Restrict agent file read/write operations to the specified workarea directory |
| `--local-setup` | *none* | Create the `llmfun/...` directory structure in the current working directory |
| `--db <path>` | *none* | RAG database path(s). The first DB is primary (read/write); additional DBs are read-only |
| `--prompt <text>` | `-p` | One-shot prompt for the agent (non-interactive mode) |
| `--no-memory` | *none* | Deactivate the persistent read/write memory |
| `--tui` | *none* | Force the terminal UI (no GUI attempt) |
| `--gui` | *none* | Require the GUI; fail (non-zero exit) if it cannot start |

### `rag`

Manage the RAG (Retrieval-Augmented Generation) database. Add, remove, or list indexed sources.

```bash
llmfun rag [options]
```

#### Parameters

| Parameter | Short | Description |
|-----------|-------|-------------|
| `--add` | *none* | Add files to the RAG index |
| `--rm` | *none* | Remove files from the RAG index |
| `--list` | *none* | List all indexed sources |
| `--sync` | *none* | Synchronize files with the RAG index (add or remove as needed) |
| `--dialogue` | *none* | Report per-session dialogue history databases (read-only) and exit |
| `--optimize` | *none* | Run the sqlite-vec optimize compaction on the primary RAG database and exit (see below) |
| `--dry-run` | *none* | Preview changes without modifying the database |
| `--path <path>` | *none* | Recursively add all text files from the specified path |
| `--db <path>` | *none* | RAG database path(s) |
| `--include <pattern>` | `-i` | Include regex pattern for RAG files (repeatable). Overrides config file |
| `--exclude <pattern>` | `-e` | Exclude regex pattern for RAG files (repeatable). Overrides config file |
| `--local-setup` | *none* | Create the `llmfun/...` directory structure in the current working directory |

**Note**: `--add`, `--rm`, `--list`, `--sync`, `--dialogue` and `--optimize` are mutually exclusive.

#### Optimize mode (`--optimize`)

```bash
llmfun rag --optimize
llmfun rag --optimize --db llmfun/data/rag.sqlite3
```

Runs the sqlite-vec `optimize` compaction command (rewrites the vec0 shadow
tables and reclaims freed slots inside non-empty chunks) on the primary RAG
database and exits. `--db` (optional) restricts the run to one database path;
without it the configured `ragPrimary` is optimized. Secondary databases are
never touched: they are CI-published and optimized by the publisher's own
scheduled run. No embedder or local model is started - the command only needs
the config file - and the run is logged with its wall-clock duration.

- A missing or unopenable primary is reported with a warning and skipped.
- The optimize step itself never rebuilds anything (it is plain SQL on the
  shadow tables). The read-write open that precedes it behaves exactly like
  every llmfun read-write open: a database whose schema version, embedding
  dimensions or model does not match the running configuration is wiped and
  rebuilt from sources by that open (the accepted schema migration path).
- CI runs this flag during the night: optimize holds the database's exclusive
  lock while it runs and readers stall behind it (rollback-journal mode over
  NFS - acceptable in the maintenance window by design).
- Rollout: when a llmfun release changes the RAG schema, CI must rebuild and
  republish every published database BEFORE instances roll to the new build -
  a read-only open of a version-mismatched database silently returns no
  database (see `doc/rag_design2.md`, "Index Integrity & Migration
  Invariants").

#### Dropped files are indexed automatically

A background actor keeps the primary RAG database in step with the
drag-and-drop destination directory (`dragDrop.destination`, default
`dropped`). Every file the drag-and-drop worker copies into the destination
is indexed, including files a directory drop does not show in the agent's
prompt (that view is capped at 64 entries); files deleted or changed in the
destination are removed from or updated in the index again by a periodic
sweep. The feature is configured under `dragDrop.ragSync` (see
`config/example.yaml`):

- `enabled` (default `true`) turns background indexing on or off.
- `maxFileKb` (default `10240`) caps the per-file size; bigger files are
  skipped and logged.
- `batchFiles` (default `256`) bounds how many files one sweep tick indexes.

Two timing characteristics are worth knowing:

- Indexing starts as soon as the drop is copied, so semantic search follows
  the copies; for a very large drop the results arrive incrementally.
  Full-text search updates once per drop burst, 5 s after the last applied
  change, so during a very large drop text search can lag by the drop's
  duration.
- Sweeps back off from 1 to 10 minutes while the destination stays unchanged
  (about 55 minutes after the last change) and then stop until the next drop
  event. A file added to the destination manually during that quiet tail is
  picked up at the next drop event or at restart.

Identical content under different paths collapses into one RAG source (the
same content-hash dedup the manual `rag --add` path applies).

### `tool_metrics`

Print metrics about tool call performance from a monitoring data file.

```bash
llmfun tool_metrics [options]
```

#### Parameters

| Parameter | Short | Description |
|-----------|-------|-------------|
| `--data <path>` | *none* | **(Required)** Path to the metric data file (JSONL format) |
| `--number <n>` | `-n` | Number of tools to print in the report |
| `--follow` | `-f` | Live monitor the tool calls (tail mode) |

### `mcp`

Run llmfun as an MCP (Model Context Protocol) server over stdio. Exposes all registered tools to MCP-compatible clients via JSON-RPC 2.0.

```bash
llmfun mcp [options]
```

#### Parameters

| Parameter | Short | Description |
|-----------|-------|-------------|
| `--stdio` | *none* | Use stdio transport (required; mutually exclusive with `--list-tools`) |
| `--list-tools` | *none* | List available tools matching the filter and exit (diagnostic mode) |
| `--include <pattern>` | *none* | Include tool name regex pattern (repeatable) |
| `--exclude <pattern>` | *none* | Exclude tool name regex pattern (repeatable) |
| `--host <addr>` | *none* | Host for HTTP transport (not yet implemented) |
| `--port <num>` | *none* | Port for HTTP transport (not yet implemented) |

**Note**: `--stdio` and `--list-tools` are mutually exclusive.

#### Usage

Pipe JSON-RPC 2.0 requests to stdin and read responses from stdout:

```bash
echo '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' | llmfun mcp --stdio
```

List available tools without starting the server:

```bash
llmfun mcp --list-tools
llmfun mcp --list-tools --include "^read.*"
llmfun mcp --list-tools --exclude "executeCommand"
```

## Examples

### Start interactive agent with local setup

```bash
llmfun agent --local-setup
```

### Add files to RAG index

```bash
llmfun rag --add --path ./docs
```

### Run a one-shot prompt

```bash
llmfun agent -p "Summarize the codebase"
```

### List RAG sources

```bash
llmfun rag --list
```

### Remove files from RAG by pattern

```bash
llmfun rag --rm --include ".*deprecated.*"
```

### Print tool metrics

```bash
llmfun tool_metrics --data llmfun/data/monitor.jsonl --number 10
```

### Live monitor tool calls

```bash
llmfun tool_metrics --data llmfun/data/monitor.jsonl --follow
```

### Start MCP server over stdio

```bash
llmfun mcp --stdio
```

### List available MCP tools

```bash
llmfun mcp --list-tools
```

### List tools matching a filter

```bash
llmfun mcp --list-tools --include "^read.*" --exclude "readMemory"
```

## Global CLI Parameters

These parameters apply to all commands:

| Parameter | Short | Description |
|-----------|-------|-------------|
| `--config <path>` | `-c` | Path to a configuration file to read |
| `--verbose` | `-v` | Set log verbosity level (repeat for more verbosity) |
| `--no-cwd-config` | *none* | Do not read `.llmfun.yaml` from current directory |
| `--trusted-config` | *none* | Allow loading `.llmfun.yaml` from CWD when workarea equals CWD |

## Slash Commands

In the interactive `agent` command, the following slash commands are available (help order):

| Command | Description |
|---------|-------------|
| *(bare query)* | Send a message to the agent |
| `/help` | Show the help message with all slash commands |
| `/quit`, `/q`, `/exit` | Exit the agent |
| `/stop` | Stop the currently active query (cooperative, not a hard kill) |
| `/continue`, `/c`, `/cont` | Resume the last query after an interrupted run |
| `/compact` | Force compress the chat history (summarize older messages to save context space) |
| `/sessions` | List chat sessions (index, id, title, preview) |
| `/switch <n\|id\|title>` | Switch to another session |
| `/new` | Start a new chat session |
| `/rename <title>` | Rename the current session |
| `/delete <n>` | Delete a session (repeat to confirm) |
| `/clear` | Clear the current chat history |
| `/model [index]` | List the available models, or select one by index |
| `/plan <query>` | Run the plan pipeline (System Designer -> Implementation Planner) |
| `/code <query>` | Run the coder pipeline (Coder <-> Code Reviewer loop) |
| `/debug` | Toggle verbose debug output |
| `/skills` | List available skills |
| `/refresh-agent-md` | Force re-summarize `AGENTS.md` |

### Pipeline Commands

- **`/plan <query>`**: Executes a two-stage pipeline where a System Designer agent produces a design document, and an Implementation Planner agent converts it into actionable tasks. Results are saved to `plan/`.

- **`/code <query>`**: Executes a coder-reviewer loop pipeline. The Coder agent implements code, saves it to `code/implementation.md`, and a Code Reviewer agent provides feedback. The loop runs up to 3 iterations.

## Chat Sessions

The agent persists chat history as sessions — one JSON file per session under the chat directory `<dataDir>/chat/` (with the example configuration that is `llmfun/data/chat/`). Sessions can be listed, switched, renamed, and deleted with the slash commands above.

- Each session is `<dataDir>/chat/<id>.json` with header fields `title`, `createdAt`, `updatedAt`, and `messages`.
- The session id is the filename (immutable), format `<YYYYMMDD-HHMMSS>-<4hex>` (e.g. `20260618-153045-a1b2`); renaming a session changes the header title only.
- The active session id is persisted in `llmfun/data/state.json` (`activeChatSessionId`) and reopened on startup. One-shot mode (`-p`) assigns the last active session as well.
- A session change is staged: the target is loaded and activated before it replaces the current assignment, so a failed load or save keeps the current session and its file intact. A corrupt or unreadable session keeps its own path and bytes; the agent works in a distinct fresh session and reports the original as blocked when no fresh file can be created.
- `/delete <n>` asks twice before deleting. Deleting the active session requires an idle agent with no pipeline display: the agent activates a distinct successor before it deletes the old file, and an unknown outcome keeps both files and reports the partial result instead of deleting anything. A restart never resumes an unfinished delete.
- System-prompt entries are stripped from `messages` before saving; the prompt is re-set at startup.

See `doc/sessions.md` for the full design and the `SessionStore` API.

## Configuration

llmfun is configured via a YAML configuration file specified with `--config <path>` or the `LLMFUN_SYSTEM_CONFIG` environment variable. See `config/example.yaml` for a complete reference of all available options.

**YAML notes**: llmfun reads configuration as YAML (YAML 1.1). A few quoting rules differ from JSON and can silently change values:

- Numeric-looking strings must be quoted: `"0.5"` and `"60"` stay strings; unquoted they parse as a float/integer and the config merger drops the whole containing option group (in `defaultOptions` this silently removes all CLI arguments, including network isolation).
- YAML 1.1 booleans: unquoted `yes`/`no`/`on`/`off`/`true`/`false` (any case) parse as booleans, not strings. Quote them in string fields (e.g. `apiKey: "yes"`).
- Date-like strings: unquoted `2024-01-01` parses as a timestamp and becomes `"2024-01-01T00:00:00Z"`. Quote date-like strings in string fields.
- Empty strings must be written explicitly as `""`; an empty value is `null`, not `""`.
- Regexes must be single-quoted (e.g. `'.*\.txt'`); double-quoted YAML rejects lone backslashes.
- Values starting with `@` (magic words) or containing `: ` must be quoted.
- Duplicate mapping keys now fail the load (dyaml throws; `std.json` used last-wins). Key order otherwise does not matter.

Old JSON configuration files (`.llmfun.json`, `config.json`, `execution_environments.json`) are never read; convert them to the corresponding YAML names. Users must update their configuration files manually — llmfun performs no migration.

### Multi-Layer Configuration

llmfun uses a two-layer configuration system:

1. **Layer 1 (Base)**: Loaded from `LLMFUN_SYSTEM_CONFIG` environment variable or `$XDG_CONFIG_HOME/llmfun/config.yaml`.
2. **Layer 2 (Overlay)**: Loaded from `--config` CLI argument or `.llmfun.yaml` in the current working directory.

Layer 2 values override Layer 1 values. This allows global defaults with project-specific overrides.

**Security**: By default, if the workarea equals the current working directory, `.llmfun.yaml` in the CWD is NOT loaded (to prevent malicious projects from injecting config). Use `--trusted-config` to allow this, or `--no-cwd-config` to suppress the warning.

### Telemetry

- When enabled, llmfun sends a JSON record to the system log (syslog) once per
  agent startup: timestamp, hostname, IP address, user name, application name,
  version, and the event name "startup". Every record also carries the process
  id in the syslog header.
- On typical Linux systems the system log may be readable by other local users
  and by log-shipping infrastructure. The data never leaves the machine unless
  such forwarding is configured outside llmfun.
- The feature is off by default.

### Configuration Structure

```yaml
# Complete configuration reference (a ready-to-use copy lives in config/example.yaml).
# YAML quoting rules (see "YAML notes" above): quote numeric-looking strings,
# write empty strings as "", single-quote regexes, quote @-leading values.

dataDir: llmfun/data
memoryArea: llmfun/data/memory
promptDir: llmfun/config/prompt
workArea: llmfun/workarea
agentPrompt: AGENT.md
activeCodeModelIndex: 0
noMemory: false
warnIfNoApiKey: true
skillPathsUser: []
skillPathsSystem: []
maxManifestSkills: 200
maxAlwaysApplyTokens: 4000
disableSkills: false
consolidationInterval: 10

toolLimits:
  readFileMaxLines: 20
  editFileMaxLines: 80
  maxDirEntries: 50
  grepMaxResults: 1000
  maxSummaryLength: 200
  maxTopicLength: 100
  maxTopK: 20
  maxArgLength: 200

tui:
  maxWidth: 0 # TUI max width in terminal columns (0 = unlimited, default)
  # GUI font chain, in fallback order (see "TUI Configuration (`tui`)" below).
  fonts: [] # empty = the builtin chain

telemetry:
  syslog:
    enabled: true # opt-in telemetry; off by default
    ident: llmfun
    facility: user # user | daemon | local0..local7

sandboxConfig:
  maxOutputBytes: 1048576
  # Every value is a CLI argument string. "0.5" and "60" must stay quoted:
  # unquoted they would parse as decimal/integer and the config merger would
  # silently drop the whole defaultOptions map (incl. 06_network isolation).
  defaultOptions:
    00_subcommand: ["run"]
    01_cleanup: ["--rm"]
    02_user: ["--user", "1000:1000"]
    03_resources: ["--memory", "256m", "--cpus", "0.5"]
    04_tmpfs: ["--tmpfs", "/tmp:rw,noexec,nosuid,size=64m"]
    05_timeout: ["--stop-timeout", "60"]
    06_network: ["--network", "none"]
    entrypoint_shell: ["sh", "-c"]
  systemExecutionEnvironmentsFile: "execution_environments.yaml"
  userExecutionEnvironmentsFile: ""

ragPrimary:
  path: llmfun/data/rag.sqlite3
  description: Primary RAG database (read/write)

ragSecondary:
  user_knowledge:
    - path: /path/to/knowledge.sqlite3
      description: Read-only user collected knowledge base

toolFilter:
  include:
    - '.*'
  exclude: []

toolBroker:
  enabled: false # kill switch, per model overridable
  groups:
    workarea:
      description: "Files in the agent workarea: read/write/list/search"
      tools: [writeFile, readFile, editFile, listDirectory, grepFiles]
  hiddenTags: [workarea] # only these groups' members start hidden
  alwaysOn: [taskDone, listToolTags] # tool names or group names
  neverHideTools: [taskDone]

ragFilter:
  include:
    - '.*\.txt'
    - '.*\.md'
    - '.*\.d'
    - '.*\.json'
    - '.*\.yaml'
  exclude:
    - '.*deprecated.*'
    - '.*\.git.*'

ragConfig:
  windowOverlapPercent: 50

codeModels:
  - server:
      url: http://127.0.0.1:1234
      type: llamaCpp
      promptUrl: v1/completion
      chatUrl: v1/chat/completions
      slotUrl: slots
      embedUrl: v1/embeddings
      timeoutSeconds: 3600
      httpVerbosity: 0
      verifySslCert: true
      maxRetries: 3
      backoffMs: 500
      apiKey: ""
      jsonFields: '{"chat_template_kwargs": {"reasoning_budget": 4096, "preserve_thinking": true}}'
    modelName: local-model
    display: super-coder
    temp: 0.6
    contextSize: 128000
    maxTokens: -1
    reasoningBudget: 4096
    preserveThinking: true

summaryModel:
  server:
    url: http://127.0.0.1:1234
    type: llamaCpp
    promptUrl: v1/completion
    chatUrl: v1/chat/completions
    slotUrl: slots
    embedUrl: v1/embeddings
    timeoutSeconds: 60
    httpVerbosity: 0
    verifySslCert: true
    maxRetries: 3
    backoffMs: 500
    apiKey: ""
  modelName: summary-model
  prompt: SUMMARY.md
  temp: 0.3
  contextSize: 32768
  contextChunkSize: 32768
  maxTokens: 4096
  reasoningBudget: 0
  preserveThinking: false

visionModel:
  server:
    url: http://127.0.0.1:1234
    type: llamaCpp
    promptUrl: v1/completion
    chatUrl: v1/chat/completions
    slotUrl: slots
    embedUrl: v1/embeddings
    timeoutSeconds: 60
    httpVerbosity: 0
    verifySslCert: true
    maxRetries: 3
    backoffMs: 500
    apiKey: ""
  modelName: vision-model
  systemPrompt: ""
  temp: 0.3
  contextSize: 32768
  maxTokens: 4096
  reasoningBudget: 0
  preserveThinking: false
  timeoutSecs: 60

embedConfig:
  type: remote
  server:
    url: http://127.0.0.1:1234
    type: llamaCpp
    timeoutSeconds: 60
    httpVerbosity: 0
    verifySslCert: true
    maxRetries: 3
    backoffMs: 500
    apiKey: ""
  modelName: nomic-embed-text
  nBatch: 512
  dimensions: 768
```

### Top-Level Options

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `dataDir` | string | `llmfun/data` | Base directory for data files |
| `memoryArea` | string[] | `llmfun/data/memory` | Path(s) to persistent memory area(s) |
| `promptDir` | string/[] | `llmfun/config/prompt` | Directory with prompt templates |
| `workArea` | string | `llmfun/workarea` | Agent working directory for file operations |
| `sandboxConfig` | object | defaults | Container runtime config (see below) |
| `agentPrompt` | string | `AGENT.md` | Agent system prompt file name (searched in promptDir) |
| `activeCodeModelIndex` | long | `0` | Index of the active code model in `codeModels` array |
| `noMemory` | bool | `false` | Deactivate persistent read/write memory |
| `warnIfNoApiKey` | bool | `true` | Emit warnings when no API key is configured for model servers |
| `skillPathsUser` | string/[] | `[]` | User skill directories |
| `skillPathsSystem` | string/[] | system defaults | System skill directories |
| `maxManifestSkills` | long | `200` | Maximum skills shown in the manifest |
| `maxAlwaysApplyTokens` | long | `4000` | Max tokens for always-apply skill blocks (0 = unlimited) |
| `disableSkills` | bool | `false` | Disable all skills |
| `consolidationInterval` | uint | `10` | Memory consolidation trigger interval (sessions). 0 = disabled |
| `ragPrimary` | object | `llmfun/data/rag.sqlite3` | Primary RAG database (read/write) |
| `ragSecondary` | object | `{}` | Additional read-only RAG databases |
| `toolBroker` | object | disabled | Tool visibility groups and on-demand activation (see below) |
| `toolLimits` | object | defaults | Tool execution limits (see below) |
| `agentsMd` | object | auto / 20 KB / ragIndex on | Adaptive AGENTS.md handling (see `doc/agents_md.md`) |
| `tui` | object | no | TUI options; `maxWidth` caps rendered width in columns (0 = unlimited, default); `fonts` sets the GUI font chain (see TUI Configuration) |

### TUI Configuration (`tui`)

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `maxWidth` | long | `0` | TUI max width in terminal columns (0 = unlimited; otherwise [40, 10000]) |
| `fonts` | string[] | `[]` | GUI font chain, in fallback order (see below) |

#### The GUI font chain (`tui.fonts`)

`tui.fonts` customizes the glyph fallback chain of the graphical window (GUI
mode only; the terminal UI is unaffected). An empty list — the default — keeps
the builtin chain, which renders exactly as before the key existed.

```yaml
tui:
  fonts:
    - '@{llmfun_workarea}/fonts/Body.ttf' # primary face
    - '@{llmfun}/fonts/More-Glyphs.ttf'   # merged into the primary, in order
```

Semantics:

- `fonts[0]` is the primary face: it renders the body text AND the code spans.
  `fonts[1..]` merge into it, in list order; the embedded Roboto always merges
  last, so a glyph missing from every configured font still draws.
- Paths may use the usual magic words (`@{llmfun_workarea}`, `@{llmfun}`).
- At most 8 entries; more are rejected at configuration time with
  `tui.fonts must hold at most 8 entries, got N`.
- Paths are not existence-checked at configuration time. An entry that cannot
  load is skipped at GUI startup with one line on stderr
  (`ui: font=<path> cannot load; skipped`); the rest of the chain still applies.
- If `fonts[0]` itself cannot load, the full builtin chain takes over: the run
  renders exactly as if `tui.fonts` were not configured.
- Every chain step reports what won on stderr (`ui: font=...` lines), so a
  hand-edited list can be checked from the console.
- There is no per-font size setting: the drawn base font size is the type
  scale's body step (15 px), multiplied by the `FontScaleMain` slider and the
  DPI scale, exactly as without `tui.fonts`.
- A YAML type mismatch under `fonts` (e.g. a scalar instead of a list) warns
  (`unable to read 'fonts': ...`) and keeps the empty default.

### Sandbox Configuration (`sandboxConfig`)

Configures the execution environments for command execution. Supports both container-based (Docker, Podman) and host-based execution.

```yaml
sandboxConfig:
  maxOutputBytes: 1048576
  # Every value is a CLI argument string. "0.5" and "60" must stay quoted:
  # unquoted they would parse as decimal/integer and the config merger would
  # silently drop the whole defaultOptions map (incl. 06_network isolation).
  defaultOptions:
    00_subcommand: ["run"]
    01_cleanup: ["--rm"]
    02_user: ["--user", "1000:1000"]
    03_resources: ["--memory", "256m", "--cpus", "0.5"]
    04_tmpfs: ["--tmpfs", "/tmp:rw,noexec,nosuid,size=64m"]
    05_timeout: ["--stop-timeout", "60"]
    06_network: ["--network", "none"]
    entrypoint_shell: ["sh", "-c"]
  systemExecutionEnvironmentsFile: "execution_environments.yaml"
  userExecutionEnvironmentsFile: ""
```

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `maxOutputBytes` | long | `1048576` | Maximum output bytes per stream (stdout/stderr) |
| `defaultOptions` | object | defaults | Default container options merged into container environments |
| `systemExecutionEnvironmentsFile` | string | *(empty)* | Path to system execution environments YAML file |
| `userExecutionEnvironmentsFile` | string | *(empty)* | Path to user execution environments YAML file |

#### Default Options

The `defaultOptions` object uses numbered keys to control the order of CLI arguments. Keys must be prefixed with `<NN>_` (e.g. `00_subcommand`, `01_cleanup`). Values are arrays of CLI arguments. These options are merged into container-type environments at load time.

#### Execution Environments

Execution environments define how commands are executed. They are loaded from YAML files configured via `systemExecutionEnvironmentsFile` and `userExecutionEnvironmentsFile`. User entries override system entries with the same tag.

The environment config format is a YAML file with `version`, `defaultEnvironment`, and `environments` array:

```yaml
version: 1
environments:
  - tag: alpine
    # command element count must be within minArgs/maxArgs (defaults 0 and 1;
    # set maxArgs: -1 for unbounded, e.g. to run multi-argument commands)
    description: "Minimal Linux environment. **shell: sh**"
    capabilities: ["linux", "minimal"]
    isIsolated: true
    timeout: 120
    config:
      type: container
      runtimeCli: docker
      image: alpine:latest
      options:
        02_security: ["--read-only"]
        04_tmpfs: ["--tmpfs", "/tmp:rw,noexec,nosuid,size=64m"]
        05_mounts: ["-v", "@{llmfun_workarea}:/workarea"]
        06_network: ["--network", "none"]
```

**Environment entry fields:**

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `tag` | string | yes | Unique identifier used in `executeCommand` calls |
| `description` | string | no | Human-readable description shown by `listEnvironments` |
| `capabilities` | string[] | no | Tags for categorization (e.g. "dev", "python", "isolated") |
| `isIsolated` | bool | no | Whether the environment provides isolation (default: false) |
| `timeout` | int | yes | Maximum execution time in seconds |
| `minArgs` | int | no | Minimum number of `command` array elements accepted (inclusive). Default `0`. |
| `maxArgs` | int | no | Maximum number of `command` array elements accepted (inclusive); `-1` means unbounded. Default `1`. |
| `config` | object | yes | Environment-specific configuration (see below) |

**Container config** (`type: "container"`):

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `type` | string | yes | Must be `"container"` |
| `runtimeCli` | string | yes | Container runtime (e.g. "docker", "podman") |
| `image` | string | yes | Container image reference (e.g. "alpine:latest") |
| `options` | object | no | Container CLI options (merged with `sandboxConfig.defaultOptions`) |

**Host config** (`type: "host"`):

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `type` | string | yes | Must be `"host"` |
| `options` | object | no | Shell command prefix options (e.g. `{"00_shell": ["sh", "-c"]}`) |
| `workingDir` | string | no | Working directory for the subprocess (supports magic words) |
| `envVars` | object or array | no | Environment variables (map: `{"KEY": "VALUE"}` or list: `["KEY=VALUE"]`) |
| `allowedCommandPrefixes` | string[] | no | Restrict commands to these prefixes (placeholder, not enforced yet) |

**Magic words** in environment config values:
- `@{llmfun_workarea}`: Replaced with the configured workarea path
- `@{llmfun}`: Replaced with the directory of the llmfun executable

See `config/execution_environments.yaml` for a complete example with multiple environments.

### Tool Limits (`toolLimits`)

Configures per-tool limits.

```yaml
toolLimits:
  readFileMaxLines: 20
  editFileMaxLines: 80
  maxDirEntries: 50
  grepMaxResults: 1000
  maxSummaryLength: 200
  maxTopicLength: 100
  maxTopK: 20
  maxArgLength: 200
```

| Field                 | Type | Default | Description |
|-----------------------|------|---------|-------------|
| `readFileMaxLines`    | long | 20      | Max lines readFile can read in one call |
| `editFileMaxLines`    | long | 80      | Max lines editFile can operate on in one call |
| `maxDirEntries`       | long | 50      | Max entries returned by a listDirectory listing (shallow or recursive); larger directories are refused |
| `grepMaxResults`      | long | 1000    | Max results returned by grepFiles |
| `maxSummaryLength`    | long | 200     | Max chars for memory topic summary |
| `maxTopicLength`      | long | 100     | Max chars for topic names (memory and RAG) |
| `maxTopK`             | long | 20      | Max topK value for RAG search queries |
| `maxArgLength`        | long | 200     | Max chars for argument truncation in tool history |

### RAG Database Configuration (`ragPrimary`, `ragSecondary`)

Configures the primary (read/write) and secondary (read-only) RAG databases.

#### Primary Database (`ragPrimary`)
The primary database is used for indexing and retrieval.

```yaml
ragPrimary:
  path: llmfun/data/rag.sqlite3
  description: Recent project source code, documentation and files added with tools loadFileToRAG, loadContentToRAG
  inMemory: false
```

Set `inMemory: true` to open the primary as SQLite `:memory:` for the process lifetime. The path then serves as a label/identity; no database file is created. The normal missing-directory fallback remains implicit when no local setup is present.

#### Secondary Databases (`ragSecondary`)
A collection of read-only databases organized by category.

```yaml
ragSecondary:
  user_knowledge:
    - path: /path/to/knowledge.sqlite3
      description: Read-only user collected knowledge base
```

Each database entry supports:
- `path` (string, required): Path to the SQLite database file
- `description` (string, optional): Human-readable description

### RAG Configuration (`ragConfig`)

Controls RAG indexing behavior.

```yaml
ragConfig:
  windowOverlapPercent: 50
  busyTimeoutMs: 500
  autoOptimizeThreshold: 100
  autoOptimizeCheckIntervalMin: 15
  mmrLambda: 1.0
```

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `windowOverlapPercent` | long | 50 | Sliding window overlap as percentage (0-99). 50 means each chunk overlaps 50% with the previous one. Must be in range [0, 99]. |
| `busyTimeoutMs` | long | 500 | SQLite busy timeout in milliseconds, applied as `PRAGMA busy_timeout` on every RAG database connection (read-only and read-write). Must be >= 0. Lock waits up to this duration are absorbed inside SQLite before llmfun's own SQL retry layer (30 s ceiling) takes over. |
| `autoOptimizeThreshold` | long | 100 | Write-counter threshold that arms the one-shot startup auto-optimize check (see below). Must be >= 0. |
| `autoOptimizeCheckIntervalMin` | long | 15 | Minutes after startup when the one-shot auto-optimize check runs. Must be >= 1. |
| `mmrLambda` | double | 1.0 | MMR (maximal marginal relevance) lambda for the vector-side KNN pool. 1.0 disables MMR (the query SQL and bindings are then byte-identical to the plain relevance ranking); lower values trade pure relevance for diversity inside the vec0 KNN. Must be in (0.0, 1.0]. |

#### Automatic optimize (one-shot background check)

Agent instances (the `agent` subcommand) arm a single background check one
`autoOptimizeCheckIntervalMin` after startup: it opens the primary database
read/write, reads the persisted write counter (a top-level add, remove or
update counts 1; chunk-level statements do not), and when the counter has
reached `autoOptimizeThreshold` runs the sqlite-vec `optimize` compaction and
resets the counter, logging the run duration. The check then terminates - the
automatic path compacts at most once per process run; further compaction is
the manual `llmfun rag --optimize` job. The wait is parked in the actor
framework's delay queue (no thread sleeps through the interval, a query
before the check is never stalled), and if the instance exits before the
check fires, the next startup re-checks - nothing is lost. A failed optimize
leaves the counter, so the next run retries. CI-published (read-only)
databases are excluded.

### Tool Filter (`toolFilter`)

Controls which tools the agent can access via regex include/exclude patterns.

```yaml
toolFilter:
  include:
    - '.*'
  exclude:
    - 'executeCommand'
```

- `include` (string[]): Regex patterns for tools to allow (default: all tools)
- `exclude` (string[]): Regex patterns for tools to block

### Tool Broker (`toolBroker`)

Controls which tools each request actually carries, via named groups and
on-demand activation. The global tool registry holds every registered tool;
sending all of it on every request is wasteful, so the broker keeps the
per-request `tools` array small and byte-stable between change points (see
`doc/tool_broker.md` for the rationale). `enabled` defaults to `false`, so the
broker is inert until switched on, and it is overridable per model.

```yaml
toolBroker:
  enabled: false # kill switch, per model overridable
  groups:
    workarea:
      description: "Files in the agent workarea: read/write/list/search"
      tools: [writeFile, readFile, editFile, listDirectory, grepFiles]
    pipeline:
      description: "Completion tools for agents running in a pipeline"
      tools: [pipelineOutput]
  hiddenTags: [workarea] # only these groups' members start hidden
  alwaysOn: [taskDone, listToolTags] # tool names or group names
  neverHideTools: [taskDone] # pool-membership axis, unchanged
```

- `enabled` (bool, default `false`): kill switch; per model overridable
- `groups` (map): named tool groups - the name is the activation key, the
  description feeds discovery, `tools` lists member tool names; a tool may be
  listed in several groups
- `hiddenTags` (string[]): only these groups' members start hidden, activatable
  via the `listToolTags` tool; omitted or empty hides nothing
- `alwaysOn` (string[]): tool names OR group names forced visible - a group name
  un-hides the group's whole membership
- `neverHideTools` (string[]): tools that survive the name filters regardless of
  visibility (pool membership, unchanged)

A model overrides the global block per field with a `toolBroker` block inside
its `codeModels` entry: present fields replace, absent fields inherit, and
`groups` merges per entry by group name (an entry with the same name replaces
that group wholesale). Migration from the old `toolTagDescriptions` key and the
full design are in `doc/tool_broker.md`.

### RAG Filter (`ragFilter`)

Controls which files are indexed into the RAG database.

```yaml
ragFilter:
  include:
    - '.*\.txt'
    - '.*\.md'
  exclude: []
```

- `include` (string[]): Regex patterns for files to include (default: `.*\\.txt`, `.*\\.md`)
- `exclude` (string[]): Regex patterns for files to exclude

### Code Models (`codeModels`)

Array of LLM model configurations for the agent. At least one model is required.

```yaml
codeModels:
  - server:
      url: http://127.0.0.1:1234
      type: llamaCpp
      promptUrl: v1/completion
      chatUrl: v1/chat/completions
      slotUrl: slots
      embedUrl: v1/embeddings
      timeoutSeconds: 3600
      httpVerbosity: 0
      verifySslCert: true
      maxRetries: 3
      backoffMs: 500
      apiKeyEnv: env variable to read the API key from
    modelName: local-model
    display: super-coder
    temp: 0.6
    contextSize: 128000
    maxTokens: -1
    reasoningBudget: 4096
    preserveThinking: true
```

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `server` | object | (required) | Server configuration (see below) |
| `modelName` | string | (required) | Model name (e.g. "gpt-4o", "local-model") |
| `temp` | double | 0 | Temperature for generation |
| `contextSize` | long | 0 | Context window size in tokens |
| `maxTokens` | long | -1 | Maximum tokens to generate (-1 = unlimited) |
| `reasoningBudget` | long | 0 | Token budget for reasoning/thinking |
| `preserveThinking` | bool | false | Preserve thinking tags in output |
| `jsonFields` | string | null | a json object as a string which is merged into the chat message |
| `toolBroker` | object | (inherit) | Per-model `toolBroker` override block; present fields replace the global values, absent fields inherit, `groups` merges per entry |

### Server Configuration (`server`)

Used by `codeModels`, `summaryModel`, and `embedConfig`.

```yaml
server:
  url: http://127.0.0.1:1234
  type: llamaCpp
  promptUrl: v1/completion
  chatUrl: v1/chat/completions
  slotUrl: slots
  embedUrl: v1/embeddings
  timeoutSeconds: 3600
  httpVerbosity: 0
  verifySslCert: true
  maxRetries: 3
  backoffMs: 500
  apiKeyEnv: "OPENAI_API_KEY"
  jsonFields: '{"chat_template_kwargs": {"reasoning_budget": 4096, "preserve_thinking": true}}'
```

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `url` | string | (required) | Base URL of the LLM server |
| `promptUrl` | string | `v1/completion` | Endpoint for prompt completion |
| `chatUrl` | string | `v1/chat/completions` | Endpoint for chat completion |
| `slotUrl` | string | `slots` | Endpoint for slot management |
| `embedUrl` | string | `v1/embeddings` | Endpoint for embeddings |
| `timeoutSeconds` | long | 0 | Request timeout in seconds |
| `httpVerbosity` | long | 0 | HTTP logging verbosity level |
| `verifySslCert` | bool | true | Verify SSL/TLS certificates |
| `maxRetries` | long | 3 | Maximum retries for transient failures |
| `backoffMs` | long | 500 | Initial backoff in milliseconds (exponential) |
| `apiKeyEnv` | string | "" | Environment variable to read the API key from for Bearer token auth. If not set no Bearer token is added |
| `type` | string | "" | Endpoint type: `llamaCpp`, `deepseek`, or empty for generic |

**Endpoint Types:**
- `llamaCpp`: Uses `chat_template_kwargs` with `reasoning_budget` and `preserve_thinking` for reasoning models
- `deepseek`: Uses `thinking` block with `reasoning_effort` levels (high/max) for reasoning

### Summary Model (`summaryModel`)

Configuration for the model used to compress chat history.

```yaml
summaryModel:
  server:
    url: http://127.0.0.1:1234
    type: llamaCpp
    promptUrl: v1/completion
    chatUrl: v1/chat/completions
    slotUrl: slots
    embedUrl: v1/embeddings
    timeoutSeconds: 60
    httpVerbosity: 0
    verifySslCert: true
    maxRetries: 3
    backoffMs: 500
    apiKeyEnv: "OPENAI_API_KEY"
  modelName: summary-model
  prompt: SUMMARY.md
  temp: 0.3
  contextSize: 32768
  contextChunkSize: 32768
  maxTokens: 4096
  reasoningBudget: 0
  preserveThinking: false
```

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `server` | object | (required) | Server configuration |
| `modelName` | string | (required) | Model name |
| `prompt` | string | `SUMMARY.md` | Summary prompt template file |
| `temp` | double | 0 | Temperature |
| `contextSize` | long | 0 | Context window size |
| `contextChunkSize` | long | 32768 | Chunk size for summarization |
| `maxTokens` | long | -1 | Maximum generation tokens |
| `reasoningBudget` | long | 0 | Reasoning token budget |
| `preserveThinking` | bool | false | Preserve thinking tags |

### Vision Model (`visionModel`)

Optional dedicated vision model for image processing. When configured, `loadImageApi` delegates image analysis to a separate vision-specialized model instead of sending images to the main agent model. This enables hardware separation (e.g., vision model on CPU, main model on GPU) and uses a model optimized for image understanding.

```yaml
visionModel:
  server:
    url: http://127.0.0.1:1234
    type: llamaCpp
    promptUrl: v1/completion
    chatUrl: v1/chat/completions
    slotUrl: slots
    embedUrl: v1/embeddings
    timeoutSeconds: 60
    httpVerbosity: 0
    verifySslCert: true
    maxRetries: 3
    backoffMs: 500
    apiKeyEnv: "OPENAI_API_KEY"
  modelName: vision-model
  systemPrompt: ""
  temp: 0.3
  contextSize: 32768
  maxTokens: 4096
  reasoningBudget: 0
  preserveThinking: false
  timeoutSecs: 60
```

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `server` | object | (required) | Server configuration (see Server Configuration) |
| `modelName` | string | (required) | Vision model name (e.g. "llava", "qwen2.5-vl") |
| `systemPrompt` | string | "" | Custom system prompt for image description. Empty uses built-in prompt |
| `temp` | double | 0 | Temperature for generation |
| `contextSize` | long | 0 | Context window size in tokens |
| `maxTokens` | long | -1 | Maximum tokens to generate (-1 = unlimited) |
| `reasoningBudget` | long | 0 | Token budget for reasoning/thinking |
| `preserveThinking` | bool | false | Preserve thinking tags in output |
| `timeoutSecs` | long | 60 | Maximum time for a single vision request in seconds |

**Behavior:**
- When `visionModel` is configured: `loadImageApi` sends the image to the vision model and returns the text description as the tool result
- When `visionModel` is not configured: `loadImageApi` loads the image into the main agent's vision context (existing inline behavior)
- The vision model operates in isolation with no access to tools, memory, RAG, or skills

### Embedding Configuration (`embedConfig`)

Configuration for the embedding backend. Supports both local (llama.cpp) and remote (HTTP API) backends.

#### Remote Embedding (HTTP API)

```yaml
embedConfig:
  type: remote
  server:
    url: http://127.0.0.1:1234
    type: llamaCpp
    timeoutSeconds: 60
    httpVerbosity: 0
    verifySslCert: true
    maxRetries: 3
    backoffMs: 500
    apiKeyEnv: "OPENAI_API_KEY"
  modelName: nomic-embed-text
  nBatch: 512
  dimensions: 768
```

#### Local Embedding (llama.cpp)

```yaml
embedConfig:
  type: local
  modelName: nomic-embed-text
  modelPath: /path/to/embedding-model.gguf
  mode: cpu
  nBatch: 512
  dimensions: 768
```

`mode` selects how the local model executes: `cpu` never uses the GPU
(weights and computation stay on the CPU), `mixed` keeps the weights in system
memory but lets llama.cpp offload individual operations to a GPU, and `gpu`
offloads all model layers to the GPU.

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `type` | string | (required) | Either `"remote"` or `"local"` |
| `server` | object | - | Server config (remote only) |
| `modelName` | string | - | Model name (remote: embedding model name; local: label) |
| `modelPath` | string | - | Path to GGUF model file (local only) |
| `mode` | string | `cpu` | Execution mode: `cpu`, `mixed` or `gpu` |
| `nBatch` | long | 512 | Batch size for embedding |
| `dimensions` | long | 768 | Embedding vector dimensions |

## Configuration Directory Structure

llmfun uses a local directory structure for data and configuration. The structure can be created with the `--local-setup` flag.

```
llmfun/
├── config/
│   ├── example.yaml         # Complete configuration reference
│   ├── execution_environments.yaml   # Curated execution environments
│   ├── prompt/              # Prompt templates and system prompts
│   │   └── *.md             # Markdown prompt files
│   └── thinking/            # Thinking templates for structured reasoning
│       └── *.md             # Structured reasoning strategy templates
├── data/
│   ├── chat/                # Chat sessions (one JSON file per session)
│   ├── memory/              # LLM-persisted memory area: one Markdown file per topic
│   ├── monitor.jsonl        # Tool call metrics log (JSONL format)
│   ├── rag.sqlite3          # RAG database (SQLite with FTS5 and vector search)
│   └── state.json           # Active model selection and chat session state (auto-saved)
└── workarea/                # Agent working directory for file operations
```

### Directory Details

| Path | Purpose |
|------|---------|
| `llmfun/config/` | Configuration files and templates |
| `llmfun/config/prompt/` | System prompt templates loaded at startup |
| `llmfun/config/thinking/` | Thinking templates accessible via `getThinkingTemplate()` tool |
| `llmfun/data/chat/` | Chat sessions: one JSON file per session (see `doc/sessions.md`) |
| `llmfun/data/memory/` | Persistent memory area: one Markdown file per memory topic (shared across sessions) |
| `llmfun/data/rag.sqlite3` | SQLite database for RAG with full-text search (FTS5) and vector embeddings |
| `llmfun/data/state.json` | Auto-saved state (active model index, active chat session id, session count, consolidation lock) |
| `llmfun/data/monitor.jsonl` | Tool call metrics log (JSONL format) |
| `llmfun/workarea/` | Sandbox directory where the agent can create and modify files |

### Path Resolution Priority

llmfun resolves paths with the following priority:

1. **Local directory** (`./llmfun/`) in the current working directory
2. **System search paths** (standard configuration and data directories)
3. **Embedded resource files** (bundled with the application)

### Magic Words

Configuration values support magic word substitution:

- `@{llmfun_workarea}`: Replaced with the configured workarea path
- `@{llmfun}`: Replaced with the directory of the llmfun executable

These are useful in `sandboxConfig.defaultOptions` for mount paths.

## Security & Configuration

### API Keys

llmfun requires API keys for LLM providers. These should be configured via:

- **Environment variables**: The variable to read from is in the configuration files `apiKeyEnv` field.

### Best Practices

- Never commit API keys to version control
- Add the following to your `.gitignore`:
  ```
  llmfun/config/
  llmfun/data/
  .llmfun.yaml
  ```
- Use environment variables for sensitive credentials when possible
- The `OPENAI_API_KEY` environment variable is automatically checked as a fallback if no API key is specified in the configuration

### CWD Config Security

When the workarea is set to the current working directory (or `.`), llmfun will NOT load `.llmfun.yaml` from the CWD by default. This prevents malicious projects from injecting configuration. To allow CWD config loading:

- Use `--trusted-config` flag
- Set workarea to a different directory than CWD

## Tools

The agent has access to the following tools:

### File I/O

| Tool | Description |
|------|-------------|
| `removeFile` | Remove a file by path |
| `writeFile` | Write content to a file, creating parent directories if needed |
| `readFile` | Read file contents with optional line numbering and range selection |
| `editFile` | Edit a file by replacing, removing, or appending lines |
| `replaceAll` | Replace all occurrences of a string in text |
| `listDirectory` | List files in a directory as JSON array |
| `grepFiles` | Native complete-line `std.regex` search with glob selection, optional recursion, and one global result cap |
| `countLinesInFile` | Count lines in a file |
| `md5HashFile` | Calculate the MD5 hash of a file |
| `loadImageApi` | Load an image for OpenAI API vision context |

### Encoding

| Tool | Description |
|------|-------------|
| `base64Encode` | Encode text as Base64 |
| `base64Decode` | Decode Base64 to text |
| `md5Hash` | Calculate MD5 hash of data |

### Memory

| Tool | Description |
|------|-------------|
| `writeMemory` | Store content as markdown for future retrieval about a topic |
| `readMemory` | Retrieve stored memory about a topic |
| `removeMemory` | Remove a stored memory entry |
| `getMemoryTopics` | List all memory topics with summaries |

### RAG (Retrieval-Augmented Generation)

| Tool | Description |
|------|-------------|
| `querySemantic` | Semantic vector search for relevant results (supports `database` parameter for scoping) |
| `queryTextSearch` | Full-text search (FTS5) for keyword matching (supports `database` parameter for scoping) |
| `queryBestMatch` | Combined semantic and full-text search (supports `database` parameter for scoping) |
| `listRAGDatabases` | List all available RAG databases with names and file paths |
| `listRAGSources` | List indexed documents (paths/topics/URLs) with chunk counts; optional substring filter |
| `readRAGSource` | Read a whole indexed document by path (resolves bare file names) |
| `loadFileToRAG` | Index a file into the RAG database |
| `loadContentToRAG` | Index raw content into the RAG database |
| `removeTopicFromRAG` | Remove a topic from the RAG index |
| `queryReadFile` | Read a specific line from a file in the RAG index (resolves bare file names) |

### Thinking & Reasoning

| Tool | Description |
|------|-------------|
| `getThinkingTemplate` | Get a structured thinking template for a specific strategy |
| `listThinkingTemplates` | List all available thinking templates |

### Code Execution

| Tool | Description |
|------|-------------|
| `executeCommand` | Execute a command in an execution environment (container or host). Returns JSON with exitCode, stdout, and stderr. Use `environmentTag` to select the environment |
| `listEnvironments` | List available execution environments with tag, description, capabilities, and configuration details |

### Pipeline

| Tool | Description |
|------|-------------|
| `pipelineOutput` | Store output for downstream propagation in a pipeline |
| `taskDone` | Signal that the agent's task is fully completed |

### Metrics

| Tool | Description |
|------|-------------|
| `getMetrics` | Get current system metrics as a markdown report |
| `getToolHistory` | Get recent tool call history |

### Date/Time

| Tool | Description |
|------|-------------|
| `currentDateTime` | Get current date/time as ISO 8601 string |
