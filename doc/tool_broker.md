# Design Document: Tool Broker

---

## 1. Overview & Purpose

The tool broker is the component between the model and the global tool
registry: it decides which tools each request actually carries. The registry
holds every registered tool definition; sending all of them on every request is
wrong on three counts.

- **Prompt budget and focus.** Every schema attached to a request is tokens the
  model reads on every turn. A raw registry dump grows the request and dilutes
  tool choice - the model does measurably worse picking from a large, noisy
  menu.
- **Cache stability.** All three supported backends cache prompt prefixes and
  reuse them on the next request, so a tools array that changes shape between
  requests re-processes work it could have reused - a real cost amplifier on
  long conversations (section 3).
- **Per-agent visibility.** Different agents need different tools at different
  times; a single static array cannot express that.

The broker's job: keep the per-request `tools` array small, focused per agent,
and byte-stable between change points. Everything below serves that job.

---

## 2. What the Broker Does

Pure functions over the registry plus small per-agent state, so the whole
mechanism is unit-testable without a live model.

- **Pool construction.** The global registry is filtered by configuration
  (include/exclude name filters, plus a never-hide list that survives the
  filters) into the *pool* - the set a broker-managed agent may ever see.
- **Selection.** The per-request array is built in a fixed order: ungrouped
  (alwaysOn) tools first in registry order, never-hidden tools forced into the
  head, then activated tools in activation order; deduplicated by name. The
  pool is never sorted or reshuffled - identical state emits byte-identical
  arrays (pinned by a unittest).
- **Activation.** An agent sees the always-on head by default; tools in hidden
  groups activate on demand, by group name or by single tool, and activation is
  sticky. Unknown group names and tool names are no-ops at this layer; the
  instructive message is the discovery layer's. A per-group activation counter
  (keyed by group name) feeds the discovery tool's presentation cap (frequency
  then name).
- **Instructive refusal at the dispatch site.** A tool in the pool but not
  visible to the calling agent (a member of a hidden group, never activated)
  refuses with "discover tools with `listToolTags`" so the model recovers by
  itself; tools excluded by configuration or absent from the registry fall
  through to the generic executors' refusals.
- **Compression-time pruning.** At compression change points, activated tools
  with no tool call in the intact pre-compression chat are pruned from the
  activation list - conservative: only structured tool-call names count,
  summary text and prose never do, and the whole chat is scanned. The apply
  gate belongs to the caller: prune only when compression actually rewrote
  history.

---

## 3. Tools-Array Stability and Prompt Caching

Part of the broker's design, and the reason its selection is shaped the way it
is.

**Why byte-stability is needed.** Every time the `tools` array changes, the
backend re-processes the prompt from wherever `tools` lands - a prompt cache
miss, which costs money and time. On tools-first backends the whole prompt is
re-processed; on a long conversation that is the worst kind of churn. Hence the
contract: the serialized array is **byte-identical between change points**,
changing only when the tool set actually changes - agent activation, compression -
never between them.

**Why churn frequency, not placement.** Where `tools` lands in each backend's
assembled prompt varies by backend and by served model template, and is neither
observable nor controllable from the client. The one lever the client owns is
*how often* the array changes. Byte-stability bounds churn frequency under every
outcome; the per-bust cost stays backend-dependent (table below).

**Why top-level body key order is irrelevant.** The position of the `tools` key
in the JSON body does not matter: llama.cpp re-renders the request through the
model's chat template, and the remote APIs assemble the prompt server-side. Only
the rendered token stream reaches the cache.

| Backend | Where `tools` lands | Effect of a tools-array change |
| :--- | :--- | :--- |
| **llama.cpp** (local inference) | At the front - rendered through the model's chat template; the shipped Qwen and DeepSeek template families embed tools into the opening system block | Whole prompt re-processed from token 0. Partial reuse is still native: the server reuses the longest common token prefix (1-token granularity, on by default), and per-request reuse counts are already surfaced to the agent. |
| **OpenAI-style remote APIs** | Last - the documented cacheable prefix is messages, images, files, then tools | Only the tools tail is re-processed; the conversation prefix survives. Caching is automatic; prompts under the 1,024-token minimum are not cached, and reuse accrues in 128-token increments. |
| **DeepSeek hosted API** | Undocumented; the vendored DeepSeek template renders tools into the system prompt, so tools-early is the standing assumption | Assume the whole prefix busts until observed otherwise. Caching is always on, quantized to 64-token blocks. |

For the local backend the served template is not observable from the repo, so
tools-first is the standing worst-case assumption - and a realistic one, since
the shipped Qwen and DeepSeek templates both embed tools first.

---

## 4. Design Rationale: Why This Shape

- **Selection order is contractual, not cosmetic.** The never-sorted,
  deterministic emission is what makes byte-identical arrays - and therefore the
  reusable prefix - possible at all; any "helpful" normalization would reshuffle
  the prefix and turn every change into a full bust.
- **Rejected alternative: trimming or reordering the array per request** to
  "help" the cache. A per-turn trim is itself a change point: each turn's array
  differs from the previous request's, so every turn busts the cached prefix from
  wherever `tools` lands - the whole prompt on tools-first backends - and
  re-processing a long conversation every turn is far more costly than the
  stable-array design, for no gain.

---

## 5. Configuration & Migration

The broker is configured per model through the `toolBroker` block in
`config/*.yaml`; a fully worked example ships as `config/example.yaml`.

```yaml
toolBroker:
  enabled: false                       # kill switch, per model overridable
  groups:
    workarea:
      description: "Files in the agent workarea: read/write/list/search"
      tools: [writeFile, readFile, editFile, listDirectory, grepFiles]
    pipeline:
      description: "Completion tools for agents running in a pipeline"
      tools: [pipelineOutput]
  hiddenTags: [workarea]               # only these groups' members start hidden
  alwaysOn: [taskDone, listToolTags]   # tool names OR group names
  neverHideTools: [taskDone]           # pool-membership axis, unchanged
```

**Resolution.** The effective config for a request is built in layers, each
later layer overriding the previous one per field: the built-in struct defaults,
then the global `toolBroker` block, then the model's own `toolBroker` block
(inside its `codeModels` entry), then the agent's broker adjust hook - an
internal integration point pipelines use to pin tools programmatically (it
mutates the freshly resolved config on first use of a model and on every model
switch; the mutation is not written back into `LlmConfig`). Within a block,
scalar and list fields replace wholesale, while `groups` merges per entry by
group name: a model group entry named like a global one replaces that group's
description and tool list and keeps the other groups.

**Consequence of the per-field override.** Groups are not "everything hidden by
default": only the group names listed in `hiddenTags` hide anything. A NEW group
inherited from the global block under a model override is therefore visible
unless the model's own `hiddenTags` names it - and a model `hiddenTags` replaces
the global list wholesale (no merge), so extending it means re-listing the
groups the model wants hidden. Override what you need.

**Migration (clean break; there is no deprecation shim - pre-1.0 project).**

- A config that never had a `toolBroker` section keeps working unchanged:
  tools in no group are alwaysOn before and after this change, so nothing is
  hidden and the broker is inert (`enabled` defaults to false).
- A config using `toolTagDescriptions` must move to `groups` entries whose
  `description` feeds discovery; the old key is dropped with a targeted
  startup warning pointing at the `groups` migration.
- A config that already had a `toolBroker` block changes in three ways:
  1. The broker starts DISABLED if it relied on the old `enabled = true`
     default rather than an explicit `enabled: true`. This is the one visible
     behavior change - check it first when upgrading.
  2. `toolTagDescriptions` is dropped (the startup warning above).
  3. The old tag categorization silently disappears unless the config migrates
     to `groups` (there is no shim).

**Mixed `alwaysOn` semantics.** `alwaysOn` entries may be tool names OR group
names in one array: a group name un-hides the group's whole membership, a tool
name un-hides just that tool.

**All-members-alwaysOn corner.** A hidden group whose members are ALL in
`alwaysOn` still shows up in `listToolTags`, and activating it is a no-op:
every member was already visible, so activation changes nothing.

---

## 6. Filesystem Limits for File Tools

The workarea file tools accept a second, opt-in guard layer: a per-category
regex filter configured under `toolLimits.filesystem`. It is an accident guard
on top of the existing containment checks, not a sandbox - the boundaries are
stated below and in `doc/threat_model.md`.

**Opt-in and entry-point agnostic.** When the `filesystem` block is absent no
regex pattern is compiled (the runtime holder is built disabled) and every
filter check is a no-op: behavior is identical to a build without the feature.
Enforcement lives inside the tool layer: `pathToWorkarea` validates each tool's
argument or root path, and recursive tools add entry-specific checks. Native
`grepFiles` also checks each regular-file candidate before opening its content.
Direct calls, MCP (`mcp --stdio`), and AgentPool therefore share the same checks
with no per-entry-point implementation.

**Configuration.**

```yaml
toolLimits:
  filesystem:
    read:
      include: ["^/workarea/llmfun/.*\\.md"]   # YAML double-quote: \\ = one regex backslash
      exclude: ["/\\.git/"]
    write:
      include: []
      exclude: []
```

**Semantics.**

| Configuration | Effect |
| :--- | :--- |
| whole `filesystem` block absent | unrestricted (opt-in) |
| `filesystem: {}` (empty block) | unrestricted |
| `read: {}` / `write: {}` | that category unrestricted |
| `include: []` (with or without excludes) | include-all; excludes still apply |
| `include: [pats...]`, `exclude: []` | only paths matching >=1 include pass |
| `include: [pats...]`, `exclude: [excl...]` | include region minus anything matching >=1 exclude (exclude wins) |

Absent, empty and explicit-empty are all exactly allow-all - there are no
special cases in the code. Every row above is pinned by a unittest.

**What is matched.** The filter sees the absolute post-transform workarea path,
not the relative path as typed. Patterns are therefore tied to the machine's
workarea path (e.g. `^/workarea/llmfun/plan/`), which keeps them unambiguous.

**Categories.** Every path-taking file tool declares one category at its call
site:

- **write**: `writeFile`, `editFile`, `removeFile`, and the `loadSkill`
  destination directory.
- **read**: `readFile`, `listDirectory`, `grepFiles`,
  `countLinesInFile`, `md5HashFile`, `loadImageApi`, `loadFileToRAG`.

**Tool-facing error strings.** An argument/root denial from `pathToWorkarea`
returns `error: path '<abs>' is rejected by the configured filesystem filter (read|write)`
with the absolute post-transform path. Root containment, symlink, and filter
errors remain verbatim. They are not rewritten as native candidate errors. A
nested native `grepFiles` candidate denied by the read filter is silently
skipped instead. A refused recursive remove returns
`error: recursive remove refused: '<abs>' is rejected by the configured filesystem filter (write); nothing was deleted`,
naming the first offending descendant in depth order.

**Regex footguns.** Patterns are compiled case-insensitively and matched as
unanchored searches, so:

- Anchor with `^` when you mean a prefix: `plan/` also matches `/x/myplan/y`
  and `/wa/Plan/` (case-insensitivity holds for all casing variants).
- Escape dots: `\.md`, not `.md` (an unescaped dot matches any character).
- Allow-all is `".*"` or an empty include list. A bare `"*"` is an invalid
  regex and aborts startup.
- An empty-string pattern (`""`) matches every path - as include it allows
  everything, as exclude it denies everything. It draws a startup warning.
- In YAML double-quoted strings backslashes must be doubled (`\\.`). Single
  quoted YAML scalars keep regex backslashes literal - `config/example.yaml`
  uses single quotes for this reason.

**Recursive operations.** The argument-path check alone is not enough for
recursive calls, so the three recursive walkers narrow per entry:

- `listDirectory` skips entries whose path fails the read filter. The
  `maxDirEntries` cap applies to shallow and recursive listings alike and
  counts returned entries only, so skipped entries do not consume the budget.
- `grepFiles` applies the read filter to each nested non-symlink regular-file
  candidate before its glob check or content open. A denied candidate is
  skipped. Directory filter verdicts do not prune descent. Enumeration and
  other operational failures follow the native behavior described below.
- `removeFile` with `recursive=true` pre-scans the tree and refuses the WHOLE
  call when any descendant fails the write filter: nothing is deleted.
  The argument-path check alone cannot protect a recursive delete, since the
  offending path is a descendant, not the argument.

**Native `grepFiles` behavior.** The synchronous native D implementation accepts
a regular-file or directory root and does not invoke external grep.

- **Inputs and defaults.** `pattern` is a `std.regex` regular expression, not a
  POSIX grep ERE. The defaults are `glob="*"`, `recursive=true`,
  `ignoreCase=false`, and `maxResults=20`. The configured
  `toolLimits.grepMaxResults` is the ceiling. `maxResults` is one global cap
  across all files, and traversal stops immediately after the Nth accepted
  record. `ignoreCase` changes regex matching only, never glob matching.
- **Glob selection.** Both slash types normalize to `/` in this root-relative,
  case-sensitive D-style glob. `*` and `?` match separators and dots. `**` has
  no special globstar meaning, while character classes and brace alternatives
  are supported. Thus `*` reaches every depth and dotfile, and `*.d` selects
  lowercase `.d` files at every depth, including dot paths. `src/*.d` includes
  `src/types.d` and `src/nested/leaf.d` but not `parser.d`. `**/*.d` requires at
  least one `/` and therefore excludes a root-level `parser.d`. For a direct
  file root `src/types.d`, only its base name is matched: `*.d` matches, while
  `src/*.d` and `**/*.d` do not. An empty glob selects no files.
- **Traversal order.** Each selected directory contributes one shallow batch.
  Files and directories are sorted together by case-sensitive ordinal order of
  their root-relative `/` paths, then a directory is descended immediately at
  its sorted position. This is merged shallow-batch depth-first order, not a
  files-first or whole-tree sort. For example, the order is `a/0.d`, `a.d`,
  `b.d`, `z/c.d`, `z0.d`. With `recursive=false`, only immediate regular-file
  children are searched. With recursion enabled, neither the file glob nor a
  directory's own filter verdict prunes descent.
- **Filtering and errors.** The root goes through `pathToWorkarea` existence,
  containment, symlink, and read-filter checks. Those errors are returned
  verbatim and can contain absolute paths. Each nested non-symlink regular-file
  candidate must also be contained and pass the read filter on its absolute
  path before the glob check or content open. Denied files and nested
  symlink/special entries are skipped. An independently allowed child below a
  denied directory can still be found, but failure to enumerate any selected
  directory is fatal even when that directory's own path is filter-denied.
  Enumeration/open/read/UTF-8/regex operational errors use fixed sanitized
  categories with normalized caller-relative display paths, not low-level
  exception text. For example, exact errors include
  `error: directory enumeration failed for './boom'` and
  `error: invalid UTF-8 in './sibling.d' at line 2`. An operational failure
  after earlier matches discards all partial match payload. Reaching the cap is
  a successful stop and retains the accepted records.
- **Single-handle streaming.** After all candidate gates pass, a file is opened
  once. At most its first 8192 bytes are inspected for NUL: a NUL at offsets
  `0..8191` silently skips the whole file, while offset 8192 is outside this
  prefix heuristic. The prefix is replayed and remaining bytes are read on the
  same handle, which is closed on every exit. This is only a prefix heuristic,
  not general binary-file detection.
- **Lines and output.** Complete physical lines are framed across reads and
  validated as UTF-8 before one regex evaluation per line. Malformed UTF-8 is
  fatal at that 1-based line. A nonempty unterminated final line is evaluated,
  while an empty file or terminal LF adds no phantom line. CR is stripped only
  before a consumed LF, and a final lone CR is preserved. Repeated matches on
  one line still produce one `path:line:text` record, with literal text and
  1-based line numbers. Display paths normalize the caller's root spelling:
  roots `.` and `./` produce `./a.d`, and `src//`, `./src`, or `src/nested/..`
  produce `src/a.d`. A direct `src//a.d` root produces `src/a.d`. Records are
  joined by LF with no trailing LF. Finding no matches is successful and
  returns an exactly empty message (`""`).
- **Plain-output and resource limits.** Newline-bearing pathnames remain
  unescaped, so one pathname can make a record appear as multiple physical
  output lines. There is no total work budget. A no-match request may scan the
  whole tree, and a wide directory is processed as one shallow batch.
  `maxResults` limits accepted output records.

**Layered merge (system config + overlay).** Nested structs merge
field-by-field and `string[]` lists are replaced wholesale. An overlay
`read: {}` does NOT reset a system-configured filter - absent overlay keys keep
the system values. Only explicit `include: []` / `exclude: []` reset a list,
and an overlay that sets only `include` silently keeps the system `exclude`
(and vice versa).

**Startup behavior.** Patterns are compiled once at startup, from the fully
merged config, never per tool call or per overlay pass. An invalid regex
aborts startup naming the category and the pattern. An empty-string pattern
warns. An empty category block is silently allow-all.

**loadSkill fallback.** When the filter denies the `loadSkill` destination,
the call does not fail: the skill body is loaded directly from the skill source
directory and the response carries an explicit degradation note stating that
`references/`, `scripts/` and `assets/` are not available in fallback mode.
The fallback is always-on (no config knob) and fires only on a filter denial -
symlinked destinations, absolute paths and containment failures keep their hard
errors.

---

## 7. Start Location Preflight

A second, independent control answers "should this process have been started
rooted here at all?". It is **not** an extension of the filter in section 6:
different config key, different code path, different response (refuse to start,
exit code 1 instead of deny a call and let the model re-plan).

**Configuration.**

```yaml
startLocation:
  filter:
    include: []                                   # empty = allow every root
    exclude: ['^/foo$', '^/home/[^/]+/batman-[0-9]+$']
```

**Semantics.**

| Configuration | Effect |
| :--- | :--- |
| `startLocation` absent, or `filter: {}` | unrestricted (opt-in, the holder is built disabled) |
| `exclude` only | allow every root except the matching ones |
| `include` only | only matching roots may be used; a miss is refused with `startLocation.filter.include` |
| `include` + `exclude` | include region minus excludes (exclude wins) |
| `workArea` or `dataDir` denied | the process refuses to start, exit code 1 |
| both denied | one message: the workarea |

**Subjects.** Exactly two, evaluated in this fixed order: the configured
`workArea`, then the configured `dataDir`. Each is resolved to a real absolute
path first (tilde expanded, relative resolved, symlinks resolved); a subject
that does not exist yet is matched as its nearest existing ancestor plus the
lexical remainder. `workArea` and `dataDir` may be the same directory.

**Anchoring rule (the trap this control invites).** Exactly one path is matched
and nothing is descended, so patterns must anchor both ends:

- `^/foo$` forbids the root `/foo` and nothing else - `/foobar` still runs.
- `^/foo($|/)` forbids `/foo` and any root below it.
- `^/foo/` does **not** forbid `/foo` (it would only match `/foo/<something>`).
- A pattern written for a descendant (e.g. `/\.ssh/`) fires only if the root
  itself is such a descendant path. Subtree protection is section 6's job.

Matching is case-insensitive and unanchored (`my.filter.ReFilter`), and the
message quotes the path that was matched, so a tilde or symlink surprise is
distinguishable from a pattern mistake.

**Refusal surface.** One line at error level, therefore on stderr - stdout stays
clean for `mcp --stdio` JSON-RPC:

```
error: workarea '/resolved/path' is forbidden (startLocation.filter.exclude[0]). Refusing to start.
error: dataDir '/configured/path' cannot be resolved (startLocation.realpath: EACCES). Refusing to start.
```

Resolution is fail-closed: any error other than "does not exist yet" refuses the
start. The preflight runs once per process, on the config each entry point
considers final (`agent` after the `-w`/`--workarea` merge, `mcp` as read;
`rag` deliberately does not run it - that subcommand opens a database and
exits). There is no CLI flag that bypasses it, and a new production subcommand
that reads configuration must decide the same question explicitly.

**Limits.** This is not a sandbox: `execute_command` reaches whatever the mount
set exposes, paths below the root are out of scope, a dangling symlink root is
matched under its own name, a symlink created after the check is not re-checked,
and `--local-setup` may create the empty default-relative data and workarea
directories before the refusal (no data file is written). Configuration is the
trust root - the last config layer wins, so a project `.llmfun.yaml` can relax a
system-level rule; run with `--no-cwd-config` plus `LLMFUN_SYSTEM_CONFIG` to make
the rule operator-owned.

---

## 8. Known Gaps & Maintenance

- **Cache-hit reporting is dropped on the floor:** the OpenAI-style and DeepSeek
  usage payloads carry per-request cache-hit fields, and llama.cpp exposes a
  reuse count that the agent already consumes - but the remote-API fields are
  not parsed, so the tools-array metric cannot be cross-checked against reported
  cache hits. Actionable later if a per-provider cross-check is wanted.
- **Assumptions to re-check:** the OpenAI prefix-order sentence and the
  DeepSeek tools-placement (both from provider documentation), and the
  tools-first template assumption for the local backend. If a provider changes
  its template or documented order, revisit the cost column in section 3 - the
  broker design itself (section 2) is unaffected.
