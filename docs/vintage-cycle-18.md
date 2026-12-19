# Vintage cycle 18 — Squad and Offspring

PREME 844c6f7 pins Oracle eab607e. Library 0.52.0 adds **22 complete
cards** on the November 27, 2026 snapshot. **13,306 of 32,454 Vintage
cards compile (41.00%)**, leaving 19,148. Both Tier 3 mechanics carry
an optional mana payment from the stack to a permanent's entry trigger.

## Scope and meaning

The forecast, dry run and release agreed on 34 new matches. Independent
review checked the printed text, face, line, normalized mana cost,
effective zones, trigger identity and token effect for each match.
Across 59,200 ability rows, all 34,545 earlier matches and all 13,284
previously complete cards retained their fingerprints from dc286c4.

- [Squad](../test/preme/vintage_squad_test.exs) matched 14 lines and
  completed Arco-Flagellant, Galadhrim Brigade, Imperial Hullbreachers,
  Powder Ganger, Roadkill Rodney, Sicarian Infiltrator, Space Marine
  Devastator, Ultramarines Honour Guard, Vanguard Suppressor and Wasteland
  Raider. Each paid twice. Checks include three draws, three opposing
  artifacts destroyed, three sacrifices per player and the two lords'
  mutual bonuses.
- [Offspring](../test/preme/vintage_offspring_test.exs) matched 20
  lines and completed Agate Instigator, Coruscation Mage, Darkstar Augur,
  Finch Formation, Intrepid Rabbit, Iridescent Vinelasher, Rust-Shield
  Rampager, Splash Lasher, Starscape Cleric, Steampath Charger, Steelburr
  Champion and Tender Wildguide. Each created one untapped 1/1 token with
  the same name and mana cost. Additional checks cover damage, flying,
  power bonuses and stun counters.

Four Squad and eight Offspring cards still have unsupported companion
abilities. The templates cover standalone mana costs. Other costs and
keyword grants such as Zinnia, Valley's Voice remain outside the batch.
The printed tests exercise the new behavior on each completed card.
Unrelated abilities do not all have play witnesses here.

## Payment and identity

Under the pinned rules 601.2b, 601.2f–h, 702.157 and 702.175, Squad
takes a nonnegative count and Offspring takes a yes or no choice.
Each instance contributes its own cost before reductions. Each paid
instance produces one trigger on entry. Squad creates its paid number
of copies together. Offspring overrides power and toughness and removes
the characteristic-defining abilities for those stats under 707.9d.

[Identity tests](../test/preme/vintage_entry_identity_test.exs)
distinguish three ways to copy an object.

1. A spell copied by Casualty carries the original Squad choices. With
   two payments, each spell resolves and produces two further tokens.
   Six permanents remain, five of them tokens.
2. A token copy of the permanent has no payment. It can trigger other
   entry abilities. Two new Squad tokens each see the other enter and
   the original sees both, producing four damage triggers.
3. A creature entering as a copy of another permanent acquires different
   abilities. Review reproduced an erroneous trigger when the new
   ability occupied the same line as paid Offspring. This happened
   with both Squad and Offspring. The replacement now clears the old
   linkage. Declining it preserves the original payment. See the
   regressions at 4a318ad and rules 607.5 and 707.7.

The original player views hid which of two identical Squad abilities
had been paid twice. Swapping payments of one and two kept total mana
constant and made it impossible to choose which trigger to counter.
Both players now see per-ability counts on the spell and the triggered
abilities. The ordering prompt shows them too. Oracle rejected a first
draft that used internal tuple IDs as map keys. The public spell view
uses sorted records with ability IDs as values.

The playtest heuristic counted enough sources for Starscape Cleric
plus Offspring with one Swamp and four Forests. It would then cancel
the entire cast for lack of a second black mana. The runner now checks
the heuristic's proposed payment on the original state before logging
an action. [Four regressions](../test/preme/vintage_entry_policy_test.exs)
hold the total constant and change a land to test declining Offspring
and reducing Squad from two payments to one.

## Independent review

The [Squad model](../test/preme/vintage_squad_review_test.exs) at
485a00c and 5852954 enumerates two independently priced lines with
counts from zero to two. Both orders of two paid triggers give 13
histories across nine assignments. Identical lines add two more.
Roadkill Rodney also exercises five payments. The [Offspring model](../test/preme/vintage_offspring_review_test.exs)
at d97dd4f and d1a9096 checks all four choices for two instances at
matching and distinct prices. Review covered cancellation, saved prompts,
countering the spell or the trigger, temporary effects, bounce and
recast, last known values, and copying the resulting 1/1 again.

| Independent edits | Printed-card tests | Expanded tests |
| --- | ---: | ---: |
| [Squad payment](../scripts/vintage_squad_payment_review_faults.json) | 5/12 | 12/12 |
| [Squad resolution](../scripts/vintage_squad_resolution_review_faults.json) | 1/3 | 3/3 |
| Squad total (10 then 18 tests) | 6/15 | 15/15 |
| [Offspring payment](../scripts/vintage_offspring_cost_review_faults.json) | 3/5 | 5/5 |
| [Offspring ability](../scripts/vintage_offspring_ability_review_faults.json) | 5/5 | 5/5 |
| [Offspring trigger](../scripts/vintage_offspring_trigger_review_faults.json) | 0/2 | 2/2 |
| [Copy exceptions](../scripts/vintage_offspring_exception_review_faults.json) | 1/2 | 2/2 |
| [Source departure](../scripts/vintage_offspring_source_review_faults.json) | 0/1 | 1/1 |
| Offspring total (12 then 21 tests) | 9/15 | 15/15 |

All 14 baselines and 60 edited runs completed with seed 17 and a
private build. Only assertion failures counted. The printed examples
paid one instance, kept its source in play and used creatures with
fixed base stats. Declines, competing payments, source departures and
a characteristic-defining ability accounted for most gaps. The copy
identity, policy and game tests are outside these scores. After the
payment map moved to event metadata, the three Squad resolution edits
were updated and scored again against both suites. The same two edits
survived the printed cases. All 30 repeated edits were detected by
assertion against the final expanded suites.

Five [Oracle scenarios](../oracle/scenarios/templates/vintage-entry-copies.yaml)
failed to compile with the old library. They cover zero, one and two
Squad payments, a colored shortfall and both Offspring choices. An
illegal request for two repetitions can still leave a legal base cast.
The scenario checker now distinguishes an explicit Squad count from a
bare cast. Multiple instances with unequal counts use engine tests
because the scenario field currently takes a single number.

## Games and replay

Eight games finished in 3,356 steps with zero invariant findings and
zero prompt retries. Replays matched every cast to its entry, then
each paid instance to the token batch by permanent and ability ID.
The last game had one double payment for Imperial Hullbreachers.
Replacement processing split the two tokens into separate events in
the same resolution. The observer groups events within each resolution.

| Seats in order | Seeds | Squad casts / triggers / tokens | Offspring casts / triggers / tokens |
| --- | --- | ---: | ---: |
| White, red | 17, 312, 42 | 12 / 4 / 4 | 12 / 6 / 6 |
| Red, white | 17, 312, 42 | 12 / 3 / 3 | 12 / 6 / 6 |
| Green, white, red | 17 | 3 / 0 / 0 | 5 / 3 / 3 |
| Red, green, white | 312 | 5 / 3 / 4 | 5 / 3 / 3 |
| Total | | 32 / 10 / 11 | 34 / 18 / 18 |

The [recurring games](../test/preme/vintage_games_test.exs) keep both
duel orders at seed 17 and the three-player game at 312. They include
all three deck lists. The [testing standard](testing-vintage.md) now
calls for contrasting spell and permanent copies, paying identical
instances differently and testing color shortages with a fixed total.

## Release checks

- About 17 minutes elapsed through the engine commit including independent
  review. The larger suites continued afterward.
- All 517 Foundations cards compile. Template checks and D5 passed with
  the two existing exceptions. Manifest and pool checks passed. The
  final pool export matched the initial release export byte for byte.
- Formatting passed on 35 Elixir files. Strict Credo reported 17 existing
  complexity and nesting findings in the playtest runner and heuristic.
  The functions and exact diagnostics matched dc286c4. Moving the new
  payment map to existing zone-change metadata avoided growing the event
  struct past 31 fields.
- The static check verified 446 edits across 85 plans. The first runs
  passed 3,058 full checks and 1,086 recurring checks. A focused rerun
  passed 98 checks including the new three-player replay. The two
  subsequent copy tests passed alongside the other seven identity
  and payment policy tests.
- On the final build at seed 17 the full suite passed 3,061 checks
  including nine properties in 304.7 seconds. The overlapping recurring
  suite passed 1,089 checks including five properties in 199.0 seconds.
  Oracle passed 27,695 checks with zero failures or blocks. All 160
  pending scenarios matched cycle 17.

## Next cycle

Pair **Sunburst** (rule 702.44) with the entry replacement that adds
a +1/+1 counter for each color of mana spent. The regenerated report
predicts eight completions among 15 Sunburst cards and six among nine
cards with the related wording. Confirm those estimates by dry run.
The entry event already carries the mana types spent. Test repeated
colors, colorless mana, payments for additional and alternative costs,
creature versus noncreature counters, spell copies and re-entry without
casting. Distinguish the mana spent from the spell's printed colors.
