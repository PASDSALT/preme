# Cycle 43 · Effect history across moves and prompts

All four [cycle 40 VM findings](cycle-40.md) now have passing tests
in the [regular suite](../../test/preme/vintage_effect_history_test.exs).
The broader checks also exposed missing prevention, incomplete event
capture and crashes involving two more variable names. These cases use
synthetic effects and do not establish how often printed cards encounter
the defects.

## What each instruction sees

* **Events.** A cascade exiled a card and returned it to the library.
  Both moves appeared in the game log. The enclosing `:let` saw neither.
  [VM](../../lib/preme/effects/vm.ex) now records the exile before the
  cast prompt. The return to the library goes through
  `step_after_emission`, which passes the newly emitted batch to
  `ExecutionContext.after_batch` before continuing. Other direct paths
  including mana, effect registration and reflexive triggers use the
  same helper. A test compares the captured moves with both sides of a
  declined cast prompt. Another checks that mana and a prevention shield
  appear exactly once and a preceding life change stays outside the capture.
* **Objects.** A card returned from a graveyard could be tapped but took
  no damage through the same variable. [Eval](../../lib/preme/ir/eval.ex)
  resolves ordinary damage and prevention recipients with the same
  object tracking used by tap, retaining player references. Exclusion
  compares both sides after following public moves. A trip through hand
  breaks the link. Tests cover damage with a specified source, batched
  damage and a prevention shield followed by independently addressed
  damage. Divisions still use original target keys. Source and
  last-known-information lookups retain their own semantics.
* **Names.** The validator permits atom names. `:"$let_stack"` could
  overwrite event capture. `:"$moved_objects"` and `:"$illegal_vars"`
  could cause map and set operations to crash. [Variables](../../lib/preme/ir/variables.ex)
  gives those three lexical names tuple keys. Other bindings and the
  existing bookkeeping keys keep their representation. Tests cover
  integer, object and event bindings, shadowing, and both replies after
  saving and loading a nested prompt. This does not repair a checkpoint
  that already lost a value to a collision.

## Evidence

On `37feb94`, 14 of the initial 20 checks failed, including errors from
colliding names. Several exercise the same defect. The checkpoint test
was added after repair. The eight original VM probes passed before
retiring their standalone file. Both remaining cycle 40 probes concern
one open question about simultaneous noncombat damage.

```sh
mix test test/preme/vintage_effect_history_test.exs --seed 17
MIX_ENV=test mix preme.mutations tmp/history-43 --plan scripts/vintage_effect_history_faults.json
MIX_ENV=test mix preme.mutations tmp/references-43 --plan scripts/vintage_effect_references_faults.json
MIX_ENV=test mix preme.mutations tmp/bindings-43 --plan scripts/vintage_binding_scope_faults.json
```

The mutation runs used a disposable worktree and filtered snapshot.
The new plans exercise missing, duplicate and unrelated events, stale
object IDs and a raw variable lookup. The existing binding plan now
targets the updated initializer. These checks measure detection of
specific edits, not the rate of undiscovered errors.

All three mutation baselines passed. Assertions detected the nine new
edits and nine prior scope edits. The two new plans also passed a repeat
run with the checkpoint test included.

Full verification passed 3,770 checks with seed 1701. All 25 focused
comparisons, the compiler pool and the Oracle digest matched the frozen
references. Oracle recorded 18,687 passes and 160 pending. The checker
verified 645 edits across 133 plans. The Vintage export matched cycle
42 byte for byte, with 13,623 of 32,454 cards compiling.

**Correction from [cycle 44](cycle-44.md).** The standalone printed
probe failed during fixture setup because the filtered snapshot omitted
Mourning Thrull. Only the synthetic damage probe reached its assertion
in this run. The cycle 44 rerun with the printed cards restored confirmed
the two-trigger result on unmodified cycle 43.
