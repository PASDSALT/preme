# PREME TV Classics

This batch reconstructs the documented swaps in the eight 60-card lists at
PREME TV revision `225a094`. It does not identify the lists with a particular
tournament registration. The TV changes are in `872bf33`, with engine
scenarios in PREME Oracle `b618f2a`. Existing replay files retain their decks.

| Deck | Removed | Added |
| --- | --- | --- |
| 1998 Draw-Go | 2 Tradewind Rider, 3 Mana Leak, 4 Stalking Stones | 2 Rainbow Efreet, 3 Power Sink, 4 Island |
| 1998 White Weenie | 4 Savannah Lions, 2 Pacifism | 4 Tithe, 2 Cataclysm |
| 2004 Affinity | 4 Atog, 4 Somber Hoverguard | 4 Arcbound Ravager, 4 Disciple of the Vault |
| 2004 UW | 3 Serra Angel, 3 Mahamoti Djinn, 3 Dismiss | 3 Exalted Angel, 3 Eternal Dragon, 3 Decree of Justice |
| 2006 Zoo | 3 Volcanic Hammer, 2 Shock, 2 Loxodon Hierarch | 3 Burning-Tree Shaman, 2 Tin Street Hooligan, 2 Umezawa's Jitte |
| 2006 Orzhov | 2 Phyrexian Arena, 2 Distress, 3 Pillory of the Sleepless | 2 Dark Confidant, 2 Castigate, 3 Umezawa's Jitte |
| 2009 Jund | 2 Mind Rot | 2 Blightning |
| 2009 UW | 2 Elspeth, Knight-Errant, 3 Pacifism, 4 Adarkar Wastes | 2 Jace, the Mind Sculptor, 3 Oblivion Ring, 4 Glacial Fortress |

Draw-Go has three substitutions for two originals. Islands keep its land
count at 24. Zoo keeps two of each card described as extra. Affinity retains
all four Cranial Plating. The TV regression test checks these slots and
expands every deck through the engine pool.

## What changed in the engine

Glacial Fortress already worked. All 17 other originals and 25 incidental
matches now compile. The Vintage pool increased from 12,955 to 12,997
with no previous ID lost or IR fingerprint changed. Template version
0.31.0 matches all 76 abilities in this 43-card review. Only the listed
slots changed in TV.

| Test file under `test/preme` | Behavior checked |
| --- | --- |
| `tv_blue_test.exs` | Phasing, attachments, damage cleanup, departure and save restoration, Power Sink payment and penalties, Eternal Dragon upkeep |
| `tv_choices_test.exs` | Cataclysm, Tithe, Decree of Justice, Jace and shared library actions |
| `tv_triggers_test.exs` | Modular 1, artifact deaths, combat and noncombat damage, activation triggers, mana spent and Equipment modes |
| `tv_hand_test.exs` | Reveal, exile, discard, damage, upkeep life loss and linked return, including token copies and removal in response |

The static meaning check flags eight linked-exile pairs because it sees
the standalone exile instruction. The VM pairs the entering object's
identity with the leave trigger at resolution. All eight pairs have public
return tests. Two simultaneous Rings, a source that leaves early, and a
token copy distinguish incorrect pairings. The advisory remains visible.

## Evidence and limits

The engine suite passed 2,296 checks, including five properties. TV
passed 37 tests. The full Oracle run passed 27,626 cases with no failures
or blocks and the same 160 pending cases. After the follow-up fixes we
reran all 23 TV scenarios, all 54 focused tests and the engine suite.

Run `mix test test/preme/tv_*_test.exs` and
`mix preme.oracle oracle/scenarios/templates/tv-*.yaml` in PREME.
In PREME TV run `mix test` and `mix preme_tv.check_decks`.
The TV client can choose to decline or pay X from 0 through 12 when
cycling Decree. The offline heuristic still declines that option.

* The Cataclysm test enumerates 32 boards and all keep assignments using
  an independent table of card types. It checks the resulting set of
  objects, including the case in which one object fills two roles.
* Separate reviewers compared the original abilities with the tests.
  Follow-up cases cover legacy saved prompts, token copies and a
  departing controller of a phased-out permanent.
* Six independently authored mutations changed discard versus exile,
  Modular's last counter count, the spent-color check, the player whose
  lands tap, attachment phasing and Jace's shuffle zone. Three further
  mutations removed exile linkage, removed land choices and restored
  phased permanents on the wrong turn. Each caused at least one assertion
  failure in a separate in-memory variant.
* For each TV matchup, run the playtest runner with the listed seat order
  at seed 17 and reversed at seed 312, invariant checks enabled, a 60-turn
  limit and a 2,500-step limit. All eight games finished without findings
  or prompt retries. Thirteen of the 18 originals were seen in the runner's
  cards-cast log. These games exercise the offline heuristic. Live model
  decisions were outside the run. The individual tests cover interactions
  missed in play, including Blightning, Decree of Justice, Eternal Dragon,
  Jace and Power Sink.

Phasing here covers an activated phase-out and indirect phasing of attached
permanents. Modular matches the printed Modular 1 pattern. Power Sink
recognizes lands with activated mana abilities through the existing classifier.
These checks do not establish coverage for every variant of those mechanics.
