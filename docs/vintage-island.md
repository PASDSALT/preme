# Vintage Mechanics 03 — Island-dependent attacks

PREME 5109af7 and Oracle 9214e81 are the starting points on the November 27,
2026 snapshot. Library 0.33.0 matches the restriction on 26 cards. Twelve
now compile in full. The other 14 still need unrelated abilities or layouts.

- Armored Galleon, Deep-Sea Serpent, Ethereal Whiskergill, Hammerhead Shark
- Red Cliffs Armada, Sea Monster, Serpent of the Endless Sea, Slipstream Eel
- Steam Frigate, Vodalian Serpent, Wu Warship, Zhou Yu, Chief Commander

Coverage increased from 13,005 to 13,017 of 32,454. The dry run and baseline
comparison found zero changes to existing fingerprints or Foundations.
Oracle 47ca29a adds [two scenarios](../oracle/scenarios/templates/vintage-island.yaml)
for the attacker's own Island and the defender's nonbasic Island.

## Mechanics and checks

Under the defending-player and declaration rules, attack eligibility depends
on which player the creature would attack, including the controller of a
planeswalker it would attack. The layer pass reads current control and land
types. The declaration prompt exposes legal targets for each candidate.
The playtest policies use this information when assembling declarations.

The [public tests](../test/preme/vintage_island_test.exs) exercise all twelve
cards. Two opponents and their planeswalkers give four potential targets
across four assignments of Islands. The tests check these targets with and
without a mandatory attack. Additional cases cover control changes, loss
of abilities, concessions and changing a land's type. The property varies
tapping and the location of the qualifying Island.

The [replays](../test/preme/vintage_games_test.exs) at seed 17 put Hammerhead
Shark in both seats. Wind Drake's deck runs either Islands or Glacial
Fortresses. The latter produce blue mana without the Island subtype.
All four games finished with zero retries or invariant findings. The
policy made 24 Shark attacks with Islands. With Fortresses, 45 attempted
declarations in replay were rejected and the policy made zero Shark attacks.

All seven [faults](../scripts/vintage_island_faults.json) produced assertion
witnesses with a focused card store. They test basic lands, land type,
tapping, ownership, other players, planeswalkers and scope. The author
also wrote the implementation. The [independent review](vintage-review-02.md)
added eight faults and fixed mandatory attack choices.

## Verification

The full seed 17 run passed 2,335 checks with seven properties. After adding
the replays the recurring corpus passed 370 checks with three properties.
Oracle passed 27,629 with zero failures or blocks and the same 160 pending
cases as Modular. The template gate, compiler manifest and formatting passed.
Strict Credo reported 36 refactoring findings on touched files. Comparing
the same checks on 5109af7 yielded the same findings by rule and function.
Local logs are under `data/runs/vintage-pilot/mechanics-03`.
