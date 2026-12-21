# Cycle 38 · Matching a trigger to its counter placement

A creature received one charge counter and three +1/+1 counters
simultaneously. A watcher for +1/+1 counters gained one life when
charge came first and three when it came second. The collector checked
the right kind, then sent the first event in the group to the stack.
The new test checks both orders, resolves the trigger and replays the
priority passes. Both paths gain three.

## Contract

* [CounterBatch](../../lib/preme/triggers/counter_batch.ex) groups
  positive placements by permanent within one event pipeline batch.
  Groups appear in order of first occurrence. A watcher selects the
  first placement satisfying both kind and placer. Multiple eligible
  placements still produce one trigger per subject for that watcher.
  The generic amount keeps the first eligible value. Summing amounts
  would need a separate rule for the ability being implemented.
* Direct placements retain the selected AddCounter. For an entering
  permanent, the payload records its new object ID, kind, amount,
  evaluated controller and original zone change or token creation.
  This lets one token enter with four counters without reporting the
  token count as the placement amount. Spell choices such as X still
  come from the originating event.
* [TriggerAmounts](../../lib/preme/ir/trigger_amounts.ex) owns the
  reference rules used by validation and the payload reads used by
  evaluation. A mixed trigger may read only amounts supplied by all
  alternatives. For example, life loss and player counter additions
  both supply a generic amount. The former takes the absolute life
  delta and the latter takes the number of counters added.

The change applies to newly collected triggers. A pending trigger
saved with the wrong placement cannot reconstruct the missing event.
The reproductions use validated synthetic abilities. No affected
printed card has been confirmed.

## Evidence

Five of the eight [regression tests](../../test/preme/vintage_counter_trigger_test.exs)
failed on `4c71e6d`. Three controls passed. The tests cover mixed kinds
and placers, interleaved permanents, separate batches, multiple tokens,
zone changes, simultaneous damage, player counters, life loss and
invalid references. The first repair lost X on an entering permanent.
An added check caught that regression with X set to seven and a
different counter amount and copy payment.

Run the tests in a configured checkout. Run the mutation plans in a
clean disposable worktree with the same inputs.

```sh
mix test test/preme/vintage_counter_trigger_test.exs --seed 17
MIX_ENV=test mix preme.mutations /tmp/placements --plan scripts/vintage_counter_trigger_faults.json
MIX_ENV=test mix preme.mutations /tmp/amounts --plan scripts/vintage_trigger_amount_faults.json
```

Each plan ran against a filtered local card snapshot after a passing
baseline. All eight injected faults failed assertions. Five changed
selection, attribution, multiplicity, token amounts or entry choices.
Three changed validation of mixed alternatives, the sign of a life
loss or support for player counters. The existing Squad plan needed
a new source match for the payment lookup. Its three edits still
failed assertions, including the case where the source had left play.
These are targeted checks for known risks. They cannot estimate the
number of defects remaining in unrelated interactions.

## Comparison with cycle 37

One of the 25 focused snapshots changed. Comparing the recorded clauses
before hashing isolated the difference to two `extract_subjects/3`
heads for `:counters_put`. The grouped input now uses a struct, and
the direct input keeps the event intact. All other clause records
matched. Only the clauses digest in `candidate-boundaries.txt` changed.

The final quick check matched all 25 comparisons and validated 611
edits across 127 plans. Compiler fingerprints matched. The Vintage
coverage export matched cycle 37 byte for byte with 13,623 of 32,454
cards compiling. Individual Oracle results matched the frozen reference
byte for byte with 18,687 passes and 160 pending.

The combined verifier encountered a module load failure during a
concurrent rebuild. With the build held steady, the separate rerun
of its test step passed all 3,690 checks with seed 1701. Use one build
at a time when running the verification script.

At the end of this cycle, a shadowed integer still produced six life
instead of five. [Cycle 39](cycle-39.md) moved the reproduction into
the regular suite after the fix.
