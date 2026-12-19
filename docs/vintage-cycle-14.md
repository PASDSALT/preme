# Vintage cycle 14 — Umbra armor

PREME 06e3544 pins Oracle fb376cb. Library 0.48.0 adds **ten complete
cards** on the November 27, 2026 snapshot. **13,232 of 32,454 Vintage
cards compile (40.77%)**, leaving 19,222. This Tier 3 change extends
destruction replacement and damage removal.

## Coverage and meaning

The forecast, dry run and release agree. All 15 new matches are
standalone Aura keywords on the front face. Independent review checked
the printed lines, IDs, faces, positions, normalized text, instructions
and battlefield scope. All 34,456 earlier matches across 59,200 ability
rows and all 13,222 complete cards retain their fingerprints from
8d30335. The new fingerprints match the dry run.

The [author tests](../test/preme/vintage_umbra_armor_test.exs) cast
each Aura on Bear Cub and check the resulting characteristics. Terror
destroys the Aura even though it bars regeneration of the creature.
The Cub keeps its identity, loses the Aura's benefit and dies to Murder.

| Aura | Enchanted Bear Cub |
| --- | --- |
| Bear Umbra | 4/4 |
| Boar Umbra | 5/5 |
| Crab Umbra | 2/2 |
| Drake Umbra | 5/5 with flying |
| Eel Umbra | 3/3 |
| Eland Umbra | 2/6 |
| Felidar Umbra | 2/2 with lifelink |
| Hyena Umbra | 3/3 with first strike |
| Mammoth Umbra | 5/5 with vigilance |
| Spider Umbra | 3/3 with reach |

Indrik, Lion, Octopus, Snake and Treefolk Umbra still have unsupported
companion text. The separate references on Dog Umbra, Umbra Mystic and
Estrid, the Masked also remain unmatched.

## Which object is being destroyed?

Under CR 702.89a the [replacement planner](../lib/preme/replacements.ex)
checks current attachments and effective keywords. The affected
permanent's controller chooses among competing effects. Each Aura is
a distinct choice even if two have the same name and text. The planner
removes the host's marked damage and processes a new destruction for
the chosen Aura. Both operations wait for the batch's choices.

An indestructible creature never needs to spend its armor. An
indestructible Aura saves the host, stays attached and can save it
again. A regeneration shield on the Aura can apply even when the spell
prohibits regenerating the creature. The host retains its tap and
combat status. Only its own damage clears.

Three [Oracle scenarios](../oracle/scenarios/templates/vintage-umbra-armor.yaml)
failed on the previous library and passed on 0.48.0. They cover lethal
damage followed by another hit, Terror with Rest in Peace, and zero
toughness. Removing Felidar Umbra from one creature and attaching it to
another moves both lifelink and protection.

Four extra probes passed outside the score. Eel Umbra entered in
response to Terror. Felidar Umbra moved in response to Murder, once
with the old host targeted and once with the new host targeted. Bear
Umbra saved a tapped attacker while its granted attack trigger was on
the stack. The creature stayed in combat and the trigger untapped a
Forest after the Aura left.

## Independent review

The [review suite](../test/preme/vintage_umbra_armor_review_test.exs)
at aefb335 and ecab8ee uses synthetic zero-cost cards. Its 2/2 model
crosses zero or one prior damage, zero to two identical Auras and four
events. The events are ordinary damage, deathtouch damage, destruction
and destruction with regeneration prohibited. The 24 histories yield
31 outcomes after exploring each legal choice. Seven destroy the
creature, three leave a nonlethal mark and 21 spend one Aura.

Other tests cover save and restore, invalid answers, stolen creatures,
nested protection, regeneration in both orders, an untapped blocker,
sacrifice, exile and bounce. Losing a player mid-choice leaves either
one mandatory replacement or the original destruction. A simultaneous
wipe moves an Aura only once. Two affected players make their choices
in turn order before either Aura moves.

## What the first tests missed

The [damage plan](../scripts/vintage_umbra_armor_damage_review_faults.json)
and [replacement plan](../scripts/vintage_umbra_armor_replacement_review_faults.json)
at ecab8ee supplied 17 independent edits. The 13 author tests at
06e3544 caught five by assertion, missed eleven and errored on one.
The 32 combined tests caught 14 by assertion and errored on three.

Two tests tried to read damage after a faulty implementation had
already killed the creature. One edit removed only one damage. Two
others disallowed protection across controllers or by an indestructible
Aura. Commit 2173a82 asserts that the original ID is still on the
battlefield with zero damage. The first results above exclude all runs
that errored, including runs with other assertion failures.

| Survivor group | Distinguishing check |
| --- | --- |
| Any Aura protects, or only one controlled by the creature's controller does | Put a plain Aura nearby and let a different player control the armor. |
| Ignore deathtouch, spend armor on an indestructible creature or skip an indestructible Aura | Apply a sublethal deathtouch hit and vary which permanent is indestructible. |
| Restrict hosts to creatures, bypass further replacements or carry the regeneration prohibition to the Aura | Protect the Aura itself, regenerate it or redirect its destination. |
| Let the owner choose, merge identical choices or reverse player order | Steal the host, offer two identical sources and require two players to make choices before the batch executes. |

Repeating both suites with the two corrected assertions gave **6/17**
for the author suite and **17/17** for the combined suite. All four
baselines and 34 edited runs completed using a focused card store,
an isolated build and seed 17. Every detection had an assertion
witness. To repeat the combined suite with the full card store, run
these commands from PREME.

```sh
MIX_ENV=test mix compile
for plan in scripts/vintage_umbra_armor_*_review_faults.json
do
  python3 scripts/vintage_mutations.py "$(mktemp -d)" --plan "$plan" || exit 1
done
```

## Game evidence

Ten stress games finished in 4,306 steps without invariant findings
or prompt retries. Replay checked the Aura's attachment immediately
before each save and the creature's identity and damage afterward.

| Matchup | Seeds | Games | Aura casts | Saves |
| --- | --- | ---: | ---: | ---: |
| Green against black with removal, both seats | 17, 312 | 4 | 10 | 1 |
| Green, black, red and red, green, black | 17, 312 respectively | 2 | 5 | 0 |
| Green against Typhoid Rats, both seats | 17, 312 | 4 | 9 | 4 |

The first group saved a Bear Cub. The [recurring duels](../test/preme/vintage_games_test.exs)
keep both seat orders against Typhoid Rats at seed 312. Each saved
two opposing creatures. All five saves used Spider Umbra. Games did
not reach a replacement ordering prompt, so the bounded histories
supply that evidence.

Green used 24 Forest, eight Llanowar Elves, 12 Bear Cub, ten Spider
Umbra and six Boar Umbra. Black used 24 Swamp and 12 each of Typhoid
Rats, Murder and Terror. The second black list replaced all removal
with more Rats. Red used 24 Mountain and 12 each of Goblin Wardriver,
Horrible Hordes and Lightning Bolt.

## Release checks and follow-up

- About nine minutes elapsed through the engine commit including
  independent review. Scoring and the longer checks continued afterward.
- All 517 Foundations cards compile. Template checks, D5 with its two
  existing exceptions, the compiler manifest and Vintage baseline passed.
  Formatting and strict Credo passed on 15 changed Elixir files.
- Oracle passed 27,679 checks with zero failures or blocks. All 160
  pending cases matched cycle 13.
- At seed 17 the full suite passed 2,886 checks including nine properties
  in 399 seconds. The recurring run passed 914 of those checks including
  five properties in 272.4 seconds. Those runs started before the two
  test assertion corrections. A focused run passed all 32 Umbra armor
  tests afterward. No engine code changed during scoring.

Cycle 15 is due for the five-cycle review. Pair **Fog's combat damage
prevention** with the **declare attackers casting restriction** if
the existing prevention and timing checks suffice. Each family has
ten potential completions. Compare an attack on the player with an
attack on another player or a planeswalker. Remove the attacker after
declaration. Separate combat damage from spell damage during combat
and check prevention across multiple combat phases and turn boundaries.
Use the new armor cards to distinguish preventing damage from replacing
the subsequent destruction.
