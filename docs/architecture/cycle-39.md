# Cycle 39 · Restoring effect variables

The last [cycle 36](cycle-36.md) reproduction bound an integer to two,
temporarily rebound it to three and gained life once in each scope.
The VM gained six. It now gains five. The same mistake could replace
an outer list of objects or events with the result of an inner effect.

## Where to look

[Bindings](../../lib/preme/effects/bindings.ex) owns variable scope.
[VM](../../lib/preme/effects/vm.ex) evaluates the initializer in its
parent scope and schedules a restoration frame immediately after the
body. A pending prompt saves that frame along with the remaining
instructions. Resuming either answer continues inside the body and
restores the previous value before the next instruction outside it.

The frame remembers whether the name existed and which variables
referred to illegal targets. An illegal target gives no information
where a legal empty selection can be counted as zero. The optional
action check and the VM use the same object binding logic.

Two kinds of history have to survive a return from an inner body.

* A public zone change may give a card a new object ID. The test moves
  one artifact to exile, moves a second to the graveyard, then uses the
  restored outer reference to return the second artifact to hand.
* When one event producer contains another, each event belongs to both
  producers. The inner result joins the parent capture once, before the
  inner body runs. An optional life loss during the inner producer
  checks both paths through a saved prompt.

A delayed effect starts a fresh VM. Integer references to the creating
scope are captured when the trigger is made. References introduced by
the delayed body stay local. Running the saved effect in the test now
gains 2, 7, 2 and 2. Previously it gained 2 four times.

## Evidence

Run the [scope tests](../../test/preme/vintage_binding_scope_test.exs)
with `mix test test/preme/vintage_binding_scope_test.exs --seed 17`.
Nine of ten failed against `12002ae`. The control for an initializer
with no information already skipped its body correctly. The tests
exercise all four answer pairs at two prompts, replaying from each
checkpoint and checking the resulting events and state.

The [fault plan](../../scripts/vintage_binding_scope_faults.json) ran
on a filtered local snapshot in a separate worktree. After a passing
baseline, assertions caught all nine edits. They changed restoration
timing, variable lifetime, illegal target status, effect history,
nested event counts and delayed capture. These probes measure the
specific failure modes exercised here.

```sh
MIX_ENV=test mix preme.mutations /tmp/scope --plan scripts/vintage_binding_scope_faults.json
```

## Compatibility and comparisons

The new restoration frame is internal to the VM. New saves preserve
it. A save made by an older engine inside an already shadowed body
can lack the overwritten value. This cycle does not reconstruct it.

Only the VM digest changed in the architecture references. A direct
comparison of recorded clauses found one new frame and three clauses
whose environment reads moved into Bindings. The public compiler
manifest, gap report and library action digest stayed the same.

The full verification at `712185e` passed all 3,700 checks, including
nine properties. All 25 focused comparisons and the compiler pool
matched. The plan checker verified 620 edits across 128 plans.
The Oracle results matched the frozen file byte for byte with 18,687
passes and 160 pending. The Vintage coverage export matched cycle 38
with 13,623 of 32,454 cards compiling.
