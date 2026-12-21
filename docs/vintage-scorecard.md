# Vintage batch scorecard

Update both tables before merging. Link each row to the evidence and carry
forward newly discovered escapes. Counts of exercised cards require a public
witness for the changed behavior. They make no claim about the rest of the
card. Mutations are detected / run. A dash means unmeasured.

Starting with cycle 26, record first candidates and confirmed real
defects in the [register](vintage-detection.json) under the
[measurement protocol](vintage-detection.md). Run `mix preme.detection`
and include its two rows in the release notes. Keep batches with zero
findings. Attribute later discoveries to the originating batch.
Cycles 1–25 have no comparable prospective rate.

| Batch | New cards | Exercised | Author mutations | Separate author | Review gaps | Escaped defects | Prior regressions |
| --- | ---: | ---: | ---: | ---: | --- | ---: | ---: |
| [Draw](vintage-draw.md) | 21 | 21 | 6/6 | — | 2 closed | — | 0 observed |
| [Land entry](vintage-land-entry.md) | 62 | 62 | 9/9 | — | 0 in scope | — | 0 observed |
| [Blocking](vintage-blocks.md) | 47 | 47 | 6/6 | — | 2 closed | — | 0 observed |
| [One blocker](vintage-blocker-limit.md) | 10 | 10 | 7/7 | 6/6 | 1 timing gap closed | Pre-merge | 0 observed |
| [TV Classics](tv-classics.md) | 42 | 42 | 3/3 | 6/6 | 3 edge cases closed | Pre-merge | 0 observed |
| [Modular N](vintage-modular.md) | 8 | 8 | 7/7 | 7/7 | Decider and bounce checks added | Pre-merge | 0 observed |
| [Island attacks](vintage-island.md) | 12 | 12 | 7/7 | 8/8 | Mandatory attack choices fixed | Pre-merge | 0 observed |
| [Graveyard replacements](vintage-graveyard.md) | 2 | 2 | 11/11 | 6/7 | Owner view fixed, one equivalent edit | Pre-merge | 0 observed |
| [Afterlife](vintage-cycle-01.md) | 9 | 9 | — | 15/15 | Unrelated death checked | Pre-merge | 0 observed |
| [Fabricate](vintage-cycle-01.md) | 12 | 12 | — | 14/14 | Chooser, recipient, re-entry, other entries and N=3 checked | Pre-merge | 0 observed |
| [Aftermath](vintage-cycle-02.md) | 12 | 12 | — | 15/15 | Free cast prompt fixed, three effects distinguished | Pre-merge | 0 observed |
| [Renown](vintage-cycle-03.md) | 13 | 13 | — | 12/12 | Older saves fixed, repeated hits and zero placement checked | Pre-merge | 0 observed |
| [Evolve](vintage-cycle-03.md) | 13 | 13 | — | 12/12 | Departed source comparison fixed, grants checked | Pre-merge | 0 observed |
| [Living weapon](vintage-cycle-04.md) | 12 | 12 | — | 15/15 shared | Attachment chooser and illegal prompts fixed | Pre-merge | 0 observed |
| [For Mirrodin!](vintage-cycle-04.md) | 8 | 8 | — | Same 15 | Same shared fixes, surviving Rebels checked | Pre-merge | 0 observed |
| [Myriad](vintage-cycle-05.md) | 21 | 21 | — | 17/17 | Three concession failures fixed | 1 fixed in cycle 06 | 0 observed |
| [Mobilize N](vintage-cycle-06.md) | 8 | 8 | — | 12/12 | Attacker concession during token choices fixed | Pre-merge | 0 observed |
| [Mentor](vintage-cycle-06.md) | 11 | 11 | — | 12/12 | Trigger ordering and target summaries refreshed | Pre-merge | 0 observed |
| [Dredge N](vintage-cycle-07.md) | 11 | 11 | — | 17/17 | Competing replacement deadlock fixed | Pre-merge | 0 observed |
| [Retrace](vintage-cycle-08.md) | 10 | 10 | — | 17/17 | Lost concession event on forced rollback fixed | Pre-merge | 0 observed |
| [Fading N](vintage-cycle-09.md) | 10 | 10 | — | 20/20 shared | High numbers, doubling and opposing upkeep covered | Pre-merge | 0 observed |
| [Vanishing N](vintage-cycle-09.md) | 5 | 5 | — | Same 20 | Duplicate instances, restored counters and control covered | Pre-merge | 0 observed |
| [Graft N](vintage-cycle-10.md) | 10 | 10 | — | 17/17 | Ambiguous recipient display fixed in ordering, stack and confirmation | Pre-merge | 0 observed |
| [Riot](vintage-cycle-11.md) | 10 | 10 | — | 16/16 | Borrowed Unleash choice after owner departure fixed | Pre-merge | 0 observed |
| [Jump-start](vintage-cycle-12.md) | 9 | 9 | — | 17/17 | Printed hyphen fixed in player views and Oracle expectations | Pre-merge | 0 observed |
| [Battle cry](vintage-cycle-13.md) | 10 | 10 | — | 16/16 | Added source departure, cleanup, shroud and other sources | Pre-merge | 0 observed |
| [Rampage](vintage-cycle-13.md) | 9 | 9 | — | 16/16 | Added shared blockers, departures, multiple instances and expiry | Pre-merge | 0 observed |
| [Umbra armor](vintage-cycle-14.md) | 10 | 10 | — | 17/17 | Two unsafe damage reads fixed and eleven surviving edits covered | Pre-merge | 0 observed |
| [Fog](vintage-cycle-15.md) | 19 | 19 | — | 17/17 | Eight survivors including shield order and unpreventable damage | Pre-merge | 0 observed |
| [Defensive instants](vintage-cycle-15.md) | 10 | 10 | — | 17/17 | Fifteen survivors including attack history and free casting | Pre-merge | 0 observed |
| [Enlist](vintage-cycle-16.md) | 9 | 9 | — | 20/20 | Missing helper IDs in player views and 14 surviving edits | Pre-merge | 0 observed |
| [Conspire](vintage-cycle-17.md) | 8 | 8 | — | 15/15 | Ten surviving edits including helper eligibility and reuse | Pre-merge | 1 Oracle adapter regression fixed |
| [Casualty N](vintage-cycle-17.md) | 6 | 6 | — | 15/15 | Infeasible sacrifice offered for two thresholds, eight surviving edits | Pre-merge | 0 observed |
| [Squad](vintage-cycle-18.md) | 10 | 10 | — | 15/15 | Per-instance counts missing in player views, nine surviving edits | Pre-merge | 0 observed |
| [Offspring](vintage-cycle-18.md) | 12 | 12 | — | 15/15 | Copied abilities inherited payment, bot overestimated colored mana, six surviving edits | Pre-merge | 0 observed |
| [Sunburst](vintage-cycle-19.md) | 8 | 8 | — | 15/15 | Eight edits escaped the printed tests, including copy and ordering changes | 0 observed | 0 observed |
| [Counters per color spent](vintage-cycle-19.md) | 6 | 6 | — | 15/15 | Seven edits escaped the printed tests, including filter and extra costs | 0 observed | 0 observed |
| [Ravenous](vintage-cycle-20.md) | 7 | 7 | — | 15/15 | Lost X on entry as a copy, redundant ordering at X = 0 | Older X defect fixed | 0 observed |
| [Devour N](vintage-cycle-20.md) | 7 | 7 | — | 15/15 | Stale prompt on concession, 13 edits escaped the printed tests | Pre-merge | 0 observed |
| [Conditional activations](vintage-cycle-21.md) | 21 | 21 | 6/6 | 1/1 | Missed a death with an ability still on the stack | 0 observed | 0 observed |
| [Combat triggers](vintage-cycle-22.md) | 22 | 22 | 6/6 | 1/1 | Missed lifelink after the damage source left | 0 observed | 0 observed |
| [Battlefield departures](vintage-cycle-23.md) | 30 | 30 | 8/8 | 1/1 | Missed lost information on owner concession | Older phasing defect fixed | 0 observed |
| [Private library searches](vintage-cycle-24.md) | 11 | 11 | 8/8 | 3/3 | Missed two disclosure faults and a missing shuffle log | 0 observed | 0 observed |
| [Upkeep-only activations](vintage-cycle-25.md) | 18 | 18 | 6/6 | 2/2 | Both extra stack restrictions caught | 0 observed | 0 observed |
| [Skulk](vintage-cycle-26.md) | 8 | 8 | 3/3 | 2/2 | Blocker's current power | Bot fixed before merge | 0 observed |
| [Static evasion](vintage-cycle-27.md) | 9 | 9 | 3/3 | 2/2 | Both edits caught | Older bot issue fixed | 0 observed |
| [Relative power](vintage-cycle-28.md) | 5 | 5 | 3/3 | 2/2 | Stacking with skulk | Same older issue | 0 observed |
| [Combat companions](vintage-cycle-29.md) | 11 | 11 | 3/3 | 3/3 | All three caught | Bot fixed before merge | 0 observed |
| [Before attackers](vintage-cycle-30.md) | 23 | 23 | 3/3 | 3/3 | Responding on the stack | 0 observed | 0 observed |
| [Proliferate](vintage-cycle-31.md) | 49 | 49 | 3/3 | 3/3 | Placement controller and continuation | 0 observed | 0 observed |
| [Damaged targets](vintage-cycle-32.md) | 18 | 18 | 3/3 | 2/2 | Damage history and object identity | 0 observed | 0 observed |
| [Damage received](vintage-cycle-33.md) | 30 | 30 | 3/3 after fixture repair | 2/2 isolated | Multiple sources, missing player | Validator fixed before merge | 0 observed |
| [Historic casts](vintage-cycle-34.md) | 12 | 12 | 3/3 | 2/2 | Owner vs caster | 0 observed | 0 observed |
| [Revolt](vintage-cycle-35.md) | 22 | 22 | 3/3 | 2/2 | Last controller, tokens and concession | Concession fixed before merge, [partial rollback](architecture/cycle-36.md#partial-rollback) found later | 0 observed |

| Batch | Targeted gameplay activations | Elapsed engineering time | Maintenance evidence |
| --- | --- | --- | --- |
| Draw | — | — | Added discard quantity and sole-target regressions |
| Land entry | — | — | Shared transition checks with combat |
| Blocking | — | — | Added timing and recipient checks, extracted combat setup |
| One blocker | 40 attacks, 0 policy blocks, 16 replay branches | 23 min to engine commit, including checks | Four games, one Oracle fixture revision, four extra review tests |
| TV Classics | 8 completed games, 13 of 18 original names in cast logs | — | 23 scenarios, 2 legacy prompt cases, 32 mixed boards |
| Modular N | 8 transfer decisions, both branches | ~11 min including checks | 1 additional scenario, 32 simultaneous death cases, seat-swapped replays |
| Island attacks | 24 legal attacks, 45 rejected probes | — | 2 scenarios, 4 games, per-attacker policy choices |
| Graveyard replacements | 15 opposing redirects across 4 games | — | 2 scenarios, 16 ownership and control cases, 25 unsupported reverse faces |
| Afterlife | 13 triggers, 26 Spirits | ~15 min shared across cycle 01 | Swapped burn for removal to exercise deaths, added 1 scenario |
| Fabricate | 7 declines, 7 Servos | ~15 min shared across cycle 01 | Added 2 scenarios and direct checks for the counter branch |
| Aftermath | 43 Mouth casts, 7 Feed casts and exiles | ~13 min through prompt fix and test revisions | 2 scenarios, 40 direct choices, 24 stack exits, 3 nested cast checks |
| Renown | 8 triggers and designations | ~13 min shared through cycle 03 engine revisions | 2 scenarios, 18 two-hit histories, save compatibility |
| Evolve | 21 triggers and counters | ~13 min shared through cycle 03 engine revisions | 2 scenarios, 42 entry pairs, 81 resolution checks, 2 grants |
| Living weapon | 21 Germs equipped by the trigger | ~14 min shared across cycle 04 through historical checks | 2 scenarios, shared 60-history model, card-name checker regression |
| For Mirrodin! | 17 Rebels equipped by the trigger | Same interval | 2 scenarios, shared model, 10 earlier Equipment cards retested |
| Myriad | 9 attacking copies, 7 exiles, 2 deaths | ~14 min through coding and replay checks | 2 scenarios, 34 histories, 5 concession branches, 1 recurring four-player game |
| Mobilize N | 9 Warriors, 4 sacrifices in two recurring games | ~11 min shared through code and replay tests | 2 scenarios, 44 allocations, 15 attacker concessions shared with Myriad |
| Mentor | 2 Mentor counters in the same games | Same interval | 2 scenarios, 24 power and attack cases, 5 trigger ordering regressions |
| Dredge N | 31 returns, 95 cards milled in four games | ~13 min through engine commit | 3 scenarios, 180 draw paths, two multiplayer regressions |
| Retrace | 15 casts, 15 selected lands discarded across four games | ~11 min through rollback fix | 3 scenarios, 160 positions, Flashback comparison, 2 rollback regressions |
| Fading N | 8 sacrifices across the two recurring games | ~9 min shared through engine commit | 3 scenarios, 33 shared entry cases, changed opposing deck to reach sacrifice |
| Vanishing N | 19 sacrifices in the same games | Same interval | 2 scenarios, 16 shared upkeep cases, 12 external removals, both trigger stages |
| Graft N | 70 transfers in six games, 23 in recurring duels | ~18 min through engine commit including review | Four Oracle scenarios and four player-view regressions, 18 entry cases, 18 land positions |
| Riot | 27 decisions in four games, all replayed for haste | ~17 min including profiling through engine commit | Four Oracle scenarios, four Unleash regressions, one private draw regression |
| Jump-start | 24 casts in 12 games, 10 in four recurring duels | ~12 min through engine commit | Three Oracle scenarios, 160 casting positions and a Storm copy test |
| Battle cry | 49 triggers in six games, 177 bonuses | ~11 min jointly with Rampage | 20 attack executions and a Landfall grant |
| Rampage | 24 triggers in six games, ten alternate double blocks | Included above | 45 blocker histories and four shared Oracle scenarios |
| Umbra armor | 24 casts and five saves in ten games | ~9 min through engine commit | 31 modeled outcomes, three Oracle scenarios and two recurring duels |
| Fog | 34 registrations, 15 combats with measurable prevention | ~11 min shared through engine commit | Ten timing histories, 24 damage batches and two recurring duels |
| Defensive instants | 41 casts in the same 11 games | Included above | 75 priority windows and four shared Oracle scenarios |
| Enlist | 70 payments and 68 bonuses across eight games | ~8 min through engine commit | 16 eligibility cases, 18 assignment histories, three Oracle scenarios and two recurring duels |
| Conspire | 20 casts, 8 paid copies resolved in eight games | ~14 min through shared engine commit | 63 color pairs, two Oracle scenarios, two recurring duels and one adapter regression |
| Casualty N | 19 casts, 18 paid copies resolved in the same games | Same interval | 60 threshold cases, two Oracle scenarios, shared duels |
| Squad | 32 casts, 10 paid triggers and 11 tokens in eight games | ~17 min through shared engine commit | 15 multi-instance histories, three Oracle scenarios, three recurring games |
| Offspring | 34 casts, 18 paid triggers and 18 tokens in the same games | Same interval | Eight two-instance choices, two Oracle scenarios, shared games and copy identity tests |
| Sunburst | 44 casts, 90 +1/+1 and 18 charge counters in eight games | ~8 min through shared engine commit | 54 placement cases, three Oracle scenarios and two recurring duels |
| Counters per color spent | 32 casts, 62 +1/+1 counters in the same games | Same interval | 182 allocations, two Oracle scenarios, shared duels and cross-card payments |
| Ravenous | 81 casts, 178 counters and seven draws in 20 games | ~12 min through engine commit | 24 X and replacement cases, two Oracle scenarios and two recurring duels |
| Devour N | 65 casts, 56 sacrifices and 143 counters in the same games | Same interval | 96 subset cases, three Oracle scenarios and shared games |
| Conditional activations | 21 activation attempts in nine games, 21 cards exercised in fixtures | — | Four Oracle scenarios, 40 activation tests |
| Combat triggers | 20 solitary attack triggers and 27 blocking triggers across nine completed games | — | 26 focused tests, four Oracle scenarios |
| Battlefield departures | 172 departure and 97 entry triggers across ten completed games | — | 33 focused tests, four Oracle scenarios |
| Private library searches | 45 cards found across ten completed games | — | 15 focused tests, four Oracle scenarios |
| Upkeep-only activations | 134 activations across ten completed games | — | 41 focused tests, four new Oracle scenarios |
| Skulk | 209 attacks by three skulk creatures | — | 9 focused tests, two scenarios |
| Static evasion | 153 attacks by three restricted creatures | — | 9 focused tests, three scenarios |
| Relative power | 86 attacks by two restricted creatures | — | 6 focused tests, one scenario |
| Combat companions | 81 attacks by three restricted creatures | — | 25 focused tests, two scenarios |
| Before attackers | 33 activations by two sources | — | 25 focused tests, three scenarios |
| Proliferate | 16 prompt responses | — | 10 focused tests, two scenarios |
| Damaged targets | 17 Lurking Deadeye triggers | — | 6 focused tests, one scenario |
| Damage received | 15 dinosaur triggers | — | 9 focused tests, two scenarios |
| Historic casts | 6 Cabal Paladin triggers | — | 11 focused tests, two scenarios |
| Revolt | 4 counter entries and 2 draw triggers | — | 15 focused tests, two scenarios |

Track elapsed work separately from compute duration. For follow-up costs,
record minutes when available alongside fixtures changed, stale anchors and
manual triage. Start an escape count after merge and record the observation
window. A prior regression is a confirmed loss of existing behavior.

The [first review](vintage-review-01.md) found four test gaps. Its follow-up
faults were designed after those findings, so the first three rows have no
blind mutation score. The older Thran Portal issue concerns unsupported text.
The [second review](vintage-review-02.md) detected 11/22 independently
authored edits with the original tests and 21/22 with expanded tests.
The event pipeline corrects the remaining edit. A separate follow-up
changed which library actually got shuffled and was caught after adding
a recipient assertion. That follow-up is outside the table.
Follow the [testing standard](testing-vintage.md) for independent handoff and
release criteria.

## Operating cycles

[Cycle 01](vintage-cycle-01.md) starts the five-cycle review interval.
The initial suites caught 22/29 independently authored faults. With the
review tests included they caught 29/29. The table reports the expanded
scores. Recheck escaped defects at the next review.

[Cycle 02](vintage-cycle-02.md) caught 6/15 independent faults with the
initial tests and 15/15 with the model. Review found one additional
engine defect outside the model. Its regression detected the separate
post-discovery edit.

[Cycle 03](vintage-cycle-03.md) caught 5/24 independent faults with the
initial tests and 24/24 after review. Two real defects needed separate
regressions. Repeat the event and change the board while the trigger
waits in the first draft. A resolution event can expose an error even
when the final counter totals agree.

[Cycle 04](vintage-cycle-04.md) caught 10/15 independently authored faults
with the first 27 tests and 15/15 with the review tests. Each edit was
scored once across both keywords. The five survivors involved control,
legality and source identity. A separate comparison against the previous
VM confirmed a pre-existing wrong-player prompt on ten older Equipment
cards. All ten now have permanent regressions.

[Cycle 05](vintage-cycle-05.md) caught 8/17 independent faults with the
first 22 tests. Eight survived and a missing prompt caused one test
error. All 17 were caught by assertion after review. Concessions exposed
a defect outside those plans. The five-cycle review found 51/100 initial
detections and 100/100 after review, across 100 newly compiling cards.
The 12-card sample showed no regressions in the local observation window.
Keep independent review and add interruptions between multiplayer
decisions. The next broad review is due at cycle 10.

[Cycle 06](vintage-cycle-06.md) detected 8/12 independent Mobilize edits
and 6/12 Mentor edits with the first tests. Review raised both to 12/12.
A separate probe reproduced a Myriad escape on 8772559, within the
first follow-up cycle on December 17, 2026. A conceding attacker could
still be asked where the next token would attack. Two further regressions
on Trusted Pegasus demonstrate an older trigger ordering issue. Both
shared paths now have permanent coverage.

[Cycle 07](vintage-cycle-07.md) detected 12/17 independent Dredge edits
with the author tests and 17/17 with the combined suite. A separate
probe found a pre-existing deadlock during mill on 14daf8d. Affected
players could be left with no valid answer when the owners of both
competing replacement effects left. The fix also covers ordinary mill.

[Cycle 08](vintage-cycle-08.md) began with 8/17 assertion detections,
seven survivors and two test errors. Explicit assertions raised that to
10/17. The expanded suite caught all 17.
An extra probe found a missing concession event during payment rollback
using a synthetic hidden replacement. We verified the event and state
together for immediate rollback and a later answer.

[Cycle 09](vintage-cycle-09.md) detected 13/20 independent edits with
the 18 author tests in 4ab92e0. The 12 review tests from 916a149 and
68f44c7 raised the score to 20/20. All runs completed without errors.
Two edits affected only numbers found on partially supported cards.
The first eight duels produced no Fading sacrifices. Changing the
opposing deck exercised both keywords in each seat at seed 17.

[Cycle 10](vintage-cycle-10.md) detected 10/17 with the 12 author
tests at 02bb327. The independent tests and plans at f70b96a and a97b4f9
raised that to 17/17. Outside those scores, four tests at 79bfcee exposed
indistinguishable recipients in the player view. They passed after the fix.
The five-cycle review found 65 more complete cards since cycle 05.
First suites caught 57/95 independent edits by assertion, including the
original cycle 08 results. Expanded suites caught 95/95.

[Cycle 11](vintage-cycle-11.md) detected 7/16 edits with 10 author
tests at 9906a11. The 17 independent tests at 5505a09 and bbf786d
raised that to 16/16 against the plans at 16b7810. The expanded dry-run
scope included three grants. The extra four Unleash tests at ed3dba1
remain outside the score. Two failed on the previous release. The
four-player profile showed stable process reductions across cycles
05–10 and a 20% decrease after sharing event snapshots.

[Cycle 12](vintage-cycle-12.md) detected 9/17 independent faults
with 10 author tests at c2c3b50. The 10 independent tests at 27b92c7
and 8e0e239 raised this to 17/17 against the plans at a45bc1b.
Two runs interrupted by compilation were discarded. The complete
repeat had 34 finished edits and eight clean baselines. Check spell
exits at the transition because multiplayer departure can remove
cards from exile before the final state.

[Cycle 13](vintage-cycle-13.md) detected 12/16 Battle cry edits and
9/16 Rampage edits with the author tests at 5b0cf56. Independent cases
at 463c086 and f94ad13, finalized with plans at db111cc and 0851018,
raised both scores to 16/16. The seeded games produced zero positive
Rampage bonuses. Separate branches from real prompts exercised ten.

[Cycle 14](vintage-cycle-14.md) detected 5/17 edits with 13 author
tests at 06e3544. Eleven survived and one errored. Independent tests
and plans at aefb335 and ecab8ee raised detection to 14/17 with three
errors. After 2173a82 asserted survival and damage together, the two
suites scored 6/17 and 17/17. All 34 repeated edits completed.

[Cycle 15](vintage-cycle-15.md) detected 9/17 Fog and 2/17 defensive
instant edits with the author tests at ad5d7aa. Independent Fog tests
and plans at 67f9336 and a6f6532 and casting tests and plans at d3c97e7
and 50fb325 raised both scores to 17/17. The five-cycle review found
77 additional complete cards since cycle 10. First suites caught 53/116
independent edits by assertion. Expanded suites caught 116/116. All
12 sampled older cards passed. Six stale edits were repaired and rescored.

[Cycle 16](vintage-cycle-16.md) detected 6/20 edits with the ten
author tests at 4645300. The independent cases and plans at c27f3d9
and 2b04e41 raised the score to 20/20. The first helpers had equal
power and toughness, so the wrong stat still gave the expected result.
Two payments in the same game produced no bonus because both attackers
died before resolution. A later Myriad check at db208fd verifies that
entering attacking creates no new Enlist opportunity.

[Cycle 17](vintage-cycle-17.md) detected 5/15 Conspire and 7/15
Casualty edits with the printed-card tests at bfe62c8. Independent
tests and plans at eacc005, 88d9b2b, 0de719a and 6a1a20f raised
both to 15/15 after a prompt assertion replaced a field access that
could crash. An extra review probe found an advertised sacrifice
that prevented the next payment. A regression now checks the offered
IDs and rejects that action if submitted directly.
The first Oracle run caught one adapter regression across 107 scenarios.
Commit e462c92 restored the activation answer path and tested both
kinds of tap payment together.

[Cycle 18](vintage-cycle-18.md) detected 6/15 Squad and 9/15
Offspring edits with the printed-card tests at e18904d. The independent
tests and plans at 485a00c, 5852954, d97dd4f and d1a9096 raised both
scores to 15/15. A separate probe found that an entry replacement
could link a new ability to the original payment by line number. Tests
at 4a318ad reproduced that failure with both keywords. Commit 844c6f7
also checks the different result when the spell itself is copied.

[Cycle 19](vintage-cycle-19.md) detected 7/15 Sunburst and 8/15
payment edits with the printed tests in bac556d. Independent Sunburst
tests and edits at 4033ee6, 59bc6c3 and 3913265 raised that score to
15/15. The payment tests and edits at 621ae2a and 5ba2fe8 also reached
15/15. Replays and additional checks in 6f0a162 cover cancellation,
spending permissions and attribution of each payment to a spell.

[Cycle 20](vintage-cycle-20.md) detected 8/15 Ravenous and 2/15
Devour edits with the printed tests in e6c9b09. Independent tests and
edits at 4ba9768 and 523e271 raised Ravenous to 15/15. Devour tests
at 69207d0, 6645cd3 and 64a7778 detected the remaining 13 edits in
9e30c38 and 81d8f15. One replacement for an equivalent ownership edit
was scored against both suites. The five-cycle checkpoint retained all
27 sampled abilities on 13 cards. Tests of the original X wording,
Riot and two Squad tokens at f37a8fb are outside the scores.

The [cycles 21–25 review](vintage-review-03.md) found **2/8** independent
edits with the release tests and **8/8** with the extra cases in 2df95e6.
The lifelink edit spans cycles 22 and 23 and counts once under combat.
A separate multiplayer trace exposed a pre-existing phasing bug. It is
outside both mutation scores.

The [cycles 26–30 review](vintage-review-04.md) found **9/12** reviewer
edits with the ordinary files and **12/12** after expansion. Removing
three overlaps with author edits gives **6/9** and **9/9**. The game
counts above share a 24-game schedule after the bot fixes. All five
batches remain provisional in the [real defect register](vintage-detection.json).

The [cycles 31–35 review](vintage-review-05.md) found **3/11** independent
edits with ordinary focused tests and **11/11** with the review tests.
One Saga edit overlaps the author plan. The corresponding scores without
it are **2/10** and **10/10**. Both scored selections caught **1/2**
held-out transfers. Two real issues surfaced during retrospective review.
The five batches through 30 have closed. Cycles 31–35 remain provisional.
The gameplay rows share the revised 24-game schedule.
