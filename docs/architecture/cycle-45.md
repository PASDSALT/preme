# Cycle 45 · What escaped the second blind review?

**Keep the independent reviews.** The new tests catch the failures
they were designed to expose. Fresh reviewers still found ways to lose
a payment dependency, check the wrong state or confuse who pays. Two
cases passed before cycle 43 and failed afterward. The review found
both before the next expansion batch.

## Design

The frozen engine and routine tests are `c1cfab0` (cycle 44). Three fresh
reviewers each had a four-minute budget, one each for mana cancellation,
trigger collection and the effect VM. They saw production code but no
test files, prior reports, history or each other's work. They chose their
own probes and could run them against the frozen code. As in
[cycle 40](cycle-40.md), this targets complex interactions. There is no
random sample of games or known denominator of undiscovered defects.

The reviewers reported 24 cases with 13 failures. I added validation to
the constructed rollback abilities. The original enabler had an invalid
empty cost, so the recorded version pays one life. Optional-action replies
now go through `Engine.handle_action`. Those changes preserved the results.
The following table uses the revised probes and seed 17. All versions
used small local card subsets. The tests supply their own game objects.

| Frozen engine | Passed | Failed |
| --- | ---: | ---: |
| Cycle 39, `6162fee` | 13 | 11 |
| Cycle 42, `37feb94` | 13 | 11 |
| Cycle 43, `0a43836` | 11 | 13 |
| Cycle 44, `c1cfab0` | 11 | 13 |

Failure names matched within each pair of rows. One failure changed
from an exception to missing data. These are case counts. A single
lookup problem accounts for three failures in the final row. Cycle 40
had 11 failing cases among 16 original probes, including the then-open
damage question. Comparing percentages across different, deliberately
selected cases cannot tell us whether the defect rate rose or fell.

## What failed on the frozen engine

| Area | Failed cases | Observation |
| --- | ---: | --- |
| [Cancellation](../../scripts/architecture/review_45/rollback_test.exs) | 2 | A retained activation needs a prior untap or counter placement. If it immediately refunds its own cost, selective cancellation undoes the prerequisite while keeping the mana. Keeping all or reversing all works. |
| [Trigger conditions](../../scripts/architecture/review_45/event_test.exs) | 2 | A death condition based on the prior creature count misses the last creature and incorrectly fires on a transition from two creatures to one. Both outcomes survive stack placement. |
| Time counters | 1 | Removing two time counters as one event triggers once. Two simultaneous one-counter removals both see the final zero and trigger twice. |
| Overlapping alternatives | 1 | A single death matches both death and departure arms of one ability. The probe expects one trigger and gets two. Keep this case tagged for interpretation. |
| [Delayed tracking](../../scripts/architecture/review_45/vm_test.exs) | 4 | Three names lose the delayed trigger. An explicitly bound `nil` leaves a trigger with no tracked token. |
| Optional sacrifice | 2 | Eligibility substitutes the chooser for the controller while execution preserves the controller. One legal choice disappears. The opposite arrangement grants three life while the token stays on the battlefield. |
| Validation | 1 | Naming an integer `:__tracked__` incorrectly makes a tracked object reference legal outside a delayed trigger. |

These are synthetic interactions. No affected printed deck or frequency
in self-play has been established. The rollback expectation follows
PREME's existing prerequisite checks. CR 734.1 explicitly discusses mana
spent on retained activations and does not spell out every nonmana
dependency. The death tests use a trigger-time condition under CR 603.10a,
separate from checking an intervening condition again at resolution.
For alternatives, CR 603.2c requires deciding whether the arms denote
distinct occurrences. The two individual arms each trigger once.

## Repair after freezing results

Cycle 43 isolated lexical names from internal keys. A delayed-trigger
reader still accessed the raw map. `:"$let_stack"` and `:"$moved_objects"`
began failing in cycle 43. `:"$illegal_vars"` previously crashed and then
silently dropped the trigger. Switching that lookup alone in memory
recovered all three. The separate `nil` case predated the change.
The validator accepts a bound atom, so the VM now distinguishes a
present `tracked_var` field from an absent field. The
[routine regression](../../test/preme/vintage_delayed_tracking_test.exs)
uses engine setup and changes only the variable name across five cases.

One control passed and four cases failed on the frozen engine in the
new regression file. After repair all five passed. Both edits in the
[tracking plan](../../scripts/vintage_delayed_tracking_faults.json)
were caught by assertions with a passing baseline. On a filtered
snapshot the review now passes 15 of 24, leaving nine failures including
the disputed overlap case. The review files remain outside the routine
suite to preserve the full case set for comparison.

## Printed follow-up

The [scan](../../scripts/architecture/followup_45/scan.exs) searched the
explicit compiled ability templates of 13,623 compiling Vintage cards.
Only Riftmarked Knight matched one of the selected shapes, the last
time counter trigger. The scan does not expand keywords or account for
abilities acquired at runtime. It cannot rule out interactions.

A [separate check](../../scripts/architecture/followup_45/knight_test.exs)
put the printed Knight in exile with two time counters. Removing both
together queued its token ability and the suspend cast ability once
each. Two removals of one in a single batch queued each twice. The
inputs came directly from the event pipeline API. Whether a legal
game generates that split remains open. This is additional evidence for
the same finding and is excluded from the blind counts.

## Reproduction

For frozen results use `15126d8`, which adds the probes and loader
selections to the cycle 44 engine before the tracking repair. For
cross-version runs pass the absolute paths to the review files from
a checkout of each engine. Use the current revision for the printed
follow-up. Expect assertion failures from the standalone cases.

```sh
mix test scripts/architecture/review_45 --seed 17
MIX_ENV=test mix run scripts/architecture/followup_45/scan.exs
mix test scripts/architecture/followup_45/knight_test.exs --seed 17
```

## Detection by test cohort

Run each fault in its own configured checkout on the frozen engine.
The [loader](../../scripts/architecture/replay_fault.exs) replaces
one fragment in memory. Require a complete suite with exit code 2 and
inspect the failed assertions.

```sh
export MIX_ENV=test
mix compile --warnings-as-errors
for fault in phase explore recipient
do
  PREME_FAULT="$fault" ERL_FLAGS="+S 3" elixir -pa "_build/test/lib/*/ebin" \
    -r scripts/architecture/replay_fault.exs -S mix test --no-compile --seed 1701 --timeout 240000
done
```

The unmodified engine passed 3,776 checks with five schedulers. The
three edited runs each completed all 3,776 checks using three schedulers.
Their only failures were assertions in the files listed here.

| One fault at a time | Failures in the previous 3,700 checks | Failures in the 76 new checks |
| --- | ---: | ---: |
| Leave a phased permanent scheduled for return after cancellation | 0 | 5 in `vintage_partial_rollback_test.exs` |
| Drop the exploring controller | 0 | 1 in `trigger_contract_test.exs` |
| Use stale damage recipients | 0 | 4 in `vintage_effect_history_test.exs` |

These reversions were selected from known repairs. The result supports
keeping the tests. It does not measure how well they detect an unrelated
future bug. Freezing the code and comparing file cohorts avoids confusing
the previous engine's behavior with the older tests' detection power.

## Recommendation

Do one focused repair pass before widening card coverage. Start with
optional sacrifice and cancellation. Both can leave a legal-looking
result after an impossible payment. Then cover triggers at the instant
of departure and the last time counter. Settle overlapping alternatives
separately. Reject tracked references outside their scope even when an
ordinary variable has the same name as the validator's marker.

For the next pass, generate paired tests around the observed failure
mechanisms. Compare the players offered a choice with the players
actually charged. Check a kept activation against its prerequisites
even when its cost is immediately refunded. Compare trigger counts
across equivalent groupings of simultaneous events. Run each binding
consumer with ordinary and colliding names. Record first detection by
tests, gameplay or review separately from deliberately injected faults.

## Final verification

The repaired checkout passed `scripts/architecture/verify.sh --full`.
All 3,781 routine checks passed with seed 1701. All 25 focused comparisons
matched with the documented cycle 44 signature change. The compiler pool
and Oracle digest matched, with 18,687 Oracle passes and 160 pending.
The plan checker verified 654 edits across 135 plans. The Vintage JSONL
export matched cycle 43 byte for byte, with 13,623 of 32,454 cards
compiling. No card expansion batches were added in this review.
