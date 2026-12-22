# Cycles 61–63 • Repeated decisions inside functions and tables

The [previous audit](decision-audit.md) found shared decisions by comparing
function names and implementations. A second pass inspected repeated
fragments across files, including module attributes, guards and inline
reductions. Each candidate needed a concrete question whose answer should
stay the same across callers. Repeated documentation, delegation and the
independent Oracle were excluded.

## What changed

- **61 • Payments.** [ManaTypes](../../lib/preme/mana_types.ex) defines
  WUBRG order, colorless mana and when a reduction has a positive typed
  component. Six paths use that decision. Explicit reduction policies and
  the planner's preferences for spending generic mana stay separate.
  [ManaCost](../../lib/preme/mana_cost.ex) shares the expansion algorithm
  and three callers no longer expand already concrete costs. The flow
  solver still needs the mode that preserves two-color hybrid symbols.
  Spells and special actions share remaining life and reservation events.
  Their preflight sums retain existing behavior for malformed costs.
  Spell preflight counts positive integers and special actions sum integers.
- **62 • Qualities.** [QualityPredicates](../../lib/preme/quality_predicates.ex)
  preserves both the meaning and ordering of color expressions. Printed
  hexproof has 15 named entries. Counters and protection also recognize
  lands, battles and kindred. Protection from each color produces five
  separate predicates. Subtype and compound parsing remain in Layers.Base.
- **63 • Template reports.** [Normalizer.record](../../lib/preme/templates/normalizer.ex)
  handles missing fields, legendary short names, spell detection and line
  joining for the ambiguity checker, coverage and scenario gate. Compilation
  and coverage share whole-card match options. The ambiguity checker keeps
  its own diagnostic options. Raw face inputs retain their own fallback rules.

## Tradeoffs and next review

Compared with [cycle 60](health-d8594c0.md), the [report](health-742407d.md)
shows 118 fewer library lines and 53 isolated rule files, up from 51.
Compile edges increased from 55 to 74. Sixteen files depend on ManaTypes
at compile time and four on QualityPredicates. The validator dropped its
compile dependency on ManaPool. Guards and pattern matches use constants
from these tables, so changing the tables can trigger recompilation.
The largest mutually dependent group remains at 47 files.

Two concrete candidates remain for discussion before a coupling pass.

1. Stack and Layers.Base independently supply face-down characteristics
   and the disguise ward ability. Compare casting and battlefield views
   for morph, megamorph and disguise. Preserve the battlefield-only
   treatment of cloak when defining the shared fields.
2. Stack, SpecialActions and Effects.VM repeat the auto-payment answer
   grammar and source policy. Preserve the extra boolean accepted by
   optional costs and each handler's cancellation and error paths.

Attachment handling illustrates a limit. OptionalAction asks whether
any legal pair exists. Effects.VM filters a choice among multiple hosts
for one source and can leave legality to event processing in other cases.
Both already call EventPipeline for attachment legality. Matching fragments
alone are insufficient grounds to collapse these paths.

## Verification

All 3,998 full-suite checks passed. The offline run passed 489 with one
exclusion. The standalone suite passed 82, including all 729 combinations
of minus one, zero and one across the six mana types and all 32 color sets.
All 26 release comparison groups matched. Oracle reproduced 18,847 outcomes
with 18,687 passes and 160 pending.

The four new plans cover [mana](../../scripts/vintage_mana_types_faults.json),
[life reservations](../../scripts/vintage_life_reservation_faults.json),
[qualities](../../scripts/vintage_quality_predicates_faults.json) and
[record normalization](../../scripts/vintage_template_record_faults.json).
The tests detected all ten edits in the final plans. Target validation
checked 738 edits across 165 plans.

An earlier edit that dropped only the explicit legendary supertype survived.
The normalizer can recover that fact from the type line before the em dash.
Report readers historically scan the entire line, so the two checks can
differ for malformed input. This pass retains both behaviors. The revised
edit drops both type inputs and the test catches the missing short name.
