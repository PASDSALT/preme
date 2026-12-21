# Cycle 42 · Which player or object did a trigger name?

The [cycle 40 review](cycle-40.md) found three mismatches between
validation and resolution. Checking the other event shapes exposed
two more. All five reproduced on `16c4cc0` with synthetic abilities.
We have no estimate of how often they affect printed cards or games.

| Event | Failure before repair | Expected result |
| --- | --- | --- |
| Explore | The effect gave nobody life. | Use the controller recorded at completion. |
| Foretell | The card stayed in exile. | Match the player and use the new ID of the exiled card. |
| Batch sacrifice | Validation accepted a reference to one permanent. | Allow the player, even when the batch retains the first move as evidence. |
| Investigate | Validation accepted a reference to one Clue. | Allow the player regardless of the number of tokens created. |
| A permanent ceases to exist | A leaves trigger lost the departing controller. | Read the controller from last known information as for a zone move. |

## Keeping validation and resolution aligned

[TriggerReferences](../../lib/preme/ir/trigger_references.ex) registers
the 37 atom events and declares their singular references together.
The validator uses those keys. Three parameterized families still
have separate argument checks. [Eval](../../lib/preme/ir/eval.ex)
resolves identities from the subject and event. A player subject
normally prevents borrowing an object from a constituent event.
Foretell makes a specific exception for the matching player's card.

The [tests](../../test/preme/trigger_contract_test.exs) give independent
expectations for all 40 shapes, including one example per parameterized
family. They check the intersection of available references for 1,482
ordered pairs of distinct alternatives. State triggers cannot participate
in alternatives. This checks the reference calculation alone. Filters
and other constraints can still rule out a combination.

The runtime checks use synthetic watchers. Most supply event payloads
directly to collection, inspect the ability on the stack and check life
after resolution. Explore runs through the effect VM. Foretell, sacrifice
and departures run through the event pipeline. These cases do not cover
all event producers, filters, target choices or intervening conditions.

## Reproduce

```sh
mix test test/preme/trigger_contract_test.exs --seed 17
MIX_ENV=test mix preme.mutations tmp/identity-42 --plan scripts/vintage_trigger_identity_faults.json
MIX_ENV=test mix preme.mutations tmp/references-42 --plan scripts/vintage_trigger_references_faults.json
```

The mutation runs used a disposable worktree with a filtered local
snapshot. Both baselines passed. Assertions caught all eight edits,
including borrowing the first sacrificed permanent and accepting a
reference supplied by only one alternative. These are deliberately
chosen faults and give no estimate of the unknown defect rate.

The standalone cycle 40 scripts now have four passes and six failures.
Four failures concern the effect VM. Two probe the same open question
about simultaneous damage.

## Verification

All 3,749 checks passed with seed 1701, including 39 in the new file.
The 25 focused comparisons, compiler pool and Oracle result digest
matched the frozen references. Oracle recorded 18,687 passes and 160
pending. The plan checker verified 636 edits across 131 plans.
The Vintage JSONL export matched cycle 41 byte for byte, with 13,623
of 32,454 cards compiling.

**Correction from [cycle 44](cycle-44.md).** The standalone printed
probe failed during fixture setup because the filtered snapshot omitted
Mourning Thrull. Only the synthetic damage probe reached its assertion
in this run. The cycle 44 rerun with the printed cards restored confirmed
the two-trigger result on unmodified cycle 43.
