# PREME architectural intervention

> This study records the original experiment. Its Git revisions and instructions
> for rebuilding t07 require the original history. For the current engine use
> [the release checks](../../README.md#engineering-and-regression-checks) and
> [release snapshots](release/). The original t07 snapshots remain here for comparison.

The reference engine is t07, commit `1f816a4651984ff1dbfae010c51caae2973186f0`.
This branch deliberately excludes uncommitted t08 work. Keep the reference commit
available for replays. The first instrumentation commit leaves its engine intact.
Do not merge later mechanics into the comparison branch.

## Experiment revisions

| Revision | Commit | Intervention | Measurements |
| --- | --- | --- | --- |
| A | `1f816a4` | Original t07 | [Inventory](t07-inventory.txt) |
| B | `00c6582` | Shared payment logic, rollback, projection and reporting | [Inventory](candidate-inventory.txt) |
| C | `b37eaf5` | Casting plans, trigger collection, oracle targets, departure policy and closed slots | [Inventory](revision-c-inventory.txt) |
| D | `44d9b24` | Layer evaluation, template compiler and VM mechanics | [Inventory](revision-d-inventory.txt) |
| E | `71e34c6` | Oracle decisions, optional actions, trigger scope, event plans, dependency cycles and mutation checks | [Inventory](revision-e-inventory.txt) |

E starts from D's documentation tip (`ec408cf`). Its last engine change is
`787d3fb`. See [revision E](#revision-e) and the [module guide](OWNERSHIP.md).

D starts from C's documentation tip (`5180728`). Its last engine change is
`0868da4`. See [revision D](#revision-d) for the verification details.

C starts from the documentation tip of B (`5dd634e`). The last engine change
on C is `ba7690e`. Commit `b37eaf5` adds tests and the target replay. See
[revision C](#revision-c) for the scope and limitations of this comparison.

## Before and after B

Use `1f816a4` for A and `00c6582` for B. The later documentation commits
leave the engine and tests unchanged. See the [t07 inventory](t07-inventory.txt)
and [candidate inventory](candidate-inventory.txt) for the complete file lists
and dependency groups.

| Measurement | A | B |
| --- | ---: | ---: |
| Elixir lines under lib | 142,544 | 141,115 |
| Stack lines | 11,758 | 7,218 |
| Oracle.StepExecutor lines | 9,629 | 8,833 |
| Effects.VM lines | 12,855 | 12,708 |
| Mix xref files | 104 | 127 |
| Compile dependencies | 20 | 20 |
| Export dependencies | 236 | 266 |
| Runtime dependencies | 358 | 439 |
| Outgoing dependencies from Stack | 30 | 41 |
| Dependency cycles | 6 | 4 |
| Largest cycle in files | 12 | 12 |
| ExUnit checks passed with seed 1701 | 1,604 | 1,657 |
| Oracle passes | 27,574 | 27,574 |
| Oracle pending | 161 | 161 |
| Oracle failures or blocks | 0 | 0 |

Most of the reduction in Stack comes from moving work into smaller files.
The net reduction across lib is 1,429 lines. Both the number of dependencies
and the number of exported functions grew. The projection and meaning report
cycles disappeared. The four remaining cycles have the same members as t07.

All 19 focused replay groups matched on B. The full sorted oracle files
compared equal byte for byte, including pending reasons. Compilation with
warnings as errors, formatting and strict Credo passed. Comparing loaded
PREME modules by exported function name and arity found all 1,878 t07
exports present on B, including generated functions. These checks cover
the observed cases. They cannot prove equivalence on every legal history.

## Experimental boundary

Change PREME internals only. Keep the oracle pin, templates, card data, supported
mechanics, public driver API, game rules, prompt payloads and replay behavior
fixed. Leave SupPreme, Pea and agent policy unchanged. Record suspected defects
separately. A fix can change the experiment even when it improves correctness.

## Reproducing the comparison

Run from the candidate worktree root with the reference Elixir and OTP versions,
pinned oracle checkout, local card data and locked dependencies. Keep t07 in
the Git history. Use a separate build directory for each worktree.

```bash
scripts/architecture/verify.sh --quick
scripts/architecture/verify.sh --full
```

Quick mode checks mutation targets, verifies frozen inputs, builds the inventory and compares the
focused replay and compiler digests. Full mode also compares the vintage compiler pool,
then runs the test suite and the entire oracle in sequence. Each invocation prints the directory containing its
results. A nonzero exit means the comparison is incomplete or failed. Inspect
the first difference before accepting a refactor.

The inventory reports the environment, Git objects for templates, baselines and
oracle (in that order), local input hashes, Mix file dependencies and physical
line counts. Inspect the inventory diff. Expect changes to module structure.
The scheduler count printed by OTP can vary by machine.

The oracle digest includes each sorted result map, including its file, identifier,
kind, status and reasons. For a mismatch, compare the two local ETF snapshots
row by row before proceeding. These are end results. They cannot establish that
intermediate states are identical.

The object-cost fixture covers five cost kinds for ordinary activated abilities
and mana abilities. Each case hashes the full initial engine response and three
independent replies to the same prompt (cancel, invalid empty selection, valid
selection). It includes continuations, game state, ordered events, projections
and filtered events for both players. Use the same runtime to compare Erlang
external term encodings. Never regenerate reference hashes from the candidate.
[Cycle 44](cycle-44.md) documents the one expected change to recorded
damage clauses. The verifier applies it to a temporary copy of the
expected output, leaving the t07 reference intact.

The X payment fixture exercises casting and activation with X at zero, below the
limit and at the limit. It captures legal actions, both intermediate prompts, the
payment plan, cancellation, automatic payment and both players' views. The six
cases use synthetic cards so they do not depend on the card pool.

The migration fixture reads the two original private helper implementations
from the pinned t07 commit and compiles only those clauses in a temporary
module. It compares entire effect lists across 216 combinations of source,
affected set, duration, controller and evaluation mode. It also checks a frozen
digest. The fixture tests transformations directly. The full engine tests
exercise the zone checks at the call sites.

The library fixture replays scry and surveil for two players. It covers empty
libraries, reordered cards, invalid partitions and players leaving both before
and after making a choice. The manifest fixture checks compiler output, the
gap report and recorded clauses for both VM and LibraryActions. These checks
cannot detect all changes to effect semantics.

## Sequence

1. Capture reference measurements and replay fixtures.
2. Share object-cost prompt construction, then isolate continuation queries for
   payment and X choices. Preserve callback names and private saved payloads.
3. Characterize prospective and committed effect migration before sharing logic.
   Keep any existing discrepancies observable until a separate rules change.
4. Preserve ClauseRecorder and ManifestGaps coverage before moving VM dispatch
   or compiler clauses. Compare compiled IR and meaning dumps at that boundary.
5. Split execution and oracle choice handling by responsibility, adding focused
   replay cases before each move. Keep automatic choice policy in the adapter.
6. Repeat the inventory and behavioral checks at the final candidate. Report
   remaining differences and measurement limitations before resuming agent trials.

## Checkpoint 1 — prompt contracts

Reference instrumentation is commit `0e2b952`. Candidate engine `3ee2da4` includes
the following changes.

- `519be4c` shares the selection prompt for five object costs across ordinary and
  mana abilities. Stack still selects candidates and resumes saved actions.
- `673d63f` moves pending payment interpretation to `Prompt.PaymentSpec`.
  PaymentPlanner still owns search and execution.
- `3ee2da4` makes `Prompt.ActionFacts` the reader of Stack continuations for
  LegalActions. It distinguishes spell and ability X limits and target sources.

| Check | Reference | Candidate |
| --- | ---: | ---: |
| ExUnit, seed 1701 | 1,604 passed | 1,608 passed |
| Oracle passes | 27,574 | 27,574 |
| Pending | 161 | 161 |
| Oracle failures or blocks | 0 | 0 |
| Mix xref files | 104 | 107 |
| Compile / export / runtime edges | 20 / 236 / 358 | 20 / 240 / 366 |
| Cycles | 6 | 6 |

All 16 replay hashes matched. The full sorted oracle result files compared equal
byte for byte. Four new contract tests account for the ExUnit count change.
The intermediate builds exceeded the 250 ms budget on one or both timing tests
during concurrent runs. Both passed on the candidate in the full suite and
again in isolation with their original thresholds. This is not a speed benchmark.

The three new modules increase the file dependency count. The improvement to
test in future trials is whether fewer callers need to know continuation shapes.
No conclusion about agent productivity follows from this checkpoint alone.

Next, characterize continuous-effect migration for both prospective and committed
entry, including control changes and multi-object sets. Do not normalize the two
paths until their distinct baseline outcomes have been recorded.

## Checkpoint 2 — spell entry and library choices

Candidate engine `4736749` includes two structural changes.

- `5d7c9d6` moves locked object and source migration into
  `ContinuousEffect.on_spell_entry/5`. Layers checks the origin zone before
  requesting a preview. EventPipeline checks both zones before committing.
  When control changes end an effect, the preview retains the effect minus
  the old target while the committed move removes the entire effect. The
  original behavior is preserved even if other targets remain.
- `4736749` gives `Effects.LibraryChoice` responsibility for collecting scry
  and surveil choices in order, skipping departed players and recording empty
  libraries. VM and LibraryActions retain the original callbacks, application
  of events and continuation handling. Pile splitting shares only the exact
  partition check.

The candidate passed 1,612 ExUnit checks (four more than checkpoint 1).
The full sorted result file matched the t07 file byte for byte across 27,735
oracle checks (27,574 passed, 161 pending). All 216 migration comparisons,
14 library traces, 16 earlier replays and four compiler digests matched.
Formatting, strict Credo and compilation with warnings as errors passed.

The six engine files changed in this checkpoint lost 160 net lines. Mix xref
now counts 108 files, 20 compile edges, 243 export edges, 371 runtime edges
and six cycles. Removing duplicate implementations added dependencies on the
shared choice module. No cycle count improvement is claimed.

Next candidate for extraction is graveyard ordering in Oracle.StepExecutor.
Trace ordinary submission, a live action and explicit mana-source activation
before sharing label translation and illegal-answer checks. Keep the outer
loops responsible for resuming the appropriate action and accumulating events.

## Checkpoint 3 — oracle card ordering

Candidate `54f2cad` shares label resolution (`17ae5cc`) and card ordering across
ordinary prompts, open actions and explicit mana payments. See the
[card-ordering guide](card-orders.md) for caller ownership and defaults.
The rules engine, oracle specification and choice-pool implementation did not
change in this checkpoint.

The 42 new t07 cases (`0c27375`) exercise milling, direct activation, explicit
payment and both library destinations. The fixture compares success and
failure results, including exact diagnostics. Four additional ExUnit tests
cover identity after a zone move, retaining another player's answers, illegal
probes, separate library sides and malformed input.

Full verification passed all 1,616 tests. The sorted 27,735 oracle results
matched t07 byte for byte, with 27,574 passes and 161 pending. All six focused
comparisons, formatting and strict Credo passed.

StepExecutor went from 9,629 to 9,411 lines. Including both extracted modules,
this removes 87 lines. Mix xref reports 110 files, 20 compile edges, 245 export
edges, 376 runtime edges and six cycles. The number of order-selection paths
decreased while the number of module dependencies increased.

A next extraction candidate is explicit trigger-order matching. Exercise
source, grantor, line, event object and ambiguous entries before moving the
translation. Keep automatic ordering, trigger-target inference and tracking
of pending stack objects separate until their behavior has replay coverage.

## Checkpoint 4 — trigger ordering

Candidate `368f249` moves explicit trigger matching and ordering inferred from
target entries into [TriggerOrder](trigger-orders.md). Both paths use the same
event-object ambiguity check. StepExecutor still handles interchangeability,
illegal actions, prompt submission and pending stack bookkeeping.

The [reference fixture](../../scripts/architecture/trigger_orders.exs) in
`567da2c` compiled the original private t07 clauses for the reference run.
It uses the unchanged ChoicePool implementation. Both aggregate result digests
matched for 236,376 explicit and 191,394 inferred inputs. These are synthetic
two-trigger combinations, including invalid descriptions. Five focused tests
also cover self-grants, delayed abilities, ambiguous event objects and target
entry reuse.

All 1,621 ExUnit checks and seven focused comparisons passed. The full sorted
oracle result file matched t07 byte for byte (27,574 passed and 161 pending).
Formatting, strict Credo and compilation with warnings as errors passed.

StepExecutor went from 9,411 to 8,894 lines. The new module has 501 lines.
Mix xref reports 111 files, 20 compile edges, 245 export edges, 378 runtime
edges and six cycles. The change isolates a decision that can now be tested
without constructing game state. Its effect on agent performance is unmeasured.

## Checkpoint 5 — spell costs and payment

Candidate `0afb389` separates [spell costs and payment](spell-payments.md).
CastCost locks the total and prepares the mana prompt. SpellPayment validates
the allocation and stages convoke, improvise and delve events. Stack retains
the original callbacks, cost commitment, automatic payment and rollback.

The t07 fixture in `757c6e2` recorded 300 payment attempts across 15 synthetic
prompts. Its digests and all seven earlier comparisons matched. The full sorted
oracle result file matched t07 byte for byte (27,574 passes, 161 pending).
All 1,625 ExUnit checks passed, including four new contract tests. Formatting,
strict Credo and compilation with warnings as errors passed.

Stack went from 11,671 to 11,294 lines. Including the two new modules, this
checkpoint added 55 lines. Mix xref reports 113 files, 20 compile edges, 249
export edges, 391 runtime edges and six cycles. Stack's outgoing dependency
count rose from 31 to 33. The experiment should measure whether localizing
payment decisions offsets the extra dependencies for future agents.

A next candidate is non-mana cost selection. Characterize candidate filtering,
allocation of counters and object reuse before moving those decisions. Keep
the commit and rollback paths stable until event delivery has separate coverage.

## Checkpoint 6 — non-mana cost candidates and counter removal

Commit `7629c4b` records 504 ordered candidate lists and 252 allocation results
from t07. To reproduce those two digests, run the following in the candidate
worktree with the test build compiled.

```bash
MIX_ENV=test mix run --no-compile scripts/architecture/cost_candidates.exs --reference
```

Reference mode loads the selection and allocation clauses from the pinned Stack
source and compiles them in a temporary module. Both modes use synthetic objects
and supplied characteristics. The normal comparison runs the candidate against
the frozen digests. This fixture isolates filtering and validation. It does not
exercise the full cost solver or delivery of payment events.

Commit `1f950aa` shares zone filtering in `Stack.CostCandidates` across prompts,
feasibility checks and automatic selection. Activation reveals can reuse a card
selected earlier. Spell reveals exclude it. Adding counters can still target a
selected permanent. `Stack.CounterRemoval` calculates remaining counters, builds
solver inputs and validates answers. Stack retains the total check, event order,
continuations, commitment and rollback.

Stack went from 11,294 to 10,859 lines. The two modules add 303 lines for a
net reduction of 132 engine lines. Mix xref reports 115 files, 20 compile edges,
254 export edges, 395 runtime edges and six cycles. Stack's outgoing dependency
count rose from 33 to 35.

All nine focused comparisons matched. The full sorted oracle results matched
t07 byte for byte (27,574 passes, 161 pending). Formatting, strict Credo and
compilation with warnings as errors passed.
All 1,629 ExUnit checks passed, including four new tests covering reuse,
zone order, shared counter capacity and ambiguous amounts.

The next candidate is the construction of demands for joint feasibility checks
and pending prompt solutions. First record cases where several valid assignments
exist. Compare the exact object choices and their order as well as whether the
cost can be paid. Keep the public Stack entry points and solver policy stable.

## Checkpoint 7 — joint feasibility and automatic choices

Commit `aea5d1c` records 750 results from the original compiled engine. Run
`scripts/architecture/cost_assignments.exs` with `MIX_ENV=test mix run --no-compile`
from each respective build's worktree, using the candidate script's absolute
path for the reference run. The fixture calls the public Stack functions
directly with synthetic prompts. It records 33 pre-mana checks, 648 object
choices, 21 crew choices and 48 counter allocations. The digests include
rejections and the order of selected objects. Some combinations probe the
helper contracts directly and may never occur through legal game actions.

Commit `fc5e27c` splits three responsibilities.

- `Stack.CostFeasibility` checks whether costs can be paid together, including
  the narrower pre-mana checks and remaining costs after a selection.
- `Stack.CostAssignment` chooses an answer to the current prompt. A spell
  sacrifice looks ahead to other sacrifices. An activation sacrifice also
  reserves objects for returns and exiles.
- `Stack.CostDemands` converts the relevant costs into ordered solver inputs.
  Both paths use the same candidate filters and counter capacities.

Stack retains both public entry points, continuation identities, individual
cost checks, event creation and commitment. The four new contract tests passed
on both compiled engines. All ten focused comparisons matched. The sorted
oracle results matched t07 byte for byte (27,574 passes and 161 pending).
Compilation with warnings as errors, formatting and strict Credo passed.

| Measurement | t07 | Checkpoint 6 | Checkpoint 7 |
| --- | ---: | ---: | ---: |
| Stack lines | 11,758 | 10,859 | 9,861 |
| Stack outgoing dependencies | 30 | 35 | 36 |
| Mix xref files | 104 | 115 | 118 |
| Compile edges | 20 | 20 | 20 |
| Export edges | 236 | 254 | 257 |
| Runtime edges | 358 | 395 | 407 |
| Cycles | 6 | 6 | 6 |

The net change under `lib/` is 83 fewer lines this checkpoint and 397 fewer
since t07. The smaller Stack depends on more modules. Agent trials will need
to measure whether finding and editing the relevant logic has become easier.

All 1,633 ExUnit checks passed (1,631 tests and two properties). The next
candidate is individual activation cost validation. Capture the first error
returned when several elements fail, including cases that also fail joint
feasibility. Keep event creation and payment rollback separate.

## Checkpoint 8 — activation cost validation

Commit `59a79d2` records 286 calls to `Engine.handle_action/3` on the original
t07 build. The fixture runs both ordinary and mana abilities through 90 ordered
pairs of failures, 12 cases involving competing costs and 41 boundary cases
each. It hashes the costs and complete responses. Some pairs fail earlier
source-zone checks before reaching individual validation.

Commit `8548e3b` routes the six validation call sites through
`Stack.ActivationCost.validate/5`. It checks elements in ability order and
passes the same characteristics snapshot to joint feasibility only if all
individual checks succeed. Earlier eligibility checks, payment events,
prompt handling and rollback stay in Stack.

Five focused tests also passed against a temporary in-memory copy of the
original Stack with its private `check_non_mana_costs/6` exposed for the run.
For example, paying 11 life twice at 20 life fails the joint check. Appending
a loyalty cost the source cannot pay produces the individual loyalty error
first.

### Existing behavior to investigate separately

On t07, a synthetic `{:discard_random, {:type, :creature}, 0}` passes validation
and raises `FunctionClauseError` during event creation. The fixture records the
exception class, module, function and arity for that input. It leaves other
exceptions uncaught. This experiment does not establish whether any supported
card produces this cost. The refactor preserves the behavior.

### Measurements

Stack fell from 9,861 to 9,585 lines. The new module adds 246 lines, reducing
the engine by 30 lines this checkpoint and 427 since t07. Mix xref reports
119 files, 20 compile edges, 258 export edges, 412 runtime edges and six cycles.
Stack's outgoing dependency count rose from 36 to 37.

All eleven replay groups matched. The full sorted oracle results matched t07
byte for byte (27,574 passes and 161 pending). Formatting, strict Credo and
compilation with warnings as errors passed.
All 1,638 ExUnit checks passed (1,636 tests and two properties).

The next candidate is activation cost event construction. Capture ordered
events and the resulting random generator state for self-discard, random
discard and discard-hand combinations before moving the code. Preserve the
existing failure for a zero count and keep event delivery and rollback stable.

## Checkpoint 9 — activation cost events

Commit `a320cf4` records 150 payment traces from the compiled t07 build.
The fixture runs 15 cost combinations with five seeds through both ordinary
and mana abilities. It answers object selection prompts with the first
candidate and accepts the offered graveyard order. Each path has two digests.
One covers ordered events, discarded object IDs and the final random generator
state. The other covers the entire sequence of engine responses, including
saved continuations. These are two views of the same 150 traces.

Commit `22fe597` shares activation event preparation in `Stack.CostEvents`.
Both activation paths now reserve selected cards, process self-discard
before random discard, and discard the rest of the hand last. Taps form a
separate group. In the remaining group, changes in place precede departures.
Spell and activation payments share the constructors for selected objects.

Stack still dispatches fixed cost elements through its private callback,
applies events and owns rollback. This retains the original exception site
for the synthetic zero-count random discard from checkpoint 8. The callback
runs during preparation and is never stored in a prompt.

Four tests cover discard exclusions, consecutive draws, taking the entire
eligible hand without advancing the random generator, and stable ordering of
built and selected events. All twelve replay groups matched. The full sorted
oracle results matched t07 byte for byte (27,574 passes, 161 pending).
Formatting, strict Credo and compilation with warnings as errors passed.

Stack fell from 9,585 to 9,324 lines. The engine shrank by 108 lines this
checkpoint and 535 lines since t07. Mix xref reports 120 files, 20 compile
edges, 259 export edges, 417 runtime edges and six cycles. Stack now has
38 outgoing dependencies, up from 37 at checkpoint 8 and 30 at t07.

All 1,642 ExUnit checks passed (1,640 tests and two properties).

The next candidate is the calculation of non-mana cost conflicts used by
`Prompt.PaymentSpec` and `SpecialActions`. Compare exact sets for tap,
departure and counter conflicts before moving that calculation. Measure
whether callers can depend directly on the narrower module while preserving
Stack's public functions.

## Checkpoint 10 — payment constraints

Commit `62c9ac6` captures 1,076 cases from the compiled t07 engine. The
replay compares 180 source and grantor constraints, 768 sets of potential
conflicts and 128 spending contexts. Each conflict case also checks the
special-action entry point. The cases include stale and partial snapshots,
missing sources, last-known information and player-specific permissions.

Commit `3ee4988` moves those queries to `Preme.PaymentConstraints`. Stack
and SpecialActions retain their public entry points and defaults. Both
planning and post-payment checks now use the same list of costs requiring
a live source. Ability spending can use last-known information after a
source leaves. Spell spending falls back to the saved context.

The extraction includes spending contexts and the special-action adapter
because both kept `Prompt.PaymentSpec` dependent on the action modules.
PaymentSpec still matches their names in saved continuation tuples. It now
calls PaymentConstraints directly for these queries. Mix xref counts five
direct dependencies for PaymentSpec, down from six. PaymentSpec left the
largest cycle, which shrank from 16 files to 15. PaymentConstraints is
outside that cycle. SpecialActions still calls Stack for other operations.

| Measurement | t07 | Checkpoint 9 | Checkpoint 10 |
| --- | ---: | ---: | ---: |
| Stack lines | 11,758 | 9,324 | 8,953 |
| Stack outgoing dependencies | 30 | 38 | 39 |
| Mix xref files | 104 | 120 | 121 |
| Compile edges | 20 | 20 | 20 |
| Export edges | 236 | 259 | 261 |
| Runtime edges | 358 | 417 | 424 |
| Cycles | 6 | 6 | 6 |

The net change under `lib/` is three additional lines this checkpoint and
532 fewer since t07. The local reduction in coupling leaves the broader
increase in dependency counts as an open question for the agent trials.

Four new tests passed on the candidate and on t07 with checkpoint 9's
PaymentSpec compiled in memory. All thirteen replay groups matched. The full
sorted oracle results matched t07 byte for byte (27,574 passes, 161 pending).
Formatting, strict Credo and compilation with warnings as errors passed.
All 1,646 ExUnit checks passed (1,644 tests and two properties).

The next candidate is mana activation rollback. Start by comparing full
and partial cancellations through the public API. Record the restored state,
event order, retained activations and player views before extracting the
logic that decides which activations can be reversed.

## Checkpoint 11 — mana activation rollback

Commit `d68d290` captures 45 engine cancellation traces from t07. Each of
spell casting, ability activation and foretell runs 15 payment histories.
The cases include paying life, tapping, adding a counter, sacrificing an
attacking creature, and scrying before or after a reversible activation.
The fixture records the public reversal tuple, the full cancellation result,
and both players' projections and filtered events.

A further 36 cases vary recorded dependencies on two activation entries
obtained from the engine. These compare retention decisions for mana spending,
counter removal, tapping and using a moved or created object, with and without
a saved state. They test the reversal function directly. Some combinations
cannot arise from the synthetic cards through normal play.

Commit `ddab993` separates two responsibilities.

- `Stack.ManaRollback` captures activation entries, checks dependencies and
  replays retained mana spending. It returns reversed entries oldest first
  and retained entries newest first.
- `Stack.UndoDiff` captures and undoes non-mana changes to objects, combat,
  players, effects and history. It also restores a cancelled spell's original
  zone position. A creature put back into combat attacks nobody if the player,
  planeswalker or battle it attacked has since left (CR 506.4c, 800.4a).

Stack keeps the public reversal function, continuation callbacks and
action-specific cancellation paths. No fields were added to saved entries.
The four new contract tests pass on both builds. All fourteen focused replay
groups matched. The sorted oracle results matched t07 byte for byte (27,574
passes and 161 pending). Formatting, strict Credo and compilation with
warnings as errors passed.

Stack fell from 8,953 to 8,039 lines. The engine grew by 33 lines this
checkpoint and is 499 lines smaller than t07. Mix xref reports 123 files,
20 compile edges, 263 export edges, 430 runtime edges and six cycles.
Stack's outgoing dependencies rose from 39 to 40. Neither new module is
in a cycle.

All 1,650 ExUnit checks passed (1,648 tests and two properties).

The next candidate is nested payment cancellation. The new traces cancel
the outer action. Add cases where cancelling an inner mana ability resumes
an existing payment prompt. Compare its refreshed pool, retained activations
and a second cancellation before changing prompt restoration.

## Checkpoint 12 — nested payment restoration

Commit `6bfc63b` records 136 t07 histories. The outer request is a spell,
ordinary ability, special action or another mana ability. A nested payment
can be cancelled or completed. The fixture checks the restored prompt ID,
then cancels again. Both responses, states, event lists and player views are
hashed. The cases include restricted mana, earlier activations and losing a
static spending permission through an irreversible sacrifice.

Commits `9d52017` and `db35981` introduce `Prompt.PaymentResume`. Full rollback
restores the saved prompt verbatim. Other paths refresh mana and update
the activation history as required. The first extraction rebuilt the spell
callback tuple, adding PaymentResume to the largest dependency cycle. Updating
only the context in the existing tuple preserves the callback and removes
that dependency. The largest cycle remains at 15 files.

Four direct tests passed on both builds. All fifteen replay groups matched.
The full sorted oracle results matched t07 byte for byte (27,574 passes,
161 pending). Formatting, strict Credo and compilation with warnings as
errors passed. Stack fell from 8,039 to 7,902 lines. The engine grew by
14 lines. Mix xref reports 124 files, 20 compile edges, 264 export edges,
433 runtime edges and six cycles. Stack has 41 outgoing dependencies.
All 1,654 ExUnit checks passed (1,652 tests and two properties).

## Checkpoint 13 — shared activation payments

Commits `5f5cf81` and `9a4f26b` capture 52 object-cost histories and 16 X
and hybrid payment trees from t07. They exercise both activation entry
points, including invalid answers, cancellations and unsupported costs.
Commits `18c10b9` and `87fe869` consolidate prompt construction and replies.
The activation path still determines the source, callback, message, and
available cost kinds. Crew keeps its power check. The saved continuation
still contains the original module, function and context.

## Checkpoint 14 — shared projections, effects and reports

- `87458ce`, `8a3dfc6` and `461bd6f` compare both meaning report modes
  against t07 for eight named cards and one unknown name. Each mode hashes
  the report term and sorted output paths with their file contents. Shared
  preparation and Markdown formatting now sit below the two grouping modes.
- `18d9d0b` consolidates mana combinations, card name options, replay setup,
  new-target answers and the check for a frozen library top. A mandatory
  retarget retains its own default. Stack supplies its own payment callback.
- `4ba9d85` moves the state view behind the existing projection API. Event
  filtering uses the same view directly. This breaks the cycle between the
  projection and its event filter. Most of the view code moved unchanged.
- `e06b3e0` gives effect handlers a common way to resolve live players
  in turn order starting with the active player. Scry and surveil capture
  every library before emitting private reveals. Each handler still owns
  its continuation and applies the completed batch.
- `cf649c3` and `007c71d` cover 96 special-action continuation cases across
  six costs. They compare the next prompt or error, including selection order,
  exclusion of earlier choices, filtered discards and previous life payments.
  Special actions retain their own error reasons and selected zone keys.
- `553dd88` and `00c6582` share selection checks across effects and costs.
  The two bipartite solvers now construct the same demand graph. Copy effects
  share base calculation while retaining separate event updates.

## Assessment at the end of B

The four dependency cycles remaining at B also existed in t07. They connect
characteristic evaluation and state, action execution, template parsing,
and trigger collection with event application. Breaking these calls would
require decisions about ownership of state or the order of dispatch. Keep
these as separate experiments with dedicated traces. The largest remaining
file, Effects.VM, still owns recorded dispatch clauses and resumable effects.

The next research question is whether agents can find and change one cost
rule with fewer edits outside the relevant module. Compare the same tasks
on both revisions using the same agent setup. Track first-pass correctness,
time, token use and files touched. Count changes to shared helpers separately
because a local edit can now affect several action paths.

## Revision C

The follow-up experiment changes where decisions are made. The largest
change in the dependency graph comes from separating trigger collection
from stacking. The other three cycles retain the same members as B.

| Measurement | B | C |
| --- | ---: | ---: |
| Elixir lines under lib | 141,115 | 140,902 |
| Stack lines | 7,218 | 6,361 |
| Triggers lines | 3,605 | 1,384 |
| Triggers.Collection lines | — | 2,322 |
| Oracle.StepExecutor lines | 8,833 | 7,906 |
| Effects.VM lines | 12,708 | 12,126 |
| Templates.Slots lines | 7,076 | 7,004 |
| Mix xref files | 127 | 136 |
| Compile dependencies | 20 | 20 |
| Export dependencies | 266 | 283 |
| Runtime dependencies | 439 | 464 |
| Dependency cycles | 4 | 3 |
| Largest cycle in files | 12 | 12 |

These are file sizes. For example, Triggers and its new collector together
grew by 101 lines. The overall reduction across lib is 213 lines. The added
module boundaries also increase navigation and dependency counts. A trial
can measure whether agents benefit from having narrower places to edit.

### Ownership

- `2fb94b4` moves casting routes, method and type filters, and timing variants
  into `Stack.CastPlans`. Enumeration and execution both call `available/5`.
  Only execution filters for the requested permission object. Both paths
  use the sorcery timing rule in `Turn.Timing`.
- `065b95a` lets EventPipeline call `Triggers.Collection` after lifelink,
  control changes and combat reconciliation. The collector queues triggers.
  Triggers still orders and stacks them, owns prompts, and delegates the
  public collection and recorded-clause functions.
- `c40c236` moves target translation into `Oracle.TargetRefs`, retargeting
  into `NewTargets`, and allocation and division into `TargetSlots` and
  `TargetDivision`. `TriggerModes` handles the scenario choice queues.
  StepExecutor still submits actions, processes errors and controls retries.
- `59af603` separates departure decisions from VM execution.
  `Effects.Departure` filters participants, accounts for unpaid choices
  and updates offers. The VM runs the effect-specific legality queries
  and resumes the appropriate operation. It owns all saved callbacks.
  Decisions are consumed immediately and never stored in game state.
- `7a75dcd` defines each of 15 closed slots with a set of accepted phrases
  and a sample phrase. Parsing, regex generation, sample values and manifest
  tables use these definitions. Guard expansion preserves the recorded type
  order. The public list of all slot types keeps its existing order.
- `ba7690e` splits VM resumption into clauses and simplifies face-down casting
  after the initial strict Credo run flagged both sites.

### Evidence and limits

- The boundary fixture hashes 24 cast cases, 12 opponent-choice departures,
  the two complete clause tables, and the regex, parsing and sample results
  for the 15 closed types. It includes damage kind's significant trailing space.
- The departure fixture calls the existing VM callbacks directly on 72
  synthetic inputs. It covers both departure roles with zero to three
  permanents. These are callback comparisons, not complete multiplayer games.
- The target fixture compares 4,136 inputs covering division, target slots,
  mode queues, stack references and retargeting. The reference hashes come
  from t07 with seven private StepExecutor helpers exposed on a renamed,
  in-memory module. Repeating the comparison with B's StepExecutor source
  on C's supporting modules produced the same hashes.
- All 2,073 exports on B remain present on C when compared by module,
  name and arity, including generated functions. C has 2,150 exports.
  The additional functions are internal support for the extracted modules.

### Final checks

All 22 replay groups matched. The 27,735 sorted oracle results matched
t07 byte for byte, including 27,574 passes and 161 pending cases. ExUnit
passed 1,664 tests and two properties with seed 1701. Nine new tests account
for the increase over B. Formatting, strict Credo and compilation with
warnings as errors passed. The template data, baseline files, oracle pin,
lockfile and local card data hashes remained unchanged.

These comparisons establish agreement on observed cases. They do not
measure agent performance or prove equivalence for untested interactions.

## Revision D

Use `44d9b24` for the intervention including its tests. The baseline remains
t07. No snapshot caching or reuse was introduced. The [C inventory](revision-c-inventory.txt)
and [D inventory](revision-d-inventory.txt) use the same toolchain and inputs.

| Measurement | C | D |
| --- | ---: | ---: |
| Elixir lines under lib | 140,902 | 141,401 |
| Templates.Loader lines | 6,307 | 1,084 |
| Templates.Matcher lines | 4,614 | 4,506 |
| Templates.Slots lines | 7,004 | 6,997 |
| Layers lines | 3,576 | 2,821 |
| Effects.VM lines | 12,126 | 10,365 |
| Mix xref files | 136 | 155 |
| Compile dependencies | 20 | 36 |
| Export dependencies | 283 | 322 |
| Runtime dependencies | 464 | 507 |
| Dependency cycles | 3 | 3 |
| Largest cycle in files | 12 | 12 |

The extraction adds 499 lines and 19 files under lib. All 2,150 module,
function and arity combinations exported by C are present among D's 2,391.
The additional internal entry points and compile dependencies are a cost of
separating the modules. CostModifiers left the characteristics cycle and
Layers.Base joined it. FaceDown joined the VM cycle. The five-file template
cycle remains. File sizes alone cannot establish whether the next agent
will need less context or produce fewer regressions.

### Where to make changes

| Step | Commit | Responsibility |
| --- | --- | --- |
| D1 | `15f140a` | ManaCost handles subtraction. RuleEffects uses it directly. CostModifiers retains the original API. |
| D2 | `323cb3c` | Effects.PlayerBinding distinguishes a may decision from a payment branch when rebinding controllers in sequences. |
| D3 | `0274588` | Templates.Instantiator substitutes slot values. Templates.Builtins owns matcher tags used during loading. |
| D4 | `dedd775` | Effects.ExecutionContext records lexical events, public object moves and irreversible actions. Ten resume paths share the same update. |
| D5 | `e00e84f` | Layers.Base handles fast characteristics, initial working entries, counters and printed values. |
| D6 | `3023894` | Layers.Dependency orders effects and simulates dependencies with the evaluator supplied by Layers. Layer 6 can still collect new effects after each choice. |
| D7 | `bf03e92` | Templates.Decoder separates fields, expressions, costs, triggers, options, replacements and instructions. Loader assembles the library and exposes the combined clause manifest. |
| D8 | `9202e6e` | Slots shares literal and slotted subject matching and quoted ability lookup. Matcher shares clause lowering and trace assembly for delayed and reflexive triggers. |
| D9 | `cbcd680` | Effects.Copy, FaceDown, ObjectChoices, OptionalPayment and Permissions own mechanic-specific logic. The VM retains dispatch, prompt callback identities and the decision to step or resume. |

The 2,402-line Instructions decoder keeps the recursive operation, ability
and modification grammar together. ClauseRecorder rejects duplicate manifest
groups across decoders. The aggregate is compared with the original manifest.
The source patterns for six existing mutations moved in `0868da4`. Reading
closed tables directly outside guards allows a reloaded keyword table to
reach all decoders. Each changed pattern matched once and an isolated
in-memory check confirmed each mutation changed its targeted result and
that restoring the source restored the result. This checks insertion only.
A full mutation campaign remains separate from the revision comparison.

### Replays and limits

- The [layer and VM replay](../../scripts/architecture/layer_vm.exs)
  compares 96 player bindings, 40 batch updates and 48 layer scenarios.
  It exposes selected private t07 functions in a temporary module when
  generating reference data. The engine has no test-only entry points.
- The [face-down replay](../../scripts/architecture/face_down.exs) compares
  40 runs through manifest, cloak and manifest dread, including empty
  zones, invalid answers, both players' views, saved callbacks and the
  next instruction.
- The [compiler pool replay](../../scripts/architecture/compiler_pool.exs)
  hashes the complete ordered coverage reports in 130 batches. The pinned
  pool has 32,454 cards and 59,200 abilities. 12,815 cards compile.
  Unmatched cards, trace data and blockers are part of the comparison.
- The first report comparison found reordered keys in printed maps after
  splitting Loader. Elixir's default inspection of small atom-keyed maps
  depends on atom allocation order. The report replay now interns seven
  keys in t07 order before either engine loads. Both checkouts reproduce
  the original four hashes under that condition. No reference hashes or
  production formatting were changed. Uncontrolled VM startup can still
  change the order of keys in rendered Markdown.

### Final checks

All 24 quick replays and the full compiler pool matched. The sorted oracle
results matched the t07 binary byte for byte across 27,735 cases, including
27,574 passes and 161 pending cases with their reasons. ExUnit passed 1,671
tests and two properties with seed 1701. Seven new tests cover the ordering
of independent, cyclic and dependent effects, deferred payments, controller
scope and event accumulation. Compilation with warnings as errors, formatting
and strict Credo passed. The frozen inputs matched the reference hashes.

This establishes agreement on the exercised cases. The effect on local
agent performance remains an open research question.

## Revision E

E continues from D with the same frozen inputs. The [module guide](OWNERSHIP.md)
is the implementation index. The numbered core notes retain their historical
descriptions.

| Change | Decision moved | Boundary retained |
| --- | --- | --- |
| E1–E2 | Explicit mana plans and trigger answers | StepExecutor submits actions, continues prompts and handles failures. The search bound and fallback order stay intact. |
| E3 | Optional action tags, guard descriptions, legality and movement queries | The VM executes instructions. Runtime bindings still evaluate separately from descriptions. |
| E4 | Trigger reference scope and recursive checks | Validator retains the validation entry points and aggregate clause manifest. |
| E5 | Simultaneous graveyard ordering and chooser departures | EventPipeline owns callbacks and event emission order. |
| E6 | Replacement reservations, pause and completion | Departures record shields only. Normal completion also reserves life and returning objects. |
| E7 | Library struct, subject decoding and field helpers | The struct keeps its module identity. The decoder no longer needs Loader for these fields. |
| E8 | Matching on prepared values and shared rules wording | Predicate assembles live and last-known contexts. Projection keeps its existing entry points. |
| E9 | Mutation target checks and module navigation | The oracle, worker and existing mutation names stay fixed. |

### Structural results

The characteristics cycle fell from 12 files to nine and the template cycle
from five to four. The 12-file runtime cycle remains. Across the whole graph
compile dependencies rose from 36 to 40. The library grew from 155 to 166
files and from 141,401 to 141,597 lines. The VM shrank by 660 lines,
StepExecutor by 903 and Validator by 480. Much of the reduction in
Projection.Descriptions is a move into the 1,833-line RulesText module.
All 2,391 exported module, function and arity combinations in D remain
among E's 2,483 exports, including generated functions.

### Mutation checks

Run `mix preme.mutate --check` after local data setup. The [t07
manifest](t07-mutations.txt) lists each original name, source match count
and insertion status. The check follows the worker's byte matching rules.
It rejects missing or duplicated names, no-op replacements, changed target
counts and switches between ready and skipped status.

Of 312 probes, 259 had usable targets at t07. The 53 historical skips
comprise 47 absent patterns and six ambiguous patterns. Five absent and
one ambiguous pattern target YAML. The remainder target Elixir. Keep these
out of the comparison until their intended scope is reviewed separately.

D retained 223 usable probes. E9 restored the missing 36 and another 12
displaced by E. Forty repairs changed only the path. Eight needed revised
source patterns. The repeated cost selection probe now hits two sites
instead of three because ordinary and mana activations share a check.
The pile probe stays at the face-down split call to avoid changing other
partitions. All 48 repaired mutations compiled individually in memory.
This measures insertion and compilation. A full mutation campaign would
be needed to determine which defects the oracle catches.

### Replays

The [additional replay](../../scripts/architecture/revision_e.exs) compares
200 payment searches, 24 replacement completions, 40 optional action tags
and guards, 120 trigger reference checks and 16 graveyard scenarios.
For t07 it compiles the original private search and bookkeeping functions
in a temporary module and reconstructs the two completion paths around
them. The 24 cases therefore cover bookkeeping separately from full
pipeline execution. Three ExUnit tests cover completion modes, partial
plan contexts and the scope of mandatory named moves.

### Final checks

All 25 focused replay groups and the 130 compiler batches covering 32,454
cards matched t07. The sorted oracle result binary was byte-identical for
27,735 cases, including 27,574 passes and 161 pending cases with reasons.
ExUnit passed 1,674 tests and two properties with seed 1701. Formatting,
compilation with warnings as errors, strict Credo and frozen input checks
passed. The report replay uses the same key ordering setup described in
revision D. No local agent runs are included in these measurements.
