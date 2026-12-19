# Vintage cycle 01 — Afterlife and Fabricate

This is the first cycle under the [operating procedure](testing-vintage.md).
It starts from PREME 5255e3c and Oracle d48fe54 on the November 27, 2026
snapshot. The pool has 32,454 cards. Library 0.35.0 raises the number
compiling from 13,019 to 13,040. All earlier fingerprints are unchanged.
The implementation and initial tests are at 34f00c2, the independent
checks at e4f20ad and the [Oracle cases](../oracle/scenarios/templates/vintage-token-keywords.yaml)
at 13faee2.

## Selection and scope

Both Tier 2 batches use the existing token engine. Afterlife covers a
mandatory death trigger. Fabricate tests how an optional cost interacts
with removal, controller changes and re-entry. The candidate ranking
predicted nine and twelve whole cards. A combined dry run confirmed 27
newly matched lines, 21 completed cards, zero ambiguities and no
Foundations changes.

| Keyword | Value | Newly compiling cards |
| --- | ---: | --- |
| Afterlife | 1 | Imperious Oligarch, Knight of Sorrows, Orzhov Enforcer, Syndicate Messenger |
| Afterlife | 2 | Debtors' Transport, Ministrant of Obligation, Orzhov Racketeers, Seraph of the Scales |
| Afterlife | 3 | Knight of the Last Breath |
| Fabricate | 1 | Accomplished Automaton, Ambitious Aetherborn, Glint-Sleeve Artisan, Highspire Artisan, Iron League Steed, Maulfist Squad, Peema Outrider, Propeller Pioneer |
| Fabricate | 2 | Angel of Invention, Elegant Edgecrafters, Visionary Augmenter, Weaponcraft Enthusiast |

Indebted Spirit, Tithe Taker, Cayth, Famed Mechanist, Cultivator of Blades,
Marionette Apprentice and Marionette Master have other unsupported text.
Only Marionette Master has Fabricate 3. An isolated fixture checks that
quantity. No general support for granting either keyword is implied.

## Behavior

The three Oracle cases failed on the old library and passed on the new
one. [Public action checks](../test/preme/vintage_token_keywords_test.exs)
exercise the changed ability on each completed card. They inspect timing,
the two distinct token types, flying, quantity, ownership and counters.
The Afterlife property varies control, destruction, exile, return to hand
and Rest in Peace. The initial draft used unsupported Swords to Plowshares.
Final Reward supplies the exile case.

- [Afterlife](../test/preme/vintage_token_afterlife_review_test.exs)
  uses the last controller when the permanent dies under CR 702.135.
  Independent checks include removing the source card from the graveyard,
  countering the trigger, and resolving two instances in either order.
- [Fabricate](../test/preme/vintage_token_fabricate_review_test.exs)
  uses CR 702.123 and 118.12. The trigger controller may pay by putting
  counters on the original permanent. If it is gone, the existing optional
  payment prompt marks the cost unavailable. It rejects payment, and
  declining creates the Servos. The independent tests vary seats, N from
  one to three, control changes, multiple instances and re-entry while
  the old trigger is waiting.

## Review and retrospective

Two reviewers separately froze expectations and proposed faults before
consulting ordinary tests. They mapped edits to source and reviewed
11 Afterlife and 16 Fabricate entries in the meaning report. All agreed
with the printed text. The frozen initial test run used the same card
subset, seed 17 and checks for every variant within each plan.

The ordinary tests detected 14/15 Afterlife faults and 8/14 Fabricate
faults. The misses explain why passing all 21 named examples was
insufficient. The Afterlife tests never killed an unrelated creature
while the source stayed alive. Fabricate missed a trigger on another
creature's entry, an incorrect chooser after control changes, the active
player choosing, tokens for the owner, capping Servos at two and accepting
payment on a returned source. These cases now inform the trigger checks
in the testing standard.

## Gameplay

Four initial burn games ended without an Afterlife trigger. The second
fixture uses a removal deck against Ministrant of Obligation and
Glint-Sleeve Artisan. Replays in both seats at seeds 17 and 312 recorded
13 Afterlife triggers creating 26 Spirits and seven declined Fabricate
payments creating seven Servos. All four games finished with no retries
or invariant findings. The [recurring games](../test/preme/vintage_games_test.exs)
use seed 17, which exercises both keywords from each seat. The direct
tests cover the counter branch the heuristic never selected.

Local evidence is under `data/runs/vintage-pilot/cycle-01`. The preflight
also reported 18 older uncollected trace sessions. This cycle continued
the existing Vintage development work. No trace records were modified.

## Verification

The combined suite caught 15/15 [Afterlife faults](../scripts/vintage_afterlife_review_faults.json),
12/12 [Fabricate faults](../scripts/vintage_fabricate_review_faults.json)
and 2/2 [payment availability faults](../scripts/vintage_fabricate_availability_review_faults.json).
All three baselines passed. All 29 edits had completed assertion witnesses.
No edit crashed or timed out. Review identified gaps in test coverage and
no confirmed engine defects. The local runs used a focused card store.
Run the same plans with the standard test store from the PREME checkout.

```sh
MIX_ENV=test mix compile
for mechanic in afterlife fabricate fabricate_availability; do
  python3 scripts/vintage_mutations.py "$(mktemp -d)" \
    --plan "scripts/vintage_${mechanic}_review_faults.json" || exit 1
done
```

- The Vintage corpus passed all 437 checks, including five properties.
- Oracle passed 27,634 cases with zero failures or blocks. All 160 pending
  cases and their reasons were identical to the previous review.
- The template gate retained its two existing exceptions. The compiler
  manifest, refreshed pool comparison, formatting and strict Credo checks
  passed. Foundations still matches all 517 cards.
- The full suite passed 2,406 checks including nine properties with seed 17
  and six parallel cases. It took 313 seconds. The separate corpus run
  took 101 seconds. The two batches shared about 15 minutes of elapsed
  work including concurrent review and verification.

## Next cycle

The refreshed [candidate ranking](../scripts/vintage_candidates.py) puts
Renown and Myriad at 13 potential completions each. Aftermath is close
behind at 12 of 27 affected cards. Choose Aftermath alone for a Tier 3
cycle to exercise casting one half of a split card from the graveyard
and exiling the spell when it leaves the stack. Check legal faces in
each zone, payment cancellation, countering and competing replacements
with an independent model before treating any of those 12 as complete.
