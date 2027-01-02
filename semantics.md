# Simulation semantics (draft)

Status: design draft. This describes intended behavior, not an implementation contract yet.

## Goals

- Tokens are immutable Erlang/Elixir-like values.
- Evaluating inscriptions is referentially transparent: the same expression and bindings produce the same value, without hidden state or side effects.
- A simulation step may fire one or more transitions concurrently.
- A transition may fire more than once in one step when the firing instances have distinct, non-conflicting input bindings.
- Users initially choose firings manually. The same semantics should later support autoplay, reachability graphs, and model checking.
- Eventually, a net (including its current marking) may itself be a token. Firing an inner transition produces a new net value; it does not mutate a shared net object.

## Values

The current value domain is:

- integers and floats, as distinct types
- binaries, representing arbitrary bytes
- tuples and lists
- atoms; `true`, `false`, and `nil` are ordinary atoms, not separate value kinds

References are out of scope for now. Binaries are unbounded at the semantic level, though an implementation may impose a documented technical size limit.

Values are immutable and compare structurally; tuple and list order matters. Integers and floats are distinct types, so `1` is not equal to `1.0`. Values also include higher-order net instances (`%Template{...}`), described below.

Lambda values may be added later. They must be pure: captured values are immutable and evaluation cannot perform IO, read a clock, mutate state, or generate uncontrolled randomness. Serialization and comparison of functions are separate open issues.

## Markings and token occurrences

A marking associates each place with a multiset of token values. At simulation start, the place's inscriptions are its initial marking: each inscription supplies an initial token value. A multiset can contain multiple equal values. The values are indistinguishable, but each copy is a separate consumable occurrence: consuming one copy of `:ready` from a place does not consume every equal `:ready` token there.

A firing candidate therefore identifies both:

1. the value bindings it uses; and
2. the input token occurrences it matches and whether each is consumed, write-locked, or read-locked.

Occurrence identity is bookkeeping for resource access, not mutable identity exposed to inscription evaluation, and is excluded from marking/value equality. Enumeration must retain enough occurrence information to allow multiple firings to consume or lock separate copies of an equal value. Within one firing candidate, an occurrence may match only one inscription. Across concurrent candidates, sharing is permitted only for read-lock matches, as specified below.

## Transition firing candidates and arc access

A **firing candidate** (also called a firing instance) consists of a transition, a consistent variable binding, the input token occurrences it matches and their access modes, and the output values computed from it. All inscriptions on all incoming arcs must match for the candidate to be valid. Variables shared across inscriptions must have consistent values.

Within a single candidate, one token occurrence can match only one inscription. This applies even when the inscriptions are on different incoming arcs from the same place. A candidate may have multiple valid bindings when different token occurrences match its patterns.

Input and output arc modes have these semantics:

- **Implicit inscription:** if an arc has no explicit inscription, it has one implicit inscription containing the empty tuple literal `{}`. It follows the same matching/evaluation rules as an explicit inscription; it is not an implicit weight of one.
- **Ordinary incoming arc:** every inscription matches one available token occurrence; the matched tokens are consumed by the firing.
- **Incoming list-mode arc:** each list pattern may match any valid subset and permutation of the tokens remaining in its source place after other selected concurrent bindings have claimed their input tokens. All remaining tokens are consumed together by the arc, including any not used by a particular pattern match. A token occurrence may be matched by only one inscription. This makes list-mode candidate resolution depend on the whole selected concurrent set.
- **Ordinary outgoing arc:** each inscription is evaluated as a pure expression using the candidate's bindings; each result is produced as one token on the target place.
- **Outgoing list-mode arc:** each inscription must evaluate to a list; each item in that list is produced as a separate token on the target place.
- **Single tips at both arc ends (write lock):** the incoming inscription(s) match and temporarily consume their tokens; the same token values are reproduced at their original place at the end of the step. Those occurrences are exclusively claimed during the step and cannot be used by another concurrent firing.
- **No tips at either arc end (read lock):** the incoming inscription(s) match tokens without consuming them. A token may be shared across concurrent firings only when every concurrent use of it is through a no-tip read-lock arc. It cannot also be claimed by a consuming, list-mode, or write-lock input.

For each candidate, input patterns are matched and combined into a consistent binding, then transition binding inscriptions are evaluated, then outgoing expressions are evaluated. Expressions are referentially transparent, so candidate evaluation does not itself change the marking. The initial expression evaluator uses checked integer `+`, `-`, and `*`; mixed integer/float arithmetic promotes to float, and `/` always returns a float. Division by zero, integer overflow, and non-finite float results are evaluation errors. Any such arithmetic error while evaluating any selected firing invalidates the entire concurrent step: no firing in that timestep commits, the marking remains unchanged, and the step counter does not advance. The runtime stages all outgoing expressions for a selected set of matched firings before committing the step. List-mode outputs expand into individual tokens; a non-list result rejects the step. The first GUI-independent candidate cursor accepts compiled transition inputs and outputs, and yields matched firings for this execution path. It searches one transition at a time in marking order, with a resumable assignment budget. Input-free transitions yield once per cursor and may be selected repeatedly by the caller. The cursor yields provisional list-input candidates; their list bindings are resolved against the selected firing set at execution time. The drawing compiler builds initial tokens and transition programs for the root net and for each template frame. Input pins must resolve from incoming patterns; transition bindings are evaluated afterward in dependency order. A binding pattern must match its expression result, or the selected step is rejected. For now `do:` evaluates a pure expression after the bindings and discards the result (including `false`); it is not a guard. Evaluation errors in either inscription kind reject the whole step.

## Concurrent simulation step

A step selects a finite set of firing candidates from marking `M`; all matches and expressions read the pre-step marking. Candidates may fire together when their input claims are compatible: exclusive claims (consuming, list-mode, and write-lock) cannot share an occurrence; overlapping read claims are compatible only when all claims on that occurrence are read locks. A token cannot match two inscriptions within one candidate, even though separate concurrent read-lock candidates may each use it.

Incoming list-mode arcs consume every token occurrence in their source place not already claimed by other selected bindings. A step may drain each source place with at most one list-mode arc; selecting two different arcs that drain the same place is rejected atomically (`CompetingListDrains`). Inscriptions on that arc share the residual pool without reusing an occurrence. At commit, the runtime searches assignments by bounded exhaustive backtracking: each element of an explicit list pattern matches any remaining occurrence from the pool in occurrence order (subsets and permutations), with `LIST_MATCH_BUDGET` attempts per firing. A top-level wildcard consumes no specific occurrence; a top-level variable or pin matches all occurrences not already used by earlier inscriptions, ordered by occurrence. Remaining unused tokens are still consumed by the drain. If the attempt budget is exhausted before finding a match or proving a mismatch, the step fails with `ListSearchExhausted`. The first assignment in this search order is selected; exposing all assignments as separate candidates is future work. Ordinary input patterns are resolved before list inputs, so pins on ordinary inputs cannot depend on list bindings yet.

The next marking is computed atomically:

`M' = M - consumed input occurrences + write-lock returns + all selected output values`

Read-lock inputs remain unchanged. Write-lock returns restore the same matched token values but do not make those occurrences available to other firings within this step. Tokens produced during a step are not available as inputs to another firing in that same step. Outputs to the same place accumulate. Producing to the same place is not by itself a conflict.

A transition with an incoming list-mode arc may not fire more than once in the same step, even with different bindings. This does not by itself prevent it from firing concurrently with other transitions when their token claims are compatible.

This is a *step semantics*: the chosen firings have no sequential order within the step. Any finite, non-empty compatible set may be selected, including a non-maximal set. A simulation step must fire at least one candidate; an empty firing set is invalid and does not advance time or the step counter.

## Lazy candidate and firing-set enumeration

Enumeration of active transitions, bindings, and concurrent firing counts is a configurable strategy, not part of what makes a candidate semantically valid. Strategies can be swapped according to context. The default should be deterministic and breadth-first-like; exact breadth levels and tie-breakers remain to be defined. A user-facing strategy may enumerate only a useful subset of valid list-pattern matches. A model checker that claims exhaustive reachability must use an exhaustive strategy or clearly report its bounds/approximation.

For manual binding, the UI first lets the user choose the desired number of concurrent firings for a transition (by selecting multiple candidate rows), then enumerates bindings for that count. The inspector also accepts comma-separated trial bindings `name = expression` evaluated left to right against earlier trial names; the resulting bindings seed the next candidate query and pre-constrain input matching (incompatible candidates are skipped). An invalid trial expression leaves the current candidate list untouched and reports a status message. A transition with an incoming list-mode arc is limited to a count of one per step.

Automatic simulation should prefer lower concurrent firing counts first. Other contexts may select a different configured strategy. Selecting multiple candidates must validate compatibility together, since claims and list-mode token pools depend on the whole selected set. The user chooses a **set of firing instances**, not merely a set of transition names; the same transition can appear multiple times with different bindings when allowed by its arc modes.

Enumerating every compatible concurrent set can be combinatorial even when the candidate list is finite. The interactive UI need not enumerate all such sets: it can stream candidates and validate a user-selected subset. Reachability exploration will need an explicit strategy for branching over concurrent sets.

A transition with no input arcs has no consumed resources, so repeated instances of the same candidate are compatible. There is no semantic multiplicity cap for manual simulation: the user/UI determines how many instances to request and select. A lazy enumerator can supply each occurrence as a separate firing instance; thus this candidate stream may be infinite. Automatic simulation should prefer lower concurrent counts, while later model checking will need an explicit exploration/bounding policy. Enumeration must avoid allowing an infinite stream for one transition to permanently starve other transitions.

## Manual simulation first; automation later

The headless manual session owns a marking separate from the editable drawing. It lists transition IDs and pages candidates per transition within an assignment budget. Candidate handles are local to the session and are invalidated only after a successful step. A rejected selection leaves both the marking and the current search state intact. The web editor’s Simulate toggle compiles a snapshot of the drawing and enters a read-only canvas mode backed by a separate worker. Select one transition to query its bindings, or one place to inspect its current token values. Checked candidates across transitions can fire together. The canvas displays per-place token counts and highlights consumption and production from the last committed step. Returning to Edit mode discards the session and clears its transient overlay. The toggle, inspector, and transient display state live in Blood (`main.blood` and `sim_ui.blood`); the browser adapter only relays opaque requests and replies to the worker. The inspector shows the current step counter and a fixed-height status area so state changes do not shift the controls. In simulation mode, initial place inscriptions are hidden, and each root transition shows a trigger button above it that fires one pseudo-random enabled binding (`FireRandom`); transitions inside template frames are omitted because they require selecting a net-instance token. The native editor drives the same protocol server in process for manual simulation. Candidate queries use bounded slices, but native commands currently run on the UI thread; autoplay or expensive operations will need a background runner.

Later autoplay needs a policy for choosing among candidates and compatible sets. A model checker/reachability graph must instead explore the permitted alternatives and define state equality, canonicalization, and termination/bounds. These are consumers of the same firing semantics, not different meanings of firing.

## Runtime architecture and portability

The simulation engine should be a GUI-independent Blood module with no dependency on `ui`, canvas state, or browser APIs. It should own the semantics for matching, candidate enumeration, concurrent-step validation, firing, breakpoints, and checkpoint serialization. Native and WebAssembly hosts should drive this same engine.

**Recommended first implementation:** compile one reusable simulation VM/engine to WebAssembly and give it a versioned, preprocessed simulation package as input. The package contains immutable template definitions, stable element identities for mapping results back to the editor, initial place markings, normalized arc modes, and parsed/compiled inscription forms. The VM keeps the live marking, enumeration frontier, settings, and breakpoints in an explicit session state. This avoids compiling a new Wasm module for every net and allows native testing of the same engine. A future net-specific compiler could optimize the same portable intermediate representation without changing the host protocol.

The browser host should run the Wasm engine inside a Web Worker and communicate through a versioned command/event protocol. The Worker owns the session; the UI sends commands and renders returned state/events. The core API should cover creating/loading a session, run, pause, resume, one-step execution, restart, querying active transitions and bindings, selecting candidates, changing enumeration settings, setting/clearing breakpoints, and exporting/importing checkpoints. Use a message-level stable protocol (for example, versioned JSON first) rather than exposing internal memory layouts or Wasm pointers as the public ABI.

The v1 worker is created with `new Worker(url, { type: 'module' })`, where `url` points to `simulation-worker.js` alongside `simulation.wasm`. Send `{ id, request }`, where `request` is a JSON string containing `version: 1` and `command`; the worker echoes `id` with either a JSON `response` string or a transport `error`. Keeping wire JSON as text avoids silently rounding 64-bit values in the transport. Clients handling large integers need a lossless JSON codec. Unit commands are strings (`"Transitions"`, `"Snapshot"`); payload commands are tagged objects (`{"Query":{"transition":20,"budget":100}}`, `{"Fire":{"candidates":[1]}}`, `{"Load":{"0":package}}`). `CompiledNet.to_package` creates the package for `Load`, including compiled template programs. `Query` accepts optional `bindings` trial seeds. `FireRandom { transition, budget }` enumerates up to `budget` assignments and fires one pseudo-random enabled binding, or reports `NoEnabledBinding`. `InnerTransitions { occurrence }`, `QueryInner { occurrence, transition, budget, bindings }`, and `FireInner { candidates }` expose explicit higher-order inner firing. `Snapshot` is a marking view, not a checkpoint. `ExportCheckpoint` returns `{"Checkpoint":{"0":checkpoint}}`; send `{"ImportCheckpoint":{"0":checkpoint}}` to restore it, including into a fresh worker. The versioned checkpoint (v3) carries compiled root and template programs, initial and current markings, counters, and breakpoints. It resumes from the saved marking, not the exact search frontier: searches restart and queued candidate handles are discarded. Keep the checkpoint JSON lossless when saving it. Query budgets are capped at 10,000 assignments per message in v1.

Long operations must be cooperative: `run` should execute bounded work slices and yield to the Worker event loop, so pause and breakpoint commands can be processed even during large enumerations. A logical concurrent firing step remains atomic; pausing must not expose a partially committed step.

A portable checkpoint should contain the simulation package or its stable template references, the current marking, step/session state, enumeration strategy and resumable frontier/cursor, breakpoint definitions, and semantic/package format versions. Importing a checkpoint on another machine must not depend on process pointers, UI handles, or a live Worker. Exact continuation requires preserving or deterministically reconstructing the enumerator state; a simpler “restart from this marking” export is a distinct, weaker operation.

The session reports breakpoint hits after the whole concurrent step commits. The inspector lists all breakpoints with per-rule hit counters, the most recent hit detail (token value or transition bindings), enable/disable checkboxes, removal, and inline condition editing. Place condition text is `[consumed|produced] [literal]`; transition condition text is comma-separated `name = literal` bindings; empty text matches any event or firing. Disabled rules are kept in the list and checkpoints but do not report hits. `SetBreakpoints` replaces the session rules and supports the same exact token values, consumption/production filters, and required name/value bindings. A hit refers to an entry in the step's token events or resolved firings. Rejected steps do not report hits. The inspector can save the running session as `bloodnet.checkpoint.json` and open a checkpoint into the active simulation; opening verifies the checkpoint's compiled net matches the current drawing and never replaces the drawing. Autoplay is controlled by the inspector's Run/Pause button; Restart sends `Reset` to restore the initial marking and step counter while keeping breakpoint rules, and an optional max-steps field stops autoplay after that many fired steps (empty = unlimited). Each `AutoStep { budget }` command runs one bounded search slice and deterministically fires the first enabled transition/binding it finds (concurrency 1), starting at the transition after the one that last fired so enabled transitions share turns round-robin. It returns `Fired`, `Breakpoint`, `Pending` (slice exhausted; continue), or `Idle` (no enabled transition can fire). A `Breakpoint` result commits that step and pauses autoplay; `Breakpoints`/`Snapshot` replies continue the loop while autoplay remains enabled. Native execution pumps a bounded number of requests per UI event and schedules the next slice on the event loop; the web worker loop is driven by the response round-trip. Selecting on the canvas pauses autoplay. A manual Run starts the step counter at zero.

## Higher-order nets and templates

A net template is a frame in the drawing explicitly marked with `net_template`. Template frames must have a non-empty atom label, and template names must be unique. A template owns the places and transitions captured by that frame (inner template frames take their own elements). The root net contains every element not captured by a template frame; an arc whose endpoints belong to different nets is a compile error (`TemplateBoundaryArc`). Once a simulation is compiled, templates do not change.

A net instance is an immutable value `%Name{...}` containing a template name and a canonical marking. In expressions, `%Name{}` creates a fresh instance with the template's initial marking; in patterns, `%Name{}` matches any instance of that template regardless of marking. Empty template places are omitted from the canonical representation. A net instance may be consumed or produced by an outer net like any other token value.

Two net instances are equal exactly when they use the same uniquely named template and each corresponding place has an equal multiset of token values. Values are stored canonically (places ordered by id, each place's tokens ordered by literal text and empty places omitted), so structural equality implements this rule. Token occurrence bookkeeping does not affect equality. Firing an inner transition produces a new immutable net-instance value; the prior value remains unchanged.

For this first implementation, an inner firing is an explicit operation between outer steps: the session lists the inner transitions available for an outer token occurrence, queries bindings for one inner transition, and fires one or more selected inner candidates as one atomic outer step. Each selected inner candidate executes one atomic inner step on its net-instance value, then the outer marking consumes the old token occurrence and produces the updated instance at the same place. If any selected inner step fails, no inner or outer change commits. Inner firings do not run concurrently with outer transitions in the same step. Nested net tokens inside an instance are values of that inner marking; selecting inner operations at deeper nesting, serialization bounds during reachability, and canonicalization cost remain open.

## Open questions to settle

1. **Concurrent list-mode arcs:** Settled for now: one drain arc per source place per step, with competing drains rejected atomically. Revisit only if the language needs to share a drain.
2. **Multiple list inscriptions:** Settled for now by bounded exhaustive backtracking in inscription order: each element consumes a distinct remaining occurrence and all residual tokens are drained by the arc.
3. **Manual inscription trials:** Settled for now: trial expressions pre-bind variables and constrain input matching; they do not replace inscriptions. Further per-inscription trial syntax remains open.
4. **Transition inscriptions:** What are the exact runtime meanings of binding and `do:` inscriptions? Can a `do:` expression only compute a value, or can it reject/guard a firing?
5. **Non-arithmetic evaluation failure:** If a pure expression fails for a reason other than arithmetic error or overflow, is that candidate simply unavailable, or does it invalidate the whole selected step?
6. **Other arc kinds:** Are inhibitor, reset, capacity, or other arc kinds planned beyond the read-lock, write-lock, ordinary consuming, and list modes defined here?
7. **Enumeration strategies:** What are the exact breadth levels and tie-breakers for the default strategy, and what strategies should manual and automatic modes expose?
8. **Nested net tokens:** How are nested net values serialized and bounded during reachability exploration?
9. **Inner and outer steps:** Settled for now: inner firing is an explicit operation between outer steps and commits as one atomic outer step. Combining inner firing with an outer concurrent step remains open.
10. **Time and fairness:** Does a step have a timestamp or duration, or are all steps purely discrete? What fairness policy should autoplay or model checking use?
11. **Checkpoint compatibility:** Which semantic/engine versions can import a checkpoint, and when must a checkpoint be rejected versus migrated?
12. **Breakpoint boundary:** The proposal pauses after the entire step commits. Is that the desired point, or should a breakpoint stop before commit with the pending step available for inspection/cancel?
