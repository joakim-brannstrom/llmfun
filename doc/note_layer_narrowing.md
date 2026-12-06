# Design note - narrow-only config layering for `startLocation`

Status: design note for a change that is not implemented. **The merge stays
"the last config layer wins"**, which is an accepted, documented limitation and
is pinned by the unit test "a later config layer can empty an earlier
startLocation exclude" in `config.d`. This note records the hardening idea the
feature deliberately left out, so it can be picked up with its own review
instead of being drifted into the preflight.

## 1. Problem

`startLocation.filter` is read from the same config layers as every other
setting, and the merge is generic. Two layers exist in `readConfigInternal`
(`source/llm/config.d`):

| Layer | File | Applied at |
| :--- | :--- | :--- |
| 1, system base | `LLMFUN_SYSTEM_CONFIG`, else `<xdgConfigHome>/llmfun/config.yaml` | `readConfigInternal`, system layer |
| 2, project overlay | `-c/--config <path>`, else `<cwd>/.llmfun.yaml` | `readConfigInternal`, overlay layer |

Inside `applyConfig` the merge is per member: a present YAML key replaces the
member, an absent key keeps the value it was given. Lists are replaced
**wholesale** (the `string[]` branch) and aggregates recurse field-by-field (the
`isAggregateType` branch). `startLocation.filter` therefore behaves like
everything else: a later layer's `exclude: []` clears the base list, and a later
`include: [...]` replaces the base include.

Three consequences, all verified in the tree:

- **The overlay is loaded by default, not by request.** Layer 2 is
  `<cwd>/.llmfun.yaml` whenever the effective workarea differs from the CWD. It
  is *deliberately* skipped in two cases: `--no-cwd-config` (which only
  suppresses the CWD file - an explicit `-c <path>` is used before that check)
  and `workArea == cwd` without `--trusted-config`; beyond that an explicit `-c`
  replaces it and a missing `<cwd>/.llmfun.yaml` simply applies nothing. The
  default workarea is `llmfun/workarea`, i.e. *not* the CWD, so running llmfun in
  a freshly cloned repository is enough to load that repository's `.llmfun.yaml`.
  No flag is needed to reach the weakening path.
- **An emptied filter silently disables the control.** An overlay `exclude: []`
  over a base that had only that exclude list leaves both lists empty, and
  `buildStartLocationFilterRuntime` compiles that to a disabled holder
  (`enabled` is false; the runtime holder is built once from the fully merged
  filter in `readConfigInternal`). `checkStartLocation` then returns none and
  the process starts - with no warning that a layer erased a rule.
- **A later include can widen explicitly.** Base `include: ['^/srv/allowed/']`,
  overlay `include: ['^/']`: the overlay list replaces the base list, and every
  root is allowed again.

This is accepted, not overlooked: the config layer is the trust root for every
path setting - `toolLimits.filesystem`, the RAG paths, the execution
environments - and inventing a different merge rule for one block is a behaviour
change larger than the feature. The shipped unit test pins it, and the shipped
docs say so in one sentence each: the *Limits* paragraph of
`doc/tool_broker.md` section 7 and the accepted-limitations list in
`doc/todo.md`.

Why it is still worth recording separately: `startLocation.filter` is the one
control whose whole job is "was this process started in the right place at
all" - the outermost gate - and its failure mode is a *silent* start in a
forbidden root, while a weakened `toolLimits.filesystem` still leaves workarea
containment (`pathToWorkarea`) in place. It is nevertheless user/operator
policy read from the same principal's files, which is exactly why the override is
an accepted limitation and why the fix belongs in a follow-up with its own review.

## 2. Proposal: layers may narrow, never widen

An `applyConfig` special case for `StartLocationLimits` - one block only; every
other member keeps last-layer-wins:

| Member | Merge across layers | Why |
| :--- | :--- | :--- |
| `filter.exclude` | **union** (never replaced) | a deny list composes as a disjunction; union is exactly "no layer can remove a denial" |
| `filter.include` | **intersection** (a later layer may add patterns and may narrow) | an allow list composes as a disjunction too, so narrowing means a path must pass *every* layer's allow list |
| absent key in a layer | keep the base | unchanged from today |
| `exclude: []` in a layer | no-op (union with the empty set) | a list that denies nothing cannot remove a denial |
| `include: []` in a layer | no-op (intersection with allow-all); with no include in *any* layer the include dimension stays **allow-all** | an empty include list is the identity of the intersection, so it can neither clear the base nor be read as deny-all (section 3.2, section 3.4) |

`filterRuntime` needs no change to *where* it is built: it is compiled once from
the fully merged `filter` after both layers, and validation already runs on the
merged result. Only the holder's shape may need to grow (section 3).

Expected effect for the pinned test: a project `exclude: []` no longer disables
the rule - the run is still refused with `startLocation.filter.exclude[0]`.

## 3. Shape

### 3.1 Insertion point

The aggregate branch of `applyConfig`:

```d
} else static if (isAggregateType!Type) {                        // aggregate branch
    __traits(getMember, conf, llmMemberName) = applyConfig(__traits(getMember,
            conf, llmMemberName), *(yamlKey in json), warn);
```

A new branch goes directly above it, next to the existing per-type special cases
(`RagDatabaseConfig`, `GroupConfig[string]`, `EmbedConfig`):

```d
} else static if (is(Type == StartLocationLimits)) {
    __traits(getMember, conf, llmMemberName) = mergeStartLocation(
            __traits(getMember, conf, llmMemberName), *(yamlKey in json), warn);
```

`mergeStartLocation` parses the layer into a **fresh** `StartLocationLimits.init`
via `applyConfig` and then combines `filter` (and the raw per-layer include
lists, section 3.3) **only**: parsing into `init` leaves `filterRuntime` empty,
and that holder is rebuilt from the merged filter afterwards, so combining it
would be meaningless. Parsing into a fresh value keeps the nested diagnostics
unchanged: the block key is already marked used before the static-if chain, and
the unknown-key warning loop (keyed on that `used` map) still fires for a typo
inside the block because the recursive call sees the layer's own object.

### 3.2 Presence is not needed

Every explicit-empty list is the **identity** of its operation, so no JSON-level
presence test is needed: "absent", `filter: {}`,
`filter: { include: [], exclude: [] }` and a bare `exclude: []` /
`include: []` all keep the base.

- `applyConfig` replacing a `string[]` wholesale becomes harmless once the merge
  composes instead of assigns: an empty exclude list unions to nothing and an
  empty include list is the identity of the intersection (section 3.4 for the
  allow-all mechanism).
- That also settles the `filter: {}` question: an explicit empty is "keep the
  base" *because* it is the identity, not because a presence flag says so. The
  "explicit empty = clear" reading cannot be produced by a composing merge at
  all.
- `CategoryFilter` therefore needs no sentinel - which is just as well, since a
  sentinel would leak into `toolLimits.filesystem.read/write`, which share the
  type.

The layer JSON is worth reading only for a **diagnostic**: "layer N tried to
clear `exclude`; the narrowing rule keeps it". That warning is optional, and it
would close the "no warning that a layer erased a rule" gap described in
section 1 - but it changes no outcome, so it must not gate the merge.

### 3.3 Realizing the include intersection

`ReFilter` is a disjunction of patterns (`vendor/mylib/source/my/filter.d`,
`ReFilter.match`), and regex-language intersection cannot be computed by list
surgery. Two candidate realizations, only the first of which is a true
intersection:

- **(a) runtime conjunction (the usable one).** Keep one compiled include
  `ReFilter` per contributing layer and require a match in *every* non-empty
  layer. `StartLocationFilterRuntime` grows from one `ReFilter` to a short array;
  `allows` loops over layers before the exclude loop. Exact for any pattern set,
  and `include: ['^/srv/allowed/sub/']` correctly narrows `['^/srv/allowed/']`.

  **Storage: the builder needs a raw carrier.** `buildStartLocationFilterRuntime`
  is called with `StartLocationLimits` only, so after a merge that keeps a
  single `filter.include` list the per-layer structure is gone, and one
  `string[]` compiled by `ReFilter` is a disjunction again. The raw lists must
  survive on the parsed struct - e.g. `string[][] includeLayers;` next to
  `filterRuntime` (not a YAML key of any block, so the member walk never touches
  it, the same idiom as `filterRuntime`). Merge: `filter.exclude` = union;
  `filter.include` = union of every layer's include patterns, so
  `validateCategoryFilter` still validates each pattern and no pattern
  disappears from diagnostics; `includeLayers` = each layer's **non-empty**
  include list in order. The builder compiles one `ReFilter` per entry, and
  `allows` requires a match in every one, failing with `deniedBy = "include"`.
- **(b) pattern-list identity.** Keep a later include pattern only if it already
  exists in the base list. Exact only for identical spellings, so it forbids the
  narrowing a user actually wants to write - not usable.

### 3.4 The empty-intersection trap (why a stored list cannot reuse today's encoding)

With (a) the empty intersection is handled **for free**: a path must match every
layer, so two disjoint include lists refuse every root with no flag and no
sentinel. The trap belongs to the variant the previous paragraph rules out -
"intersect the lists and store the result" - and it is worth stating because that
variant is the obvious first implementation.

In the shipped data model an empty include list is **allow-all**, not deny-all:
`ReFilter.match` returns true when `includeRe` is empty
(`vendor/mylib/source/my/filter.d`), and `buildStartLocationFilterRuntime`
disables the holder when *both* lists are empty. So a stored intersection
narrows in the wrong direction exactly when it matters most: base
`include: ['^/srv/']` plus overlay `include: ['^/other/']` would compute an empty
list and allow every root; and the overlay case `[] intersect ['^/srv/']` (base
has no include, section 3.6) would collapse a one-sided narrowing back to
allow-all.

If a follow-up ever does store a composed list instead of conjunctions, the
deny-all must be explicit. Prefer

- a `denyAll` flag on `StartLocationFilterRuntime` (`allows` returns false with
  `deniedBy = "include"`), over
- appending the empty pattern to the unioned exclude list: `exclude: ['']` is the
  documented deny-all spelling, but `validateStartLocation` would then warn
  "empty pattern matches everything (exclude = deny-all)" about a pattern nobody
  wrote, and the synthetic entry perturbs the very `exclude[i]` index that
  section 3.5 has to decide about.

### 3.5 Refusal text: what happens to `exclude[i]`

`allows` reports `exclude[i]` with `i` the index in the compiled exclude list. A
union shifts those indices, so `exclude[0]` in a refusal would no longer name the
first pattern of the file the user edited - it names the first pattern of the
merged list, which may live in the system config. Either keep the format as a
global index over the concatenation in layer order (system then project) and say
so in `doc/tool_broker.md` section 7, or qualify it (`exclude[<layer>:<i>]`).
This is a decision for the follow-up because the message contract is fixed by
the shipped feature (the refusal text in `doc/tool_broker.md` section 7).

### 3.6 Tests, one per direction

The harness matters, and for the *holder*, not for the merge: two
`applyLlmConfig` calls (`alias applyLlmConfig = applyConfig!LlmConfig`) do
exercise the special case - `applyConfig` is exactly where the branch lives, and
the layer's JSON is that call's argument - but they never build the runtime
holder, so they cannot assert `enabled` or a refusal. Route the rows through
`readConfigInternal` with a temp `systemConfigPath` and a `cwd` holding
`.llmfun.yaml`, so each row pins the layer order, validation on the merged result
and the compiled holder. The fixture needs a `codeModels` entry:
`readConfigInternal` runs `validateConfig` on the merged config, which throws
"No code models configured" before any assertion (the existing `readConfig`
fixtures carry one).

The three directions the proposal has to pin are: **union of `exclude`**,
**intersection of `include`**, and **an empty include list stays "allow all"**
(an empty list must never be read as deny-all, nor as "clear the base"). The
table below adds the derived cases that a naive implementation gets wrong:

| Case | Base layer | Overlay | Expected |
| :--- | :--- | :--- | :--- |
| exclude union, clearing attempt (the shipped override flips) | `exclude: ['^/foo$']` | `exclude: []` | merged `['^/foo$']`, holder enabled, `/foo` still refused with `exclude[0]` |
| exclude union, additive | `exclude: ['^/foo$']` | `exclude: ['^/bar$']` | both patterns present; each refusal names a stable index |
| include intersection, narrowing | `include: ['^/srv/']` | `include: ['^/srv/proj/']` | `/srv/proj/x` runs, `/srv/other` refused with `startLocation.filter.include` |
| include intersection, disjoint | `include: ['^/srv/']` | `include: ['^/other/']` | **deny-all** (not allow-all): every root refused with `... .include` |
| include added over an allow-all base | no include (allow-all) | `include: ['^/srv/']` | narrows only: `/srv/x` runs, `/other` refused with `... .include`; a naive `[] intersect ['^/srv/']` would store `[]` and widen |
| empty include stays allow-all | `exclude: ['^/foo$']` | `exclude: ['^/bar$']` | include is empty in the merge, so that dimension allows every root; the holder is still enabled by the unioned exclude list and denies `/foo` and `/bar` |
| explicit `include: []` keeps the base | `include: ['^/srv/']` | `include: []` | base include kept (identity of the intersection), `/srv/x` runs, `/other` refused with `... .include` |
| `filter: {}` keeps both lists | `include: ['^/srv/']`, `exclude: ['^/srv/x$']` | `filter: {}` | both kept, holder enabled |

## 4. Consequences

- **The shipped override test flips** from "runs (documented override)" to
  "still refused with `startLocation.filter.exclude[0]`".
- **Migration note for users.** A project config can no longer relax a
  system-level rule. Removing a pattern then means editing the layer that added
  it (or the operator's system config), not adding a higher layer. Users who
  relied on the override have to be told explicitly, in the release note and in
  `doc/tool_broker.md` section 7.
- **The operator lever keeps both of its halves.** `--no-cwd-config` skips the
  CWD overlay entirely (an explicit `-c` path is still read), so no narrowing is
  needed for it to work; `LLMFUN_SYSTEM_CONFIG` stays the place the rule is owned.
  The *Limits* sentence in `doc/tool_broker.md` section 7 and the matching
  accepted-limitation bullet in `doc/todo.md` must be rewritten - today they
  advertise the override as intended behaviour - but the recommended command line
  does not change.
- **The override limitation disappears.** No other accepted limitation is
  affected: the dangling symlink root, the symlink created later and the
  not-yet-created subject are resolution properties, not merge properties.
- **The asymmetry becomes documentation debt.** `doc/tool_broker.md` section 6
  states "nested structs merge field-by-field and `string[]` lists are replaced
  wholesale" for `toolLimits.filesystem`; that stays true, so the docs must say
  "for `startLocation` only" or the two blocks read as contradicting each other.
  The section 7 semantics table goes stale in two rows - "`include` only" and
  "`include` + `exclude`" become layer-qualified once includes intersect - so it
  has to be rewritten with the merge rule rather than after it.
  `doc/threat_model.md` keeps its mechanism separation and gains one sentence
  about the merge.
- **Not narrowed by this change:** the *values* of `workArea` / `dataDir`. A
  project layer can still point the workarea elsewhere; only containment
  (`pathToWorkarea`) and the filter decide what is reachable from there. This
  note hardens the rule set, not the subject.

## 5. Why not here

- It changes merge semantics for one block while `applyConfig` is a single
  generic walk shared by every struct - the definition of a change larger than
  the feature.
- It still needs its own review of the `filter: {}` interaction ("explicit empty
  must then mean 'keep the base', not 'clear it'"). The identity argument of
  section 3.2 settles the *behaviour*, but three touching points have to be
  re-checked against it: `validateStartLocation`'s allow-all/deny-all warnings
  (which fire on an empty *pattern*, not on an empty *list*), the
  empty-intersection encoding (section 3.4) and the optional "a layer tried to
  clear a rule" diagnostic that would finally close the silence described in
  section 1.
- It changes the refusal text contract (`exclude[i]`, section 3.5), which was
  fixed together with the four message shapes and the stderr-only rule and is
  pinned by the shipped unit tests.
- The explanation cost grows: today's rule is one sentence, this one needs four
  merge cases plus an empty-list table - doc and support budget the feature did
  not have.
- Recording the design is the deliverable; the implementation is a separate
  change with its own review.

## 6. Affected test rows

Rows are named by the shipped unit test they pin, or `new` where no test exists
yet.

| Row | Today | After narrowing |
| :--- | :--- | :--- |
| project config empties a system-level exclude (`config.d`, "a later config layer can empty an earlier startLocation exclude") | runs (documented override) | **flips**: refused with `startLocation.filter.exclude[0]`; rename the case to "a project layer cannot widen" |
| `startLocation` absent or `filter: {}` (`start_location.d`, "a disabled holder runs without touching any path") | runs, holder disabled | single-layer case unchanged; gains a two-layer row: `filter: {}` as an *overlay* keeps the base rule (section 3.6, last row) |
| `include` only, root matches (`start_location.d`, "include only: a matching root runs, a non-matching root names the include rule") | runs | single-layer case unchanged; gains the narrowing row (base `['^/srv/']` + overlay `['^/srv/proj/']`, `/srv/proj/x` runs) |
| `include` only, root does not match (same test) | refused with `startLocation.filter.include` | single-layer case unchanged; gains the disjoint-include row, whose expected outcome is **deny-all**, the row that fails if an empty intersection is stored as an empty include list |
| new | - | exclude union additive; exclude-index stability after a union |
| the three independence tests (`start_location.d`: "a startLocation block leaves an absent toolLimits.filesystem at allow-all", "the startup check allows while the per-call filter denies everything", "the startup check refuses while the per-call filter allows everything") | unaffected | unaffected - the holder is still compiled once from the merged filter, so the per-call filter's behaviour does not move |
| the e2e rows | unaffected | unaffected - no path, subject or entry-point behaviour changes |

## 7. Two facts not to get wrong in the follow-up

- **An empty `include` list is allow-all, not deny-all** in this data model
  (`vendor/mylib/source/my/filter.d`, `ReFilter.match`). It is therefore the
  identity of the include intersection; and any implementation that *stores* a
  computed list and can produce an empty one must encode deny-all explicitly
  (section 3.4).
- **`applyConfig` replaces a `string[]` wholesale**, so the special case has to
  *compose* (union / conjunction) rather than let the recursive call assign - and
  the raw per-layer include lists must be carried on `StartLocationLimits`,
  because the builder sees only that struct (section 3.3). `filterRuntime` is
  never merged: it is compiled once from the merged filter.
