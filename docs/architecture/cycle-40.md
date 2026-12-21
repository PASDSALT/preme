# Cycle 40 · What did the new tests catch?

**Known failures are better covered. The rate at which new defects
escape testing is still unknown.** Three fresh reviewers found ten
additional failing checks in the same areas and one unresolved rules
question. All ten failures also reproduce before the repairs. No
regression introduced by cycles 37–39 was identified in these probes.

> [Cycle 41](cycle-41.md) moved the four rollback probes into the
> regular suite. [Cycle 42](cycle-42.md) moved the three trigger reference
> probes there too. [Cycle 43](cycle-43.md) moved the VM probes and
> controls. For the original standalone results use `e893d61`.

## How the review worked

The engine and routine tests were frozen at `6162fee`. The full suite
passed all 3,700 checks with seed 1701. Three reviewers independently
read the implementation of one subsystem each. They had four minutes
apiece to design their own cases without reading test files, history,
prior findings or each other's reports. They could see the production
code. This was a targeted search of risky interactions.

The reviewers supplied 16 cases. Five passed and eleven failed.
Follow-up checks strengthened the fixtures, including using an actual
explore instruction and submitting prompt answers through the engine.
The same assertions failed on all four revisions below. Cross-version
runs used a small local card subset. The final review also ran with
the full snapshot on the frozen engine.

| Cycle | Revision | Passing | Failing |
| --- | --- | ---: | ---: |
| 36 | `6014ec5` | 5 | 11 |
| 37 | `4c71e6d` | 5 | 11 |
| 38 | `12002ae` | 5 | 11 |
| 39 | `6162fee` | 5 | 11 |

These counts describe cases. Several failures may share a cause.
The reviewers deliberately looked for gaps, so the fraction failing
cannot estimate defect prevalence. The findings predate this repair
window. The Vintage batch register remains at cycle 35.

## Did the new tests add detection?

Only three test files changed between `6014ec5` and `6162fee`. All
three were additions. I ran the same 3,700 checks on the frozen engine
with one fault injected at a time and grouped failures by test file.
That keeps the engine fixed and shows whether older tests also detected
each edit. The baseline used five schedulers and the fault runs used
four. All used seed 1701 and a 240-second timeout per test.

| Injected edit | Failures in pre-existing tests | Failures in added tests |
| --- | ---: | ---: |
| Erase the controller's departure history on undo | 1 | 7 |
| Return the first counter placement after matching | 0 | 4 |
| Leave the inner variable bound after its body | 0 | 7 |

All three edits were selected from earlier plans where detection was
already known. Two depended entirely on the new tests in these runs.
The rollback edit is broader than the original defect. It also erases
a departure that predates the payment, caught by
`vintage_retrospective_test.exs`. Counting that edit as a new catch
would overstate the improvement. The comparison measures test additions
on one implementation. It cannot isolate the effect of refactoring.

## What escaped

### 1. Partial mana cancellation

[Three controls within each rollback case](../../test/preme/vintage_partial_rollback_test.exs)
check legal actions, complete cancellation and the result of activating
only the retained source. The plain mana case passes. In the failing
cases, start casting a two-mana spell, activate A then B, and cancel
while keeping B. The mana balance and tap states look correct.

| Side effect | What survives incorrectly |
| --- | --- |
| A phases itself out | The restored permanent is still listed as phased out. |
| A schedules an extra combat | The extra phase stays scheduled. |
| Both abilities cause the same creature to damage itself | One point of damage remains, but the source and victim disappear from damage history. |

These cases use synthetic validated abilities and public actions.
[UndoDiff](../../lib/preme/stack/undo_diff.ex) restores only selected
state fields. It removes damage pairs by set difference, which cannot
distinguish a retained second hit from a reversed first one. Start with
this area. Compare each partial cancellation with executing just the
retained actions. Cover schedule, phasing and history alongside mana,
then exercise both orders, prior effects and a saved payment.

### 2. Trigger values

The [trigger cases](../../test/preme/trigger_contract_test.exs)
test what reaches the stack and resolves. [TriggerReferences](../../lib/preme/ir/trigger_references.ex)
accepts values that [Eval](../../lib/preme/ir/eval.ex) cannot supply.

* Exploring loses the controller's player ID. A gain of two leaves
  the player at 20. Turning face up supplies the player correctly.
* Foretelling emits the new card ID. The trigger loses it and a return
  to hand leaves the card in exile.
* A batch of sacrifices identifies the player but has no unique
  object. Validation accepts a singular object reference anyway.

For every supported event and reference pair, have a test place a
trigger and use the value in a visible effect. Check rejection when
the event cannot supply that value.

### 3. Effect variables and identity

The [VM cases](../../test/preme/vintage_effect_history_test.exs) use
validated effects and constructed game states. Each has a passing
control.

* A cascade exile appears in the event stream but the enclosing
  producer counts zero. The direct exile instruction counts one.
* After exile and return, the chosen permanent resolves to its new ID.
  Excluding that variable still taps both permanents.
* A returned creature is tapped through its variable but receives
  zero of the two damage addressed through the same variable.
* The validator accepts the synthetic variable name `:"$let_stack"`.
  It collides with the internal capture stack and loses both life
  changes. This is a low-priority authoring boundary case.

Check that every producer records executed events. Compare all consumers
of the same object variable after public zone moves. Keep internal
bookkeeping separate from accepted variable names.

### Open interpretation · simultaneous damage

One source damaging two creatures generates two noncombat triggers
with amounts 2 and 3. Simultaneous combat damage generates one with
amount 5. Sequential damage generates two as expected.

A [separate follow-up](../../scripts/architecture/review_40/printed_test.exs)
reproduces the distinction through public actions on both cycles 36 and
39. Attack with Mourning Thrull while controlling Ingris Stingerquill.
In a three-player game both opponents lose one, then the controller
must order two one-life triggers from the Thrull. With one opponent a
single trigger goes on the stack. The three-player path and its prompt
also replay from a save.

The proposed expectation is one trigger for two damage because the
trigger names the source without specifying a recipient. Check CR
603.2c, 700.1 and 120.9 before changing aggregation. Recipient-specific
abilities can legitimately trigger separately for each opponent, as
illustrated by the [Chandra's Spitfire ruling](https://magic.wizards.com/en/news/feature/core-set-2020-release-notes-2019-06-25).
Both cases carry the `interpretation` tag and are excluded from the ten
failures above. The follow-up brings the standalone run to 17 cases
with 12 failed assertions.

## Reproduce

These probes intentionally fail on the reviewed revision. Keep them
outside the routine suite until each expectation has been addressed,
then move the corresponding tests under `test/`.

```sh
mix test --seed 1701 --timeout 240000
mix test --seed 17 scripts/architecture/review_40
mix test --seed 17 scripts/architecture/review_40 --exclude interpretation
```

To reproduce the table, run these commands from a configured checkout
of this review. The [loader](../../scripts/architecture/replay_fault.exs)
compiles the selected edit in memory in a fresh process. Each run should
finish with assertion failures and exit code 2. Inspect the failed test
paths and the final total. A crash or incomplete run is inconclusive.

```sh
export MIX_ENV=test
mix compile --warnings-as-errors
for fault in rollback counter binding
do
  PREME_FAULT="$fault" ERL_FLAGS="+S 4" elixir -pa "_build/test/lib/*/ebin" \
    -r scripts/architecture/replay_fault.exs -S mix test --no-compile --seed 1701 --timeout 240000
done
```
