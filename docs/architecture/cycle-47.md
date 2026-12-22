# Cycle 47 · What counts as one trigger?

**Represent game facts once. Give each rule a locally testable interpretation.**
The unit of an occurrence comes from the ability's wording (CR 603.2c
and 700.1). The engine can use the same declaration to count affected
attackers or blocker–attacker pairs. Two equal-looking hits in different
event positions remain separate.

## Decisions

| Definition | Outcome |
| --- | --- |
| Cycle or discard | Keep the discard as the occurrence, including for a cycling cost. A separate cycling ability still sees the cycle number. |
| Dies or leaves | A death contributes one departure. Distinct moves still count individually. |
| Draws or draws the second card | The second draw contributes once. |
| Attacks or attacks alone | A sole attacker contributes once. |
| Deals damage or deals combat damage | The same combat source total contributes once. |
| Deals combat damage to a player or to a creature | Each qualifying hit contributes its own subject and payload. |
| Enters or receives counters | Entry and placement are independent, even if both name the same object and originate in one move. |
| Blocks a creature or becomes blocked by a creature | Keep the two directions of combat pairs. |
| Individual time removal or final removal | Removing three counters down to zero contributes three occurrences. |

**Reject incompatible units at validation.** The IR validator returns
`{:error, {:ambiguous_trigger_grouping, arms}}` for the following combinations
in either order, including within longer lists.

- A source damage total and a combat hit to a player or creature.
- An individual departure (dies, leaves or is sacrificed) and a group of
  sacrifices by one player.
- Blocking and blocking a specific creature, or becoming blocked and
  becoming blocked by a specific creature.
- Individual attackers and a count for the whole declaration.

This is an IR support decision. No ruling was found assigning a unique
payload to the hypothetical mixed damage ability. For two damage to a
blocker and three to a player, the author can express a **source total
of five** or a **player hit of three**. Use two abilities when the text
actually specifies two independent triggers. Existing queued payloads
and saved callbacks keep their shapes. Callers that assemble IR directly
must validate it. The engine does not migrate old unvalidated definitions.

The November 2026 rules and card rulings give useful independent examples.
The April 18, 2017 ruling for Archfiend of Ifnir directly resolves cycling.
Alela, Artful Provocateur (October 4, 2019) counts one cast even when the
spell satisfies two types. Angel of Deliverance (April 8, 2016) counts
one damage event across recipients. Fiend of the Shadows (January 22,
2011) counts individual players. The [prior pool review](cycle-46.md)
found no compiled top-level ability with the ambiguous combinations.

## Where to make a change

[Definition](../../lib/preme/triggers/definition.ex) maps 39 event tags
to domains and units. The matcher and its arguments supply the predicate.
[Observation](../../lib/preme/triggers/observation.ex) selects which arms
use each board. [Occurrences](../../lib/preme/triggers/occurrences.ex)
uses the unit, subject and repetition within one observation to merge
alternatives. This identity is temporary. The first qualifying payload
survives and the queue receives the existing subject and payload pair.
Only alternatives of the same ability share that identity.

| Owner | Facts and scope |
| --- | --- |
| [Damage](../../lib/preme/triggers/damage.ex) | Check hit predicates and expose amounts. DamageBatch indexes hits and orders queries without knowing matcher names. |
| [Discard](../../lib/preme/triggers/discard.ex) | Read executed discard and cycle events. Definition drops the redundant cycle predicate when both are present. |
| [Departure](../../lib/preme/triggers/departure.ex) | Index original moves by position and pre-departure controller. Match all observers once on the earlier board. Queue groups in first-sacrifice order after damage totals. Keep the first move as payload when any object qualifies. |
| [Combat](../../lib/preme/triggers/combat.ex) | Interpret declarations as combatants, pairs or a declaration count. |
| [Counters](../../lib/preme/triggers/counters.ex) | Observe placements and removals. CounterBatch keeps placement origins and distinguishes earlier time removals. |
| [PlayerActions](../../lib/preme/triggers/player_actions.ex) | Observe life changes, draws, steps, foretelling and investigating. |
| [Permanents](../../lib/preme/triggers/permanents.ex) | Observe entries, tap transitions, exploration, turning face up and plotting. |
| [Spells](../../lib/preme/triggers/spells.ex) | Observe casts, nonmana activations and targeting. |

[Subjects](../../lib/preme/triggers/subjects.ex) checks filters and
resolves the subject seen by an effect. [Source](../../lib/preme/triggers/source.ex)
captures observer information. [Collection](../../lib/preme/triggers/collection.ex)
coordinates scans and positions. [Queue](../../lib/preme/triggers/queue.ex)
uses the observed board for conditions and the live state for limits.
[EventObject](../../lib/preme/triggers/event_object.ex) records the
object referenced by the effect before choices narrow the ability.
Deferred targeting, delayed registrations, state triggers and madness
have dedicated paths because their timing and eligibility differ.
Delayed death triggers still receive the executed moves.

When adding a matcher, register its unit, implement its domain predicate
and check its pass, subject references, filter and event eligibility.
Exercise it alone, with an overlapping predicate and with a distinct
occurrence. The registry test compares the ordinary atom vocabulary
with IR.TriggerReferences and checks every recorded extraction clause.

## Evidence

```sh
elixir scripts/architecture/local_rules.exs
MIX_ENV=test mix run scripts/architecture/trigger_parity.exs
MIX_ENV=test mix run scripts/architecture/damage_batch_parity.exs
MIX_ENV=test mix run scripts/architecture/damage_overlap.exs
MIX_ENV=test mix run scripts/architecture/trigger_overlap.exs
```

- [Local tests](../../test/preme/triggers/definition_test.exs) include
  all 64 two-blocker, three-attacker relations, both orders of compatible
  arms, mixed controllers and counter multiplicity. An independent
  [identity model](../../test/preme/triggers/occurrences_test.exs) checks
  2,197 triples, including equal subjects with different payloads.
- [Pipeline tests](../../test/preme/trigger_snapshot_test.exs) check
  cycling against ordinary discards, departing observers, order and limits.
- The [mixed replay](../../scripts/architecture/trigger_parity.exs)
  matched full results on 3,375 ordered triples against `5698708`.
  The [damage replay](../../scripts/architecture/damage_batch_parity.exs)
  matched 729 against `814fbde`. Both use accepted definitions.
  The intentional cycling correction has a separate rules witness.
- The compiler still sees all 44 extraction clauses. The mixed replay
  checks the multiset against `5698708` with one explicit change to a
  recorded body pattern. Final time removal reads the counters map on
  an object without requiring a GameObject struct in the standalone suite.
  The clauses now appear in domain order. The release check accounts
  for that exact digest and the [cycle 44 change](cycle-44.md) while
  leaving the original fixture intact.

## Cost and boundaries

From `5698708` to [cfccda4](health-cfccda4.md), Collection went from
2,347 to 406 lines. The library gained 286 lines across 18 additional
files. The largest remaining filter owner is Subjects at 471 lines.
The standalone set grew from 25 to 38 files, including event structs
and the clause recorder used to verify domain coverage. Those support
files account for many modules in the report. The previously observed
47-, 11- and 4-file dependency groups retain their exact membership.
Passing units into the indexes removed a new three-file cycle found
during review. Dynamic dispatch still needs the domain registry tests.

## Verification

The final full run passed 3,947 tests and properties, 58 standalone checks
and six architecture tests. All 25 focused comparisons and the compiler
pool matched. All 18,847 Oracle results matched, including 18,687 passes
and 160 existing pending cases. The offline run passed 442 checks with
one exclusion. All 43 seeded faults across the 12 updated Vintage plans
were detected by assertions, including two new faults that double-count
cycling and allow mixed units.
