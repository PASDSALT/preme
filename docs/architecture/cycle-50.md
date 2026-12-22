# Cycle 50 • Turn-face-up cost validation

[Cycle 49](cycle-49.md#special-action-coverage) found six combinations
that passed IR validation and failed during payment. Morph, including
megamorph, and disguise now return `{:error, {:unsupported_cost_element, element}}`
during validation for random discard, adding counters to another
permanent or removing counters across permanents. Ordinary spell costs
retain those forms. Card expansion remains paused.

[TurnFaceUpCost](../../lib/preme/turn_face_up_cost.ex) owns the supported
forms. Mana and life are paid directly. Hand selection and zone departure
guards also drive reservations in CostDemands and prompts in SpecialActions.
IR.Validator checks spell syntax and duplicates first so malformed inputs
keep their existing errors. The runtime still rejects unsupported elements
if a caller bypasses validation.

The [isolated test](../../test/preme/stack/turn_face_up_cost_test.exs)
checks eight supported forms, all three rejected families and an unknown
kind. [Validation tests](../../test/preme/turn_face_up_validation_test.exs)
cover all three ability variants with unsupported elements alone and on
either side of mana, including both counter removal shapes. The
[diagnostic](../../scripts/architecture/turn_face_up_costs.exs) checks
that validation and execution agree on the original six examples.

All 26 fixture comparisons matched, including the compiler pool. The
full suite passed 3,967 checks. The offline run passed 459 with one
exclusion. The standalone suite passed 69 tests. Oracle matched all
18,847 results with 18,687 passing and 160 pending.

The [report](health-88aa575.md) adds one isolated file, two compile
edges for the shared guards and one runtime edge compared with
[cycle 49](health-02d6121.md). The mutually dependent groups stayed stable.
