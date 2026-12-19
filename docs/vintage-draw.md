# Vintage expansion 1 — draws with explicit subjects

The starting point is `vintage-baseline-2026-12-16` (PREME `013253f`), the
20261127 Oracle data and seed 17. This batch uses the pilot's Maple proposal
and Oracle scenarios at `5cf2e2c`. The two patterns reuse existing instructions.
No engine operation or card-specific dispatch was added.

## Compilation and meaning

The Vintage dry run found 25 newly matched abilities on face 0 of 25 normal
cards. The 21 new entries in pool coverage (`baselines/pool_coverage.tsv` after import)
record the Oracle IDs and compiled fingerprints. All 12,815 prior entries
were identical. The result is **12,836 of 32,454** with all 517 Foundations
cards unchanged and zero pool ambiguity errors.

In 24 abilities the plural verb binds to “you”. The controller draws the
printed number even when another player is a target or the preceding
sentence affects everyone. Funeral Rites has a separate sequence with
independent draw, loss and mill counts. The pilot's blind review covered
the original five spells. For this batch the author checked the complete
set against the meaning dump. The [independent review](vintage-review-01.md)
found no blocking issue in this batch.

| Draw path exercised | Newly compiling cards |
| --- | --- |
| Draw and lose life | Ambition's Cost, Ancient Craving, Night's Whisper, Succumb to Temptation, Visions of Villainy |
| Each player loses life first | Crushing Disappointment |
| Draw, lose life, mill | Funeral Rites |
| Chosen draw mode | Abzan Charm, Gruesome Realization, Impossible Choice, Test of Conviction |
| Opponents discard | Bad Deal, Mindculling |
| Create a token or gain life | Circle of Power, Voyage Home |
| Enter or death trigger | Phyrexian Gargantua, Sphinx of Enlightenment, Bequeathal |
| Sacrifice or loyalty ability | Infernal Idol, Moriok Replica, Nicol Bolas, the Deceiver |

Four more cards gained a draw match only. Decode Transmissions still needs
Void, Feed the Infection needs its poison condition, Liliana's Contract needs
its upkeep win condition, and Rowan's Grim Search needs bargain and its
conditional library selection. They are excluded from the gain.

## Behavioral scope

[Public-action tests](../test/preme/vintage_draw_test.exs) track the top
cards by object ID and their identity after moving, check recipients and
life totals, and run playtest invariants at each transition. The opposing
creature in Bequeathal's test starts enchanted. The planeswalker starts
with sufficient loyalty. Mana is supplied directly. The tests exercise the
draw mode of modal spells and do not certify every alternate mode, cost
reduction, later token trigger or unrelated ability.

Six spells cross two turn orders (two and three players) and three library
depths. Additional cases cover failed draws, an invalid mode, a life gain
replacement, two opponents discarding, pronoun binding and eight independent
draw/loss/mill combinations. An early test counted moves to hand as mills.
Restricting the check to library-to-graveyard moves fixed that fixture.

The [Oracle scenarios](../oracle/scenarios/templates/vintage-controller-draw.yaml)
check recipients, exhaustion after successful draws, and full and short mills.
Run the validation commands in the [testing standard](testing-vintage.md)
plus `mix test test/preme/vintage_draw_test.exs --seed 17`.

## Mutation checks

Run one fault at a time against the same 28 tests. For the first three,
edit a temporary copy of the Funeral Rites template. For the rest, use
the pilot's `batch/fault.exs` in a separate Elixir VM. All failures were
assertion mismatches. No run crashed or timed out.

| Change | Failing tests |
| --- | ---: |
| Gain life instead of losing it | 3 |
| Lose life before drawing | 1 |
| Draw for each player | 2 |
| Queue one extra draw | 27 |
| Lose one extra life | 20 |
| Always mill one | 2 |

Only the event-order test caught the reordered life loss. Final zones and
life totals alone would have accepted it.

## Final checks

ExUnit passed 2,091 tests and four properties. Oracle passed 27,578 cases
with zero failures or blocks. All 161 pending cases and reasons matched
the starting baseline. Template checks, the compiler manifest check and
the updated Vintage comparison passed. The local run records are under
`data/runs/vintage-pilot/expansion-01` in the workspace.
