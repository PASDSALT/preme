# Vintage cycle 20 — Ravenous and Devour

PREME f37a8fb pins Oracle 35a9412. Library 0.54.0 adds **14 complete
cards** on the November 27, 2026 snapshot. **13,334 of 32,454 Vintage
cards compile (41.09%)**, leaving 19,120.

## Scope and meaning

The forecast, dry run and release agreed on 31 newly matched lines
and 14 completions. Across 59,200 ability rows, all 34,603 earlier
matches and all 13,320 complete cards retained their fingerprints from
ea487b8. Independent reviewers checked each printed line against its
face, raw and normalized text, parameter, effective zones, compiled
ability and synthesized replacements or triggers.

- [Ravenous](../test/preme/vintage_ravenous_test.exs) matched 12 lines.
  Aberrant, Hormagaunt Horde, Jacked Rabbit, Mawloc, Termagant Swarm,
  Tervigon and Zoanthrope are complete. At X = 5, Mawloc fought a Bear
  Cub and exiled it. Zoanthrope dealt five damage. Each drew one card.
- [Devour](../test/preme/vintage_devour_test.exs) matched nine instances
  of Devour 1, seven of Devour 2 and three of Devour 3. Caldera Hellion,
  Feaster of Fools, Gluttonous Slime, Gorger Wurm, Predator Dragon,
  Thorn-Thrash Viashino and Thunder-Thrash Elder are complete. Each
  sacrificed two creatures. Feaster tapped both for convoke first.
  The Hellion survived its own three damage as a 5/5.

Five Ravenous and twelve Devour cards still have other blockers.
Quality-specific Devour, variable multipliers and separate abilities
that ask what was devoured remain outside this batch. The witnesses
exercise the new behavior on every completion. They do not establish
every unrelated ability.

## Findings and fixes

**Ravenous, Tier 2.** Rules 702.156a and 107.3m use the spell's X for
two purposes. It determines the initial +1/+1 counters and whether the
draw triggers. The [independent tests](../test/preme/vintage_ravenous_review_test.exs)
vary X from zero to seven under ordinary, double and halved placement.
They also cover repeated X costs, Stifle, removal, two instances and
the distinction between spell copies and token copies.

Review reproduced an older error from c3f3985 on the cycle 19 build.
A spell cast for X = 5 entering as a copy of a creature with the plain
X-counter ability got zero counters. The entry copy path now retains
the resolving spell's X while clearing payments tied to the replaced
abilities. It also drops an empty X placement before offering replacement
order. With X = 0, Riot and Doubling Season, the player now goes directly
to Riot's choice.

**Devour, Tier 3.** Rules 614.13a, 701.21 and 702.82 require distinct,
controlled creatures. The [choice handler](../lib/preme/replacements/devour.ex)
stages sacrifices as zone moves in the existing replacement plan.
It reserves each selection across repeated instances, simultaneous
entrants and multiple tokens from one creation event. A graveyard
replacement may change the destination without reducing the count.

The [independent model](../test/preme/vintage_devour_review_test.exs)
enumerated all 32 subsets of a five-object board for each multiplier.
Three of the five objects were eligible. The 24 legal subsets gave
the expected counters and movements. All 72 illegal subsets were
rejected. Other cases check repeated IDs, tokens, ownership, death
triggers, indestructible creatures and reanimation.

When the owner of a borrowed entrant conceded, the choosing player
retained the old source, multiplier and prompt ID. Replanning now
removes the departed object, refreshes the offer and rejects the old
answer. Six additional concession traces varied the departing player
and the outstanding choice. [Cross-mechanic tests](../test/preme/vintage_entry_x_test.exs)
retain both X regressions and a combined Ravenous, Squad and Devour
example. Two simultaneous tokens choose separate sacrifices. The
second cannot reuse the first token's selection.

## Independent scoring

The printed tests at e6c9b09 and the expanded suites ran against the
same final edits on a private compiled build at seed 17. Each unmodified
control passed. All scored detections have completed assertion reports.

| Batch | Printed tests | With independent tests | Independent tests and plans |
| --- | --- | --- | --- |
| Ravenous | 8/15 with 7 tests | 15/15 with 15 tests | 4ba9768, 523e271 |
| Devour | 2/15 with 7 tests | 15/15 with 17 tests | 69207d0, 6645cd3, 64a7778, 9e30c38, 81d8f15 |

Ravenous examples missed edits to counter-based thresholds, multiple
instances, copied X, repeated X symbols, additional costs and source
removal. For Devour, always taking both eligible creatures allowed
counting the entire offer to pass. The examples also missed changes
to eligibility, ownership, death events, repeated choices, rounding
and concessions. The [testing standard](testing-vintage.md) now asks
for a proper nonempty subset, independent legality checks and histories
that separate X from the final placement.

One preliminary Devour edit sent a borrowed creature to its controller's
graveyard. The zone pipeline independently redirected it to its owner
under rule 400.3. An edit dropping that sacrifice replaced this equivalent
case and ran against both suites. The historical Mobilize concession
plan needed a new source fragment after the prompt dispatch changed.
Both of its edits were rerun and detected by the expanded suite.

## Games and replay

Twenty games finished in 12,108 steps without invariant findings or
prompt retries. Replay matched all 146 casts of the four focal creatures
to their entry movements by stack ID. Expected counts came from the
spell's X or from sacrifices in the resolution. Each qualifying draw
was checked against the resolving ability's source and controller.

| Policy and seats | Games | Steps | Ravenous casts / counters / draws | Devour casts / sacrifices / counters |
| --- | ---: | ---: | ---: | ---: |
| Standard duels | 6 | 2,070 | 18 / 36 / 0 | 15 / 14 / 35 |
| Standard three | 2 | 1,479 | 7 / 14 / 0 | 10 / 9 / 24 |
| Standard four | 2 | 2,621 | 10 / 20 / 0 | 9 / 8 / 21 |
| Variable X duels | 6 | 1,884 | 22 / 31 / 0 | 15 / 12 / 29 |
| Variable X three | 2 | 1,452 | 10 / 30 / 3 | 7 / 5 / 13 |
| Variable X four | 2 | 2,602 | 14 / 47 / 4 | 9 / 8 / 21 |
| Total | 20 | 12,108 | 81 / 178 / 7 | 65 / 56 / 143 |

The [recurring duels](../test/preme/vintage_games_test.exs) keep both
seat orders at seed 17. The other duel seeds were 312 and 42. The
standard bot chose X = 2. A test-only policy allocated the available
mana above the two fixed symbols to X. The duels still missed five.
For the second multiplayer set, green used 36 Forest, 12 Aberrant and
12 Tervigon. Seven draws occurred at X = 5 through 8.

The additional decks used 14 Plains, 14 Island, ten Suntouched Myr,
ten Skyreach Manta and twelve Imperial Hullbreachers for artifacts,
and 24 Forest, eight Llanowar Elves, eight Runeclaw Bear, twelve Bear
Cub and eight Fog for Bears. At seeds 17 and 312 respectively the
standard triples used artifacts/green/red and red/artifacts/green.
The variable triples used green/red/Bears and red/green/Bears.
Four-player orders were green/Bears/red/artifacts and the reverse.

## Five-cycle review

Cycles 16–20 added 73 cards to the 13,261 complete at cycle 15. During
the local observation window on December 18, 2026, no new defect traced
to a cycle 16–19 release appeared after merge. The X-copy bug found this
cycle dates to Batch W. This short window has no production telemetry.

| Cycle | New cards | First detections | Expanded | Recurring seconds | Full seconds |
| --- | ---: | ---: | ---: | ---: | ---: |
| [16](vintage-cycle-16.md) | 9 | 6/20 | 20/20 | 208.4 | 410.1 |
| [17](vintage-cycle-17.md) | 14 | 12/30 | 30/30 | 347.3 | 322.9 |
| [18](vintage-cycle-18.md) | 22 | 15/30 | 30/30 | 199.0 | 304.7 |
| [19](vintage-cycle-19.md) | 14 | 15/30 | 30/30 | 300.1 | 362.4 |
| 20 | 14 | 10/30 | 30/30 | 252.7 | 335.1 |

The printed tests caught **58/140** seeded faults. The independent cases
caught all 82 remaining edits. The previous five cycles scored 53/116
and 116/116 on a different mix. The gap is large in both groups. Keep
independent review for reusable mechanics, with particular attention
to choices that are legal individually but interact within a batch.
These results measure sensitivity to the selected faults.

Maintenance included a cold-load timeout in cycle 16, fixed by preloading
cards, and a cycle 17 Oracle adapter regression behind 107 scenario
failures. In cycle 18 review caught payment inheritance across copies,
hidden counts and a bot that overestimated colored mana. The recurring
suite grew from 966 to 1,159 checks. The full suite grew from 2,938 to
3,131. Suite times reflect shared-machine runs with overlapping
coverage and omit some follow-up tests. Use the fixed workload for
engine comparisons.

### Older sample

We sorted each cycle's completions by SHA-256 of the UTF-8 string
`17:` followed by the name and selected the first three. This picked
only Squad in cycle 18. We supplemented the original draw with the
first Offspring card in that order, Splash Lasher. All 13 card records,
27 ability records and compiled meanings including effective zones
matched their original releases. All 13 corresponding public tests
passed at seed 17. Some other abilities received only a meaning check.

| Cycle | Sample | Observations |
| --- | --- | --- |
| 16 | Linebreaker Baloth, Coalition Skyknight, Hexbane Tortoise | Decline or tap a helper, then check power, toughness and damage |
| 17 | Rally the Galadhrim, Dig Up the Body, Burn Trail | Copy two helpers, recover a sacrifice and split damage between players |
| 18 | Galadhrim Brigade, Ultramarines Honour Guard, Imperial Hullbreachers | Pay twice, check two token copies and resulting stats |
| 18 supplement | Splash Lasher | Create one 1/1 token and stun two creatures |
| 19 | Pentad Prism, Crystalline Crawler, Suntouched Myr | Two charge counters, two +1/+1 counters and one +1/+1 counter respectively |

### Fixed workload

The [benchmark](../scripts/vintage_bench.exs) compared cycle 15 (926f677) and
cycle 20 using the cycle 15 subset and four BEAM schedulers. Each pass
warmed up, then ran three duels and a three-player game at seed 17
and a four-player game at seed 312. The first pass ran during
development. The reverse pass used f37a8fb after the full suite, recurring
suite and Oracle finished.

Action hashes, outcomes, steps and turns matched across all four runs.
Each pair below goes from cycle 15 to cycle 20.

| Workload | First pass (ms) | Reverse pass (ms) | Reverse runner reductions (millions) |
| --- | ---: | ---: | ---: |
| Median duel, 384 steps | 5,791 → 6,797 | 5,588 → 5,586 | 410.3 → 414.2 |
| Three players, 942 steps | 19,160 → 24,369 | 18,258 → 18,681 | 1,273.3 → 1,278.6 |
| Four players, 1,320 steps | 29,876 → 30,177 | 27,141 → 27,697 | 1,792.0 → 1,801.7 |

The reverse pass put duel time within two milliseconds and multiplayer
times about 2% higher. Runner reductions increased by less than 1%
on each workload in both orders. The large first-pass timing differences
did not repeat. This comparison spans five cycles and cannot attribute
the small increase to an individual change.

## Release checks

- About 12 minutes elapsed through the engine commit, including independent
  review. The full suites and final performance checks continued afterward.
- The [five new Oracle scenarios](../oracle/scenarios/templates/vintage-entry-sizes.yaml)
  failed to compile with the old templates. All passed with the release.
  Oracle passed 27,705 checks with no failures or blocks and the same
  160 pending scenarios as cycle 19.
- All 517 Foundations cards compile. Template checks and D5 passed with
  two existing exceptions. Manifest and baseline checks passed. The
  final export matched the initial release export byte for byte.
- Formatting and strict Credo passed on all 25 changed Elixir files.
  The static check verified 506 edits and test paths across 96 plans.
- At seed 17 the full suite passed 3,131 checks including nine properties
  in 335.1 seconds. The overlapping recurring suite passed 1,159 checks
  including five properties in 252.7 seconds. The three cross-mechanic
  tests also passed together after adding the simultaneous Squad token
  case while the larger suites ran.

## Next cycle

Pair **Skulk** (rule 702.118) with **all creatures able to block this
creature do so** (rule 509.1c). The regenerated report estimates seven
completions among 15 Skulk cards and six among ten with the blocking
requirement. Confirm both estimates by dry run. The existing solver
handles requirements per attacker. Check the requirement on each
eligible blocker using exhaustive small assignments, conflicting
requirements, menace, equal power and power changes. Compare the
choices shown to players with those the engine accepts.
