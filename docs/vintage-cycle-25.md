# Vintage cycle 25 — Upkeep-only activations

Library 0.59.0 adds **18 cards** on the November 27, 2026 snapshot.
**13,436 of 32,454 Vintage cards compile (41.40%)** and 19,018 remain
unsupported. Oracle is pinned at 68555d5.

## Coverage

The [matcher](../lib/preme/templates/matcher.ex) recognizes the upkeep
restriction on activated abilities and uses the existing
`during_your_upkeep` condition. It checks whose turn it is and the current
step when the player activates the ability. The effect can resolve after
the player has sacrificed the source.

The two pool exports agreed byte for byte. Comparing with 4f232e4 found
23 new ability matches and 18 new cards, exactly the forecast set. All
34,740 previous matches remain supported. Only Eternal Dragon and its
second ability changed fingerprints. The new total is 34,763 matched
lines. The compiler manifest changed only in the list of activation
conditions recognized by the matcher.

All 24 matched upkeep lines had a unique parse, and all 72 checks of the
condition passed across the controller's upkeep, the opponent's upkeep
and the controller's main phase. Five cards still have unrelated blockers
elsewhere in their text. These are Energy Vortex, Firemane Angel, Grim
Reminder, Marjhan and Rock Hydra.

## Eternal Dragon

The former whole-ability template overlapped the general grammar. Removing
it leaves one match. The cost, targets and timing are unchanged. The old
template specified the graveyard as the source zone and used an
owner-relative graveyard for the move. The generic activation starts with
a battlefield default and uses a graveyard move. Under CR 113.6m,
`Characteristics.source_zones/1` derives the effective source zone from
the effect that moves the card itself. Both versions compute the graveyard.

The two existing [Oracle scenarios](../oracle/scenarios/templates/tv-blue.yaml)
retain their IDs and steps under the general activation prefix.

I ran the same four Dragon checks against 0.58.0 and 0.59.0. Both
passed all four. They check the activation window, a successful return
and loss of access from hand, two pending activations, and exile in
response with Tormod's Crypt. The first comparison used Mtenda Griffin
as an unrelated graveyard card. That card was unsupported in 0.58.0,
so both comparison runs used Bear Cub instead.

## Gameplay checks

The [focused suite](../test/preme/vintage_upkeep_test.exs) checks all 18
new cards and Eternal Dragon. For each card the suite checks the legal
action list and direct activation with priority during the controller's
upkeep, draw step and main phase, and during the opponent's upkeep.
A Control Magic case checks that the new controller gets the activation
window and the life gain while the owner receives the sacrificed card.

| Source | New cards | Resolution checks |
| --- | ---: | --- |
| Battlefield | 13 | Life, damage, discard, bounce, pump, trample, shroud, counters, untap, reanimation and costs |
| Graveyard | 5 | Hammer of Bogardan, Shard Phoenix and Undead Gladiator return to hand. Necrosavant and Nim Devourer return to the battlefield. |

Hell's Caretaker selects the target before sacrificing. Necrosavant
requires a sacrifice as a cost. Nim Devourer returns first and can
itself be sacrificed. The Augur of Skulls test answers the targeted
player's discard and graveyard-order prompts.

## Game replays

Ten repeated-card games finished with zero invariant findings and zero
prompt retries. Each action log replay reached a finished game. Every one
of the 134 recorded activations of the new abilities occurred in the
activating player's upkeep. The counts include 16 activations of Hammer
of Bogardan from the graveyard. Each seat order used seeds 17 and 312,
a 5,000-step limit and a 180-turn limit.

| Seat orders | Games | Activations |
| --- | ---: | ---: |
| Black and green, both orders | 4 | 57 |
| Red and black, both orders | 4 | 33 |
| Green, red, black | 2 | 44 |

| Deck | Cards and quantities |
| --- | --- |
| Black | 26 Swamp, 10 Augur of Skulls, 6 Hell's Caretaker, 10 Black Knight, 8 Sengir Vampire |
| Green | 26 Forest, 12 Llanowar Augur, 4 Life Chisel, 12 Bear Cub, 6 Colossal Dreadmaw |
| Red | 26 Mountain, 14 Emberwilde Augur, 6 Hammer of Bogardan, 8 Hill Giant, 6 Lightning Bolt |

## Verification and review

[Four new Oracle cases](../oracle/scenarios/core/activated-abilities.yaml)
cover payment before life gain, priority during an opponent's upkeep,
a return from the graveyard and a forbidden main-phase activation.
Oracle validation found zero problems across 3,835 files. The 19 source
and 73 snapshot tests passed. Formatting and strict Credo passed on
the six changed Elixir files.

All 24 cases in the two changed Oracle files passed. The template checks
and scenario gate passed with the two existing exceptions. All 517
Foundations cards still compile. The refreshed compiler manifest and
pool baseline passed their checks.

The tests caught all six [deliberate faults](../scripts/vintage_upkeep_faults.json)
across the initial run and one corrected rerun. The first main-phase
edit compared the step to a phase name and had no effect. The corrected
edit allowed activation during the precombat main phase and failed an
assertion. Other edits expanded the timing window, excluded graveyard
sources or required the owner to be active. Control Magic exposed the
owner check.

The engine passed 3,322 checks with seed 17, including nine properties.
The offline suite passed 378 checks with one snapshot test excluded.
The full Oracle run passed 18,667 checks with zero failed or blocked
cases. All 160 pending IDs and reasons matched the previous baseline.

The implementation, tests, scenarios and mutations share an author.
See the subsequent [independent review](vintage-review-03.md).
