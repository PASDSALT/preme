# Cycle 37 · Reversing battlefield departures

The [cycle 36 reproduction](cycle-36.md#partial-rollback) found a
gameplay error during partial cancellation. Sacrificing two Lotus
Petals while casting Shivan Dragon and retaining just the second
activation left the mana but erased revolt. Greenwheel Liberator
entered without its two counters. On `6014ec5` that case failed and
the other three combinations of order and prior departure passed.

## What changed

[TurnHistory](../../lib/preme/turn_history.ex) now counts departures
by last controller. The rules evaluator checks whether the controller's
count is positive. [UndoDiff](../../lib/preme/stack/undo_diff.ex)
uses the same per-activation count differences as draws and discards.
Reversing one sacrifice subtracts one even when other permanents left
under the same controller. A turn reset clears the counts.

Keep the quantity through intermediate states. Reducing a count to
a boolean before recording the undo operation loses information that
an outer cancellation can need later. An irreversible shuffle can also
preserve one activation while another is reversed.

## Saved games

Format 10 saves from before revolt default to zero. Saves containing a
controller set establish at least one departure per member. They cannot
supply an exact count of all earlier departures. Old payment logs record
only the first addition to the set. When an earlier reversal would erase
a retained activation's departure, [ManaRollback](../../lib/preme/stack/mana_rollback.ex)
checks that activation's own saved last-known battlefield objects for
the controller. It does not infer prior events from the whole game.

Separate from the generated legacy fixture in the test suite, a local
replay wrote saves using the cycle 36 engine after one and two Petals.
The new engine loaded those saves and produced two counters after keeping
the first alone, the first of two, or the second of two. The last case
failed with just the set-to-count conversion. Keep this compatibility
path while the older payment records remain supported.

## Evidence

Run the [ten regular regression tests](../../test/preme/vintage_revolt_rollback_test.exs)
from a configured checkout.

```sh
mix test test/preme/vintage_revolt_rollback_test.exs --seed 17
MIX_ENV=test mix preme.mutations tmp/rollback-37 --plan scripts/vintage_revolt_rollback_faults.json
```

* The four two-Petal branches agree with paying only the retained
  source, with and without an earlier bounce. The tests also replay the
  cancellation from a saved prompt.
* Shimmering Grotto exercises nested cancellation. The remaining
  graveyard card must have the correct entity even when different
  activation paths allocate different object IDs. A second cancellation
  can undo or retain the surviving Petal.
* Full cancellation restores the starting game. Keeping both activations
  preserves two contributions. The irreversible case sacrifices
  Darksteel Colossus to Phyrexian Altar before and after a Petal.
* Two compatibility cases cover earlier saves and old payment logs.
  Retaining only a newly activated land must leave no departure.
* With three Petals, all six orders and eight retention subsets exercise
  48 paths. Check the remaining battlefield, mana and departure count
  before resolving Liberator and checking its counters.

Both the first nine cases and the final ten detected three isolated
edits on a filtered local snapshot. The edits suppressed subtraction, erased the entire count
during subtraction, or ignored the older payment log. Each failed an
assertion after a passing baseline. These targeted checks are separate
from the natural defect recorded against cycle 35. The tenth test added
the exhaustive three-Petal paths afterward. Across the repository,
125 plans now validate 603 edit locations and their test paths.

## Architecture comparisons

Ten of the 25 focused comparisons matched unchanged. The other 15
serialize turn history or undo records. Before accepting the new
digests, a temporary comparison converted counts to membership and
count deltas to the corresponding set changes immediately before
hashing. All 15 then reproduced their cycle 36 reference digests.
Commit `cb57ecd` records the new hashes. The verifier uses the actual
count representation. The compiler and Oracle references are unchanged.

The two [open synthetic probes](../../scripts/architecture/open_interactions_test.exs)
still fail on a filtered counter trigger's payload and the lifetime
of a shadowed integer binding. Run them separately with
`mix test scripts/architecture/open_interactions_test.exs --seed 17`.
