# Vintage cycle 23 — Leaving the battlefield

Library 0.57.0 brings Vintage compilation to **13,407 of 32,454 (41.31%)**
on the November 27, 2026 snapshot. The 30 additions match the forecast
card for card. 19,047 cards remain unsupported. The Oracle pin is 4442e2a.

## Coverage

Two [trigger prefixes](../templates/prefixes.yaml) use existing events.
PREME checks the departing permanent immediately before the move under
CR 603.10a. It checks the arriving permanent after the move. The second
prefix accepts both events and applies the self filter in each pass.

| Trigger | Matched lines | Newly compiling cards |
| --- | ---: | ---: |
| Source leaves the battlefield | 35 | 22 |
| Source enters or leaves the battlefield | 8 | 8 |

The dry run and the final pool export agreed on every added fingerprint.
All 34,683 previously matched lines and 13,377 previously compiling cards
retained their fingerprints from 51d6961. The new total is 34,726 matched
lines. The meaning dump covers all 43 affected cards and reports no
linked-exile warnings. Thirteen still have other blockers. For example,
the Drone token ability on Kaito, Dancing Shadow matches inside a loyalty
ability, but Kaito still has unmatched text.

## Behavior

The [33 focused tests](../test/preme/vintage_departures_test.exs) exercise
the changed behavior on all 30 completions.

- Returning a stolen Onulet sends the card to its owner and awards life to
  the player who controlled it immediately before it left.
- Deadwood Treefolk cannot target itself after death. When Bear Cub dies
  alongside it, the Cub is the only legal target in either graveyard order.
- Eldrazi Displacer exiles and returns Aven Riftwatcher. The two triggers
  use different object IDs for the same card and gain four life in total.
  An exiled token copy triggers once even though the token ceases to exist.
- Baffling End leaves its original victim in exile when the opponent gets
  a Dinosaur. Experimental Synthesizer still permits playing the exiled
  land after the artifact has left.
- Other cases include an Aura losing its host, damage from a departed
  source, a modal choice, a mandatory sacrifice and optional payment.

[Four Oracle scenarios](../oracle/scenarios/templates/vintage-departures.yaml)
cover a bounce on the opposing turn, simultaneous deaths under different
controllers, entry followed by a return to hand, and artifact destruction.

## Game replays

Ten repeated-card games finished with no invariant findings or prompt
retries. Replaying each action log also reached a finished game. Counts
use only the new trigger lines and classify the source by its latest
battlefield move. Each seat order used seeds 17 and 312 with limits of
5,000 steps and 180 turns.

| Seat orders | Games | Entry triggers stacked | Departure triggers stacked |
| --- | ---: | ---: | ---: |
| White and green, both orders | 4 | 36 | 94 |
| Red and white, both orders | 4 | 32 | 26 |
| Green, red, white | 2 | 29 | 52 |
| Total | 10 | 97 | 172 |

| Deck | Cards and quantities |
| --- | --- |
| White | 26 Plains, 10 Aven Riftwatcher, 16 Tocasia's Onulet, 8 Day of Judgment |
| Green | 26 Forest, 14 Thragtusk, 10 Brandywine Farmer, 10 Bear Cub |
| Red | 26 Mountain, 14 Keldon Marauders, 10 Subterranean Shambler, 10 Lightning Bolt |

## Verification and review

All 3,266 engine checks passed with seed 17, including nine properties.
The 33 focused tests passed again after strengthening the Baffling End
case. The offline run passed 378 checks with one snapshot test excluded.
Formatting and strict Credo passed on the five changed test files.

The four new scenarios failed on 0.56.0 because their source cards did
not compile. All four passed on 0.57.0. The full Oracle run passed
18,659 checks with zero failures or blocked cases. All 160 pending IDs
and reasons matched the previous baseline. Oracle validation found zero
problems in 3,834 files. Its 19 source and 73 snapshot tests passed.

The template checks and scenario gate passed with the two existing
exceptions. Foundations remains at 517 of 517 cards. The compiler
manifest and refreshed coverage baseline both checked cleanly.

The first simultaneous-death fixture expected target selection before
ordering the graveyard. It now exercises both orders. The exile fixture
uses Scour from Existence because the original removal spell did not
compile. The damage fixture uses a creature with enough toughness to
survive so the test can inspect the four marked damage.

Two initial edits in the [mutation plan](../scripts/vintage_departure_faults.json)
compared a destination to a bare graveyard atom. Graveyards also carry a
player ID. This made one edit ineffective and the other suppress every
move. Both edits were corrected and rerun. The corrected graveyard
exclusion failed the Aura test. Restricting the trigger to deaths failed
the return-to-hand test.

Across the initial run and the rerun of both graveyard edits, assertions caught all eight
final edits. They cover destination filters, old and new object identity,
duplicate triggers, ownership and both branches of the combined trigger.

The implementation, scenarios, tests and mutations share an author.
See the subsequent [independent review](vintage-review-03.md).
