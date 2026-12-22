# Cycle 46 · One batch for damage triggers

The overlaps below record earlier behavior. See [cycle 47](cycle-47.md) for current validation and collection.

[DamageBatch](../../lib/preme/triggers/damage_batch.ex) indexes positive
executed hits by position. Two equal hits in separate slots stay distinct.
For a source hitting a creature for one and a player for two, the source
dealt three, the creature received one, and the source hit two recipients.
All four questions use the same hits. Use `dealt_by`, `received_by`,
`between` and `recipients` for those queries. Source trigger amounts keep
combat and noncombat separate even when the same source did both.

[Collection](../../lib/preme/triggers/collection.ex) visits damage observers
once. Each ability selects candidate groups, then the usual subject and
filter checks apply. Only matched observations get scheduled. Individual
hits keep their positions relative to unrelated events, followed by object
totals in ID order and source totals in first-hit order. Queueing checks
turn limits against live state. Effects and saved continuations still see
the same payload shapes. The [overlap question](decision-review.md#overlapping-damage-triggers)
remains open.

## Evidence and cost

- The [standalone tests](../../test/preme/triggers/damage_batch_test.exs)
  compare 5,832 bounded triples with direct filtering. The [integration
  test](../../test/preme/trigger_snapshot_test.exs) interleaves a tap,
  identical hits and a limited watcher.
- The [comparison with `814fbde`](../../scripts/architecture/damage_batch_parity.exs) matched full collection results for
  all 729 ordered triples from eight hits and a tap. Both creatures had
  the six damage matchers, tap, two alternatives and a limited watcher.
  For three combat hits across two sources and two damaged objects,
  tracing `candidate_trigger_oids/1` counted seven visits before and one
  after. This measures scans only. Totals can still be summed per watcher.
- The three damage and hurt mutation plans caught all 12 seeded faults
  with assertion failures. Run the historical comparison separately with
  `MIX_ENV=test mix run scripts/architecture/damage_batch_parity.exs`.
- The change adds 20 lines to Collection and 77 to DamageBatch. The
  benefit is that hit identity, grouping and ordering are independently
  testable. Adding a damage matcher requires both a candidate selection
  and a subject test. Exercise the pair through Collection.

## Where else can one action match twice?

Run the [diagnostic](../../scripts/architecture/trigger_overlap.exs) with
`MIX_ENV=test mix run scripts/architecture/trigger_overlap.exs`.
Each row uses a single validated ability with two alternatives. Sacrifice
and cycling go through EventPipeline. Declarations and draws go directly
to Collection as completed events.

| Alternatives | Input | Queued subjects |
| --- | --- | --- |
| Sacrificed or one or more sacrificed | One sacrifice | Object, player |
| Same | Two sacrifices by one player | Both objects, then player |
| Dies or one or more sacrificed | One sacrificed creature | Object, player |
| Discard or cycle | One cycling discard | Same new object twice |
| Blocks or blocks a creature | One block | Blocker, attacker |
| Becomes blocked or becomes blocked by a creature | One block | Attacker, blocker |
| Dies or sacrificed | One sacrificed creature | Object once |
| Attacks or attacks alone | One attacker | Attacker once |
| Draws or draws second card | Second draw | Player once |

**Next extraction — sacrifices.** Collection still scans individual
MoveZone events and a separate summary per sacrificing player. Index the
original moves once by pre-departure controller. Preserve the first move
as the batch payload, even if a later move satisfies the predicate. Cover
mixed controllers, control changes, observer departure and delayed death
triggers. Delayed triggers currently read the executed moves directly.

**Separate rules questions.** Cycling produces distinct DiscardCard and
CardCycled events with a shared move. Blocking has one declaration with
object and pair interpretations. A blanket merge by object would lose
repeated hits and miss the blocking case. Decide which combinations the
IR should support and which subject and payload they should expose before
changing counts. These are constructed abilities.

**Current exposure.** Across 32,454 Vintage pool entries, none of the
compiled top-level `any_of` events in `PoolCoverage.analyze_card/4` reports
used the double-match combinations here or in the damage diagnostic.
Thirteen ability lines on compiling cards combined `blocks_creature` and
`becomes_blocked_by`. Both arms name pairs in opposite directions.
The diagnostic combines an object and a pair. This check excludes
abilities created dynamically during play.

**Keep separate responsibilities.** CounterBatch replaces placements with
one selectable group and marks earlier time removals in place. Lifelink
creates a life change per source and beneficiary before collection.
TurnHistory records facts across batches. None of these sends a second
damage summary through trigger collection.
