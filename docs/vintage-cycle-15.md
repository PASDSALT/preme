# Vintage cycle 15 — Fog and defensive instants

PREME ad5d7aa pins Oracle 04c9a35. Library 0.49.0 adds **29 complete
cards** on the November 27, 2026 snapshot. **13,261 of 32,454 Vintage
cards compile (40.86%)**, leaving 19,193. Both batches were Tier 3.

## Coverage and meaning

The forecast counted ten completions per family. The shared Fog clause
also reached two compound spells, six activated abilities and one
trigger. The dry run and final library agreed on all 37 new ability
fingerprints. All 34,471 existing matches across 59,200 ability rows
and all 13,232 previously complete cards retained their fingerprints
from cd37211. Independent review compared the 37 new matches with the
printed lines, effective zones, costs, targets and instructions.

### Fog

The existing prevention mechanism now accepts a global scope. It covers
combat damage to players, creatures and planeswalkers until cleanup,
including creatures that enter after resolution. Targeted prevention
retains its original set of objects. The [19 card tests](../test/preme/vintage_fog_test.exs)
exercise both sides of a block and an unblocked attacker.

| Cards | Additional observation |
| --- | --- |
| Fog, Darkness, Holy Day, Pause for Reflection, Moment's Peace, Constant Mists, Root Snare, Lull, Haze of Pollen, Angelsong | Normal casts using printed mana costs |
| Respite, Blessed Respite | Life for two attackers or the targeted player's graveyard shuffled into their library |
| Kami of False Hope, Spore Frog, Knight-Captain of Eos | Sacrifice the source or a separate Soldier |
| Spore Flower, Spike Weaver, Dawnstrider | Remove three spore counters, pay and remove a counter, or pay, tap and discard |
| Leery Fogbeast | Triggers on becoming blocked |

Separate probes exercised flashback, buyback, convoke and cycling all
three cycling spells. Cycling drew a card and combat damage still occurred.
Clinging Mists, Jaheira's Respite, Tangle and Winds of Qal Sisma still
have unsupported lines. Nine further cards with the sentence embedded
in more complex wording were unchanged.

### Defensive instants

A declaration records which players were directly attacked. The record
survives removal of attackers and resets for a new combat. Attacking a
planeswalker and entering the battlefield attacking do not add a player.
Ordinary casting and offers during resolution consult the same restriction.
The spell still needs permission to be cast.

The [ten card tests](../test/preme/vintage_attacked_test.exs) check
early rejection, a legal cast and the printed effect for Assassin's Blade,
Champion's Victory, Defiant Stand, Eightfold Maze, Just Fate, Rally the
Troops, Remove, Scorching Winds, Treetop Defense and Warrior's Stand.
Command of Unsummoning, Deep Wood, Heavy Fog and Harsh Justice each
gained the restriction but still lack another ability.

## What the first tests missed

The reviewers froze cases independently before reading the implementation
and author tests. Each of five plans ran against the original and expanded
suite at seed 17 on a stable build with a focused card store. All ten
baselines and 68 edited runs completed. Every detection had an assertion
witness. The exploratory probes and game runs are outside these scores.

| Batch | Original tests | Detected | Expanded tests | Detected | Independent cases and plans |
| --- | ---: | ---: | ---: | ---: | --- |
| Fog | 19 | 9/17 | 27 | 17/17 | 67f9336 and a6f6532 |
| Defensive instants | 10 | 2/17 | 23 | 17/17 | d3c97e7 and 50fb325 |

The [Fog review](../test/preme/vintage_fog_review_test.exs) caught eight
survivors involving the combat flag, planeswalkers, unpreventable damage,
source identity, caster departure and three shield ordering mistakes.
Ten histories varied resolution time and blocking around double strike
and lifelink. A matrix of 24 damage batches varied amount, recipient and
flags after resolving Fog. The unpreventable combat flag was supplied at
the replacement planner boundary. A later Lightning Bolt revealed how
much finite protection remained after choosing between two shields.

All ten original casting tests used the same direct attack. The
[casting review](../test/preme/vintage_attacked_review_test.exs) held
the spell constant and varied two attackers independently over omission,
two players and two planeswalkers. Across 25 declarations and three seats,
18 windows allowed the spell and 57 barred it. Expectations came from
the declaration. Checks covered discovery, direct attempts, an unrestricted
control and zone changes. Other histories covered bounce, Myriad, extra
combats, repeated casts, alternate costs, free offers and departure.
The 15 survivors included relying on current attackers, confusing owner
with caster and treating the restriction as a timing permission.
Attack reselection and attacks on battles remain outside this model.

Four [Oracle scenarios](../oracle/scenarios/templates/vintage-combat-instants.yaml)
failed on the prior library and passed here. Fog kept Spider Umbra attached
through otherwise lethal combat. Scorching Winds still dealt spell damage
during combat. Treetop Defense remained legal after the only attacker
left. Just Fate was illegal after blocks.

## Games and replay

Eleven games finished in 7,383 steps with zero invariant findings or
prompt retries. Each restricted cast was checked against the original
declaration. There were 18 Just Fate, 20 Scorching Winds and three Remove
casts. Holy Day registered prevention 26 times, Fog five times and Leery
Fogbeast three times.

| Seats in order | Seeds | Restricted casts | Registrations | Damage steps with a measurable difference | Damage difference |
| --- | --- | ---: | ---: | ---: | ---: |
| White, red | 17, 312 | 10 | 5 | 4 | 7 |
| Red, white | 17, 312, 42, 101, 2026 | 15 | 13 | 3 | 12 |
| Green, white, red then red, green, white | 17, 312 respectively | 7 | 7 | 4 | 33 |
| Red, blue, white, green then green, white, blue, red | 17, 312 respectively | 9 | 9 | 4 | 39 |

On 18 transitions to damage with prevention active, the original game
had no combat damage events. Repeating the same pass from a copy of the
state with only combat prevention removed yielded **39 events totaling
91 damage in 15 transitions**. Three transitions still dealt zero.
These comparisons cover a single step each. They say nothing about
which player would win an alternate game.

The first two seeds produced no measurable prevention with white second.
Three extra seeds supplied that missing case. The [recurring duels](../test/preme/vintage_games_test.exs)
retain white first at 312 and second at 42. Each requires a legal
defensive cast and an attacker reaching damage under Holy Day.
The green deck used 24 Forest, eight each of Llanowar Elves, Bear Cub
and Fog, and six each of Spider Umbra and Leery Fogbeast. Blue used
24 Island, 14 Wind Drake, eight each of Remove and Radical Idea, and
six Eel Umbra. The duel tests contain the red and white lists.

## Five-cycle review

From cycle 10 at 86a0a32 through cycle 15, the pool grew from 13,184
to 13,261 complete cards. The local observation window ran from the
evening of December 17 through early December 18, 2026. No new escaped
engine defect attributable to cycles 11–14 was identified in that short
window. We have no production telemetry for this comparison.

| Cycle | New cards | First detections | Expanded | Recurring seconds | Full seconds |
| --- | ---: | ---: | ---: | ---: | ---: |
| [11](vintage-cycle-11.md) | 10 | 7/16 | 16/16 | 281.6 | 375.4 |
| [12](vintage-cycle-12.md) | 9 | 9/17 | 17/17 | 201.6 | 347.5 |
| [13](vintage-cycle-13.md) | 19 | 21/32 | 32/32 | 253.0 | 359.2 |
| [14](vintage-cycle-14.md) | 10 | 5/17 | 17/17 | 272.4 | 399.0 |
| 15 | 29 | 11/34 | 34/34 | 144.7 | 187.5 |
| Total | 77 | 53/116 | 116/116 | | |

The first score retains the cycle 14 test error as a missed detection.
[Cycles 06–10](vintage-cycle-10.md) scored 57/95 and 95/95. Different
fault mixes make a trend hard to interpret. Here, ten spell examples
exercised one positive history. Adding more spells with that history
would have left most mistakes undetected. Keep independent review and
vary the history before expanding the list of examples. The expanded
scores measure sensitivity to known faults within these bounds.

Cycle 11 also caught an older Unleash issue on a borrowed entrant and
a stale forecast in a test. The table uses the corrected full rerun.
Other maintenance included the Jump-start spelling, a card title collision
and unsafe assertions on surviving permanents. The recurring corpus grew
from 778 to 966 checks and the full suite from 2,749 to 2,938. Runs
shared the machine with other work, so use the fixed games for performance.

The new [plan check](../lib/mix/tasks/preme.mutations.ex) verifies 366 edits
and their test paths across 68 plans. Four Aftermath edits needed the
shared casting check and two Modular edits needed more context after
Graft gained identical code. All six were rerun and detected by assertion.
The remaining historical edits received a static check only.

### Older sample

For each cycle from 11 through 14, sort newly complete cards by SHA-256
of the UTF-8 string `17:` followed by the card name and take the first
three. All 12 identities and ability records matched the original release.
The corresponding public behavior tests passed at seed 17.

| Cycle | Sample | Observations |
| --- | --- | --- |
| 11 | Rampaging Rendhorn, Frenzied Arynx, Zhur-Taa Goblin | Counter or immediate attack |
| 12 | Radical Idea, Chemister's Insight, Sonic Assault | Normal casting and Jump-start |
| 13 | Loxodon Partisan, Hunding Gjornersen, Craw Giant | Attack and block bonuses |
| 14 | Spider Umbra, Eel Umbra, Drake Umbra | Protection followed by a second destruction |

### Fixed workload

The [benchmark](../scripts/vintage_bench.exs) ran against both revisions
with the same card subset and four schedulers. Each pass warmed up, then
ran three duels at seed 17, three players at seed 17 and four at 312.
The second comparison ran cycle 15 first after both test suites finished.
All action hashes, outcomes, turn counts and step counts matched.

| Workload | First pass 10 → 15 (ms) | Reverse pass 10 → 15 (ms) | Reverse process reductions (millions) |
| --- | ---: | ---: | ---: |
| Median duel, 384 steps | 7,902 → 5,632 | 4,632 → 4,098 | 462 → 410 |
| Three players, 942 steps | 24,515 → 19,346 | 15,761 → 13,073 | 1,515 → 1,272 |
| Four players, 1,320 steps | 40,024 → 24,645 | 23,716 → 18,745 | 2,232 → 1,789 |

Elapsed time varied substantially between passes. Runner process
reductions fell roughly 11%, 16% and 20% respectively in both orders,
consistent with the shared event snapshots measured in cycle 11.
This comparison spans all five cycles and cannot isolate the cost of Fog.

## Release checks and next cycle

- About 11 minutes elapsed through the engine commit including review.
  Longer checks and scoring continued afterward.
- All 517 Foundations cards compile. Template checks, D5 with its two
  existing exceptions, compiler manifest and Vintage baseline passed.
  Formatting and strict Credo passed on all 19 changed Elixir files.
- At seed 17 the full suite passed 2,938 checks including nine properties.
  The recurring run passed 966 of those checks including five properties.
- Oracle passed 27,683 checks with zero failures or blocks. The same
  160 pending cases remain as in cycle 14.

Take **Enlist** next. The regenerated report estimates nine complete
cards among twelve matches. It reuses the distinction between declaring
an attacker and entering attacking. Test which creatures may tap, when
their power is measured, and whether removal or control changes affect
the bonus. Keep Learn, Cipher and Banding as separate candidates with
ten potential completions each.
