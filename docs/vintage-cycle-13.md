# Vintage cycle 13 — Battle cry and Rampage

PREME 5b0cf56 pins Oracle 6bfedc5. Library 0.47.0 adds **19 complete
cards** on the November 27, 2026 snapshot. **13,222 of 32,454 Vintage
cards compile (40.7%)**, leaving 19,232. Both Tier 2 mechanics reuse
existing combat events and continuous effects.

## Coverage and meaning

The forecast counted nine direct completions per mechanic. The dry
run found a tenth Battle cry card through a Landfall grant. All 24
new ability fingerprints matched the dry run. All 34,432 earlier
matches across 59,200 rows and all 13,203 earlier complete cards
retained their fingerprints from a7a368f. Independent review compared
the pinned text, IDs, faces and lines with the compiled instructions,
including trigger source, timing, quantity and duration.

The [Battle cry tests](../test/preme/vintage_battle_cry_test.exs)
compare an attacking Bear Cub with one held back. They check the
source, recipients and resulting damage for Accorder Paladin, Goblin
Wardriver, Kuldotha Ringleader, Loxodon Partisan, Primaris Chaplain,
Rhox Veteran, Rosnakht, Heir of Rohgahh, Sanguine Evangelist and
Signal Pest. Reckless Pyrosurfer only boosts the Cub after its Landfall
trigger resolves. Hero of Bladehold, Hero of Oxid Ridge, Imperial
Hullbreachers, Iraxxa, Empress of Mars and Ria Ivor, Bane of Bladehold
still have unmatched text.

The unrelated instant Battle Cry exposed a collision in the card-name
check. The [checker](../lib/preme/templates/checker.ex) accepts an
exact multiword keyword only when its spelling maps to the registered
atom and another card supplies both the keyword metadata and a
standalone printed line. The instant retained its fingerprint.

The [Rampage tests](../test/preme/vintage_rampage_test.exs) vary the
number of blockers from zero to three on each of nine attackers while
a separate blocker guards against a second attacker.

| N | Newly complete cards |
| ---: | --- |
| 1 | Balduvian War-Makers, Horrible Hordes, Hunding Gjornersen, Marhault Elsdragon |
| 2 | Chromium, Craw Giant, Frost Giant, Wolverine Pack |
| 3 | Aerathi Berserker |

## What is still in combat when the trigger resolves?

Battle cry (CR 702.91) gives each other attacking creature +1/+0
until end of turn. With Dalkovan Packbeasts and Goblin Wardriver,
resolving Mobilize first gives three 2/1 attackers. Reversing the
order gives three 1/1 attackers. In both orders the Packbeasts
become 1/4. A first fixture incorrectly assumed 0/3 base stats.

Rampage N (CR 702.23) triggers once per instance when the creature
becomes blocked. On resolution, the attacker gets N times the number
of blockers beyond the first in both power and toughness. Removing
the last blocker leaves the bonus at zero. A blocker leaving later
does not reduce the bonus.

Four [Oracle scenarios](../oracle/scenarios/templates/vintage-combat-bonuses.yaml)
failed on the old library and passed with both mechanics. They combine
Goblin Wardriver and Frost Giant, return a Battle cry source to hand,
check a single block and remove blockers before and after resolution.

## Independent review and test discrimination

The [Battle cry model](../test/preme/vintage_battle_cry_review_test.exs)
at 463c086 covers all 16 attack subsets and both applicable source
orders in 20 executions. The [Rampage model](../test/preme/vintage_rampage_review_test.exs)
at f94ad13 covers values 1–3, zero to four blockers and every number
removed before resolution. Of 45 histories, 42 produced a trigger and
18 produced a positive bonus. The trample fixture needed to respond
to the graveyard ordering prompt after simultaneous deaths.

| Mechanic | Independent plan | Author tests | Combined tests | Faults detected before → after |
| --- | --- | ---: | ---: | ---: |
| Battle cry | db111cc | 11 | 20 | 12/16 → 16/16 |
| Rampage | 0851018 | 9 | 22 | 9/16 → 16/16 |

The first Battle cry suite distinguished both Mobilize orders but
missed four faults. Bounce the source, include a shrouded attacker
and another attacker with Battle cry, and check cleanup. The first
Rampage suite varied blocker quantity but missed seven faults. Change
the count before resolution, including down to zero, share a blocker,
remove the ability, put Rampage on defense, resolve two instances
independently and follow the bonus through cleanup.

All eight baselines and 64 edited runs completed using seed 17, a
focused card store and an isolated copy of the compiled modules.
Each detection had an assertion witness. To repeat the combined
checks with the full card store, run these commands from PREME.

```sh
MIX_ENV=test mix compile
for plan in scripts/vintage_{battle_cry,rampage}_*_review_faults.json
do
  python3 scripts/vintage_mutations.py "$(mktemp -d)" --plan "$plan" || exit 1
done
```

Outside those scores, 12 Battle cry probes covered concessions,
Mentor ordering, grant expiry, loss of abilities, delayed exile and
return, and companion abilities. Ten Rampage probes crossed two orders
with five points at which a defending player left a three-player game.
All passed. The blocker model covers declarations and removals. It
does not exhaust effects that add blockers during combat.

## Game evidence

Six stress games finished in 3,334 steps without invariant findings
or prompt retries. Replay checked each affected set against current
attackers and each Rampage bonus against the source's blockers.

| Seats | Seed | Battle cry triggers | Bonuses given | Rampage triggers | Alternate double blocks |
| --- | ---: | ---: | ---: | ---: | ---: |
| Red, green | 17 | 4 | 5 | 2 | 3 |
| Green, red | 17 | 6 | 15 | 1 | 2 |
| Red, green | 312 | 8 | 15 | 1 | 1 |
| Green, red | 312 | 0 | 0 | 2 | 4 |
| Red, white, green | 17 | 11 | 33 | 6 | — |
| Green, red, white | 312 | 20 | 109 | 12 | — |
| Total | | 49 | 177 | 24 | 10 |

All 24 Rampage triggers resolved with one blocker and zero bonus.
Replaying ten legal double blocks at duel prompts verified +1/+1 on
each branch. The [recurring tests](../test/preme/vintage_games_test.exs)
keep the seed 17 duels with five of those branches. The multiplayer
games add a white list of 24 Plains, 12 Accorder Paladin, 10 Dalkovan
Packbeasts and 14 Horrible Hordes to the red and green lists in that file.

## Release checks and follow-up

- About 11 minutes elapsed through the engine commit, including
  independent review. The longer checks continued afterward.
- Template checks and D5 passed with the two existing exceptions.
  All 517 Foundations cards compile. The compiler manifest and Vintage
  baseline checks passed. Formatting and strict Credo passed on 23
  changed Elixir files.
- Oracle passed 27,676 checks with zero failures or blocks. The 160
  pending cases matched cycle 12 exactly.
- At seed 17, the full suite passed 2,852 checks including nine
  properties in 359.2 seconds. The recurring suite passed 880 of
  those checks including five properties in 253 seconds.

For the next cycle, take **Umbra armor** on its own. The candidate
report shows ten potential completions among 15 standalone lines.
Also inspect three other references on Dog Umbra, Umbra Mystic and
Estrid, the Masked. Exercise the destruction replacement with lethal
damage, explicit destruction, competing Auras and regeneration. Check
that sacrifice and zero toughness still put the creature into its
owner's graveyard.
