# Vintage cycle 16 — Enlist

PREME 4645300 pins Oracle 36d8966. Library 0.50.0 adds **nine complete
cards** on the November 27, 2026 snapshot. **13,270 of 32,454 Vintage
cards compile (40.89%)**, leaving 19,184. This Tier 3 change adds
an optional cost during attack declaration and a linked trigger.

## Scope and meaning

The forecast, dry run and release agreed on 12 new ability matches.
Independent review checked each printed line, face, effective zone,
normalized text and generated effect. All 34,508 earlier matches
across 59,200 ability rows and all 13,261 complete cards retained
their fingerprints from 926f677.

The [printed-card tests](../test/preme/vintage_enlist_test.exs)
decline and pay the cost for Argivian Cavalier, Balduvian Berserker,
Barkweave Crusher, Benalish Faithbonder, Coalition Skyknight, Coalition
Warbrute, Hexbane Tortoise, Linebreaker Baloth and Yavimaya Steelcrusher.
Each test checks the tap, trigger, unchanged toughness and unblocked
damage. Aradesh, the Founder, Guardian of New Benalia and Keldon
Flamesage still have unsupported companion abilities.

Attackers are chosen first. The active player may then choose one
eligible helper per Enlist instance in ascending attacker ID order.
Helpers must be untapped creatures under that player's control, with
haste or continuous control since the turn began. A vigilant attacker
cannot help. A nonattacking defender can. The engine reserves each
choice until the declaration is complete. If a defender leaves during
selection, a fresh declaration avoids stale targets and partial payment.

Each paid ability records the original helper's identity. The player
can respond to the trigger. It reads the helper's current or last known
power on resolution and applies a nonnegative power bonus until cleanup.
The pinned rules are 508.1g–j, 702.154, 608.2h and 107.1b. The
[Dominaria United release notes](https://magic.wizards.com/en/news/feature/dominaria-united-release-notes-2022-08-26)
also explain the timing and limits on payment.

## Review and discrimination

A test with two identical attackers initially found missing helper
identities in the player view. The ordering prompt and both players'
stack views now expose the original public helper ID. The test checks
both orders and the resulting power of each attacker.

The [independent tests](../test/preme/vintage_enlist_review_test.exs)
were frozen at c27f3d9 and completed with the fault plans at 2b04e41.
The eligibility model checks 16 combinations of tapped status, summoning
sickness, haste and declaration, including five illegal declarations.
For two attackers and for two instances on one attacker, the assignment
model checks all seven legal ways to use two helpers. Both orders of
two paid triggers give 18 resolution histories across the two layouts.
Other checks include ordinary attack and tap triggers, control changes,
concessions, countering, save and restore, ability loss and expiration.

| Independent edits | Original 10 tests | Combined 28 tests |
| --- | ---: | ---: |
| [Payment](../scripts/vintage_enlist_payment_review_faults.json) | 3/13 | 13/13 |
| [Linkage](../scripts/vintage_enlist_link_review_faults.json) | 2/2 | 2/2 |
| [Bonus](../scripts/vintage_enlist_bonus_review_faults.json) | 1/4 | 4/4 |
| [Last known power](../scripts/vintage_enlist_resolution_review_faults.json) | 0/1 | 1/1 |
| Total | 6/20 | 20/20 |

All eight baselines and 40 edited runs completed at seed 17 with a
private build and focused card store. Each detection had an assertion
witness. The original tests missed seven eligibility faults and three
mistakes involving multiple payments. They also used only 1/1 and 3/3
helpers. Borrowing toughness instead of power passed every example.
Negative power, departing helpers and permanent bonuses needed separate
histories. A later test at db208fd checks both Myriad trigger orders.
The copy enters attacking with Enlist but cannot enlist the remaining
helper. That test is outside the scores.

Three [Oracle scenarios](../oracle/scenarios/templates/vintage-enlist.yaml)
failed on the old library and passed on the new one. They check Giant
Growth on the helper in response, bouncing Wall of Spears and declining
the attack cost.

## Games and replay

Eight games finished in 4,237 steps with zero invariant findings or
prompt retries. Replay checked each helper against the declaration
and the tap events. Each observed bonus matched the helper's power,
affected only its own source and increased that source's power by
the expected amount.

| Seats in order | Seeds | Payments | Bonuses | Total power added |
| --- | --- | ---: | ---: | ---: |
| White, red | 17, 312, 42 | 17 | 17 | 30 |
| Red, white | 17, 312, 42 | 12 | 12 | 23 |
| Green, white, red | 17 | 21 | 19 | 31 |
| Red, green, white | 312 | 20 | 20 | 32 |

On turn 16 of the first multiplayer game, Coalition Skyknight and
Benalish Faithbonder died from lethal damage before their triggers
resolved. Both abilities resolved with no attacker left to boost.
This accounts for the difference between 70 payments and 68 bonuses.

The [recurring duels](../test/preme/vintage_games_test.exs) retain
white first at seed 17 and second at 42, covering Wall of Spears and
a Soldier token. Red first at 312 yielded zero payments. The duel tests
contain the white and red lists. Green used 24 Forest, eight each of
Llanowar Elves, Barkweave Crusher and Fog, and six each of Spider Umbra
and Leery Fogbeast.

## Release checks

- About eight minutes elapsed through the engine commit including
  independent review. Scoring and the larger suites continued afterward.
- All 517 Foundations cards compile. Template checks and D5 passed with
  the two existing exceptions. Compiler manifest and Vintage baseline
  checks passed. The static plan check verified 386 edits across 72 plans.
- Formatting and strict Credo passed on 19 changed Elixir files. The
  repeat allowed 60 seconds to parse each file after the default five
  seconds skipped four files under load. All 69 checks ran.
- Oracle passed 27,686 checks with zero failures or blocks. All 160
  pending entries matched cycle 15.
- At seed 17 the full suite passed 2,968 checks including nine properties
  in 410.1 seconds. This run preceded the additional Myriad test and
  the extraction of a test helper. All 29 focused checks passed afterward.
- Under concurrent load, four older tests timed out waiting for the
  shared card store. The first recurring run passed 992 of 996 checks.
  Commit 1fc1d7d moves the cold load before the recurring tests start.
  The individual test limits and the lazy default for focused runs stay
  unchanged.
  The repeat passed all 997 checks including five properties and the
  extra Myriad case. ExUnit reported 208.4 seconds excluding setup.
  These tests overlap the full suite.

## Next cycle

Pair **Conspire** with **Casualty** if a shared cost and copy mechanism
suffices. The regenerated report predicts eight completions among 11
Conspire cards and six among 14 Casualty cards. Both connect an optional
additional casting cost to a copy trigger. Conspire needs two distinct
untapped creatures, each sharing a color with the spell. Casualty checks
the sacrificed creature's power. Test cancellation, multiple instances,
retargeting, the original spell leaving the stack and a copy created
without casting. The [testing standard](testing-vintage.md) now calls
for asymmetric stats and verification of intermediate results in both
trigger orders.
