# llmfun

LLM agent harness - a CLI tool that orchestrates AI agents with tool calling, RAG, pipelines, metrics, skills, and a terminal UI. Supports remote API and local llama.cpp inference.

## Tech Stack

- **Language:** D (primary), C (vendor: sqlite3, sqlite3-vec, imtui), C++17 (cpp_tui, imgui_rich_md, llama.cpp)
- **Build:** Dub (`dub.sdl`) + Makefiles for the C/C++ components
- **Database:** SQLite3 with FTS5 and sqlite3-vec (vector search)
- **Key libraries:** argparse, requests, dyaml, colorlog, mylib, miniorm, nusilly (test runner)

## Directory Layout

```
llmfun/
|-- source/
|   |-- app.d                  # Thin command dispatcher
|   |-- utility_app.d          # Manual test utility entry (dub config llmfun_util)
|   `-- llm/
|       |-- agent/             # Agent library + run driver, AgentActor, projection/attachment/session seams
|       |-- app_agent/         # agent subcommand: shell host, entries, command client, pipeline invocation, slash
|       |-- app_rag.d          # rag subcommand
|       |-- app_mcp.d          # mcp subcommand
|       |-- app_tool_metrics.d # tool_metrics subcommand
|       |-- agent_pool.d       # Thread pool for agent execution
|       |-- chat.d             # Chat history, turn ids, history projections
|       |-- config.d           # Multi-layer configuration
|       |-- memory_tier.d      # Memory tier lifecycle actor (short/long/archive)
|       |-- query.d            # HTTP client with retry, streaming
|       |-- skill.d            # Skill management (Agent Skills standard)
|       |-- summary_agent.d    # Context compression / summarization
|       |-- session/           # Chat session persistence (SessionStore)
|       |-- pipeline/          # Pipeline engine and DAG
|       |-- rag/               # RAG databases, dialogue + reasoning indexes
|       |-- tool_call/         # Tool registry, broker, tools (io/ = file tools)
|       |-- mcp_server/        # MCP server (JSON-RPC 2.0 over stdio)
|       |-- metric/            # Metrics aggregation and monitoring
|       |-- tui/               # TUI D bindings
|       `-- ui/                # Neutral UI DTOs shared by agent projections and view receivers
|-- common/                    # Shared embedder interface and config types
|-- local_model/               # Local inference via llama.cpp
|-- cpp_tui/                   # C++ TUI library with C API for D interop
|-- vendor/                    # Vendored C/C++ libraries and mylib
|-- config/                    # Example configs (example.yaml, execution_environments.yaml)
|-- llmfun/                    # Nested project dir: config/prompt/ (AGENT.md, nudges), skills/, data/
`-- doc/                       # Design docs (see References)
```

If your identity is **llmfun**:
- The file tools (read/write/edit/grep/list) use paths relative to `./`; the source code is under `./llmfun`.
- `execute_command` runs in `/workarea`; the absolute source path is `/workarea/llmfun`.
- Paths in this file are repo-relative: a module path such as `rag/database.d` lives under `source/llm/`.

## Commands

**Container:** use the image `llmfun/app:latest` for `execute_command`. Pass the whole command line as ONE string in a single-element array: `execute_command(environmentTag="llmfun", command=["cd llmfun && dub build --config=application"])`.

```bash
dub test                                          # Unit tests (primary gate)
dub build --config=application                    # Main app (remote API only)
dub build --config=application-with-local-model   # Main app + llama.cpp
dub build --config=llmfun_util                    # Manual test utility (runs no tests)
./build/llmfun agent                              # Interactive agent
./build/llmfun rag add <path>                     # Add a file to the RAG index
./build/llmfun rag query "question"               # Query the RAG
./build/llmfun rag --dialogue                     # Read-only dialogue DB report
./build/llmfun tool_metrics                       # View tool metrics
./build/llmfun mcp --stdio                        # MCP server over stdio
./build/llmfun mcp --list-tools                   # List available MCP tools
```

## Code Conventions

### Comments

- **Ddoc, not doxygen:** `///`, `/** */`, `/+ +/`.
- **Module header:** every module starts with a 1-3 line ddoc comment before `module`.
- **Explain why, not what.** Write the code first, add comments only where genuinely needed.
- **Short:** one thought per line, 1-2 lines. No fixed-width wrapping, no mid-sentence line breaks.
- **Good vs bad:** `// reset here, as we will release the slot below` explains why; `// Get the number of items and store it in count` restates the code. Task-specific comments ("this fixes the problem you mentioned") are meaningless to a future reader.
- **Never add comments to copied code** that were not there originally.

### Strings and variables

- Prefer interpolated strings: `i"Found $(count) results".text`, not `format!"Found %s"`.
- Prefer backtick strings when embedding `"` or `\`.
- **Never initialize a `string` with `= ""`** - D auto-initializes.
- A `string` has immutable character data. Do not repeat `.idup` when passing, retaining, or copying a valid immutable string between owners or actors; a value copy shares the immutable data.
- Use `.idup` to create immutable data from mutable storage such as `char[]`, or from a `const(char)[]` view when immutable ownership is required. An unchecked cast does not establish this ownership; later mutation through a mutable alias is not a valid ownership test.
- Preserve independent mutable array shells, JSON values and nested objects where ownership requires. A separate fresh-buffer requirement must be explicit; it is not implied by ordinary immutable value ownership.
- Prefer an immediately invoked local function over a declared variable plus branches.
- Zero-initialize floating point explicitly; D's default is NaN.

### Const and arrays

- `const` locals over `string[]` infer `const(string[])`, which no `string[]` parameter accepts; declare them `auto`.
- Read-only string arrays: `string[]` internally, `const(string)[]` for no-rewrite; never `const(string[])`.
- By-value array parameters share the caller's buffer: element changes mutate the caller's array; rebinding and `~=` do not.

### Loops and ranges

- **Prefer a range filter over `foreach` + inner `if`** when the `if` only decides whether the body runs: `foreach (x; xs.filter!(x => test(x))) use(x);`, not `foreach (x; xs) if (test(x)) use(x);`.
- A count of matching elements is `xs.filter!(x => test(x)).count`, not a manual accumulator.
- Keep `foreach` + `if` when the `if` binds a value the body uses (`if (auto record = key in map)`) or returns with a computed detail; `filter` cannot carry that value or short-circuit.

### Formatting

- K&R brace style (opening brace on the same line).
- Local imports inside functions/structs where the symbols are not pervasive.
- No magic numbers without named constants.
- No wrapper functions for stdlib symbols - import locally at the point of use.

### Error handling

- **No empty catch blocks** - log or handle: `catch (Exception e) { logger.trace(e.msg); }`.
- Use `std.logger` for diagnostics, never `stderr`.
- **Never catch `Error` or `Throwable`.**
- For `@safe nothrow` code that cannot use `.collectException`, wrap the throwing call in try/catch and nest another try/catch around the logging call; that empty inner catch is the only allowed exception to the rule above.

### Attributes

- **@safe wherever possible.** If the compiler rejects it, fix the cause instead of downgrading.
- **@trusted only to bridge** `@safe` and `@system`: verify the inputs and keep it minimal.
- **@system** only for raw pointers, assembly, and C interop.
- **pure** when the function reads or writes no global mutable state.
- **nothrow** when the function cannot throw; prefer error-return types in such APIs.
- **Never use `protected` in a class.** Use `private` for implementation details, `package` for internal seams, or `public` for supported API; do not create subclass-only visibility contracts.

### General

- **ASCII only** in source, comments, and docs: no emdash, no unicode arrows. Use `-`, `->`, `x`, `...`.
- **Prefer reusing existing infrastructure** over introducing new components.

## Architecture & Patterns

### Entry point

`app.d` is an ultra-thin dispatcher: it parses CLI args via `argparse` and routes to `appMain` overloads in `app_agent/package.d`, `app_rag.d`, `app_mcp.d`, `app_tool_metrics.d`.

The `agent` subcommand has one runtime. `appMain` starts `app_agent/actor_entry.d` for a normal invocation and `app_agent/actor_one_shot.d` for `-p`. The interactive entry builds its own actor system and worker pool, spawns the shell-only `AppAgentActor` host and waits for the root's typed `AgentDone`; the one-shot entry is synchronous to its caller, publishes one correlated `TurnTerminal` and attaches no view. Neither entry reads a runtime selector or an environment mode. Both take their pool capacity from `runtimePoolSize()` (max(4, totalCPUs)) in `app_agent/runtime_config.d`.

`-p` keeps two deliberate limits of the actor path: (1) console output is rendered from the closed run's own `ProcessResult`, so a multi-step run prints the final step's console lines and never replays session history; (2) the one-shot builds no dialogue/reasoning index worker, so it does not feed the memory tiers. It does keep the assigned session in the global state file.

### Agent

- `Agent` (`agent/package.d`, module `llm.agent`): vision, streaming, feedback, stuck-loop detection.
- `AgentContext` (`agent/context.d`) is the tool-execution context: decoupled from `Agent` and constructible standalone with injected RAG/metrics dependencies.
- `AgentPool` (`agent_pool.d`) runs agents concurrently on a thread pool; agents communicate through a `Chat` history with role-based messages.
- The generic library stays independent of the application shell: `Agent.process` and `Agent.runToCompletion` are supported synchronous API (pipeline nodes and the resumable `AgentRunDriver` use the same semantics).

### Main-agent execution

- `AgentActor` (`agent/actor.d`) is the execution owner. It builds the main `Agent`, chat, tools, monitor, prompt, skills and stats on its own execution path, owns the assigned session and runs one logical step per command.
- `AgentRunDriver` (`agent/run_driver.d`) holds the resumable run state. One `advance` is one loop iteration: `process(interrupt)`, result observation, decisions, compression and resets stay in order. `Agent.process`/`Agent.runToCompletion` remain the synchronous facade with the same semantics, so pipeline nodes and `AgentPool` need no actor.
- `AgentSessionController` (`agent/session_controller.d`) stages load, save, rename and activation through the typed `AgentSessionPort` (`agent/session_port.d`); `app_agent/session_port_adapter.d` is the application side. The agent is the only writer of the assigned session, and the shell handles non-active sessions and the global state file from acknowledgments.
- Every accepted run closes through `AgentRunFinalizer` (`agent/run_finalizer.d`) with one correlated `TurnTerminal` that carries independent execution, persistence and presentation outcomes. A rejected command gets a `CommandResult` and no run id.

### View projection and attachment

- Neutral value DTOs and codecs live in `ui/types.d` and `ui/typed.d`, and the wire protocol is `agent/protocol.d`; none of them imports the application shell.
- `AgentViewProjection` (`agent/projection.d`) builds complete snapshots from agent-owned state. `AgentAttachment` (`agent/attachment.d`) negotiates view selection and snapshot acceptance, and it pauses one due continuation while a required exchange is outstanding.
- `app_agent/host_view.d` (shell) and `tui/view_receiver.d` (TUI actor) hold presentation-only state: one selected agent and epoch, revisioned live deltas, and a final/ready gate. Ordinary revisions may have gaps and are repaired by the next complete snapshot; no UI event decides a control result.

### Service ownership and teardown

- `CompositionServices` (`composition_services.d`) is the root. It owns the `RagAccessFactory`, prepares the persistent schema, registers dependents in `ServiceLifetimeRegistry` and finalizes process backends after the barriers; it never shares one raw primary RAG.
- The main agent and each pipeline invocation open their own complete `OwnedRagAccess` from the factory. Services that use such resources (memory tier, auto-optimize, dialogue/reasoning worker, drop sync, schema preparation) take an `ExternalResourceOwner` lease and confirm it after their last operation. Clients see value-only `RagAccess`; no database, embedder or mutable array escapes it.
- Shutdown order is commit, bounded index drain, owner-local RAG/resource close, `AgentStopped`, remaining dependent last-operation and owner-close barriers, root backend/final-state cleanup, then system/pool teardown. `app_agent/shutdown_supervisor.d` reports clean, degraded or unconfirmed outcomes, and a `Down` without `AgentStopped` stays unconfirmed.
- An `AgentActor` death is terminal: every handler and the run path are `nothrow`, so an `Exception` cannot end the actor, and an `Error` ends the process by design. A `Down` from the main agent is recorded as "agent unavailable" (`markMainAgentUnavailable`) and stops the shell; nothing replaces the incarnation in-process.

### Chat sessions

- One JSON file per session under `<dataDir>/chat/<id>.json`. `SessionStore` (`session/`) speaks JSON only; `app_agent` bridges it to the agent's `Chat`.
- Session id == filename, immutable, `<YYYYMMDD-HHMMSS>-<4hex>`, regex-validated at every store entry point (path traversal). Title lives in the header; rename edits the header only.
- Single active writer: only the `AgentActor` session controller writes the assigned session, and the shell never does. Every write is atomic (tmp file + rename).
- A staged change loads and activates the target before it replaces the current assignment, so a failed load or save keeps the current file. A corrupt session keeps its own path and bytes; the agent uses a distinct fresh session or reports the session as blocked.
- An active delete needs an idle agent with no pipeline display, activates a distinct successor before the checked deletion, and is ignored while running, stopping or displaying. An unknown outcome forbids deletion and a restart never resumes it.
- System-prompt entries are stripped before save and re-set at startup. One-shot mode (`-p`) assigns the last active session as well.
- Full documentation: `doc/sessions.md`.

### Turn ids and compression

- Every history entry carries a `turnId`; 0 = no turn. A turn is one user query plus everything produced while answering it.
- Only `Chat.add` decides boundaries: a user-query message opens a turn, every other insertion continues it; vision chats open one explicitly.
- The counter is per-Chat, never static/shared; the high-water mark persists in the session header.
- Invariants (sorted history, active-turn stamps > 0, no id reuse) are pinned by unittests; older-format session files are reconstructed on load.
- Projections: `getDialogueHistory()` (facts) and `getReasoningTrace()` (trace). Harness control traffic appears in neither.
- Compression multicasts a checkpoint once per compression that evicts verbatim content. Listeners must not block and must not throw.

### Searchable dialogue and reasoning history

- `DialogueIndex` (`rag/dialogue_index.d`) is constructed by the shell host in `AppAgentActor.startSetup`, holds an `ExternalResourceOwner` lease and drives a worker actor on its own thread (`rag/dialogue_worker.d`); the worker owns its own embedder and exchanges value messages only. `ReasoningIndex` shares that worker. The shell owns these indexes but never writes the assigned session.
- Episodes go into per-session SQLite WAL databases (default `llmfun/data/dialogue`), one db per session, as Topic sources. Dedup identity is topic + content; a turn split across two checkpoints merges. FTS is rebuilt synchronously after every job that committed chunks.
- Turn metadata is always derived by decoding topic names, never from worker memory.
- Indexing is asynchronous (~2-3 s lag, stated in the tool description). When the agent should query is prompted from `llmfun/config/prompt/AGENT.md`, not from a code constant.
- `llmfun rag --dialogue` reports over the session databases read-only; a session whose read-only open fails is skipped with a warning.
- Reasoning counterpart: `ReasoningIndex` (`rag/reasoning_index.d`). Docs: `doc/dialogue_search.md`, `doc/reasoning_search.md`.

### Slash commands

- Delegate registry (`app_agent/slash.d`): `SlashCommand` structs with name, aliases, help lines, `SlashArgMode`, help `order`, and an `AgentStatus delegate(ref AgentApp, string)` handler.
- Built-ins are registered by group modules: `slash_core.d`, `slash_session.d`, `slash_model.d`, `slash_pipeline.d`, `slash_skills.d`.
- Dispatch stays on the shell. A handler that needs agent state submits a correlated request (`ActorCommandClient` for model/prompt/run controls, `ActorSessionHost` for session switch/rename/delete/metadata) and renders the correlated `CommandResult`; no handler reads main-agent fields, and one-shot never builds the registry.
- Help text is generated from the registry (order asc, then registration index); a golden unittest locks it.
- Plugin API: `addStartupSlashCommand`, `AgentApp.registerSlashCommand`, `slashCommands()`, `sendChatMessage`, plus `SlashCommand`/`SlashArgMode`/`AgentStatus`. Docs: `doc/slash_commands.md`.

### Tools and the tool broker

- A tool is a function taking a `Context` and a params struct, marked with the `@Function("description")` UDA and collected by the `RegisterLlmFunctions!()` mixin in `tool_call/package.d`.
- Group membership is configuration, not code: `toolBroker.groups` maps a group name to `{description, tools}`, `hiddenTags` lists groups that start hidden, `alwaysOn` forces tools or whole groups visible, `neverHideTools` (default: the task-completion tool; config-file values use D-axis registry names, see `config/example.yaml`) bypasses the tool filter, `enabled` is the kill switch.
- A tool in no group is always on. Hidden group members become visible when the model activates the group via `list_tool_tags`; activation is sticky and pruned at compression points. `tool_search` discovers tools by keyword.
- `tool_call/io/` is the file-tool package (`read_file`, `write_file`, `edit_file`, `grep_files`, ...). Docs: `doc/tool_broker.md`.

### Message bus

Agent-to-agent messaging: `source/llm/msgbus/` (lock-free body `core.d`, actor `actor.d`, ten tools in `tools.d`). Delivery is `dynSend(endpoint, "busDeliver", batch)` through a `DeliverySink`; the endpoint **is** the agent actor, which is registered unattached and attaches once. The ten tools are hidden from any agent whose tool context holds no `MsgbusPort` (a `ReFilter` exclusion, not `toolBroker.hiddenTags`). Docs: `doc/msgbus.md`.

### Memory tiers

- Memories are Markdown files in every configured `memoryArea` dir, under the subdirs `short/`, `long/`, `archive/`. Writes always land in `short/` (rewriting an existing `long/` memory requires including its stored content). `get_memory_topics` lists `short/` only; `long/` is RAG-indexed; `archive/` is unreachable.
- `MemoryTierActor` (`memory_tier.d`) runs one diff-based pass at startup and on every tick: create any missing tier dirs, flat-layout upgrade, reconcile disk vs RAG, promote aged `short/` entries to `long/`, demote aged `long/` entries to `archive/`. Failures are logged and skipped, so a crash window heals on the next pass.
- Agent-facing rules: `llmfun/skills/llmfun-memory/SKILL.md`.

### Pipeline, RAG, skills

- DAG pipeline engine in `pipeline/package.d` (topological sort in `pipeline/graph.d`); nodes propagate outputs to downstream nodes.
- `/plan` and `/code` stay synchronous: `PipelineInvocation` (`app_agent/pipeline_invocation.d`) runs the unchanged graph on the invoking shell with an invocation-local RAG (`app_agent/pipeline_resources.d`) and monitor. The `AgentActor` owns the display bracket: an acknowledged start precedes the bounded lanes, a reliable FIFO fence precedes close, and the parked main view is restored after it closes.
- RAG: embedder factory with HTTP (OpenAI-compatible) and local (llama.cpp) backends; storage is the SQLite stack in Tech Stack above (`doc/database.md`).
- Skills follow the Agent Skills standard: a directory with `SKILL.md` plus optional `references/`, `scripts/`, `assets/`. Built-ins live in `llmfun/skills/`; loading copies the skill into the sandbox workarea. Docs: `doc/skills.md`.

### Configuration

- Layers: CLI args > file config > defaults. Base config from `LLMFUN_SYSTEM_CONFIG` (or the XDG system path), overlay from `--config` or `.llmfun.yaml` in the CWD.
- Security: the CWD config is skipped when the workarea equals the CWD unless `--trusted-config` is given.
- Covers `ToolLimits`, `RagConfig`, `toolBroker`, `SandboxConfig` execution environments, skill/prompt paths, and endpoint types (`llamaCpp`, `deepseek`).
- Magic words `@{llmfun}` (binary directory) and `@{llmfun_workarea}` (workarea path) are substituted in paths, env vars, and container options.

### TUI

- C++ TUI (`cpp_tui/`) renders Dear ImGui in the terminal with markdown via the vendored `imgui_rich_md`; D bindings in `tui/package.d` handle streaming and inter-thread messages; the pure C API (`tui_api.h`/`tui_api.cpp`) is the D interop seam. D can import `.c` files directly - no bindings or `extern(C)` needed.
- Session sidebar: rows with active marker and `[N]` count, a per-row menu (Rename/Delete), and an fzf-style fuzzy filter over title + preview. New/Delete are guard-and-skipped while busy; a pending session switch defers to a single last-click-wins slot. Mutually exclusive with the pipeline panel.
- Persistent messages render a derived header `[NR] <summary> [TIME]` (D side only): NR is the 1-based ordinal among displayed persistent messages, TIME the measured LLM/tool duration. Display-only lines and the one-shot CLI are undecorated.
- Max width: `tui.maxWidth` (0 = unlimited, valid 0 or [40, 10000]) is clamped in C++ every frame. Docs: `doc/tui_design.md`.

### MCP server

- MCP over stdio with JSON-RPC 2.0 (`mcp_server/`: `types.d`, `protocol.d`, `transport.d`, `package.d`), bridging to the tool registry via `descAllFunctions()` and `executeFunc()`.
- Runs as a `std.concurrency` actor driven by value messages; no shared state, and SIGINT/SIGTERM are blocked and consumed by the main thread.
- Methods: `initialize`, `tools/list`, `tools/call`, `ping`, `resources/list`, `prompts/list`. Tool visibility via `ReFilter` (`--include`/`--exclude`). Docs: `doc/mcp.md`.

## Testing

The runner is **nusilly** (a `silly` fork); every argument after `--` is passed to the test binary.

- `dub test` compiles and runs all inline `unittest` blocks; it is the primary gate.
- A failing test exits non-zero (`Error Program exited with code 1`); a green run ends with `Summary: N passed, 0 failed in X ms`.
- It takes about a minute (rebuild + run). Do not skip it to save time.
- Tests run multithreaded (one worker per CPU) - every test must pass in that default configuration. `-t 1` is only for diagnosing why a test fails; a test that requires single-threaded execution is wrong and must be rewritten.
- **Tests must not swap the global logger** (`logger.sharedLog`) or assert on log output. Any thread can log during the swap, so captured output is nondeterministic. Make the tested behavior observable through return values, out-parameters, or explicitly passed collectors instead.
- New code includes inline `unittest` blocks.

Filtering (after `dub test --`): `-i <regexp>` include, `-e <regexp>` exclude (do not combine them; both match module and test names), `-t <n>` threads, `--fail-fast` (only an `Error`/`Throwable` stops the run, not an `AssertError`), `-v` verbose, `--no-colours`, `-h`.

### Naming and experiments

A string UDA names a unittest (the first one wins); unnamed tests report as `<module> __unittest_L<line>_C<col>`.

For a temporary experiment, add `@("my_experiment") unittest { ... }` to any module, run `dub test -- -i '.*my_experiment.*'`, then remove it. Module-wide: `dub test -- -i '.*llm\.rag.*'`.

### Test descriptions

Give every unittest an `@("...")` description - it is what `dub test` prints when the test fails.

Describe the scenario (input or condition and expected outcome), not the implementation: `@("0/0 escalation ladder is rejected")`, `@("a valid enum member name selects that member; an invalid one keeps the default")`.

Not: `@("validateConfig calls checkNudges first")` or `@("parses the value through the Nullable branch")`. Avoid internal jargon - the description must be readable without knowing the code's internals.

## Agent Rules

- **Always verify facts** with RAG search or memory before asserting them; internal knowledge is not enough for names, technical details, or version-specific information.
- **Read the relevant source files** before writing code; changes must blend with the existing codebase.
- **Run `dub build`** after changes to verify compilation.
- **Run `dub test`** after changes to tested code; do not replace it with partial checks.
- **Never write PR descriptions, commit messages, or reviewer responses** on behalf of the user.
- **Never commit or push** without explicit human approval. When committing for the user, use `Assisted-by:`, never `Co-authored-by:`.
- **Track known gaps** in `doc/todo.md`.

## References

- `doc/database.md` - database schema and RAG details
- `doc/rag_design.md`, `doc/rag_design2.md` - RAG design
- `doc/tool_broker.md` - tool broker and tool groups
- `doc/msgbus.md` - message bus: boundary, structure, tools, errors, pause
- `doc/sessions.md` - chat session storage and agent integration
- `doc/dialogue_search.md`, `doc/reasoning_search.md` - dialogue and reasoning indexes
- `doc/compression.md` - context compression
- `doc/skills.md` - skills system
- `doc/slash_commands.md` - slash command registry and plugins
- `doc/tui_design.md` - TUI architecture
- `doc/mcp.md` - MCP protocol details
- `doc/mcp_client.md` - MCP client (stdio) configuration and lifecycle
- `doc/threat_model.md` - threat model
- `doc/todo.md` - task tracking and known gaps
