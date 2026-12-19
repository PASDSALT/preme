# Vintage cycle 17 — Conspire and Casualty

PREME bfe62c8 pins Oracle 3ddeadb. Library 0.51.0 adds **14 complete
cards** on the November 27, 2026 snapshot. **13,284 of 32,454 Vintage
cards compile (40.93%)**, leaving 19,170. Both Tier 3 changes link an
optional cost to a specific cast trigger.

## Scope and meaning

The forecast, dry run and release agreed on 25 new matches. Independent
reviews checked the printed lines, face, normalized text, effective zone
and generated effects. Across 59,200 ability rows, all 34,520 earlier
matches and all 13,270 complete cards retained their fingerprints from
c88de1b.

- [Conspire](../test/preme/vintage_conspire_test.exs) matched 11 lines
  and completed Aethertow, Barkshell Blessing, Burn Trail, Ghastly
  Discovery, Gleeful Sabotage, Memory Sluice, Rally the Galadhrim and
  Traitor's Roar. The tests check the effects of both resolutions,
  including the order of attackers put back on a library and the power
  of each target used for damage.
- [Casualty](../test/preme/vintage_casualty_test.exs) matched six lines
  at 1, five at 2 and three at 3. The six completed cards are Dig Up
  the Body, Illicit Shipment, Join the Maestros, Light 'Em Up, Make
  Disappear and Rooftop Nuisance. Tests recover the sacrificed creature,
  search twice, produce two Ogres, damage two targets, counter separate
  spells and draw twice. Commit 01cc7c0 also follows both tapped creatures
  through the skipped untap and the next ordinary untap.

Eleven cards still have unsupported companion abilities. Keyword grants
and Casualty X on Ob Nixilis, the Adversary remain out of scope.

Under the pinned rules 601.2b, 601.2f–h, 702.78 and 702.153, the player
announces each additional cost separately. Conspire taps two distinct
untapped creatures the player controls. Each must share a color with the
spell. They may share different colors and summoning sickness is irrelevant.
Casualty sacrifices one controlled creature with current power at least
the printed number. A tapped creature qualifies. Each paid instance
triggers once. The trigger can copy the original even after it has been
countered. A copy can take new targets and creates no new cast event.

## Review and discrimination

The [Conspire review](../test/preme/vintage_conspire_review_test.exs)
at eacc005 and 88d9b2b checked 21 pairs with repetition for each of
three color sets. Nine of 63 cases allowed payment. A crowded board
covered all six ordered choices among three eligible creatures. Other
cases included both hybrid payments, stolen helpers, cancellation,
mana abilities, multiple instances, target departure, countering the
trigger or the spell, and players leaving. A joint test pays Conspire
and Casualty with one shared creature in both printed orders. The tap
must happen before the sacrifice.

The [Casualty review](../test/preme/vintage_casualty_review_test.exs)
at 0de719a and 6a1a20f checked 60 combinations of threshold, base
power, counters and tapped status, plus both trigger orders and all
four payment choices for two instances. Initial fixture corrections
accounted for a prior control spell in the graveyard and a graveyard
order choice after two sacrifices.

An additional probe found a real prompt defect. With Casualty 1 followed
by Casualty 3 and creatures of power 1 and 3, the first prompt offered
both creatures. The engine rejected the three-power choice on submission.
The regression failed against the old prompt. The engine now offers only
single sacrifices that leave a valid assignment for the remaining costs
and still rejects the impossible reply. The [testing standard](testing-vintage.md)
now calls for completing each advertised choice from the original prompt.

| Independent edits | Printed-card tests | Expanded tests |
| --- | ---: | ---: |
| [Conspire helpers](../scripts/vintage_conspire_helpers_review_faults.json) | 0/5 | 5/5 |
| [Conspire payment](../scripts/vintage_conspire_payment_review_faults.json) | 5/10 | 10/10 |
| Conspire total (8 then 25 tests) | 5/15 | 15/15 |
| [Casualty cost](../scripts/vintage_casualty_cost_review_faults.json) | 3/8 | 8/8 |
| [Casualty ability](../scripts/vintage_casualty_ability_review_faults.json) | 3/3 | 3/3 |
| [Casualty trigger](../scripts/vintage_casualty_trigger_review_faults.json) | 0/2 | 2/2 |
| [Casualty copy](../scripts/vintage_casualty_copy_review_faults.json) | 1/2 | 2/2 |
| Casualty total (6 then 13 tests) | 7/15 | 15/15 |

The printed-card cases paid legal costs and checked results. They missed
all five helper faults, including control and summoning sickness, and
accepted several wrong thresholds. They rarely distinguished a single
instance from several. The expanded cases independently checked the
candidate sets, declined payments and the identity of the source after
it left the stack.

The scorer used seed 17, a private build and a focused card store.
One edit requiring three helpers also caused a test to read a missing
prompt field. That run counted as an error. After asserting the prompt
shape, the repeated plan completed. All 12 baselines and 60 scored
runs completed and each detection had an assertion witness. The scores
precede the untap extension. Repeating all 30 edits against the
expanded suites after the extension and engine refactor produced
30 assertion detections.

Four [Oracle scenarios](../oracle/scenarios/templates/vintage-copy-costs.yaml)
failed to compile on the old library and passed on the new one. They
cover a green and a white helper for Barkshell Blessing, declining Burn
Trail, and Light 'Em Up at and below the required power.

The first full Oracle run exposed one regression in the scenario reader.
All 107 failures across 55 files involved activated abilities. Conspire
had redirected every tap payment to the player's `choose` list. The
activation field `tap` went unused, including when a scenario supplied
an illegal choice. The full engine tests and the four new scenarios
passed despite the regression. Commit e462c92 selects the answer source
by prompt origin. A [mixed regression](../test/preme/vintage_copy_cost_adapter_test.exs)
first failed at Bramblesnap's activation and then passed through the
activation and a copied Barkshell Blessing after the fix.

## Games and replay

Eight games finished in 3,847 steps without invariant findings or prompt
retries. Replay reproduced each outcome. Matching cast and copy object IDs
showed that each paid spell created one copy and every copy resolved.
The table gives casts and resolved copies for each spell.

| Seats in order | Seeds | Burn Trail | Join the Maestros |
| --- | --- | ---: | ---: |
| Black, red | 17, 312, 42 | 8 / 2 | 4 / 4 |
| Red, black | 17, 312, 42 | 6 / 4 | 9 / 8 |
| Green, black, red | 17 | 2 / 2 | 2 / 2 |
| Red, green, black | 312 | 4 / 0 | 4 / 4 |
| Total | | 20 / 8 | 19 / 18 |

The [recurring duels](../test/preme/vintage_games_test.exs) keep both
seat orders at seed 17. Each saw two copies of each spell. The tests
contain the red and black lists. Green used 24 Forest, 12 Bear Cub
and eight each of Llanowar Elves, Runeclaw Bear and Fog.

## Release checks

- About 14 minutes elapsed through the engine commit, including review.
  Scoring and the larger suites continued afterward.
- All 517 Foundations cards compile. Template checks and D5 passed with
  the two existing exceptions. Compiler manifest and pool checks passed.
  The static check verified 416 edits across 78 mutation plans.
- Formatting and strict Credo passed on 31 changed Elixir files after
  extracting keyword and prompt helpers. All 69 checks ran.
- The recurring suite passed 1,037 checks including five properties
  in 347.3 seconds before the adapter regression was added. The
  post-refactor suite passed 148 checks. The focused rerun after
  e462c92 passed 67 checks, including the new regression.
- At seed 17 the final full suite passed 3,010 checks including nine
  properties in 322.9 seconds. These runs overlap. The final coverage
  export matched the original cycle 17 export byte for byte.
- Oracle passed 27,690 checks with zero failures or blocks. All 160
  pending entries matched cycle 16.

## Next cycle

Pair **Squad** (rule 702.157) and **Offspring** (702.175). Grouping
all printed mana costs in the regenerated report gives 10 potential
completions among 14 Squad cards and 12 among 20 Offspring cards.
Confirm these estimates with a dry run. Both require carrying a
payment from a spell on the stack to the permanent that enters.
Test zero, one and repeated Squad payments, Offspring's 1/1 exception,
a countered spell, a countered trigger and re-entry without casting.
Check that token copies do not inherit a payment and trigger again.
