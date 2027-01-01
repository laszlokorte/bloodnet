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

Values are immutable and compare structurally; tuple and list order matters. Integers and floats are distinct types, so `1` is not equal to `1.0`.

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

For each candidate, input patterns are matched and combined into a consistent binding, then transition binding inscriptions are evaluated, then outgoing expressions are evaluated. Expressions are referentially transparent, so candidate evaluation does not itself change the marking. The initial expression evaluator uses checked integer `+`, `-`, and `*`; mixed integer/float arithmetic promotes to float, and `/` always returns a float. Division by zero, integer overflow, and non-finite float results are evaluation errors. Any such arithmetic error while evaluating any selected firing invalidates the entire concurrent step: no firing in that timestep commits, the marking remains unchanged, and the step counter does not advance. The runtime stages all outgoing expressions for a selected set of matched firings before committing the step. List-mode outputs expand into individual tokens; a non-list result rejects the step. The first GUI-independent candidate cursor accepts compiled transition inputs and outputs, and yields matched firings for this execution path. It searches one transition at a time in marking order, with a resumable assignment budget. Input-free transitions yield once per cursor and may be selected repeatedly by the caller. The cursor yields provisional list-input candidates; their list bindings are resolved against the selected firing set at execution time. The drawing compiler builds initial tokens and transition programs for a flat net. Input pins must resolve from incoming patterns; transition bindings are evaluated afterward in dependency order. A binding pattern must match its expression result, or the selected step is rejected. For now `do:` evaluates a pure expression after the bindings and discards the result (including `false`); it is not a guard. Evaluation errors in either inscription kind reject the whole step. Frames do not yet define nested instances at runtime.

## Concurrent simulation step

A step selects a finite set of firing candidates from marking `M`; all matches and expressions read the pre-step marking. Candidates may fire together when their input claims are compatible: exclusive claims (consuming, list-mode, and write-lock) cannot share an occurrence; overlapping read claims are compatible only when all claims on that occurrence are read locks. A token cannot match two inscriptions within one candidate, even though separate concurrent read-lock candidates may each use it.

Incoming list-mode arcs consume every token occurrence in their source place not already claimed by other selected bindings. The manual runtime allows one drain arc per place per step and rejects competing drains atomically. Inscriptions on that arc share the residual pool without reusing an occurrence. The first strategy visits tokens by occurrence ID and greedily matches explicit list patterns as ordered subsequences. A wildcard needs no match occurrences; a top-level bind or pin sees all residual occurrences not already matched by an earlier inscription. This is intentionally not an exhaustive subset/permutation search. Ordinary input patterns are resolved before list inputs, so pins on ordinary inputs cannot depend on list bindings yet.

The next marking is computed atomically:

`M' = M - consumed input occurrences + write-lock returns + all selected output values`

Read-lock inputs remain unchanged. Write-lock returns restore the same matched token values but do not make those occurrences available to other firings within this step. Tokens produced during a step are not available as inputs to another firing in that same step. Outputs to the same place accumulate. Producing to the same place is not by itself a conflict.

A transition with an incoming list-mode arc may not fire more than once in the same step, even with different bindings. This does not by itself prevent it from firing concurrently with other transitions when their token claims are compatible.

This is a *step semantics*: the chosen firings have no sequential order within the step. Any finite, non-empty compatible set may be selected, including a non-maximal set. A simulation step must fire at least one candidate; an empty firing set is invalid and does not advance time or the step counter.

## Lazy candidate and firing-set enumeration

Enumeration of active transitions, bindings, and concurrent firing counts is a configurable strategy, not part of what makes a candidate semantically valid. Strategies can be swapped according to context. The default should be deterministic and breadth-first-like; exact breadth levels and tie-breakers remain to be defined. A user-facing strategy may enumerate only a useful subset of valid list-pattern matches. A model checker that claims exhaustive reachability must use an exhaustive strategy or clearly report its bounds/approximation.

For manual binding, the UI should first let the user choose the desired number of concurrent firings for a transition, then enumerate bindings for that count. It should later also let the user enter trial expressions for individual inscriptions to try to bind a firing. A transition with an incoming list-mode arc is limited to a count of one per step.

Automatic simulation should prefer lower concurrent firing counts first. Other contexts may select a different configured strategy. Selecting multiple candidates must validate compatibility together, since claims and list-mode token pools depend on the whole selected set. The user chooses a **set of firing instances**, not merely a set of transition names; the same transition can appear multiple times with different bindings when allowed by its arc modes.

Enumerating every compatible concurrent set can be combinatorial even when the candidate list is finite. The interactive UI need not enumerate all such sets: it can stream candidates and validate a user-selected subset. Reachability exploration will need an explicit strategy for branching over concurrent sets.

A transition with no input arcs has no consumed resources, so repeated instances of the same candidate are compatible. There is no semantic multiplicity cap for manual simulation: the user/UI determines how many instances to request and select. A lazy enumerator can supply each occurrence as a separate firing instance; thus this candidate stream may be infinite. Automatic simulation should prefer lower concurrent counts, while later model checking will need an explicit exploration/bounding policy. Enumeration must avoid allowing an infinite stream for one transition to permanently starve other transitions.

## Manual simulation first; automation later

The headless manual session owns a marking separate from the editable drawing. It lists transition IDs and pages candidates per transition within an assignment budget. Candidate handles are local to the session and are invalidated only after a successful step. A rejected selection leaves both the marking and the current search state intact. The web editor’s Simulate panel compiles a snapshot of the drawing and opens a manual session in the separate simulation worker. It can query one transition at a time, select candidates across transitions, fire them together, and inspect the resulting marking. The canvas displays per-place token counts and highlights consumption and production from the last committed step. Closing the panel discards the session and clears this transient overlay. The native editor is not connected yet.

Later autoplay needs a policy for choosing among candidates and compatible sets. A model checker/reachability graph must instead explore the permitted alternatives and define state equality, canonicalization, and termination/bounds. These are consumers of the same firing semantics, not different meanings of firing.

## Runtime architecture and portability

The simulation engine should be a GUI-independent Blood module with no dependency on `ui`, canvas state, or browser APIs. It should own the semantics for matching, candidate enumeration, concurrent-step validation, firing, breakpoints, and checkpoint serialization. Native and WebAssembly hosts should drive this same engine.

**Recommended first implementation:** compile one reusable simulation VM/engine to WebAssembly and give it a versioned, preprocessed simulation package as input. The package contains immutable template definitions, stable element identities for mapping results back to the editor, initial place markings, normalized arc modes, and parsed/compiled inscription forms. The VM keeps the live marking, enumeration frontier, settings, and breakpoints in an explicit session state. This avoids compiling a new Wasm module for every net and allows native testing of the same engine. A future net-specific compiler could optimize the same portable intermediate representation without changing the host protocol.

The browser host should run the Wasm engine inside a Web Worker and communicate through a versioned command/event protocol. The Worker owns the session; the UI sends commands and renders returned state/events. The core API should cover creating/loading a session, run, pause, resume, one-step execution, restart, querying active transitions and bindings, selecting candidates, changing enumeration settings, setting/clearing breakpoints, and exporting/importing checkpoints. Use a message-level stable protocol (for example, versioned JSON first) rather than exposing internal memory layouts or Wasm pointers as the public ABI.

The v1 worker is created with `new Worker(url, { type: 'module' })`, where `url` points to `simulation-worker.js` alongside `simulation.wasm`. Send `{ id, request }`, where `request` is a JSON string containing `version: 1` and `command`; the worker echoes `id` with either a JSON `response` string or a transport `error`. Keeping wire JSON as text avoids silently rounding 64-bit values in the transport. Clients handling large integers need a lossless JSON codec. Unit commands are strings (`"Transitions"`, `"Snapshot"`); payload commands are tagged objects (`{"Query":{"transition":20,"budget":100}}`, `{"Fire":{"candidates":[1]}}`, `{"Load":{"0":package}}`). `CompiledNet.to_package` creates the package for `Load`. `Snapshot` is a marking view, not a resumable checkpoint. Query budgets are capped at 10,000 assignments per message in v1.

Long operations must be cooperative: `run` should execute bounded work slices and yield to the Worker event loop, so pause and breakpoint commands can be processed even during large enumerations. A logical concurrent firing step remains atomic; pausing must not expose a partially committed step.

A portable checkpoint should contain the simulation package or its stable template references, the current marking, step/session state, enumeration strategy and resumable frontier/cursor, breakpoint definitions, and semantic/package format versions. Importing a checkpoint on another machine must not depend on process pointers, UI handles, or a live Worker. Exact continuation requires preserving or deterministically reconstructing the enumerator state; a simpler “restart from this marking” export is a distinct, weaker operation.

Breakpoints can match place token consumption/production and transition firings with bindings. Proposed behavior is to commit a whole concurrent step atomically, report all matching events, and pause at the resulting step boundary before starting another step. The event record should retain consumed/produced token values and transition bindings so the UI can explain the stop and the checkpoint can resume it.

## Higher-order nets and templates

A net template is a frame/component in the drawing explicitly marked for use as a template. Template names are unique. Once a simulation starts, its templates do not change. A net instance is an immutable value containing a reference to its template and a marking. Firing one of its transitions produces a new net-instance value with an updated marking; the prior value remains unchanged. A net instance may be consumed or produced by an outer net like any other token value.

Two net instances are equal exactly when they were created from the same uniquely named template and each corresponding place has an equal multiset of token values. Token occurrence bookkeeping does not affect this equality. This enables value semantics for higher-order nets: an inner firing constructs another snapshot rather than mutating a shared object. The cost of equality/canonicalization, recursion rules for nets containing net tokens, serialization and bounds during reachability exploration, and interaction between inner stepping and an outer simulation step remain open. In particular, it must be specified whether an inner firing is an explicit operation between outer steps or can be selected as part of an outer concurrent step.

## Open questions to settle

1. **Concurrent list-mode arcs:** The current runtime rejects competing drains from the same place. Revisit only if the language needs a rule for sharing a drain.
2. **Multiple list inscriptions:** How are disjoint subset/permutation matches assigned among multiple inscriptions on one list-mode arc? They cannot overlap because one token occurrence may match only one inscription; any remaining residual tokens are still drained by the arc.
3. **Manual inscription trials:** Do user-entered trial expressions constrain/replace an inscription's pattern or expression, or supply a value to test against it?
4. **Transition inscriptions:** What are the exact runtime meanings of binding and `do:` inscriptions? Can a `do:` expression only compute a value, or can it reject/guard a firing?
5. **Non-arithmetic evaluation failure:** If a pure expression fails for a reason other than arithmetic error or overflow, is that candidate simply unavailable, or does it invalidate the whole selected step?
6. **Other arc kinds:** Are inhibitor, reset, capacity, or other arc kinds planned beyond the read-lock, write-lock, ordinary consuming, and list modes defined here?
7. **Enumeration strategies:** What are the exact breadth levels and tie-breakers for the default strategy, and what strategies should manual and automatic modes expose?
8. **Nested net tokens:** How are nested net values serialized and bounded during reachability exploration?
9. **Inner and outer steps:** Is firing inside a net token an explicit operation between outer steps, or can it be selected as part of an outer concurrent step?
10. **Time and fairness:** Does a step have a timestamp or duration, or are all steps purely discrete? What fairness policy should autoplay or model checking use?
11. **Checkpoint compatibility:** Which semantic/engine versions can import a checkpoint, and when must a checkpoint be rejected versus migrated?
12. **Breakpoint boundary:** The proposal pauses after the entire step commits. Is that the desired point, or should a breakpoint stop before commit with the pending step available for inspection/cancel?
