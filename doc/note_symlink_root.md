# Design note - refuse a symlinked workarea root

Status: design note for a change that is not implemented. **The preflight does
not refuse a symlinked root today.** Implementing it would close the
`doc/todo.md` item "workarea is not allowed to be a symlink. Security reasons."
and would turn the documented dangling-symlink limitation into a refusal, which
is why it needs its own review instead of riding along with the start-location
preflight.

## 1. Problem

`startLocation.filter` matches the *resolved* root (`realpath`), not the
configured spelling. Two consequences:

- **A live symlinked root is matched under its target.** A workarea spelled
  `/home/me/work` that links to `/mnt/big/work` is matched as
  `/mnt/big/work`, so `exclude: ['^/home/me/work$']` does **not** fire - the
  pattern author has to know the target. Symmetrically, a rule that forbids
  `/mnt/big/work` *does* fire for the innocent-looking link. That is intended
  (the refusal message quotes the resolved path), but it means "the root is a
  symlink" is not itself a signal the preflight acts on.
- **A dangling symlink is matched under its own name**: `realpath` reports
  `ENOENT` and reveals nothing about the link, so `resolveSubject` falls back to
  "nearest existing ancestor + lexical remainder" and the link's own path is
  what the filter sees. The dangling-link unit test in `start_location.d` pins
  this.

Everything *below* the root is already handled by the per-call path checks:
`pathToWorkarea` refuses a symlink argument (`source/llm/tool_call/utility.d`)
and walks the parent components of the target, refusing a symlinked one. That
walk stops at the workarea root itself (`checkPath.startsWith(ctx.workArea)`
**and** `checkPath.length > ctx.workArea.toString.length`), so **the root is the
one hole left**: a process started with a symlinked root reads and writes
through the link, and no layer inspects it.

## 2. Comparison: the two strings are already in hand

The proposed check needs no new resolution and no new config key. Inside
`evaluateSubject` both values exist for the same subject, one after the other:

| Value | Where it already exists | Semantics |
| :--- | :--- | :--- |
| configured, lexical | `toAbsoluteSubject(configured, why)` -> the returned `AbsolutePath` -> `.toString` | tilde-expanded, made absolute against `getcwd`, `buildNormalizedPath`-normalized (`my.path`) |
| resolved, physical | `resolveSubject(...)` -> `resolvedPath` | `realpath(3)` of the same path, or ancestor + lexical remainder |
| how it resolved | `resolveSubject`'s own branch | direct `realpath` hit, or the `ENOENT`/`ENOTDIR` fallback |

All three are already computed for the same subject at that point, once per
process (the preflight stays one-shot, at most two resolutions per subject), so
the rule adds no resolution and no string compare - only the one `lstat` of
section 3, which is not a resolution.

`getcwd()` returns a physical path on Linux, so a CWD-relative configured root
(the default `llmfun/workarea`) is already free of symlinked components: the
`lstat` then inspects the real leaf, not an artifact of how the shell spelled
the CWD.

## 3. Proposed rule

Refuse to start when the configured root is a symlink:

```
for each subject in (workarea, dataDir):            # workarea first
    lex = AbsolutePath(configured).toString          # already computed
    resolved, viaAncestorFallback = resolveSubject(lex)   # already computed
    if lstat(lex) says "symlink":
        if viaAncestorFallback:                      # realpath said ENOENT/ENOTDIR
            refuse: "<label> '<lex>' is a dangling symlink. Refusing to start."
        else:
            refuse: "<label> '<lex>' is a symlink to '<resolved>'. Refusing to start."
```

- **Predicate.** `lstat` on the configured path, i.e. "the leaf is a link",
  `S_IFLNK` (`core.sys.posix.sys.stat.lstat`, available in Phobos 2.113.0).
  `std.file.isSymlink` is the readable equivalent but throws `FileException`
  for a nonexistent path, so inside the existing `@safe nothrow` decision
  either it is wrapped in `try`/`catch` (fail-closed, like
  `toAbsoluteSubject`) or an `lstat` bridge mirrors `realpathC`, the one
  `@trusted` C bridge the module already has.
- **Discriminator: the resolution branch, not a string compare.** `resolveSubject`
  already knows which way it resolved - a direct `realpath` hit, or the
  `ENOENT`/`ENOTDIR` ancestor fallback. Thread that one bit out
  (`out bool viaAncestorFallback`) and let it choose between the two wordings.
  Comparing `resolved == lex` instead is only correct while every *parent*
  component is canonical: with a symlinked ancestor plus a dangling leaf, the
  fallback returns `buildPath(resolvedAncestor, tail)`, so `resolved != lex` and
  the message would claim a link "to" a nonexistent target. The flag costs no
  extra syscall and is exact in that combined case (see the last test row).
- **Message.** Same channel, same shape as the shipped refusals: one ASCII
  line, quoted paths, `Refusing to start.`, emitted through
  `reportStartLocationRefusal`, i.e. error level -> stderr, never stdout, exit
  code 1.
- **Both subjects.** `workArea` and `dataDir` get the same rule. A symlinked
  `dataDir` redirects every write the agent makes just as effectively; an
  asymmetry would need a reason stronger than convention, and the shared
  message builder already supports the second label.
- **Runs regardless of the filter.** This rule is not a filter match, so it
  must not sit behind `checkStartLocation`'s first line
  (`if (!conf.startLocation.filterRuntime.enabled) return none;`): a config with
  no `startLocation` block would otherwise keep the hole. It also must not be
  suppressed by `trace: false` - on `mcp --stdio` only the success diagnostic is
  dropped, refusals still go to stderr.

**The predicate is `lstat`-only (decided, not deferred).** The narrower spelling
"the two differ **and** the lexical path exists as a symlink" would leave a
*dangling* root accepted, while the todo item asks for no symlinked root *at
all*, and a dangling link is one. The predicate is therefore **`lstat`-only**,
with the resolution branch selecting the wording. Two consequences to keep
straight:

- The string compare disappears from the rule entirely: `lstat` plus the
  resolution branch are the whole decision (section 3's discriminator bullet).
- A link whose resolution fails with `EACCES`/`ELOOP` never reaches the new rule:
  `resolveSubject` already refuses it, so the new message keeps exactly two
  branches and never has to name a target it does not have.

If a reviewer ever prefers the narrower literal rule, the two dangling-link rows
disappear and the accepted dangling limitation stays - but that is a deliberate
reversal, not the default reading.

## 4. Cost and risk

- **Cost:** one `lstat` per subject, two per process, on a path that is already
  being `realpath`-ed at the same place. No config key, no new message channel,
  no thread, no dependency, no second resolution. `checkStartLocation` keeps its
  `Optional!string ... @safe nothrow` signature.
- **Risk - it refuses previously working setups.** `/home/x/work ->
  /mnt/big/work` works today and would stop working. That is a compatibility
  break of the legitimate kind (the setup is the thing the security item is
  about), but it is a break: it needs a release note and it needs to be called
  out in `doc/tool_broker.md` section 7's *Limits* list, which currently
  advertises the accepted dangling case.
- **Risk - CI and container images** that mount a home or a scratch directory
  through a link would fail to start until the config points at the target.
- **Not covered, and should not be claimed:** a symlink created *after* the
  check is still not re-detected (the gate is one-shot), a symlinked ancestor of
  the root is not refused (only the root itself is the subject), and the per-call
  filter keeps its own independent symlink walk.
- **The rule inherits the preflight's surface set.** Placed inside
  `checkStartLocation`, it runs for `agent` and `mcp` only; `rag` calls no
  preflight, so a symlinked `dataDir` would stay accepted for the one subcommand
  that *writes* the primary database - and the primary database's default path is
  derived from `dataDir` (the `dataDir` default is `llmfun/data`, the primary
  database default is `llmfun/data/rag.sqlite3`). Either state that as a known
  limit or decide `rag`'s wiring in the follow-up; do not let this note imply the
  hole is closed on every surface.

## 5. Test rows it would add

| Row | Fixture | Expected |
| :--- | :--- | :--- |
| live symlinked `workArea` | `real/` + `link -> real/`, config `workArea: link`, deny-all filter | exit 1, one stderr line naming **both** `link` and its resolved target, no stdout |
| regular root unaffected | plain directory, `exclude: ['^/nonexistent$']`, then a deny-all `exclude: ['']` | the preflight returns no refusal for the non-link (the run continues exactly as today); the deny-all config still refuses with the existing `is forbidden` line and **no** symlink wording |
| dangling root refused | `deadorphan -> missing/`, config `workArea: deadorphan` | exit 1, the *dangling* wording; this row retires the accepted dangling-link limitation, so the dangling-link unit test and the *Limits* paragraph in `doc/tool_broker.md` section 7 must change with it |
| `dataDir` as a symlink | as the live-symlink row, `dataDir` linked | decided explicitly: same rule, same wording with the `dataDir` label |
| symlinked ancestor | `workArea: /tmp/area/root` where only `/tmp` is a link | **not** refused (the leaf is a directory); the filter's resolved-path matching already covers the target |
| no filter block | the live-symlink tree with `startLocation` absent | still refused - proves the rule is not gated by `filterRuntime.enabled` (section 3) |
| `mcp --stdio` | the live-symlink tree with `--stdio` | exit 1, refusal on stderr, 0 bytes on stdout (stdout stays the JSON-RPC stream) |
| symlinked ancestor **and** dangling leaf | `areaLink -> realArea`, `realArea/deadorphan -> missing/`, config `workArea: areaLink/deadorphan` | exit 1 with the **dangling** wording - never "is a symlink to '<nonexistent target>'"; this is the row that fails if the discriminator is a `resolved == lex` compare instead of the resolution branch (section 3) |

## 6. Why not here

- The shipped feature is scoped to a **startup gate on a filter**: "the root
  matches a forbidden pattern". "The root is a symlink" is a different predicate,
  evaluated with a different syscall, on the same subject - it is a boundary
  change, not a pattern.
- The dangling-link case is an *accepted*, documented limitation: `doc/todo.md`
  and the *Limits* paragraph of `doc/tool_broker.md` section 7 state that a
  dangling symlink root is matched under its own name. Flipping it is a
  behaviour change that must land with its own release note, its own review and
  the dangling-link rows rewritten - not as a silent widening while the
  preflight is being accepted.
- The rule also inherits the preflight's surface set: `rag` would keep running
  without the check (section 4), so the follow-up must decide `rag`'s wiring
  rather than present this rule as closing the hole everywhere.
- Widening the gate's scope silently is the failure mode this note exists to
  avoid: recording the design is the deliverable, the implementation is a
  separate change with its own review.

A wrong claim to avoid repeating: "`AbsolutePath("")` resolves to `getcwd`" -
false. `my.path.absolutePath` returns `null` for an empty path, and
`proc.pipeProcess` treats an empty working directory as "inherit the parent CWD".
