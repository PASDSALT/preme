# Cycle 48 • One fact, several decisions

Card expansion stays paused. This audit followed a sample of rules through
their producers, consumers and tests. It found one reproducible behavior
problem outside payment. The remaining candidates are maintenance risks.
The order below gives the behavior problem priority.

## Prevention splits

Two 2/2 creatures each deal two damage to Alice at the same time. Alice has
a shield for the next three damage. One creature triggers to gain its
controller one life when it deals damage, the other gains two. Both
abilities pass IR validation. Only one point of damage gets through.

Run the [probe](../../scripts/architecture/prevention_overlap.exs) with
`MIX_ENV=test mix run scripts/architecture/prevention_overlap.exs`.

| Ability text | Damage order by gain amount | Observed result |
| --- | --- | --- |
| Absent | 1 then 2 | Gain two queued automatically |
| Absent | 2 then 1 | Gain one queued automatically |
| Distinct | Either | Alice chooses how to split prevention |

The [replacement planner](../../lib/preme/replacements.ex) treats matching
sources as interchangeable using ability kind, event and text. It loses the
effect here. The existing lifelink vs vanilla test distinguishes keywords
and misses this case. This is a synthetic engine example. Impact on the
published card pool is unknown. The payment change leaves it reproducible.

**Next change.** Build the eligible items once at the current replacement
step. Carry stable indices, amounts, affected player, shield capacity,
source distinctions and other applicable replacement keys. Today
`damage_item_uses_shield?` uses the live subevent, while
`damage_event_interchange_sig` starts over with `new_sub(ev)`, dropping
applied history. Test that risk separately. The trigger damage batch exists
after prevention and comes too late for this choice.

Require evidence that automatic allocation preserves the outcome. Test
both orders, missing and equal text, each allowed allocation through the
pipeline, and a truly interchangeable pair. Check existing automatic
choices against Oracle. Keep the allocation arithmetic independently
testable by enumerating small shields and item capacities.

## Tap and crew

A crew answer can have enough power and still use up the only legal
permanent for a later tap. Previously availability and the prompt each
computed available power. Feasibility and automatic assignment assembled
different versions of the outstanding work. Assignment trimmed the crew
a second time. The underlying solver already knew how to reserve power.

| Question | Owner and facts |
| --- | --- |
| Who is eligible now? | [CostDemands](../../lib/preme/stack/cost_demands.ex) gathers remaining demands via CostCandidates. The open offer keeps its saved candidates and powers. |
| Could anyone crew? | [TapPlan](../../lib/preme/stack/tap_plan.ex) may omit nonpositive contributions when checking availability. |
| Does this answer meet the offer? | TapPlan checks distinct eligible IDs and sums every selected signed power. |
| Is there a complete allocation, and what could we choose first? | TapPlan uses [Matching](../../lib/preme/cost_solver/matching.ex) for both queries. The first answer is one witness. Players may choose other legal assignments. |
| Can the actual choice stand? | Stack reserves the chosen IDs and rechecks the unpaid suffix via CostFeasibility. |

Plans live for one check. This preserves prompt order and avoids caching
board facts across mana abilities or departures. ActivationCost and
ObjectCostPrompt use the same offer rules. CostAssignment consumes a
witness. CostSolver retains its public entry points. Only one positive
crew requirement is supported. Mana provenance, counter capacity and
search invalidation have separate contracts.

The [independent model](../../test/preme/stack/tap_plan_test.exs) enumerates
three objects, each absent from crew or worth −1, 0, 1 or 2. Two independent
tap pools each range over eight subsets. With thresholds 0 through 3 this
gives 32,000 plans. Every successful first answer in either order must
belong to a complete allocation. A second check covers all eight subsets
of 750 offers plus malformed responses. [Engine tests](../../test/preme/cost_assignment_test.exs)
exercise both orders and reject locally sufficient choices that strand
the next cost. Larger boards and interactions still rely on integration tests.

## Other candidates

1. **Hand costs.** [CostFeasibility](../../lib/preme/stack/cost_feasibility.ex)
   and [CostAssignment](../../lib/preme/stack/cost_assignment.ex) independently
   restore random discard demands from the full ability. Give CostDemands
   one description of what remains. Enumerate overlapping hands, including
   revealing a card before discarding it. Two discards need distinct cards.
   Preserve random selection at payment time.
2. **Target groups.** [Targeting](../../lib/preme/targeting.ex) interprets
   same-zone and different-controller constraints in availability, answer
   checks, incremental selection, retargeting, resolution and maximum subset
   size. Share group membership facts per slot. Check partial completions
   against subset enumeration. Retargeting can retain old targets, and
   resolution can consult last known information about another target.
   Preserve those separate decisions and errors.
3. **Departure during effects.** [VM](../../lib/preme/effects/vm.ex) already
   calls OptionalAction for a refreshed optional action and ObjectChoices
   for sacrifice candidates. Compare first offers with rebuilt offers
   after an irrelevant departure before moving any further logic. Keep
   pending players, earlier choices and continuation frames explicit.
4. **Layer dependencies.** Leave [Dependency](../../lib/preme/layers/dependency.ex)
   recomputation in place. Applying an effect can change the next graph.
   DependencySolver already isolates the graph decision. Reusing the first
   graph would freeze facts at the wrong time.

## Evidence

The [report](health-ff84382.md) compared with [cycle 47](health-cfccda4.md)
shows 36 more library lines and eight more runtime edges across nine
changed production files. Compile and export counts and the three mutually
dependent groups stayed stable. Two more files run in isolation. The
benefit is that a change to crew arithmetic or competing assignments can
now be checked without an engine setup. The extra module boundary costs
a reader another lookup when tracing the board to a concrete assignment.

All five [seeded payment faults](../../scripts/vintage_tap_plan_faults.json)
failed by assertion. The standalone suite passed 61 tests, architecture
checks passed six, the full suite passed 3,951 including nine properties,
and the offline suite passed 443 with one excluded.
All 26 fixture comparisons matched, including 33 feasibility, 648 object,
21 crew and 48 counter cases in the cost assignment fixture. The pinned
Oracle comparison matched all 18,847 results including reasons, with
18,687 passing and 160 pending.
