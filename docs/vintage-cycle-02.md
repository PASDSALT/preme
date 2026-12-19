# Vintage cycle 02 — Aftermath

This Tier 3 cycle starts at PREME 896a7aa and Oracle 13faee2, on the
November 27, 2026 card snapshot. The [candidate report](../scripts/vintage_candidates.py)
predicted 12 completions from 27 Aftermath cards. The dry run matched
all 27 lines and completed those 12 cards without ambiguity. Template
library 0.36.0 raises the Vintage count from 13,040 to 13,052 of 32,454.
The old fingerprints and all 517 Foundations cards are unchanged.

## What changed

- CR 702.127a and 709.3 apply to the selected half. Aftermath allows the
  player to cast that half from their graveyard for its usual costs.
  A different permission can allow a cast from another graveyard.
  No permission lets a player cast the Aftermath half from hand or exile.
- The permission check in [CastPlans](../lib/preme/stack/cast_plans.ex)
  also applies to legal action discovery. The [replacement](../lib/preme/replacements.ex)
  looks at the spell's active keyword and cast zone. Flashback still
  depends on the alternative cost paid. Exile applies to any departure
  from the stack, including a countered spell or a spell with no legal
  targets. A spell copy that was never cast has no such cast origin.
- [Nested cast prompts](../lib/preme/effects/permissions.ex) now use the
  same face characteristics and zone restriction as direct casts.

The initial implementation and ordinary tests are at f9721f3. The
independent model and edits are at e69b0e5. The prompt fix and review
follow-ups are at 5e7e10a. [Oracle scenarios](../oracle/scenarios/templates/vintage-aftermath.yaml)
are pinned at 8064838.

## Coverage and boundaries

The independent reviewer checked all 27 second halves against printed
text, face, line, cost, type and compiled keyword. Twenty-five are
sorceries. Mind and Cooperate are instants. Fifteen cards still have
other unmatched abilities, including Refuse // Cooperate. They contribute
no full-card credit.

Each [named test](../test/preme/vintage_aftermath_test.exs) checks
discovery, illegal first and fused halves, cancellation, mana spent,
the chosen spell on the stack, resolution, exile of the original card
and rejection of a new cast from exile. The witnesses cover the changed
half. They do not certify every interaction of every first half.

| Completed card | Resolution witness |
| --- | --- |
| Claim // Fame | Power increase and haste, plus loss of the target in response |
| Consign // Oblivion | Opponent discards two and orders the graveyard |
| Farm // Market | Draw two, discard two, order the graveyard |
| Heaven // Earth | X = 2 damages ground creatures and spares the flyer |
| Mouth // Feed | Two qualifying creatures draw two cards |
| Never // Return | Exile a graveyard card and make a Zombie |
| Onward // Victory | Grant double strike to the target |
| Prepare // Fight | Choose two targets in order and observe both sides of the fight |
| Road // Ruin | Three lands deal exactly three damage to a surviving creature |
| Spring // Mind | Draw two cards, or draw none if countered |
| Start // Finish | Sacrifice an own creature as a cost before destroying the target |
| Struggle // Survive | Move cards from both graveyards to the corresponding libraries |

Review strengthened Feed, Ruin and Survive to distinguish a fixed draw
of one, lethal damage below the correct amount, and a one-sided shuffle.
Additional cases cover competing replacements with Rest in Peace and
both halves gaining flashback from Snapcaster Mage. The Oracle games
cast Mouth then Feed on the same turn and counter Mind. Both scenarios
failed to compile with the old library. The first full Oracle run caught
incorrect line citations that the scenario-only runner skipped. Aftermath
is line 1 of the second face and line 2 of each of those whole cards.

## Independent review

The reviewer froze the expectations and fault descriptions before
inspecting implementation or ordinary tests. The [bounded model](../test/preme/vintage_aftermath_review_test.exs)
compares offered actions and 40 direct attempts across five origins,
two grant settings, two timings and both halves. A separate matrix
resolves 24 paid casts across six permission and face combinations and
four exits. It checks the destination, owner, same-name neighbor,
target outcome and number of moves. The exit matrix uses a synthetic
split card and a synthetic return-to-hand response. These tests also
cover cancellation at targets and payment, exact mana and an ordinary
split card. They bound the cases tested, without proving the entire engine.

| Independently designed edits | Ordinary tests | With model |
| --- | ---: | ---: |
| [Cast eligibility and cost](../scripts/vintage_aftermath_cast_review_faults.json) | 3/10 | 10/10 |
| [Stack departures](../scripts/vintage_aftermath_exit_review_faults.json) | 3/5 | 5/5 |

The original ExUnit suite concentrated on positive casts from the
owner's graveyard. It missed combined-face restrictions, blanket
restrictions on second halves, casts from hand and exile, both errors
in granting access to another graveyard, timing, an owner-only exit
rule and a replacement applied only on the way to the graveyard.
These scores cover the focused tests only. The separate Oracle scenarios
and gameplay tests were outside the mutation run.

### A defect outside the model

Both sets of tests missed a separate list of candidates built during
resolution. Kari Zev's Expertise offered Struggle // Survive for a free
cast from hand. Struggle costs three and Survive costs two but requires
a graveyard. Neither half is legal under the two-mana limit. Direct
commands correctly rejected both.

The reviewer independently reproduced the issue with Electrodominance.
[Regression tests](../test/preme/vintage_aftermath_permission_test.exs)
now check the contents of a mixed list, the absence of an empty prompt
at X = 2 and successful resolution of Struggle at X = 3. The extra
[prompt edit](../scripts/vintage_aftermath_prompt_review_faults.json)
was designed after finding the defect and is scored separately.

## Gameplay

Four games used 26 Forests and 34 Mouth // Feed against 26 Mountains
and 34 Hill Giants, alternating seats at seeds 17 and 312. All finished
without retries or invariant findings. The replays counted 43 Mouth casts,
43 Hippos and seven graveyard casts of Feed, all seven exiled. Seed 312
in seat A never exercised Feed. The [recurring checks](../test/preme/vintage_games_test.exs)
use seed 17, which cast Feed once in seat A and three times in seat B.

## Verification

The final 23 focused checks detected all 15 original edits and the one
post-discovery edit with completed assertion witnesses. The hand and
exile fault anchors changed from private to public function declarations
when the prompt began sharing the restriction. The behavior of the edits
stayed the same. A validation run overlapped recompilation of the stack
module and produced a missing-module error. That run was discarded.
Both original plans were rerun on the stable build. All clean baselines
passed, with no crashes, timeouts or stale replacements in the rerun.

The local runs used a focused store at seed 17. From PREME, run the
plans on the default test store with the following commands.

```sh
MIX_ENV=test mix compile
for plan in cast exit prompt; do
  python3 scripts/vintage_mutations.py "$(mktemp -d)" \
    --plan "scripts/vintage_aftermath_${plan}_review_faults.json" || exit 1
done
```

Local logs, data comparisons, replay files and review notes are in
`data/runs/vintage-pilot/cycle-02`. The implementation and test revisions
took about 13 minutes elapsed with review and checks running concurrently.

- The Vintage corpus passed 462 checks including five properties in 116.5 seconds.
- The template gate passed with the same two exceptions. The compiler
  manifest, pool comparison, formatting and strict Credo checks passed.
- The full suite passed 2,431 checks including nine properties with seed
  17 and six parallel cases in 310.8 seconds.
- Oracle passed 27,636 cases with no failures or blocks. All 160 pending
  cases and their reasons matched cycle 01.

## Next cycle

The refreshed ranking suggests Renown (13 prospective completions)
and Evolve (11) as two related Tier 2 batches. Both place +1/+1
counters through triggers. Check the conditions on announcement and
resolution, especially what happens with multiple pending triggers.
Confirm the expected 24 cards in the dry run before counting them.
