# First review of local decisions

Compare the [starting report](health-587a0b1.md) and [second report](health-8f508b4.md)
with the [measurement guide](complexity.md). Both use the test environment
and the same toolchain. To inspect the first four extractions use
`git diff 587a0b1 8f508b4 -- lib`. This spans eight engine files and one
development task. No public driver format or saved callback name changed.

## What became easier to check

| Decision | Earlier paths | Owner and facts | What still needs a game |
| --- | --- | --- | --- |
| May undo remove this object or resource? | ManaRollback mixed the board, checkpoints and ordering rules | [ObjectDependencies](../../lib/preme/stack/object_dependencies.ex) sees availability at the rollback base, indexed uses and the proposed retained set | ManaRollback chooses the base and supplies identities. UndoDiff must restore the right objects. |
| Is any mode answer possible? | Spell, activation, trigger placement, refresh and pre-removal each checked the minimum | [ModeSpec](../../lib/preme/mode_spec.ex) gets printed modes, count, repetition and the current legal subset | Stack and Triggers determine eligibility and targetability. Stack-sensitive pre-removal still waits. Unambiguous choices require an additional uniqueness check. |
| Which plan or cost did the player choose? | Two Stack callbacks interpreted identifiers | [CastChoice](../../lib/preme/stack/cast_choice.ex) uses saved plans or payable options at the time of the question | Stack refreshes permissions before a pending plan is chosen. A selected plan supplies costs for later steps. Refreshing an additional cost restores just that question to the queue. |
| Which damage occurrences exist? | Two passes in Collection | [DamageBatch](../../lib/preme/triggers/damage_batch.ex) sees executed hits after prevention. Object totals use sorted IDs. Source totals use first occurrence and separate combat status. | Collection keeps individual hits for recipient-specific triggers and finds observers. |

The mode check has the strongest evidence of reduced duplication. A reviewer
can exercise all five minimum-count decisions by changing one predicate.
Prompt maxima still reflect printed bounds. The validator checks IDs against
the legal subset. For casting, one name can refer to two plans, while
additional costs accept the first matching name. The projected indices
disambiguate both. The [announcement witness](../../test/preme/announcement_refresh_test.exs)
submits both plans and both surviving costs, rejects the filtered index
and checks the life paid. A bystander leaves on either side of the plan
choice. In a separate three-player case, a departing target removes a
mode without changing the question ID. Losing a required mode cancels
once. Losing the condition for an alternative plan invalidates all three
forms of the old reply.

## Evidence and limits

The [bounded models](local-reasoning.md) run with plain Elixir. In temporary
copies of the four owners, each of these edits caused an assertion failure.

| Owner | First edit | Second edit |
| --- | --- | --- |
| ObjectDependencies | Allow restoration by a retained action | Reverse the untap direction |
| ModeSpec | Require more than the minimum | Offer repeatable choices with no legal mode |
| CastChoice | Use a filtered position as the cost index | Accept the first ambiguous plan |
| DamageBatch | Reverse source order | Treat all damage as combat |

The rollback comparison covers 48 checkpoints and 224 responses. These
checks preserve prior behavior. The bounded models make a different claim
about the rule on small inputs. For two seeds and every subset of two
mana sources, the [driver tests](../../test/preme/engine_api_test.exs) also compare the complete state after
sampling then cancelling with cancelling then sampling. Neither verifies every possible game.

The first release check caught stale damage fault locations. Three plans
span grouping and observer discovery. Each edit can now override its plan's
source so the same fault labels and witnesses follow the responsible code.
All 12 faults caused assertion failures after clean baselines. The next
checkpoint also detected all 11 faults in the departure and trigger
snapshot plans. Run the witnesses with separate output directories.

```sh
for plan in damage_batch hurt hurt_review departure trigger_snapshot; do
  MIX_ENV=test mix preme.mutations "tmp/$plan" --plan "scripts/vintage_${plan}_faults.json"
done
```

## How the measurements affected the decision

The library grew by 41 lines. The largest ten files shrank by 56 lines.
Three new runtime edges point to decision owners. Compile and export
edges and the 47, 11 and 4 file dependency groups stayed unchanged.
The standalone set grew from 18 to 23 files, including two existing
specification modules. Counting all 471 additional standalone lines as
newly separated logic would overstate the change.

Keep these signals advisory. The extra edges are easy to explain and
the large dependency group remains a separate investigation. The edits
to fault plans are a concrete cost of moving code that the library graph
misses. For the next review, record which files a reviewer had to open
to locate a decision, which parallel paths they missed and which tests
caught those omissions. Compare tasks of similar scope before claiming
a reduction in review time.

## Trigger observers and overlapping events

Before `9ea522b` three paths in Collection built their own source metadata.
[Observer](../../lib/preme/triggers/observer.ex) now supplies identity and
decides when to capture last known information. Collection still supplies
the object, characteristics and combat status from the selected board. It
checks lost players on the live board, including during a look back.

| Observation | Controller | Last known information |
| --- | --- | --- |
| Before the event | Effective controller or owner | Stored record, otherwise capture before the event |
| After the event | Effective controller or owner | Stored record if present |
| State trigger | Effective controller or owner | None |
| Deferred targeting | Controller at selection | Capture at selection |

Delayed triggers already carry a controller. This table does not apply to
them. The [snapshot tests](../../test/preme/trigger_snapshot_test.exs)
check an object leaving and returning under a different controller. Its
entity stays the same. Its IDs, controllers and last known information
differ. Only the returning source queues a trigger if the prior controller
has lost. The standalone tests cover the four observations with three
controller cases, plus stored and missing records for each observation.

[Occurrences](../../lib/preme/triggers/occurrences.ex) combines the
results of matching alternatives. A death can also be a departure. Two
time counter removals can each contribute an occurrence. The independent
model numbers repeated matches within each arm and takes the first
instance of each numbered match. It agrees on all 2,197 triples of arms
of length zero through two over three subject and payload pairs.

These changes add two runtime edges and 77 library lines relative to
`8f508b4`. The largest groups remain unchanged. The extra types and routing
make this a more expensive extraction than mode availability. The practical
test is whether a future observer change can be reviewed against this
table and its witnesses without tracing all three collection loops.

## Static tool trial

At `9ea522b`, compile the 25 registered files together outside Mix and
apply the eight edits above individually to temporary copies. Compare
each result with the same unmodified files. The following observations
use Elixir 1.20.4 and OTP 29. These faults were chosen to exercise rules
and mostly preserve types. This small sample cannot rank tools generally.

| Check | New diagnostic or failure |
| --- | --- |
| Plain ExUnit models | All eight edits failed assertions |
| Elixir compiler | Ignoring retained actions and ignoring combat status each left an unused variable |
| Credo strict | No new finding. The same three nesting or complexity findings in DamageAssignment and RollbackPlan appeared in every run. |
| Dialyzer | One new warning for the unreachable false branch when replacing the nonempty test with literal true |

The Dialyzer run used a local table for erts, kernel, stdlib and Elixir.
It reported three unresolved remote types in TargetSpec in every run
(GameObject, Player and Predicate). Xref isolation concerns executable
dependencies. Type references can still need external definitions.
Repeat with full type information before adopting a type gate. Keep
compiler warnings and rule witnesses in CI. Use Credo and Dialyzer when
reviewing complicated flows or changing contracts.

## Sampling and review checkpoint

Compare the [final report](health-8f94e7d.md) for this series to the
[starting point](health-587a0b1.md). Across `587a0b1..8f94e7d`, the
standalone set grew from 18 to 25 files. The library grew by 147 lines.
The seven new runtime dependencies include five new rule owners and
two references to existing effect callbacks. The membership of all
three groups of mutually dependent files stayed the same.

The sampler needs to recognize the exact scry and surveil callbacks
before it can reinterpret a pending list as library slots. Their context
is private to the engine. The sampler checks that the recorded slots
still agree with the library, then applies the same permutation used
for hidden cards. A renamed callback or different saved shape will
require reviewing the sampler as well as LibraryChoice. This is the
clearest remaining example of a change spanning two owners in this
series. The [driver test](../../test/preme/engine_api_test.exs) reverses
the other player's library before either choice, compares full sampled
states at four seeds, and plays both replies through the engine.

Keep the current rejection once a private answer exists. A later seat
cannot infer an earlier player's actual partition from the visible board.
A search policy that wants to simulate such decisions can start a branch
before any seat has answered.

### Questions for an independent review

Start with the [ownership guide](OWNERSHIP.md), the two reports and
`git diff 587a0b1 8f94e7d -- lib test`. Record the files needed for
each answer before checking this explanation.

* Which pending questions could present an unavailable mode after a player
  leaves? Is there any minimum-count decision outside the shared owner?
* When two activations change the same object, which facts determine
  whether keeping one prevents undoing the other?
* Which board supplies the controller, last known information and player
  loss status for a source that leaves and returns?
* Would a change to the format of simultaneous private choices fail
  closed? Which production owners and tests would need to change?

Identify one plausible defect that would pass the local tests. Explain
which integration witness would detect it or propose a missing witness.
Report specific paths and affected behavior before considering any metric.

## Independent review of 1035a71

A fresh reviewer traced the code and ran small engine examples before
reading the explanation above. The five mode availability paths did
share one decision. Two failures came from information lost before the
rule ran. A third came from assuming an unfamiliar saved format was safe.

| Decision | What the reviewer reproduced | Repair and evidence |
| --- | --- | --- |
| Retain an activation | An initially tapped artifact required a one-life untap, then tapped and sacrificed itself for mana. Keeping it refunded the life because the final board had no tap to compare. | Stack passes successful tap events to ManaRollback before applying the remaining costs. [Payment tests](../../test/preme/mana_prerequisite_test.exs) cover uninterrupted sacrifice and a pause to order the graveyard. |
| Rebuild a pending plan | A conditional one-life alternative disappeared. The same question and answer could now buy a four-life plan. | CastChoice retains one slot per surviving plan and never reuses a retired slot. [Local tests](../../test/preme/stack/cast_choice_test.exs) cover duplicate costs and successive refreshes. [Engine tests](../../test/preme/announcement_refresh_test.exs) check tagged and numeric replies, life paid and activated mode refresh. |
| Sample a library choice | An empty library counted as a private answer. A renamed pending field could retain the real hidden cards and a malformed entry could crash. | LibraryChoice owns the decoder. It distinguishes automatic empty completions from private choices and rejects unknown shapes. [Driver tests](../../test/preme/engine_api_test.exs) exercise both effects across three seats and incompatible saved formats. |

A full response comparison also caught the tap record appearing in
standalone mana prompts. Only activations during payment need that record.
The original cost event fixture matched once this distinction was made.
The [rollback replay](../../scripts/architecture/rollback_parity.exs) loads
the historical Stack alongside the historical ManaRollback so both sides
of the old recording call agree.

The follow-up report at `7a539e1` has the same 25 standalone files and
the same dependency groups. The repairs changed the facts reaching the
rules. For the next review, follow one fact through a pause, a disappearing
object or an invalidated choice before deciding whether its contract is
sufficient. A graph cannot show a missing event or a reassigned reply ID.

### Open review of overlapping damage triggers

Keep validation and trigger counts unchanged pending a separate rules review.
This is a supported intermediate representation that can be constructed
directly. No published card was identified as affected.

The [diagnostic](../../scripts/architecture/damage_overlap.exs) validates
a single `filter: :self` ability with `event: {:any_of, [total, recipient]}`
and applies a simultaneous batch through EventPipeline. Run it from PREME.

```sh
MIX_ENV=test mix run scripts/architecture/damage_overlap.exs
```

Use either `:deals_damage` or `:deals_combat_damage` for the total arm.
The first combat hit deals one damage to the recipient named in the
second arm. The split case adds two damage from the same source to the
other recipient in the same batch. Both total arms produce these results.

| Recipient arm | Hits | First queued subject and amount | Second queued subject and amount |
| --- | ---: | --- | --- |
| `:deals_combat_damage_to_player` | 1 | Source, 1 | Source, 1 |
| `:deals_combat_damage_to_player` | 2 | Source, 1 | Source, 3 |
| `:deals_combat_damage_to_creature` | 1 | Damaged creature, 1 | Source, 1 |
| `:deals_combat_damage_to_creature` | 2 | Damaged creature, 1 | Source, 3 |

[DamageBatch](cycle-46.md) now selects hit and total observations from
one batch. Occurrences.union combines arms within one observation. A rule for this
overlap must specify the number of occurrences, which object is named,
and which amount an effect reads. Grouping by subject alone would lose
distinct hits and would miss the two subjects in the creature case.
Review the meaning of the combined event before deciding whether to
support it or reject it at validation. The diagnostic prints observations
without asserting that today's behavior is correct.
