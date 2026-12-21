# Cycle 41 · Cancelling part of a mana payment

A player activates A then B to pay for a spell. They cancel the spell
and keep B. For independent, reversible activations, the result should
match activating only B and keeping it on cancellation. The player
can have the right mana and the right tapped permanents while the
game still has the wrong phase schedule or damage history.

## Four failures

The [cycle 40 review](cycle-40.md) supplied the first three failures.
Testing another cancellation after a saved payment exposed the fourth.

| Reversed action | What went wrong | Repair |
| --- | --- | --- |
| Phase out a permanent | It was live and scheduled to return, which could make a saved game fail to load. | Remove the scheduled return for each restored ID, including indirectly phased attachments. |
| Schedule an extra combat | Combat still occurred after reversing the activation. | Record the added phases per anchor and subtract only those occurrences. |
| Deal damage from the same source to the same victim twice, keeping the second hit | Damage remained marked but the history pair disappeared. | Record positive object hits even when the pair was already present. |
| Keep the second deathtouch hit during inner cancellation, then undo it in the outer payment | The creature died with zero damage because its deathtouch flag survived. | Transfer the undo record for the flag as well as the history pair. |

[ManaRollback](../../lib/preme/stack/mana_rollback.ex) walks the
activation log backwards. At each reversal the surviving later
activations are available in execution order. [UndoDiff](../../lib/preme/stack/undo_diff.ex)
transfers each first insertion to the earliest retained hit that
justifies it. A source and victim together identify a damage history
entry. Deathtouch only needs the victim. The revised activation record
travels back to an enclosing payment, where the player can reverse it
again. Earlier history outside this payment stays intact.

## What the tests compare

The [regular tests](../../test/preme/vintage_partial_rollback_test.exs)
use validated synthetic mana abilities, a synthetic spell and, for
nested payments, Shimmering Grotto. No affected printed mana ability
has been established.

* Three independent sources give six orders and eight retained subsets.
  Running each with and without prior effects gives 96 comparisons.
  Two sources each cause the same creature to damage itself, add a
  combat, gain life and phase themselves out. A third gains life.
  In the prior-effects case a fourth source already caused a hit,
  added a combat and phased out before the spell was announced.
* Compare every field of the resulting game state with the branch
  that activated only the retained sources in the same order.
  Separately, reload the saved payment and replay the cancellation
  with the original prompt ID.
* The nested test cancels a Grotto payment retaining B and C, then
  keeps B, C or both when cancelling the spell. Its reference branch
  accounts for the one additional prompt ID consumed by the inner
  payment. Replay from both checkpoints.
* Additional controls cover equipment phasing with its host and
  separate sources damaging the same victim. The deathtouch test
  isolates damage so invalid phase records cannot mask the outcome.

These comparisons assume the retained actions are legal in isolation.
A payment depending on earlier mana, a created object or an
irreversible event may require keeping additional activations.

## Reproduce

```sh
mix test test/preme/vintage_partial_rollback_test.exs --seed 17
MIX_ENV=test mix preme.mutations tmp/partial-41 --plan scripts/vintage_partial_rollback_faults.json
```

Use a clean disposable worktree for the mutation run. Eight of the
ten tests failed on `e893d61`. The plain mana case and the control
with distinct damage sources passed. The original deathtouch case
also included phasing. Running it with damage alone confirmed that
the old engine lost the creature even when the checkpoint loaded.

## Compatibility

New activation records include damage pairs and extra phases only
when applicable. Older records still load without these fields, but
they may lack evidence of a repeated hit or a scheduled phase. An
already inconsistent save containing a permanent both on the
battlefield and phased out is outside this repair.

A local compatibility check used a cycle 40 save made after one source
phased out and another produced mana. With PREME modules loaded, cycle
40 left the duplicate return record on cancellation. Cycle 41 restored
the permanent, kept the other source tapped and reloaded the result.
In a fresh process before the relevant atoms were loaded, both versions
rejected the fixture during safe decoding. The decoder is unchanged.

## Verification

Both runs of the [fault plan](../../scripts/vintage_partial_rollback_faults.json)
used a filtered local snapshot in a separate worktree. Each started
with a passing baseline. Assertions detected all eight edits, including
clearing every phase return, discarding all additional combats,
retaining an unrelated hit and failing to carry undo information into
the outer payment. The second run used the isolated deathtouch test.
The three cycle 37 revolt faults also still failed assertions.

The remaining standalone [cycle 40 probes](cycle-40.md) gave four passes
and nine failures. Seven concern triggers or the effect VM. The other
two probe the same open question about simultaneous damage. They stay
outside the regular suite.

Full verification passed 3,710 checks with seed 1701. All 25 focused
comparisons and the compiler pool matched without changing reference
files. The plan checker verified 628 edits across 129 plans. Oracle
results matched the frozen reference byte for byte with 18,687 passes
and 160 pending. The Vintage export matched cycle 39 byte for byte
with 13,623 of 32,454 cards compiling.
