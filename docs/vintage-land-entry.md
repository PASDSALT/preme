# Vintage expansion 2 — conditional land entry

Baseline PREME `9e3d296`, Oracle data 20261127, seed 17. This batch uses
template library 0.28.0 and [Oracle scenarios at 7dc1587](../oracle/scenarios/templates/vintage-land-entry.yaml).
It adds nine replacement templates using existing count, comparison and
subtype operations.

## Selection and compilation

Group the cards with one unmatched ability and no layout, mana or stat
blockers by normalized wording, grouping numeric variants together.
Thresholds for other lands led with 15 completions for “or more” and
another 10 for “or fewer”. Related conditions use the same entry event.

| Entry condition for avoiding the tap | Matched | Newly compiling |
| --- | ---: | ---: |
| Two or more other lands | 15 | 15 |
| Two or fewer other lands | 11 | 10 |
| Two or more basic lands | 10 | 10 |
| A basic land | 5 | 2 |
| Two or more opponents | 10 | 10 |
| Opponents control eight or more lands | 8 | 8 |
| Either of two subtypes, both article orders | 6 | 6 |
| One subtype introduced by “an” | 3 | 1 |
| **Total** | **68** | **62** |

The dry run, wave order and coverage baseline (`baselines/pool_coverage.tsv` after import)
agree on the 62 additions. All 12,836 existing IDs and fingerprints were
unchanged. The new total is **12,898 of 32,454**. There were no ambiguity
errors or Foundations changes.

Archway of Innovation, Ba Sing Se, Fire Nation Palace, Realm of Koh,
The Lonely Mountain and Thran Portal still have unsupported abilities.
None counts toward the gain.

## Meaning and behavior

All 68 changes are on face 0 of normal-layout cards. The author compared
the compiled conditions with the printed quantities, comparison directions,
controllers, basic supertype and subtype alternatives. The meaning dump
covers all 68 cards. The [independent review](vintage-review-01.md)
found no blocking issue in this batch.

The [entry tests](../test/preme/vintage_land_entry_test.exs) use public land
plays on 199 boards across the 62 cards. They check the move and new object
identity, mana availability, a rejected second land play, and the surveil
branch on the five lands that trigger when entering untapped. Other modes
and unrelated activated abilities are outside the scope of this batch.

- Wastes counts as basic. Tundra has basic land types but does not count
  as basic. A separate synthetic entry check exercises Equipment.
- Sea of Clouds checks the number of remaining opponents after a concession.
  Turbulent Fen checks the sum of two opponents' lands on all 81 boards
  with zero through eight lands each.
- At the event pipeline level, eight conditions are tested with another
  land arriving simultaneously in both orders, then with it arriving
  earlier. Only the earlier arrival counts. A separate case changes the
  entering controller while keeping the same owner.

The [testing standard](testing-vintage.md) lists the release checks. Run
`mix test test/preme/vintage_land_entry_test.exs --seed 17` for the focused
suite. The workspace run files are under
`data/runs/vintage-pilot/expansion-02`.

## Mutation checks

Each edit ran alone in a temporary copy of the template library against
the same 68 tests. All nine caused assertion failures. No run crashed or
timed out.

| Single change | Failing tests |
| --- | ---: |
| Require strictly more than two other lands | 17 |
| Require strictly fewer than two other lands | 11 |
| Count nonbasic lands toward the two basics | 10 |
| Look for a single basic under opposing control | 3 |
| Count all players as opponents | 11 |
| Count the entering player's lands toward the opposing total | 10 |
| Require both subtypes for “an … or a …” | 4 |
| Require both subtypes for “a … or an …” | 4 |
| Look for the single subtype under opposing control | 4 |

## Final verification

ExUnit passed 2,159 tests and four properties. Oracle passed 27,595 cases,
including all 17 new scenarios, with zero failures or blocks. The 161
pending cases and reasons were identical to the previous batch. Template
checks, the compiler manifest check, formatting, focused Credo and the
updated coverage comparison passed.
