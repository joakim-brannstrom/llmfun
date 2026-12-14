# Chat Sessions in llmfun

llmfun persists chat history as sessions. Each session is one JSON file, and the agent always works in one active session. Multiple histories can coexist, be listed, switched between, renamed, and deleted from the agent prompt via slash commands.

The session layer is deliberately chat-free: it stores and parses JSON only and has no dependency on the `Chat` type. The application bridge feeds session JSON into the agent's own `Chat` (`AgentSessionPort` load) and writes `Chat.toSaveJson()` back through the store on commit; `app_agent/session_port_adapter.d` is the application side of that port.

---

## Table of Contents

- [Overview](#overview)
- [Storage Format](#storage-format)
  - [File Layout](#file-layout)
  - [Header Fields](#header-fields)
  - [Example Session File](#example-session-file)
- [Module Layout](#module-layout)
- [SessionStore API](#sessionstore-api)
- [Session References](#session-references)
- [Strong Typing: SessionId](#strong-typing-sessionid)
- [Agent Integration](#agent-integration)
  - [Startup](#startup)
  - [Commit Points](#commit-points)
  - [Slash Commands](#slash-commands)
  - [Delete Confirmation](#delete-confirmation)
- [TUI Sidebar](#tui-sidebar)
  - [Panel UI](#panel-ui)
  - [Message Flow](#message-flow)
  - [Mutual Exclusion with the Pipeline Panel](#mutual-exclusion-with-the-pipeline-panel)
  - [Busy Gating and the Late-Click Effect](#busy-gating-and-the-late-click-effect)
  - [Rename and Delete Semantics](#rename-and-delete-semantics)
  - [Refresh Rule](#refresh-rule)
  - [C API](#c-api)
- [TUI Search/Filter](#tui-searchfilter)
  - [Filtering](#filtering)
  - [Ranking](#ranking)
  - [Highlighting](#highlighting)
  - [Selection and Escape](#selection-and-escape)
  - [Filter Lifecycle](#filter-lifecycle)
  - [Test Coverage](#test-coverage)
  - [Follow-ups (designed for, deferred)](#follow-ups-designed-for-deferred)
- [Error Handling](#error-handling)
- [Concurrency and Atomicity](#concurrency-and-atomicity)
- [Tests](#tests)

---

## Overview

The core idea is simple: **one JSON file per session, no in-memory cache**.

| Aspect | Decision |
|--------|----------|
| Storage | One JSON file per session in the chat directory (`<dataDir>/chat/`) |
| Identity | Session id = filename (immutable). Renaming changes the header title only |
| State | The store is stateless; the shell holds the acknowledged active `SessionMeta` |
| Format | JSON contract only — the session module knows nothing about `Chat` |
| Active session | Persisted in `state.json` as `activeChatSessionId` and reopened on startup |
| Writes | Atomic (tmp file + rename), single writer (the `AgentActor` execution path through `AgentSessionPort`) |

---

## Storage Format

### File Layout

```
<dataDir>/chat/
    20260618-153045-a1b2.json
    20260618-153512-3c4d.json
    ...
```

- The directory is created by the `SessionStore` constructor if missing.
- Each file is named `<id>.json`; the id is the filename without the extension.
- A stale `<id>.json.tmp` file (left by a crash between write and rename) is swept at store construction.

### Header Fields

Every session file is a JSON object:

| Field | Type | Description |
|-------|------|-------------|
| `title` | string | Human-readable title; defaults to the creation date `YYYY-MM-DD` |
| `createdAt` | integer | Unix seconds when the session was created |
| `updatedAt` | integer | Unix seconds of the last save; bumped on every save |
| `messages` | array | Chat messages as produced by `Chat.toSaveJson()` |
| `resume` | object | Durable resume boundary: `{"v":1,"open":<bool>,"runId":"<id>"}`. `open:true` means the last durable state is inside a turn that has not finished, so `/continue` may run it again. `runId` is diagnostic only. Absent means closed. |
| *other keys* | any | Unknown header keys are preserved and round-trip on save (see below) |

`messageCount`, `userMessageCount`, and `preview` are **not stored** — they are computed from `messages` on load/list/save:

- `messageCount` — total entries in `messages`
- `userMessageCount` — entries with `role == "user"`
- `preview` — content of the latest real user query, truncated to 25 characters (`PreviewMaxChars`). A real query is a `role == "user"` entry whose `save_data["user"]` is the JSON boolean `true`, the stamp the chat layer writes for every real user query. Harness nudges (user-role entries without the stamp) are counted in `userMessageCount` but never become the preview. When several real queries qualify, the latest one with non-empty string content wins.

Unknown header keys are preserved in `SessionMeta.extra` and merged back into the file on every save. Future per-session settings (model, temperature, …) can be added without any format migration.

### Example Session File

```json
{
    "title": "2026-06-18",
    "createdAt": 1782304245,
    "updatedAt": 1782304560,
    "messages": [
        {
            "role": "user",
            "content": [
                {"type": "text", "text": "Explain D's const system"}
            ]
        },
        {
            "role": "assistant",
            "content": [
                {"type": "text", "text": "D distinguishes immutable, const, ..."}
            ]
        }
    ]
}
```

---

## Module Layout

The implementation lives in the package `source/llm/session/` (module `llm.session`):

| Module | Purpose |
|--------|---------|
| `session/package.d` | Public re-exports of `types`, `store`, `resolve` |
| `session/types.d` | `SessionMeta`, `SessionFile`, the `SessionId` strong type, id generation and validation, `PreviewMaxChars`/`MaxIdRetries` constants |
| `session/store.d` | `SessionStore`: the persistence layer (create/load/save/list/rename/remove) |
| `session/resolve.d` | `resolveSessionRef`: maps user input to a session id |
| `session/tests.d` | All unit tests (module `llm.session.tests`, following the `tool_call/io/tests.d` pattern) |

`generateId`, `generateDateTitle`, `isValidId`, and the constants are `package`-visible so the tests can reach them without widening the public API.

---

## SessionStore API

The constructor takes a `Path` and resolves it to an `AbsolutePath`, so all file operations are independent of the current working directory. It creates the directory if needed, verifies it is usable (throws otherwise), and sweeps stale `.tmp` files.

| Method | Behavior |
|--------|----------|
| `create()` | Generates a unique id, sets the title to the current date, writes an empty session (`messages: []`) with `createdAt == updatedAt == now`. Returns the new `SessionMeta` |
| `load(id)` | Returns `Optional!SessionFile` (`meta` + full `doc`). Returns none for an invalid id format, missing file, or corrupt JSON (with a warning) |
| `save(id, meta, doc)` | Rebuilds the header from `meta` (title, createdAt, preserved extra keys) plus `updatedAt = now`; copies only `doc["messages"]` (missing → `[]`). Recomputes counts/preview, writes atomically, returns the updated meta. An invalid id returns the meta unchanged with a warning |
| `list()` | Scans `*.json`, skips invalid filenames and corrupt files with warnings (never throws), sorts by `updatedAt` descending (ties broken by id descending so `/sessions` numbering is deterministic) |
| `rename(id, title)` | Rejects empty titles; loads, sets the new title, resaves **preserving** `updatedAt`. Returns `Optional!SessionMeta` (none on empty title, unknown id, or invalid id) |
| `remove(id)` | Silent no-op if the file does not exist; warns on invalid id format |

### ID Generation

Session ids use the format `<YYYYMMDD-HHMMSS>-<4hex>`, e.g. `20260618-153045-a1b2`:

- The timestamp part comes from the local clock; the 4-hex suffix is random.
- Collisions (same second, same suffix) are retried with a fresh suffix, bounded by `MaxIdRetries = 5` attempts total; if all collide the store throws.
- The session-id regex `^\d{8}-\d{6}-[0-9a-f]{4}$` validates the id at **every** store entry point (load/save/rename/remove), which also rules out path traversal through the filename.

---

## Session References

`resolveSessionRef(const SessionMeta[] sessions, string arg)` is a pure function that maps a user argument to a session id. It is shared by the CLI slash commands and any future UI. Precedence:

1. Integer string → 1-based index into the session list (out of range → none)
2. Exact id match
3. Case-insensitive exact title match

Returns `Optional!SessionId` (none when nothing matches).

---

## Strong Typing: SessionId

`SessionId` is a `NamedType!string` (mylib `my.named_type`):

```d
alias SessionId = NamedType!(string, Tag!"SessionId", null,
        Comparable, ForwardStringable, Lengthable);
```

A session id is not interchangeable with titles, previews, or other strings — the compiler rejects accidental mixing. The traits provide `==`/ordering (`Comparable`), `%s` formatting (`ForwardStringable`), and `length`/`empty` (`Lengthable`).

Practical notes:

- The empty value is `SessionId.init` (mylib `NamedType` has no default constructor; `SessionId()` does not compile).
- The string boundary is `state.json`: `LlmConfig.activeChatSessionId` stores the plain string, converted to/from `SessionId` via `.get` and `SessionId(value)` at the config boundary.

---

## Agent Integration

The store is stateless and the actor runtime splits the two roles. `AgentApp` (module `llm.app_agent`) owns the `SessionStore`, the acknowledged `activeSession` metadata, the pending delete confirmation and the global state file. The `AgentActor` owns the assigned session file: it loads, stages, commits and renames it through `AgentSessionPort`, and it is the only writer. The shell asks for a change (`ActorSessionHost` in `actor_session_host.d`) and adopts what the correlated acknowledgment reports.

### Startup

`AppAgentActor.startSetup()` resolves the startup descriptor through the shell's `SessionStore` (saved `activeChatSessionId` if it still exists -> else the most recently updated session -> else a fresh one), then hands it to the agent. The `AgentActor` stages the descriptor, loads it into its own chat, resets the response index (preventing replay of old history), syncs the context size and activates the staged assignment.

A descriptor that cannot be loaded keeps its own path and bytes. The agent stages a distinct fresh session instead, or stays blocked when fresh creation fails, and it reports that outcome; it never writes empty history over the corrupt file.

One-shot mode (`-p`) resolves the same way: the run is assigned the last active session, and the global state file records it. The one-shot build creates no dialogue/reasoning index worker and attaches no view.

### Commit Points

The in-memory chat is persisted back to the assigned session file:

- **After every model result** - the actor's result observation converts the chat with `toSaveJson()` and commits through `AgentSessionController.commit`; the application port strips `role: "system"` entries in `SessionPortAdapter.save` (the system prompt is re-set at startup, so it is never persisted). The result's projection is emitted before the commit.
- **At run close** - `AgentRunFinalizer` commits the closed-run document once, before the terminal is published.
- **At shutdown** - the shutdown controller commits before the bounded index drain and the owner-local resource close, and reports the commit outcome in `AgentStopped`.

A commit happens when the document is dirty **or when the resume boundary changes**, and turn
start is committed before the first model call, so a run that is killed mid-turn is resumable.
A commit that does not know the boundary (compression, shutdown) preserves the stored value
instead of writing a guess. A failed commit keeps the previous file and the caller's dirty
state, so the next attempt retries it.

### Resume boundary

The header key `resume` records whether the last durable state of the session is an unfinished
turn. It is written by the same commit as `messages`, so the marker and the transcript can never
disagree, and it survives a restart, a `/switch` and a history compression.

- `open:true` - `/continue` (`/c`) continues the interrupted turn **including after a restart
  and after a history compression**.
- **It re-runs the step that was in flight**, so a shell command or a file edit whose result was
  never committed runs again: the contract is at-least-once, not exactly-once.
- When the last durable turn is complete, `/c` is refused and the reason is shown.
- `/clear` closes the boundary, and `/clone` copies it (a clone of a live turn is resumable too).
- `AgentActorStatus.resumeAllowed` publishes the same durable permission, so a client can
  disable `/c` instead of offering a command that will be refused.

### Slash Commands

Session commands are shell handlers that delegate the stateful half to the actor:

| Command | Handler | Behavior |
|---------|---------|----------|
| `/sessions` | `doListSessions` | Lists sessions from the store (most recent first): index, `[*]` active marker, short id, title, preview, message count, updated date |
| `/switch <n\|id\|title>` | `switchToSession` | Resolves the argument in the store, then submits one correlated selection; the agent commits the outgoing session, stages and activates the target |
| `/new` | `doCreateSession` | Creates a fresh session in the store and submits it as the selection |
| `/rename <title>` | `doRenameSession` | Renames a session's title (empty title rejected, previous title kept) |
| `/delete <n>` | `doDeleteSession` | Deletes a session; repeats require confirmation (see below) |
| `/clear` | `clearActorChat` | Submits the correlated clear; the agent wipes the chat history **inside** the assigned session and commits it |

A switch is staged before it swaps: the agent commits the outgoing session exactly once, then loads and activates the target. A failed load or activation keeps the current assignment and its file, and the shell reports the correlated failure instead of assuming the switch happened. Switching to the already-active session still commits, so pending changes are persisted.

Deleting the **active** session needs an idle agent with no pipeline display. The agent stages and activates a distinct successor **before** the old file is removed; the shell then deletes it with a checked remove that is refused while the old session is still current and before the selected global state is acknowledged. An unknown outcome keeps both files and reports the partial result instead of deleting anything. A restart never resumes an unfinished delete.

### Delete Confirmation

`/delete <n>` asks twice before it acts (the index refers to the current `/sessions` order, so it may change between the two invocations):

- First `/delete <n>` → stores the resolved id in `pendingDeleteId` and asks for confirmation.
- Repeating `/delete <n>` for the **same** id → deletes it.
- `/delete <n>` with a **different** id → cancels the pending deletion and asks to start over.
- Any other command clears the pending state.

The decision logic is the pure helper `decideDeleteCommand(pendingId, resolvedId)`, returning `ignore` / `confirm` / `clear`.

---

## TUI Sidebar

The TUI has a session sidebar: a left panel listing all sessions (id, title, preview, message count, active marker) with switch / new / rename / delete / pin-toggle / clone operated from the panel. Every sidebar action funnels into the existing `AgentApp` methods (`switchToSession`, `doCreateSession`, `doDeleteSession`) or the store directly (`sessionStore.rename`, `sessionStore.clone`), preserving the three-layer architecture (D actor thread -> C API -> C++ imtui renderer) and its message-passing style.

### Panel UI

The panel is a `ChatTabSessionPanel` (`cpp_tui/tui.h`), auto-opened at startup:

- Open width is 30 columns (`PanelWActivated`); collapsing leaves an 8-column "Open" button strip so the output area never covers it.
- One row per session: title truncated to the row width with an ellipsis (UTF-8 safe) plus the always-kept ` [N]` message-count suffix; the active row is highlighted; hovering shows a tooltip with the full title and preview. The preview has no line of its own: it is tooltip text that still feeds the filter, and it returns as a second row line with the rebuilt rail.
- "New" at the top queues a create action. A row's menu opens on right-click, on the `...` that appears while the row is hovered, and on `m` — which acts on the row under the pointer, else the row with keyboard focus, else the active session, else the first visible one. It is a small popup with `Rename` and `Delete` items, anchored to the row it acts on (flipped above it near the bottom edge, where it would otherwise cover that row's title). Rename is available on any row, and delete is single-press (the arm/confirm re-ask is gone). `m` reads the frame's input *characters*, because the ncurses backend never turns a printable key into a key event; it does not fire while the rename box is open or a text field edits.
- The rows live in a child with a vertical scrollbar, so every session is reachable: drag the one-cell bar in the TUI (no wheel events are forwarded), use the wheel in the GUI, or click a row and walk with the arrow keys — ImGui scrolls the focused row into view.

### Message Flow

```
startup / mutation / query completion:
  AgentApp (shell actor)
    sendSessionList() -> UiSessionList(items) -> UI thread
      ui.setSessionList(items) -> tuiSetSessionList(state, items, n)
        -> C++ replaces the panel snapshot (full replace)

sidebar interaction:
  C++ renderTabChatSessionPanel: row button / `|...|` menu / rename window
    -> SessionAction pushed onto panel.actions
  UI thread (after ui.render()): ui.pollSessionAction() polls at most one
    action (tuiIsSessionActionReady + tuiGetSessionAction), stashes it
  Next loop iteration (after draining ui.userQuery):
    listener.userQuery(query)                        -- non-empty query first
    listener.sessionSelect|New|Rename|Delete|        -- click after
      PinToggle|Clone
  TUIListener dispatch (implemented by the AgentApp actor):
    sessionSelect    -> doSidebarSelect    -> switchToSession(id)
    sessionNew       -> doSidebarNew       -> doCreateSession()
    sessionRename    -> doSidebarRename    -> sessionStore.rename(id, title)
    sessionDelete    -> doSidebarDelete    -> doDeleteSession(id)
    sessionPinToggle -> doSidebarPinToggle -> flip llmConf.pinnedChatSessions
                       (the pin set persisted in state.json), saved eagerly
    sessionClone     -> doSidebarClone     -> sessionStore.clone(id), then
                       switchToSession(cloneId)
    each mutating callee ends with exactly one sendSessionList() refresh
```

The diagram omits two UI-thread gates: the drained query is sent only when its
stripped form is non-empty, and the exact raw string `/stop` (and the composer
Stop) is forwarded as the typed `/stop` query instead of being sent as model
input. The shell then signals the global stop and submits the correlated
`StopTurn`; a trailing-space `/stop ` arrives as an ordinary query and dispatches
to the same handler after the strip.

The inbound snapshot lives in `source/llm/tui/package.d` (module `llm.tui`),
the outbound actions are dispatched through the `TUIListener` interface in the
same module:

| Direction | Message | Payload |
|-----------|---------|---------|
| D -> UI | `UiSessionList` | `UiSessionItem[]` (id, title, preview, messageCount, isActive, updatedAtMs, flags); immutable for `std.concurrency` send. `updatedAtMs` is `SessionMeta.updatedAt * 1000` (0 = unknown) and `flags` carries the bits that cross: bit 0 is `running` (set for the active session while the actor has a run on the stack - `AgentApp.runInFlight`, not a parameter of the send) and bit 1 is `pinned` (from the pin set persisted in `state.json`). Unread stays UI-local |
| UI -> D | `TUIListener.sessionSelect` | `SessionId id` |
| UI -> D | `TUIListener.sessionNew` | none |
| UI -> D | `TUIListener.sessionRename` | `SessionId id`, `string title` |
| UI -> D | `TUIListener.sessionDelete` | `SessionId id` |
| UI -> D | `TUIListener.sessionPinToggle` | `SessionId id` |
| UI -> D | `TUIListener.sessionClone` | `SessionId id` |

The action poll mirrors the existing submit-query poll (`tuiIsSubmitReady` / `tuiGetSubmitQuery` / `tuiResetSubmit`): the C++ side owns UI state, the D side polls and forwards, the shell actor owns semantics. `pollSessionAction` frees every returned string exactly once with `String_Free` (a no-op on the empty-queue `None` sentinel's `{NULL, 0}` fields).

The per-frame stash is deferred to the top of the next loop iteration so that a same-frame query + click reaches the agent in a deterministic order: the drained user query is sent first, then the click. A query typed in frame N runs in the session it was typed in; the switch applies after. The agent's `sendSessionList()` is guarded by `uiMsg.isActive()`, so one-shot mode (`-p`) never sends.

### Mutual Exclusion with the Pipeline Panel

The chat tab has one left-panel slot shared with the pipeline panel. The
pipeline panel renders whenever it has agents — open or collapsed — so it
always wins the slot while agents are present; the session panel renders only
when the pipeline is empty. The rule is keyed on **agents-present**
(`!state.left.agents.empty()`), not on the pipeline's open/closed state, and
panel state is preserved, so the session panel reappears exactly as it was
when the pipeline clears. The output area offset comes from the workbench's rail
column (`ui::computeShell()` through `views::shellLayoutFor()`):
session panel open = 30 columns, collapsed = 8-column "Open" strip, pipeline
present = the pipeline panel's width. See `doc/tui_design.md` for the panel
internals.

### Busy Gating and the Late-Click Effect

While the agent is busy (`readyStatus == false`), sidebar actions are guard-and-skip (the vendored ImGui has `BeginDisabled`, but graying is not the implemented pattern). The `|...|` menu itself still opens while busy; its `Delete` item is guarded, the header `New` button is guarded, and a row click defers the switch in a single last-click-wins slot (`pendingSelectId`) that flushes as an ordinary select on the first ready frame; menu `Rename` is unguarded (only its Enter-submit step keeps its gate). Because the C++ queue and the agent mailbox are separate, a click that is already in flight when the busy state flips is still delivered and processed between queries — the observable effect is a click that appears to fire after the current query completes.

### Rename and Delete Semantics

- The rename box binds to **its row** (`renameRowId`; any row via the menu — no follow-active rebind) and the action carries that id; D renames that id regardless of the current active session, so a rename can never hit the wrong session if a switch raced in between. Menu `Rename` on row B while the box is open on row A retargets the box to B and reinitializes its buffer, discarding A's draft (logged). That branch is defensive-only with a mouse: opening another row's menu first deactivates the open input, so the focus-loss terminate fires before the popup's Rename item can run — it is kept as a safety net. Empty/whitespace-only titles are rejected in the panel and again in D; there is no length cap anywhere (matching `/rename` and `SessionStore.rename`). The panel buffer holds 256 bytes; a title that does not fit initializes the buffer empty, so a blind Enter is rejected as empty until a new title is typed — no silent truncation. The buffer is (re)initialized only on open/retarget, never per frame.
- Delete is single-press via the menu: clicking `Delete` queues `{Delete, id}` immediately (guard-and-skipped while busy) — no armed/pending state exists in the C++ panel anymore. The slash-command `/delete` keeps its own two-step confirmation state machine (`decideDeleteCommand` and the agent-side `pendingDeleteId`, untouched), and every sidebar handler still clears the agent-side `pendingDeleteId` on entry, so a stale slash confirmation can never fire against a session that was switched away from, renamed, or deleted via the sidebar.
- The workbench rail says the same thing in its own view: the row menu's `Delete` and the `d` row key queue `{Delete, id}` in one press, with no confirmation anywhere. `d` acts only on the row under the pointer or the row that holds the keyboard-nav focus (`targetRow()`); there is no fallback to the active session, so a stray `d` does nothing. `Esc` has no delete step - the rail's chain is "close the rename box, then clear the search". The `/delete` slash command keeps its own two-step rule (above) because it is a typed command, not an aimed click.
- Pin toggle and clone follow the same aimed-row shape: the row menu has `Pin`/`Unpin` and `Clone` items, and the rail's `p` row key toggles the pin. A pin is the agent's state, not a workbench preference: the persisted pin set is `llmConf.pinnedChatSessions` in `state.json` (saved eagerly on toggle), and the toggle queues the action through the one registry entry like the other sidebar mutations - D applies it and sends the refreshed snapshot, so the pinned bit comes back as `SessionItem.flags` bit 1. Clone duplicates the session in the store under a fresh id (same title and messages, recomputed counts, untouched original) and makes the clone the active session via `switchToSession`. The single-send refresh rule applies to both paths, so neither sends the list twice.
- Deleting the active session goes through the same fallback (most recently updated remaining session, else a fresh one); deleting a non-active session removes it and refreshes without switching.

### Refresh Rule

The sidebar snapshot is a full replace: D sends the complete ordered list (`SessionStore.list()` order, i.e. `updatedAt` descending) with `isActive` marking the active session, and C++ replaces its copy wholesale. Refresh points:

1. At startup, after the first complete snapshot is accepted.
2. After every completed run, from the terminal's merged session snapshot (`ActorSessionHost.turnTerminal` -> `mergeCurrent` -> `refreshSidebar`); `/clear` is covered because the actor's commit bumps `updatedAt` and recomputes counts/preview on every save. Composer readiness comes from the projected snapshot's `ready` flag, not from `uiMsg.ready()`.
3. At the end of every mutation chain: a correlated switch/activation result, `doRenameSession`, `doDeleteSession` (non-active path); `doCreateSession` goes through the selection chain. A rejected or failed correlation sends the refreshed list without assuming the change happened.

The mutating callees send the list themselves; a sidebar handler sends only when its path does not end in a sending callee - no double sends per sidebar action. `doSidebarRename` goes straight to the store (there is no active-only rename callee for an arbitrary id), so it sends the refreshed list on both the success and the error path. `doSidebarClone` keeps the same rule on its unknown-id failure path. Slash-triggered mutations are exempt from the single-send rule: they arrive as user queries, so the callee send and the receive-loop refresh may both fire in one pass. Idempotent (C++ full replace), accepted.

### C API

The sidebar boundary lives in the pure C API (`cpp_tui/tui_api.h`, `TUI_API_VERSION` bumped 1 -> 2 — a documentation marker only, nothing consumes it at compile or runtime):

| Function | Behavior |
|----------|----------|
| `tuiSetSessionList(TuiState*, const SessionItem*, size_t)` | Full replace of the panel snapshot; copies all inbound strings during the call; recomputes the active id; closes the rename box when its binding row is absent from the snapshot; null-safe |
| `tuiIsSessionActionReady(TuiState*)` | 1 iff at least one action is queued; pure check, consumes nothing; null-safe |
| `tuiGetSessionAction(TuiState*)` | Pops exactly one action from the front (consume-on-read); returned strings are malloc'd and must be freed with `String_Free`; `{TuiSessionAction_None, {NULL, 0}, {NULL, 0}}` when empty; null-safe |

See `doc/tui_design.md` for the panel internals and layout comments.

## TUI Search/Filter

The filter adds fzf-style search/filter to the session panel: a single-line
filter input in the panel header narrows the visible session rows in real
time, ranks them best-match first, and Enter or a click selects a match.
The feature is C++-only: it filters the local snapshot in the render loop
and reuses the existing Select action (and the busy-defer pending-switch
slot), so there is no D-side change, no C API change
(`TUI_API_VERSION` stays 2), no file-format change, and no slash-command
change.

### Filtering

- The filter is a single-line text input fixed in the panel header (below
  the `Sessions` separator, above the scrollable rows; it takes one header
  row from the row area). It stays put while the rows scroll. Click to
  focus — it never auto-focuses, so it cannot steal keyboard focus from the
  main query input.
- A session matches when the query is a case-insensitive byte-level
  subsequence of its **title or its preview**. Matching is byte-level with
  no slicing, so it is UTF-8 safe: a multi-byte character matches as its
  exact byte sequence and is never split, and case-folding is ASCII-only.
- An empty or whitespace-only query means "no filter": the full list in
  snapshot order, identical to the unfiltered panel.
- The list re-filters and re-ranks every frame as the query changes — a
  pure local computation (no caching, no agent round-trip), so it works
  while the agent is busy.
- A query longer than 64 bytes is truncated by the input.

### Ranking

Matching rows are ordered best-match first by a simplified fzf score
computed on the leftmost subsequence alignment of the query in the text:

| Factor | Points |
|--------|--------|
| each matched query byte | +100 |
| matched byte at a word boundary (start of text, or right after a space, `-`, `_`, `/`) | +40 |
| consecutive match (adjacent text byte) | +25 |
| skipped byte between consecutive matches | -3 each |
| position of the first matched byte | -1 each |

- Higher score = better match. Equal scores keep the snapshot order (stable
  sort), so the unfiltered order is the tie-break.
- For both fields combined, the score is `max(titleScore, previewScore/2)`
  — the title is weighted 2x over the preview.
- The raw score can be negative for a valid but poor match on a long title
  (the gap and first-position penalties are unbounded by title length). The
  returned score is therefore clamped to a floor of 0: `-1` means no match,
  `>= 0` means match. Clamped very-poor matches all tie at 0 and keep
  snapshot order.
- The weights are named constants in `cpp_tui/session_fuzzy.h`
  (`kFuzzyBase`, `kFuzzyBoundary`, `kFuzzyConsecutive`, `kFuzzyGap`,
  `kFuzzyFirstPos`), kept as a tunable baseline for the deferred
  best-alignment (DP) scoring.

### Highlighting

With a non-empty filter, the matched characters of each visible row's title
are rendered in a distinct highlight color. The highlight covers the whole
word enclosing each matched character, snapped to UTF-8 character
boundaries (a multi-byte character is highlighted whole or not at all — an
ASCII prefix match lights an accented word whole, e.g. `caf` highlights
`Café`), and is clipped to the displayed title prefix: the ellipsis and the
` [N]` count suffix are never highlighted. A session that matches only
through its preview shows no title highlight. With an empty filter, titles
render exactly as before.

### Selection and Escape

- **Enter** in the filter input selects the best-ranked visible session (a
  no-op when nothing is visible). Selecting the already-active session is a
  no-op select (logged, no action).
- **Click** on a filtered row selects it (the existing row-click behavior).
- **Busy deferral**: while the agent is ready the Select action is queued
  immediately; while busy the selection is deferred in the pending-switch
  slot (last action wins) and flushes as an ordinary Select on the first
  ready frame — the same busy-defer logic as row clicks.
- **Clear on selection**: the filter clears at selection time — Enter with
  a non-empty visible list (even when the top match is already the active
  session) or a click on a row — so the panel returns to the full list
  immediately. The switch itself is async: the switched session becomes
  active when the snapshot refreshes.
- **Escape** clears the filter (the rename box closed): the full list
  returns. When the rename box is open (its active row visible), Escape
  closes the rename box instead — rename wins, the filter is untouched.
- **Rename box and the filter**: if the filter hides the active row while
  the rename box is open, the box closes automatically (logged) — an open
  box bound to a hidden row would be dead state its own Escape handling can
  no longer reach.
- **No-match indicator**: a non-empty filter that matches nothing renders a
  single dimmed `no matches` line in the rows area (instead of a blank
  area). Clearing the filter (Escape or backspace) restores the full list.
  An empty snapshot (no sessions) renders no rows and no indicator,
  regardless of the filter.

### Filter Lifecycle

The filter text is C++ panel state. It **persists** across:

- **snapshot refreshes** — setting a new session list does not touch the
  filter; it re-applies to the new list (re-ranked, or `no matches` if it
  now matches nothing),
- **panel close/reopen** — the text survives in the buffer and re-applies
  on reopen (the collapsed 8-wide strip renders no filter),
- **pipeline-panel occupancy** — the session panel is hidden while the
  pipeline panel owns the left slot, but the filter survives and re-applies
  when the session panel returns.

It is **cleared** by Escape and by a selection. Every programmatic clear
also forces a fresh input widget state, so a cleared field can never be
re-asserted with stale text.

### Test Coverage

- `test_session_fuzzy` (`cpp_tui/test_session_fuzzy.cpp`) — standalone
  unit test for the matcher: match/no-match, case-folding, subsequence
  order, ranking, clamping, multi-byte behavior. Links only the standard
  library, which also verifies the header is TUI-independent.
- The rail's coverage is `test_rail` + `test_rail_gui`, a
  committed panel-level headless smoke harness driving the real
  `TuiState` and frame loop through the text backend (no terminal), with a
  13-session seed: type/narrow/rank, no-match, Esc, Enter, click,
  busy-defer + flush, snapshot refresh, rename-box close, Esc priority,
  rename+filter coexistence, multi-byte + highlight, clamp, >64-byte
  truncation, focus, nav stability, persistence, empty snapshot, log-line
  verification.
- `llmfun_tui --frames N` (`--smoke` = 30 frames) — the sidebar dry-run
  seed (three sessions) exercises the panel render path with the filter
  input in the header.

Build and run from the repo root (glibc environment):

```
make -f tui.mak
cd build/tui
./test_session_fuzzy
# (`./test_rail` and `./test_rail_gui --out DIR` cover the rail)
```

### Follow-ups (designed for, deferred)

Keyboard list navigation (up/down cursor + Enter on the cursor row), query
operators (`^` start anchor, space-separated multi-word), and
best-alignment (DP) scoring replacing the leftmost alignment. See
`doc/tui_design.md`
(Filter Input) for the internals.

---

## Error Handling

The store never throws on bad input; it logs a warning via a `@safe nothrow` `safeWarn` helper (a nested catch keeps logging failures from aborting the operation) and degrades gracefully:

| Condition | Result |
|-----------|--------|
| Invalid id format (load/save/rename/remove) | Warning, none / meta unchanged / no-op |
| Corrupt or missing file on load | Warning (corrupt only), `none` |
| Corrupt or invalid file during list | Skipped with a warning; the rest are still listed |
| Rename with empty title | Warning, `none` — caller keeps the previous title |
| Remove of a non-existent file | Silent no-op |
| All id-generation retries exhausted | Throws (genuine failure: the id space for that second is exhausted) |
| Directory not creatable at construction | Throws |

---

## Concurrency and Atomicity

- **Single writer per file**: the `AgentActor` session controller is the only writer of the assigned session. The shell host owns its own store for listing, create, clone, non-active rename/delete and the checked removal of a retired active file. The two owners never write the same file: the shell's active-session paths go through `ActorSessionHost`, and `deleteOldFile` refuses `removeChecked` while the old session is still current and before the selected global state is acknowledged (`app_agent/actor_session_host.d`).
- **Atomic writes**: content is written to `<id>.json.tmp` and renamed over `<id>.json`. A crash between write and rename leaves only a `.tmp` file, which is swept on the next store construction.

---

## Tests

Unit tests live in `session/tests.d` (module `llm.session.tests`) and cover:

- create/list/load/save/rename/remove happy paths and round-trips (`save` then `load`)
- Preview extraction and truncation at 25 chars
- `extra` preservation of unknown header keys
- Corrupt JSON, invalid id formats, empty-title rename, remove of missing files
- `resolveSessionRef` precedence (index / id / case-insensitive title) and misses
- List ordering (updatedAt descending, deterministic ties)
- Collision retry during id generation

The delete-confirmation helper `decideDeleteCommand` is unit-tested in `slash_session.d`. The actor-side session rules - staged activation, corrupt-history recovery, checked deletion, unknown-outcome handling and the restart policy - are covered by `session_port_tests.d`, `session_fault_tests.d`, `session_controller_tests.d` and the actor acceptance tests.

Run them with `dub test`; the session warnings printed during the run are the expected negative-path test output.

The C++ filter has its own executables in `cpp_tui/` — see
[TUI Search/Filter](#tui-searchfilter) (Test Coverage)
for build and run details.
