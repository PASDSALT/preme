# Vintage cycle 05 — Myriad and the five-cycle review

PREME 709678f and Oracle 93de29e started at 13,098 of 32,454 Vintage
cards on the November 27, 2026 snapshot. Library 0.39.0 brings that to
**13,119 (40.4%)** with 19,335 remaining. This was one Tier 3 batch.
The engine needed to put tokens into combat, choose destinations after
token multiplication and track them through a delayed ability.

## Coverage and meaning

The exact-keyword forecast found 13 completions from 19 lines. The
dry run found 30 newly matched lines and **21 completions**. Eight of
the completed cards used keyword lists or grants. The independent
review compared every line to its original name, Oracle ID, face,
line number and text, including two without reminder text. All previous
card and ability fingerprints were preserved.

| Form | Newly compiling | Still missing other text |
| --- | --- | --- |
| Standalone | Banshee of the Dread Choir, Broodbirth Viper, Caller of the Pack, Conclave Evangelist, Dalek Squadron, Goldlust Triad, Herald of the Host, Scion of Calamity, Sumala Rumblers, Tabaxi Toucaneers, Tiamat's Fanatics, Warchief Giant, Wyrm's Crossing Patrol | Chittering Dispatcher, Genasi Enforcers, Gnoll War Band, Hammers of Moradin, *The Master, Multiplied*, Wizards of Thay |
| Keyword lists | Polygoyf, Scurry of Squirrels | Battle Angels of Tyr, Elturel Survivors |
| Static grants | Blade of Selves, Cybermen Squadron, Legion Loyalty | — |
| Other grants | Duke Ulder Ravengard, Firbolg Flutist, Mass of Mysteries | Corporeal Projection |

The [card tests](../test/preme/vintage_myriad_test.exs) exercise all 21
through attacks. They check both instances on Scurry of Squirrels,
the subjects of the grants and which abilities the copies inherit.
The [Oracle scenarios](../oracle/scenarios/templates/vintage-myriad.yaml)
at c3b03ec failed with the old templates and passed with the new ones.
They cover a duel with no eligible opponent and a granted trigger on
the attacker. The multiplayer evidence comes from ExUnit and game replays.

## Which cases distinguished wrong behavior?

The [independent model](../test/preme/vintage_myriad_review_test.exs)
at d83f902 preceded inspection of the engine change and the first tests.
Across two to four seats it chooses every possible defender and every
subset of other opponents with and without Doubling Season. In 34
histories the model expects 12 empty and 22 nonempty resolutions, 42
copies and one delayed trigger per nonempty resolution. It compares
the actual choices, token characteristics, damage, identities and
exile events. An untapped, counter-bearing original with vigilance
and a same-name neighbor distinguish the objects.

Separate cases cover all four pairs of player and planeswalker choices
after doubling, an invalid destination, saving a prompt, bouncing or
stealing the source, countering cleanup and resolving two cleanup
triggers in either order. The bounds exclude arbitrary replacement
chains and multiplayer variants.

The reviewer mapped 17 preselected mistakes to three plans at e394d1b.
At 972e68c the 22 original tests caught 8 by assertion. Eight survived
and one errored. The original score excludes the error.

| Undetected change | Distinguishing case |
| --- | --- |
| Stop after declining | Decline the first opponent and accept the second. |
| Ignore the chosen planeswalker | Send doubled copies to different destinations. |
| Assume the defender sits next | Attack each opponent in turn. |
| Require the source to remain | Return it to hand before resolution. |
| Give the new controller the copies | Steal the source while the trigger waits. |
| Copy the original's counters | Compare its 3 power with the copies' 2. |
| Offer all planeswalkers or also offer creatures | Compare the entire legal set including nearby ineligible objects. |
| Only offer one opponent | Check the second prompt's shape before reading its fields. This originally raised BadMapError. |

At 447ed71 the expanded 33 tests caught **17/17** by assertion. All six
baseline runs passed. There were no stale edits or timeouts. The revised
author test checks the prompt explicitly. The review model
also detects the missing prompt independently. All three plans use seed
17 and a focused card store. To reproduce the expanded checks against
the default store, compile the test build first.

```sh
MIX_ENV=test mix compile
for plan in scripts/vintage_myriad*_review_faults.json; do
  python3 scripts/vintage_mutations.py "$(mktemp -d)" --plan "$plan" || exit 1
done
```

## A defect outside the model

The bounded model held the player list fixed. During exploratory review
an opponent conceded while the attacker was choosing a destination for
a copy. The pending prompt still offered the absent opponent. Moving the
concession to different points also lost a previously accepted copy or
allowed a selected attacker to enter combat against a departed defender.

The [concession tests](../test/preme/vintage_attacking_tokens_test.exs)
at 1eb59e9 reproduced all three failures. The fixture needed a correction
at f7e3ab7 to let surviving defenders answer their own blocker prompts.
The engine now refreshes the choice, preserves committed tokens and
rechecks destinations at entry. A copy without a legal destination
enters tapped outside combat and is still tracked for exile. All five
branches pass. These tests are separate from the mutation score.

## Mixed multiplayer games

Stress decks repeated cards deliberately. They combined Myriad with
earlier mechanics including Equipment, Fabricate and Evolve. Replaying
the saved public actions against the corrected engine reproduced the
three outcomes. Every copy was tracked by ID. No game needed a prompt
retry or raised an invariant finding.

| Seats | Seed | Steps | Turns | Myriad copies | Delayed triggers | Combat damage from copies | Exiled | Died |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 3 | 17 | 880 | 23 | 1 | 1 | 4 | 1 | 0 |
| 4 | 17 | 1,343 | 30 | 2 | 2 | 5 | 1 | 1 |
| 4 | 312 | 1,342 | 30 | 6 | 5 | 6 | 5 | 1 |

The seed 312 game is now in the [recurring suite](../test/preme/vintage_games_test.exs).
It pairs all IDs with delayed triggers and battlefield exits, and requires
combat damage from a copy and at least one exile. The bounded tests check
exact quantities when the board is fixed.

A separate interaction probe equipped Stalwart Aven with Blade of
Selves and Flayer Husk alongside Cloudfin Raptor. The 1/3 copy triggered
Evolve on the Raptor. The equipped original and the copy dealt 2 and 1
damage to different players. Both acquired Renown in either trigger
order. Cleanup left the original, its counter and its designation intact.
The probe is saved with the local run in `mixed.exs`.

## Five-cycle review

The five cycles increased the compiling count from 13,019 to 13,119.
For each of the first four cycles, sort new names by the SHA-256 of
UTF-8 `17:` plus the name and take the first three. The sampled card
records and all their ability records remained identical. We compared
the text with the existing public witnesses for the original mechanic.

| Cycle | Sample | What the replay checks |
| --- | --- | --- |
| 01 | Accomplished Automaton, Syndicate Messenger, Knight of Sorrows | Both Fabricate 1 outcomes and one flying Spirit for each Afterlife 1 death under changed control |
| 02 | Heaven // Earth, Consign // Oblivion, Start // Finish | Second-half costs including X and sacrifice, targets and exile of the whole card |
| 03 | Tyranid Prime, Elusive Krasis, Adaptive Snapjaw | Evolve on another creature with its own instance, plus one counter for each eligible entrant |
| 04 | Necropouncer, Skinwing, Drossclaw | Creation before attachment, exact Germ identity, stats and granted abilities |

The sample did not draw Renown or For Mirrodin! and says nothing about
unrelated lines such as Drossclaw's life loss. The mixed games include
Stalwart Aven and Barbed Batterfist. The full corpus retains the
dedicated tests for both families.

The observation window runs from the cycle 01 local integration on
December 17, 2026 through the cycle 05 pre-merge checks that afternoon.
No confirmed defect attributed to cycles 01–04 surfaced after those
merges in this window. The older Equipment chooser issue fixed in
cycle 04 predated that cycle and affected ten earlier cards. Cycle 05
has no post-merge observation time yet. These are local test results
over hours, with no production telemetry.

### Test strategy and maintenance

| Cycle | New cards | Initial detections | After review | Corpus seconds | Full suite seconds | Maintenance work |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| [01](vintage-cycle-01.md) | 21 | 22/29 | 29/29 | 101 | 313 | Replaced burn with removal to reach Afterlife. |
| [02](vintage-cycle-02.md) | 12 | 6/15 | 15/15 | 116.5 | 310.8 | Added a separate check of nested casting choices. |
| [03](vintage-cycle-03.md) | 26 | 5/24 | 24/24 | 92.2 | 311.5 | Added save compatibility, repeat events and response cases. |
| [04](vintage-cycle-04.md) | 20 | 10/15 | 15/15 | 99.3 | 174.7 | Replayed ten earlier cards with a changed Equipment controller. |
| 05 | 21 | 8/17 | 17/17 | 227.5 | 376.2 | Added a four-player replay and five concession paths. |

The original suites detected 51 of 100 independent edits by assertion.
Expanded suites detected all 100. These are selected rule mistakes with
different difficulty across cycles. The scores measure discrimination on
those examples. They do not predict the percentage of engine defects
caught. Changes outside the bounded models still exposed defects, notably
the nested casting prompt in cycle 02 and concessions here.

Keep the short cycle and independent review. Budget time to change the
world between decisions, especially after a prior choice commits part of
an effect. Exercise the shared path on earlier cards when runtime behavior
changes. These checks target the failures we observed more directly than
additional undirected game volume. Schedule benchmark runs separately
from release suites. Wall times in the table include different levels of
contention. The current corpus and full suite overlapped Oracle and
mutation checks. Neither table column isolates engine speed.

### Fixed workload

Use the same pinned data on both revisions. The [benchmark](../scripts/vintage_bench.exs)
runs a warm-up, three measured duels at seed 17, a three-player game at
seed 17 and a four-player game at seed 312. Each deck is a repeated-card
stress fixture. Store load is outside the game timer.

```sh
ERL_FLAGS="+S 4:4" MIX_ENV=test mix run scripts/vintage_bench.exs
```

All six action logs matched exactly across revisions, including the
warm-up. Outcomes, turn counts and steps matched. Neither build reported
a prompt retry or invariant finding. Both used the same focused snapshot.

| Workload | Steps | Turns | Before | After |
| --- | ---: | ---: | ---: | ---: |
| Duel median | 384 | 13 | 4.728 s | 7.829 s |
| Three seats | 942 | 25 | 16.109 s | 28.608 s |
| Four seats | 1,320 | 30 | 24.526 s | 45.163 s |

The frozen 80-check historical suite at seed 17 also passed both times,
including all twelve sampled names. Its execution time went from 1.7
to 1.9 seconds, or 8.9 to 11.0 seconds including setup.

A second run of the original 709678f build immediately after the
comparison took 7.435 seconds for the median duel, up from 4.728
seconds on that same build. The new build was 5.3% slower than the
repeat control. Host conditions changed substantially, and three
measurements per run cannot resolve whether that smaller difference
comes from the engine. Repeat on a quiet host with alternating revisions
before claiming a slowdown or improvement. Earlier cycles have no
comparable fixed-workload measurements.

## Release checks and follow-up

Implementation, independent review and the four-player replay took
about 14 minutes elapsed with work in parallel. The broader review and
release checks brought total elapsed time to about 24 minutes.
Run artifacts are under `data/runs/vintage-pilot/cycle-05` in the
workspace.

- All 34,262 previously matched lines retained their fingerprints.
  The template checks passed with the two existing exceptions. All
  517 Foundations cards are unchanged. The compiler manifest, Vintage
  baseline, formatting and strict Credo checks passed.
- Oracle passed 27,646 cases with no failures or blocks. All 160 pending
  cases and their reasons matched cycle 04.
- The Vintage corpus passed 605 checks including five properties.
  The full suite passed 2,576 checks including nine properties with six
  parallel cases. Both used seed 17.

For cycle 06, start with **Mobilize N**. The current report estimates
eight completions from twelve affected cards. Verify that each attacking
Warrior can select a destination, then check sacrifice at the next end
step even if control changes. Myriad exiles at end of combat, which
gives a useful negative control. If that fits a reusable mechanic batch,
pair it with **Mentor** (ten potential completions among nineteen).
Check that a token entering after attack declarations cannot be selected
retroactively. If destination handling needs another subsystem change,
keep Mobilize on its own. Dredge leads the raw ranking at eleven of
fourteen and needs a separate draw replacement review.
