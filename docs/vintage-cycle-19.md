# Vintage cycle 19 — Sunburst and counters per color spent

PREME 6f60b08 pins Oracle 93aedae. Library 0.53.0 adds **14 complete
cards** on the November 27, 2026 snapshot. **13,320 of 32,454 Vintage
cards compile (41.04%)**, leaving 19,134. These two Tier 2 batches
reuse payment tracking and the existing counter replacement machinery.

## Scope and meaning

The forecast, dry run and release agreed on 24 new ability matches and
14 completions. Across 59,200 ability rows, all 34,579 earlier matches
and all 13,306 complete cards kept their fingerprints from 48b5cdd.
Independent reviews compared each changed face and line with the raw
text, normalized form, compiled ability, effective zones and self scope.

- [Sunburst](../test/preme/vintage_sunburst_test.exs) matched eight
  creatures and seven noncreatures. Baton of Courage and Pentad Prism
  entered with charge counters. Etched Oracle, Skyreach Manta,
  Solarion, Suncrusher and Suntouched Myr entered with +1/+1 counters.
  Sawtooth Thresher stayed 1/1 after a colorless payment.
- [The explicit +1/+1 wording](../test/preme/vintage_converge_test.exs)
  matched seven lines with the Converge ability word and two without.
  The six completions are Crystalline Crawler, Rancorous Archaic,
  Skyrider Elf, Springmantle Cleric, Tajuru Stalwart and Woodland
  Wanderer. At X = 3 the Elf received four counters for five mana.

Seven Sunburst cards and three with the explicit wording still have
unsupported companion abilities. Modular—Sunburst, grants, Glinting
Creeper's two counters per color and Prism Array's crystal counters are
outside these templates. The witnesses cover the changed behavior on
every completion. They do not establish every unrelated ability.

## Rules and tests

Under rules 614.1c, 614.12 and 702.44a–d, the resolving spell's payment
determines the number of counters. Each color contributes at most one.
Sunburst reads the copiable types after an entry copy choice and ignores
type-changing effects. The explicit wording always adds +1/+1 counters.
A zero result produces no replacement choice.

- The [Sunburst review](../test/preme/vintage_sunburst_review_test.exs)
  held the cost at six and varied zero to five colors, three type lines
  and three counter environments for 54 cases. With two Sunbursts and
  two colors, applying Doubling Season between the replacements gives
  six counters. Applying it last gives eight. Other tests cover Riot,
  animation, copy choices, spell copies and reanimation.
- The [payment review](../test/preme/vintage_converge_review_test.exs)
  enumerated all 126 four-mana allocations for Crystalline Crawler
  and 56 three-mana allocations for Tajuru Stalwart. All 147 legal
  allocations gave the expected counts. All 35 lacking required green
  were rejected. Separate cases cover snow, filters, Dash, Offspring,
  Casualty, save and restore, counter multipliers and recasting.
- [Two further interactions](../test/preme/vintage_color_entry_test.exs)
  at 6f0a162 are outside the mutation scores. Pentad Prism spends both
  charge counters on Tajuru Stalwart. Cancelling restores both counters.
  Under Vizier of the Menagerie, Springmantle Cleric gets zero counters
  for five colorless and two for red, blue and colorless (rule 118.14).
- [Five Oracle scenarios](../oracle/scenarios/templates/vintage-mana-colors.yaml)
  failed to compile against the old templates and passed against the
  release. They include a zero-toughness Myr dying before priority and
  a player leaving an Island untapped.

## Games and replay

Eight games finished in 3,260 steps with no invariant findings or prompt
retries. Replays matched each cast to its payment and entry by stack
object ID. The expected count came from the SpendMana allocation.
Sixteen payments included colorless mana. Every entry agreed.

| Decks in seat order | Seeds | Sunburst creatures, casts / counters | Prism, casts / counters | Green, casts / counters |
| --- | --- | ---: | ---: | ---: |
| Artifacts, green | 17, 312, 42 | 12 / 30 | 3 / 6 | 10 / 21 |
| Green, artifacts | 17, 312, 42 | 13 / 35 | 4 / 8 | 15 / 26 |
| Bears, artifacts, green | 17 | 4 / 12 | 1 / 2 | 1 / 3 |
| Green, Bears, artifacts | 312 | 6 / 13 | 1 / 2 | 6 / 12 |
| Total | | 35 / 90 | 9 / 18 | 32 / 62 |

The [recurring games](../test/preme/vintage_games_test.exs) retain
both duel orders at seed 17. The third deck used 24 Forest, eight
Llanowar Elves, eight Runeclaw Bear, twelve Bear Cub and eight Fog.

## Review and testing changes

The printed tests at bac556d and the independent tests ran against
the same isolated edits, compiled modules, seed 17 and pinned card
subset. Each set passed its own unmodified control. Only completed
runs with assertion failures counted as detections.

| Batch | Printed tests | Printed plus independent tests | Independent tests and plans |
| --- | --- | --- | --- |
| Sunburst | 7/15 with 8 tests | 15/15 with 15 tests | 4033ee6, 59bc6c3, 3913265 |
| Counters per color spent | 8/15 with 6 tests | 15/15 with 15 tests | 621ae2a, 5ba2fe8 |

The eight Sunburst survivors dropped a copied keyword, merged duplicate
instances, used the original or final type, offered a choice for zero,
gave an uncast spell copy counters, skipped charge doubling or rounded
up. These cases require a change of identity, type or replacement
environment beyond the printed examples.

The seven payment survivors counted available mana, included filter
input, ignored snow payments, inherited the original spell's payment
on a copy, skipped alternative or additional costs, or bypassed a
counter multiplier. Spending an entire prepared pool can make reading
the pool look correct. The [testing standard](testing-vintage.md)
now calls for keeping extra colors available and following payment
events by spell ID. Review found no engine defect in the tested scope.

## Release checks

- About eight minutes elapsed through the shared engine commit, including
  independent test design. Mutation scoring ran for about five minutes
  alongside the broader suites.
- All 517 Foundations cards compile. Template checks and D5 passed with
  two existing exceptions. The manifest and baseline checks passed.
  The final pool export matched the first release export byte for byte.
- Formatting and strict Credo passed on all 19 changed Elixir files.
  The static check verified 476 edits across 89 plans.
- A focused run of all 32 new card and interaction tests passed, including
  the two cross-card tests added after the broader suites started.
- At seed 17 the full suite passed 3,093 checks including nine properties
  in 362.4 seconds. The overlapping recurring suite passed 1,121 checks
  including five properties in 300.1 seconds.
- Oracle passed 27,700 checks with zero failures or blocks. All 160
  pending scenarios matched cycle 18 exactly.

## Next cycle

For cycle 20, pair **Ravenous** (rule 702.156) with **Devour N**
(rule 702.82). Both set entry counters. The fresh candidate report
estimates seven completions among 12 Ravenous cards and seven among
19 Devour cards. Confirm the patterns by dry run. Check X at four
and five, spell copies, sacrifice choices, death triggers, simultaneous
entries and counter multipliers. If Devour requires a new subsystem
for choices during entry, give it its own Tier 3 review.

Include the fifth-cycle checkpoint in the [testing standard](testing-vintage.md).
Sample older cards, mix mechanics, run longer multiplayer games and
compare benchmark results and escaped defects with cycle 15.
