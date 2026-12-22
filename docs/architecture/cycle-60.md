# Cycles 56–60 • Shared decisions at different stages

All five priorities from the [cycle 55 audit](decision-audit.md) have
been implemented. Card expansion remains paused. The audit identified
12 overlapping questions. Each now has a shared implementation for
the part that should agree. The table records where callers must
continue to differ.

| Cycle and decision | Owner | Caller responsibilities |
| --- | --- | --- |
| 56 • Owner zones | [ZoneEntry.owner_zone](../../lib/preme/zone_entry.ex) | Replacements normalizes the proposal. EventPipeline normalizes the actual destination before testing same-zone identity. |
| 56 • Entry legality | [ZoneEntry.decision](../../lib/preme/zone_entry.ex) | [Entry](../../lib/preme/event_pipeline/entry.ex) reads the proposed face and controller. Planning supplies its snapshot. Execution reads current characteristics. |
| 57 • Target dependencies | [TargetSpec.find_reference](../../lib/preme/target_spec.ex) | IR checks prior declarations and player-capable slots. Stack closes transitively over deferred choices. Targeting filters by changed slots before reevaluating predicates. |
| 58 • Repeated cost kinds | [CostLimits.check](../../lib/preme/cost_limits.ex) | Text and IR select different subsets of the ordered checks. Both retain their original first error. |
| 58 • Combined random discards | CostLimits with `:locked` | Stack checks before opening the mana window. CostFeasibility also checks proposed combinations. Each line can be valid in isolation. |
| 58 • Reusing a revealed card | [HandPlan.reusable?](../../lib/preme/stack/hand_plan.ex) | CostCandidates applies the rule when excluding and reserving IDs. Tap choices keep their own reservations. Adding counters does not consume a permanent. |
| 58 • Paying life | [LifePayment.payable?](../../lib/preme/life_payment.ex) | Callers subtract earlier selections, check individual or total amounts, and retain their own errors. Rollback still follows the payment history. |
| 59 • Activation checks | [Stack](../../lib/preme/stack.ex) and [ActivationCost](../../lib/preme/stack/activation_cost.ex) | Both paths check source, timing, conditions and limits in the same order. The prefilter can reject an already tapped source early. Execution resolves mana, checks cycling where relevant and validates payment in printed order. |
| 59 • Hybrid groups | [HybridMana.expand](../../lib/preme/hybrid_mana.ex) | ManaCost sorts groups and deduplicates final choices. ManaPool normalizes first, rejects unresolved X and deduplicates each step. Oracle keeps its independent implementation. |
| 60 • Menace | [BlockRequirements.minimum](../../lib/preme/combat/block_requirements.ex) | A zero count is valid for menace itself. The search separately scores compulsory blocks and checks maximums. The menace mutation now targets the shared minimum. |
| 60 • Copy base | [GameObject.effective_copy_base/2](../../lib/preme/game_object.ex) | A live object supplies metadata. LKI supplies the saved override, even if the object has since moved. |
| 60 • Player status | [Player.status](../../lib/preme/player.ex) | A live recipient must be present. A rule prohibiting entry under a lost controller requires a recorded loss. Missing IDs satisfy neither. Existing player selection and ordering stay with their callers. |

## What was checked

- [Zone decisions](../../test/preme/effects/zone_entry_test.exs) cover
  784 combinations. [Entry tests](../../test/preme/zone_entry_review_test.exs)
  vary the supplied observations and destination, exercise both faces
  and a face-down entry, and run a misplaced library move through the
  pipeline. The owner correction preserves the existing object and entity
  IDs. The move still receives a batch ID.
- [Slot traversal](../../test/preme/stack/slot_reference_test.exs)
  compares first match and membership in 4,096 nested cases. Actual
  target legality remains separate from dependency detection.
- [Cost tests](../../test/preme/stack/cost_limits_test.exs) exercise
  64 subsets in three contexts and 324 life balances with reservations.
  [Payment tests](../../test/preme/hand_payment_test.exs) include both
  activation routes, both declaration orders and ordinary or random
  discard. The [cost probe](../../scripts/architecture/cost_overlap.exs)
  reproduced the original output byte for byte. Of 324 pairs, 306 were
  accepted by both routes and 11 had the same rejection. All seven
  parser-only rejections remain. Four of those committed through direct
  IR activation and three were unpayable.
- The [hybrid probe](../../scripts/architecture/hybrid_overlap.exs)
  matched 18 expansions and 1,440 pool decisions. [Symbol tests](../../test/preme/stack/hybrid_mana_test.exs)
  check order and accumulation. [Mana tests](../../test/preme/mana_test.exs)
  exercise duplicate payment paths. The [action probe](../../scripts/architecture/mana_action_overlap.exs)
  matched 14 accepted and 34 rejected actions. [Lock tests](../../test/preme/mana_ability_lock_test.exs)
  cover nested windows and failed reactivation.
- [Block tests](../../test/preme/combat/block_requirements_test.exs)
  compare zero through two blockers against menace and a maximum of one.
  The [copy probe](../../scripts/architecture/copy_overlap.exs) matched
  all eight combinations of zone, orientation and override. [Player
  status tests](../../test/preme/player_status_test.exs) cover all three
  statuses in effect and trigger consumers.

## Architecture review

The [new report](health-d8594c0.md) compared with [cycle 54](health-a6fd47e.md)
shows 51 standalone rule files, up from 47. The library shrank by 85 lines.
Compile edges increased by two, export edges decreased by 14 and runtime
edges increased by 27. The mutually dependent groups still contain
47, 11 and 4 files. Activation orchestration still lives in Stack.

A repeat [source scan](../../scripts/architecture/decision_scan.exs)
found 236 groups with matching clause text and 229 shared names,
previously 237 and 229. For example, the live and saved copy adapters
still have the same name, but now share the rule. Several player helpers
have identical bodies because they delegate. Review what a change
would require editing before interpreting these counts.

The audit remains bounded. It does not establish completeness across
all rule combinations. A useful next review would trace real definitions
through activation prefilters and changed zone destinations, with special
attention to cases where a proposed action disappears before validation.

## Verification

The full suite passed 3,989 checks. All 26 comparison groups matched
without new exceptions. Oracle matched 18,847 outcomes, including
18,687 passes and 160 pending. The standalone suite passed 78 checks.
The offline suite passed 480 with one exclusion.

The standalone witnesses detected all ten edits in the new
[zone](../../scripts/vintage_zone_entry_faults.json),
[slot](../../scripts/vintage_slot_reference_faults.json),
[cost](../../scripts/vintage_cost_limits_faults.json) and
[hybrid](../../scripts/vintage_hybrid_mana_faults.json) plans. The
block requirements test also caught the relocated menace edit.
All 728 edits and test paths across 161 plans passed the target check.
Only the enumerated mutations above were run for this review.
