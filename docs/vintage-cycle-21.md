# Vintage cycle 21 — Conditional activations

Library 0.55.0 adds **21 complete cards** on the November 27, 2026 pool.
**13,355 of 32,454 Vintage cards compile (41.15%)**, leaving 19,099.
Oracle af6032e adds four cases to the activated abilities suite.

## What changed

The structural planner at 47dc083 found four activation restrictions
whose predicates already parsed in other contexts. The activation parser
now reuses those expressions. Existing activation checks evaluate them
before costs are paid. There is no intervening condition to recheck when
the ability resolves.

| Requirement | Newly matched lines | New cards | Boundary exercised |
| --- | ---: | ---: | --- |
| Seven cards in your graveyard | 14 | 13 | Six, seven and eight cards, opposing graveyard, sacrifice as cost |
| A creature died this turn | 4 | 4 | Prior graveyard contents, opponent's creature dying, history reset |
| You control a creature with power at least four | 3 | 2 | Combined power, opposing creature, temporary changes, mana ability |
| You attacked this turn | 2 | 2 | Opposing attack, own declaration before damage, graveyard source |

The 21 forecast Oracle IDs matched the new completions exactly. Across
59,200 ability rows, all 34,634 earlier matches and all 13,334 previously
compiling cards retained their fingerprints. The meaning dump showed 21
battlefield activations and two graveyard activations. Bloodsoaked Champion
and Repeating Barrage use the graveyard through the existing effective
source-zone calculation. Fanatic of Rhonas and Loot, the Anomaly still
have other unmatched text.

## Verification

- [Activation tests](../test/preme/vintage_activation_test.exs) compare
  legal actions with direct requests under each condition. Nomad Stadium
  cannot provide its own seventh card. Bonders' Enclave still draws when
  the qualifying creature loses power in response.
- [Resolution tests](../test/preme/vintage_activation_resolution_test.exs)
  complete the remaining effects. Across the two files, 40 tests exercise
  all 21 new cards. Some fixtures set turn history directly. The
  [Oracle cases](../oracle/scenarios/core/activated-abilities.yaml)
  use public actions to cause a death and declare an attacker.
- The [mutation plan](../scripts/vintage_activation_faults.json) detected
  all six changes to graveyard thresholds, power comparisons and turn
  history. The static checker verified 512 edits across 97 plans.
- The default Oracle run passed 18,651 checks with no failures or blocks.
  All 160 pending IDs and reasons matched the baseline. The Oracle source
  and snapshot suites passed 19 and 73 tests respectively.
- At seed 17 the engine passed 3,207 checks including nine properties.
  Foundations retained all 517 cards. Template checks, the scenario gate
  with two existing exceptions, the manifest and the coverage diff passed.

Nine stress games at seeds 17 and 312 finished and replayed with no
invariant findings or prompt retries. The action logs contained 15
Bonders' Enclave activations, five Bloodsoaked Champion activations and
one Barbarian Ring activation. The games did not exercise the death
condition. Its evidence comes from the direct tests and Oracle.

The first run exposed stale version and card-count assertions. The
planner test also used a death condition as a negative example for the
activation parser. It now uses a kicker condition. The resolution fixtures
needed the predefined token store and the correct damage field.

The implementation, tests, scenarios and mutations share an author.
See the subsequent [independent review](vintage-review-03.md). This batch
measures a selected group of conditions with existing predicates.
It does not estimate the yield of all remaining restrictions.

## Next candidates

The refreshed planner estimates 23 cards for the restriction before
attackers are declared on your turn. Test skipped and additional combat
phases before attempting that timing change. The two combat triggers
from the earlier grammar investigation remain a separate option.
