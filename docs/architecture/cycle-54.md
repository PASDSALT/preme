# Cycles 51–54 • Competing payment costs

A useful question for each prompt is whether taking the proposed answer
leaves a way to pay the other costs. The answer depends on what is scarce.
Two departures consume two permanents. Removing counters can spend part
of a permanent's inventory. Revealing a card can leave it available for
discard. Treating every object ID as exclusive would get two of those
three cases wrong.

## 51 • Departures

[DeparturePlan](../../lib/preme/stack/departure_plan.ex) groups sacrifices,
returns and battlefield exile, including the unblocked attacker restriction.
CostDemands supplies eligible IDs from the current board. Matching reserves
a distinct ID per unit. A single sacrifice offer can be filtered by
fixing that choice and solving the remainder. For a multi-object choice
the whole answer must work together. Special actions also use this
assignment for graveyard exile, whose ID pool is separate.

[Local tests](../../test/preme/stack/departure_plan_test.exs) enumerate
512 triples of pools over three IDs and compare the offer and first answer
with all distinct triples. [Engine tests](../../test/preme/payment_witness_test.exs)
pay all six ordered pairs of sacrifice, return and exile on a spell, an
activation and a morph. Each first payment must leave the only eligible
permanent for the second one.

The release comparison changed 17 of 648 synthetic object answers.
Zero-based cases 0, 1, 8 and 9 preserve a return target. Cases 72–74,
77 and 79 change the chosen assignment when a sacrifice follows. Cases
80–87 now report no complete assignment. Some fixtures supply IDs already
selected in the continuation. A changed answer can also be a different
valid tie break. The engine tests check reachable prompts separately.
The comparison script adjusts just the expected objects digest in its
temporary copy. The frozen release data and the other three assignment
groups are unchanged.

## 52 • Counter inventory

[CounterRemoval](../../lib/preme/stack/counter_removal.ex) looks up live
objects and subtracts prior selections. [CounterPlan](../../lib/preme/stack/counter_plan.ex)
uses one capacity per object and counter kind even if several costs
offer the same counters. CostSolver.Capacity finds a flow for all demands.
The same model supplies feasibility and the first answer. Stack checks
the submitted amount and the remaining costs before committing events.

[Local tests](../../test/preme/stack/counter_plan_test.exs) compare 6,912
plans with direct enumeration over three buckets with capacities zero to
two, two eligibility sets and two amounts from one to two. Engine tests
exercise flexible and named costs in both orders, reject a stranding
allocation and cancel at the second prompt.

## 53 • Planning and rollback

LegalActions no longer guesses a counter allocation when assignment fails.
A failed object probe is inconclusive so ordinary search can still explore
the available choices. A feasible assignment for this family cannot prove
that all subsequent actions will succeed. PaymentConstraints still tracks
which changes warrant a fresh look at an outstanding payment.

The [rollback witness](../../test/preme/mana_prerequisite_test.exs)
retains a mana consumer and its counter prerequisite through both orders
of a simultaneous graveyard choice. The existing rollback code passed
without changes. Keep the pre-mana check partial because mana abilities
can change which objects and resources are available.

## 54 • Independent review

The reviewer exercised 72 distinct combinations of route, departure order,
quantity and counter placement. All reached commitment or graveyard ordering.
Two further probes found pre-existing problems in validator-accepted
synthetic abilities. Whether any published card uses them is unknown.

* A mana ability could skip returning an unblocked attacker or tapping
  creatures for total power. ObjectCostPrompt now selects the same
  interactive costs for both activation routes. They share counted and
  power validation. Tests cover cancellation, insufficient power and
  both orders against competing sacrifices or named taps.
* Two additional cost lines could each require a random discard. The first
  random pick could strand the second payment despite a possible assignment.
  HandPlan applies PREME's existing one-random-discard limit to the combined
  spell cost at lock and during feasibility checks. Both line orders now
  return `{:error, {:duplicate_discard_random_cost, costs}}` before a mana
  or object prompt. This is an engine support limit. A single random
  discard can still require multiple cards.

## Verification

Running the old and new activation implementations on the same inputs
changed six of 26 mana choice traces and one of 41 boundary responses.
The six are power zero, power two and returning an unblocked attacker,
each with and without a mana payment. The boundary change is power zero.
All now offer the object choice. Ordinary activations were unchanged.

The nested payment comparison caught a regression during this refactor.
CastCost.lock combines permissions from the casting plan and the current
board. Only the former can be carried forward unconditionally. Sacrificing
a permanent that lets a player spend mana as any color must revoke that
permission on refresh. All 136 traces matched after the repair.

The local tests caught all five seeded changes across the
[departure](../../scripts/vintage_departure_plan_faults.json) and
[counter](../../scripts/vintage_counter_plan_faults.json) mutation plans.
They detect dropping later demands, offering a stranded choice, omitting
exile and double-counting inventory.

The [health report](health-a6fd47e.md) shows 47 isolated files, up from
44 in [cycle 50](health-88aa575.md). Library size grew by 64 lines.
There are two more compile edges and eight more runtime edges. The
mutually dependent groups still contain 47, 11 and 4 files. The gain is
that the allocation decisions can be checked in isolation. The largest
dependency group remains a concern.

The final full run passed 3,977 checks and matched all 26 comparison
groups with the documented adjustments. Oracle matched all 18,847
outcomes, including 18,687 passes and 160 pending. The offline suite
passed 469 with one exclusion. The standalone suite passed 72 tests.

## Readiness

Keep card expansion paused pending a decision on a bounded trial. The
next useful check is to take a small sample of proposed cards and trace
each unfamiliar combination from validation through prompts to actual
payment and cancellation. Require a local decision owner and a witness
for each new interaction. Stop the trial if a supported cost can disappear
between stages or a solver answer strands a payment in its own domain.
The two review findings show why local enumeration needs end-to-end tests.
