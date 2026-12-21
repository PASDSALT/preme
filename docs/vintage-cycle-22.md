# Vintage cycle 22 — Solitary attackers and blocking triggers

Library 0.56.0 adds **22 cards**, bringing Vintage compilation to
**13,377 of 32,454 (41.22%)** on the November 27, 2026 snapshot.
19,077 cards remain unsupported. The engine pins Oracle aeffac0.

## Scope

Two new [trigger prefixes](../templates/prefixes.yaml) use existing
declaration events. The controlled-creature prefix filters on the
attacker's controller. Its effects can refer to the attacker even if the
ability belongs to another permanent. The other prefix listens to either
blocking or becoming blocked and applies to the source itself.

| Trigger | New matches | Newly compiling | Other blockers remain |
| --- | ---: | ---: | --- |
| A creature you control attacks alone | 16 | 13 | Seifer Almasy, Derelict Attic // Widow's Walk, Team Avatar |
| The source blocks or becomes blocked | 10 | 9 | Karn, Silver Golem |

The dry run and final pool export agreed on every new ability and card
fingerprint. All 34,657 earlier matches and 13,355 previously compiling
cards retained their fingerprints from 696c3e1. The 22 new Oracle IDs
matched the structural planner's forecast. The meaning dump covered all
26 matching lines and reported no linked-exile warnings.

## Behavior

[The focused suite](../test/preme/vintage_combat_pairs_test.exs) exercises
the new behavior on every completion. It checks all eight subsets of three
attackers with the trigger source on each side, including a source that
attacks by itself. Exalted and the new trigger can coexist on a single
permanent. A creature put into combat by Mobilize does not alter the
declaration. Reversing the two triggers changes the bonus from two to five
because Angelic Exaltation counts creatures when its trigger resolves.

On defense, one creature blocking two attackers gets one trigger. An
attacker facing two blockers also gets one trigger. When both players
trigger, the defending player's ability resolves first. Goblin Cadets
changes controller and leaves combat in either role. The tests cover
declared blocks. Effects that introduce blockers later in combat were
outside this grammar change.

[Four Oracle scenarios](../oracle/scenarios/templates/vintage-combat-pairs.yaml)
check double blocking, a defensive power and toughness change, opposing
copies of the same enchantment and a two-creature attack.

## Game replays

Nine stress games used repeated-card decks, with invariant checks and a
replay of the action log. Each two-player pairing was run in both seat
orders. The three-player game reached the default 900-step limit. Raising
the limit to 5,000 allowed the same seed to finish at step 958. Both the
initial run and replay of each completed game finished with no invariant
findings or prompt retries. The counts below exclude the truncated run
and the older exalted trigger on Battlegrace Angel.

| Deck | Cards and quantities |
| --- | --- |
| White | 26 Plains, 10 Angelic Exaltation, 16 Jukai Trainee, 8 Battlegrace Angel |
| Green | 26 Forest, 14 Chub Toad, 10 Brushwagg, 10 Bear Cub |
| Red | 26 Mountain, 14 Goblin Elite Infantry, 10 Dromosaur, 10 Lightning Bolt |

| Pairing | Seeds | Solitary attack triggers stacked | Blocking triggers stacked |
| --- | --- | ---: | ---: |
| White and green | 17 | 9 | 0 |
| White and red | 312 | 2 | 0 |
| Green and red | 17, 312 | 0 | 21 |
| Green, red and white | 17 | 9 | 6 |

## Review

The first land-play check omitted the permission source. It now follows
the exact legal action to play the exiled Forest. Suppressing solitary
triggers also exposed a missing prompt check in the life-loss test. It
now asserts the prompt kind and target list together so an absent prompt
produces an assertion failure. The implementation, scenarios, tests and
mutation plan share an author. See the subsequent [independent review](vintage-review-03.md).

## Verification

- All 3,233 engine checks passed with seed 17, including nine properties.
  The 26 focused tests passed again after the prompt assertion changed.
  The offline suite passed 378 checks with the snapshot test excluded.
- All four new scenarios failed to compile their cards under 0.55.0 and
  passed under 0.56.0. The full Oracle run passed 18,655 checks with no
  failures or blocked cases. All 160 pending IDs and reasons matched the
  baseline.
- The tests caught all six [deliberate faults](../scripts/vintage_combat_pairs_faults.json)
  with assertion failures across the initial run and the rerun of both
  solitary attack edits. The faults change how attackers are counted,
  suppress blocker triggers, or change how multiple blocks are handled.
- All 517 Foundations cards still compile. Formatting and strict Credo
  checks passed on the five changed test files.

## Next candidate

The planner estimates 22 completions for the source leaving the
battlefield. A combined dry run with the enters-or-leaves wording
identified 30 candidates. Check which object the effect refers to after
the zone change before counting those cards as supported.
