# Vintage cycle 10 — Graft and the five-cycle review

Starting at PREME 471452e and Oracle b078e96, library 0.44.0 adds **10
complete cards**. On the November 27, 2026 Vintage snapshot, **13,184 of
32,454 cards compile (40.6%)** with 19,270 remaining. This was one Tier 3
change. Moving a counter needed support in the replacement planner, so
Riot stays on the candidate list.

## Coverage and meaning

The forecast and dry run both found 13 new lines on 12 creatures and
one land. Across 59,200 records all 34,391 earlier ability matches kept
their fingerprints. All 13,174 complete cards retained theirs as well.
An independent reviewer compared the raw cards and meaning dump by
Oracle ID, face, line, cost, types, keyword quantity, entry replacement,
filter, condition, choice and source zone. No linked-exile warnings arose.

| Graft | Newly compiling cards |
| --- | --- |
| 1 | Simic Initiate, Llanowar Reborn |
| 2 | Aquastrand Spider, Sporeback Troll, Vigean Graftmage |
| 3 | Helium Squirter, Plaxcaster Frogling, Simic Basilisk |
| 5 | Vigean Hydropon |
| 6 | Cytospawn Shambler |

Cytoplast Manipulator, Cytoplast Root-Kin and Novijen Sages still require
other text. Graft 4 appears only on partial cards. The behavioral checks
below establish properties of Graft within the tested states. They do
not cover every other ability on these cards.

## One move, two affected permanents

Under CR 702.58, each instance supplies entry counters and its own
trigger. Another creature entering under any player's control can trigger
it. Check for a +1/+1 counter on the source at entry and resolution.
The trigger controller chooses whether to move one, even if control has
since changed. Graft has no targets, so shroud does not prevent the move.

CR 122.5 requires both halves to be possible. The [move check](../lib/preme/effects/counter_move.ex)
requires two distinct live battlefield objects and an available counter.
It guards both the optional prompt and execution. A move that loses its
recipient leaves the donor unchanged. If a future card introduces a
prohibition on placing or removing these counters, extend the shared
check before enabling it.

The [replacement planner](../lib/preme/replacements.ex) keeps the donor
and recipient together while ordering placement effects. Neither side
commits during a choice. A concession that removes either object cancels
both halves. Once a legal placement is modified, the donor loses exactly
one counter even if the recipient gains two or the amount rounds to zero.
State-based actions see both results together.

## Behavior and review

All four [Oracle scenarios](../oracle/scenarios/templates/vintage-graft.yaml)
failed on the prior template library and passed on the new one. They cover
the donor dying at zero toughness, a tapped land declining then accepting,
donation to an opponent with doubling and a bounced recipient.

The [author tests](../test/preme/vintage_graft_test.exs) play all ten
cards, pay for spells, inspect entry, branch at each may prompt and check
both objects and both counter events. Blastoderm adds shroud, a different
counter type and an opposing controller. Unsummon removes the recipient
before the trigger resolves.

The [independent tests](../test/preme/vintage_graft_review_test.exs)
were frozen at f70b96a. Eighteen entries cross printed values 1–6 with
ordinary, doubled and halved placement. Eighteen land positions vary
controller, available counters and the entrant. Further cases cover two
Soldiers in both trigger orders, duplicate instances, simultaneous entry,
Stifle, blink, control changes and four different players leaving during
a choice. Extra probes covered ability loss, replacement choices, control
returning after concession and simultaneous triggers for different players.

### A hidden choice between two public creatures

Rise of the Dark Realms returned Memnite and Ornithopter together. Each
trigger had a different internal recipient. The player ordering the
triggers could see only different trigger IDs. Reversing the order then
gave identical player views at confirmation, even though accepting would
put the counter on a different creature.

Four [regressions](../test/preme/vintage_counter_move_projection_test.exs)
in 79bfcee failed before the fix and passed afterward. Trigger summaries,
stack information and the confirmation now include the live donor and
recipient object IDs and counter kind. A returned card's new hand object
is never substituted for the departed permanent. Tests compare the two
orders, both viewers' stacks and the recipient actually credited. These
checks stay outside the mutation score.

## Mutation evidence

The reviewer supplied 17 edits in a97b4f9. With seed 17 and a focused
card store, the 12 author tests detected 10 of 17 by completed assertion.
The seven survivors show what the per-card examples missed.

| Plan | Surviving edits | Distinguishing check |
| --- | --- | --- |
| [Keyword](../scripts/vintage_graft_keyword_review_faults.json) | Admit noncreatures, skip tokens, omit the intervening condition | Compare a noncreature with two Soldiers and a depleted source |
| [Choice](../scripts/vintage_graft_may_review_faults.json) | None | A creature returned to hand cannot receive the counter |
| [Move](../scripts/vintage_graft_movement_review_faults.json) | Credit the current controller after theft | Check shroud and who places the counter after control changes |
| [Placement](../scripts/vintage_graft_placement_review_faults.json) | Merge instances, refund on rounding to zero, split the move on departure | Double instances, reverse replacement order and interrupt pending placement |

The 23 combined tests detected **17 of 17**. All eight baseline runs
and 34 mutation runs completed. Each detection had an assertion witness
and none relied on a crash or timeout. The four projection regressions
came from exploratory review after the plan was fixed.

To rerun the expanded suite with the full card store, run these commands
from PREME.

```sh
MIX_ENV=test mix compile
for plan in scripts/vintage_graft_*_review_faults.json
do
  python3 scripts/vintage_mutations.py "$(mktemp -d)" --plan "$plan" || exit 1
done
```

## Mixed games

All six games finished with zero prompt retries and invariant findings.
Replaying 5,579 steps reproduced each winner. Each transfer matched the
public recipient, the debit, the credit and the player placing the counter.
These repeated-card decks stress interactions. The heuristic accepts
every Graft offer, even when it helps an opponent. The two recurring
[duels](../test/preme/vintage_games_test.exs) also try declining each
offer on a separate branch.

| Seats in order | Seed | Steps | Own transfers | Opposing transfers |
| --- | ---: | ---: | ---: | ---: |
| Green, red | 17 | 462 | 7 | 5 |
| Red, green | 17 | 455 | 4 | 7 |
| Green, white, red | 17 | 844 | 2 | 8 |
| Black, green, red | 312 | 915 | 6 | 10 |
| White, green, black, red | 17 | 1,594 | 4 | 6 |
| Green, red, white, black | 312 | 1,309 | 4 | 7 |
| **Total** | | **5,579** | **27** | **43** |

Green and red are the recurring lists. White used 24 Plains, 12 Blade
Instructor, 14 Dalkovan Packbeasts, five Dragonback Lancer and five
Sunhome Stalwart. Black used 24 Swamps, 15 Darkblast, 11 Stinkweed Imp
and ten Golgari Thug. The logs also show 13 Dredge choices, five
Retrace casts, seven Lavacore Elemental sacrifices and 40 Warrior
sacrifices. These are observations of the branches reached. The
card-specific tests determine correctness.

## Five-cycle review

From cycle 05 at 8772559 through cycle 10, 65 more cards compile.
The review window runs from the cycle 05 release on December 17, 2026
through the cycle 10 release checks later that day. This is a short
local observation window, with no production telemetry.

### Older card sample

For each of cycles 06–09, sort that cycle's new names by the SHA-256
of UTF-8 `17:` plus the name and take the first three. All twelve card
records and all their ability records were identical to the first
release covering them. All twelve existing public-action tests passed
again at seed 17.

| Cycle | Sample | Behavior rechecked |
| --- | --- | --- |
| 06 | Blade Instructor, Nyxborn Unicorn, Hammer Dropper | Mentor puts one counter on the smaller attacker |
| 07 | Life from the Loam, Shenanigans, Stinkweed Imp | Mill three, one or five cards respectively and return the same card |
| 08 | Savage Conception, Monstrify, Raven's Crime | Pay mana and a land, resolve the spell and return it to the graveyard |
| 09 | Jolting Merfolk, Ancient Hydra, Calciderm | Enter with four fade, five fade or four time counters respectively |

The sample missed Mobilize and gives limited evidence about later
upkeeps. The larger corpus includes those cases, and the mixed games
exercise Mobilize and Vanishing with Graft.
### Test strategy and maintenance

| Cycle | Complete cards added | First assertions | With review | Corpus seconds | Full suite seconds |
| --- | ---: | ---: | ---: | ---: | ---: |
| [06](vintage-cycle-06.md) | 19 | 14/24 | 24/24 | 273.6 | 300.6 |
| [07](vintage-cycle-07.md) | 11 | 12/17 | 17/17 | 285.5 | 465.2 |
| [08](vintage-cycle-08.md) | 10 | 8/17 | 17/17 | 179.7 | 253.5 |
| [09](vintage-cycle-09.md) | 15 | 13/20 | 20/20 | 227.5 | 271.3 |
| 10 | 10 | 10/17 | 17/17 | 353.5 | 515.7 |

The first suites detected 57 of 95 independent edits by assertion.
In cycle 08 two further edits produced test errors. Replacing unsafe
reads with explicit assertions raised the first-suite total to 59.
The [previous five cycles](vintage-cycle-05.md) started at 51 of 100.
Faults differ in difficulty and scope. These percentages do not estimate
the share of all defects found.

One confirmed escape from a cycle release was Myriad in cycle 05.
Cycle 06 reproduced the attacker leaving during a token decision.
It also exposed a shared ordering bug on Trusted Pegasus. Cycle 07
reproduced a replacement deadlock with ordinary mill. Cycle 08 exposed
a missing concession event during rollback. Cycle 09 added stronger
boundary tests without finding a defect. In cycle 10 the state changed
correctly but the player lacked the information needed to choose.
No new escape attributed to cycles 06–09 was identified in this window.

Keep the independent reviewer and reserve time for exploratory cases
after freezing the fault plan. Add a player-view check whenever the same
source can offer two different outcomes with the same visible wording.
The [testing standard](testing-vintage.md) now calls for matching each
choice to its public recipient and final result.

A static maintenance check across 44 independent review plans found all
219 source edits anchored exactly once and each test glob still matching.
Only the current cycle's plans were rescored here. The recurring corpus
and full suite overlap. On this machine their timings also overlap other
work, including Oracle and mutation checks. Compare game speed separately.

The five expanded suites caught 95 of 95 seeded edits. The cycle 10
corpus has 778 checks, up from 605 at cycle 05. The full suite grew
from 2,576 to 2,749. With both Oracle passes and mutation runs sharing
the machine this cycle, the full suite took 515.7 seconds. Keep the
fast card-specific checks during development and run the complete
regressions before merging. For timing comparisons, keep the benchmark
outside the regression run.

### Fixed workload

The [benchmark](../scripts/vintage_bench.exs) used four schedulers
and the same subset of the pinned card snapshot as the cycle 05 review.
Store loading is outside the timer. Each pass ran a warm-up and three
measured duels at seed 17, a three-player game at seed 17 and a four-player
game at seed 312. Each measured duel uses the same actions. The second
comparison ran the release build first, after the test suites finished.

| Workload | First pass 05 → 10 (ms) | Change | Reverse pass 05 → 10 (ms) | Change |
| --- | ---: | ---: | ---: | ---: |
| Median duel, 384 steps | 6,114 → 6,426 | +5.1% | 6,893 → 6,310 | −8.5% |
| Three players, 942 steps | 21,725 → 23,538 | +8.3% | 23,068 → 26,102 | +13.2% |
| Four players, 1,320 steps | 33,850 → 38,481 | +13.7% | 37,602 → 42,695 | +13.5% |

All action hashes, winners, step counts and turn counts matched in
both comparisons. The duel difference changed sign. The multiplayer
slowdown repeated in both orders, most clearly at four players. The
fixed decks contain no Graft cards and the comparison spans five
cycles. These timings cannot attribute the cost to a specific change.
Before another subsystem expansion, profile the four-player trace and
compare intermediate revisions with the same action hash. Retain the
short seeded review because it exposed this cost while game results
remained unchanged.

## Release checks and follow-up

- PREME 02bb327 pins Oracle 9f95b0e. The elapsed interval through the
  engine commit was about 18 minutes, including independent review and
  the player-view fix. The longer suites continued afterward.
- Template checks and D5 passed with the two existing exceptions.
  All 517 Foundations cards compile. Manifest, coverage and formatting
  passed. Strict Credo found no issues across 24 changed Elixir files.
- The 778 recurring checks include five properties. The complete PREME
  run at seed 17 with six parallel cases passed 2,749 checks including
  nine properties. The recurring checks are part of that total.
- Oracle passed 27,665 checks with zero failures or blocks. The two
  runs produced identical output, and all 160 pending cases match
  cycle 09.

After the performance check, take **Riot** next, with nine potential completions among thirteen
affected cards. Check the entry choice between a counter and haste,
multiple instances and what happens when placement is replaced. Use
Arcbound Slasher to distinguish Modular's four counters from Riot's
optional additional one. Include older Graft donors so the test
distinguishes an entry replacement from a later transfer. Keep
Jump-start available as a separate graveyard casting batch.
