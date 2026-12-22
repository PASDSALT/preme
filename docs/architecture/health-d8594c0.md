# PREME architecture observations

Library tree `4059eb2fd3b46c07010cb4a8c836dfb1ae088cba`. Test environment, Elixir 1.20.4, OTP 29.
See [measurement notes](complexity.md) for scope and interpretation. No thresholds apply.

| Source group | Files | Modules | Lines | Public signatures with specs |
| --- | ---: | ---: | ---: | ---: |
| Library | 278 | 357 | 158755 | 993 / 1771 |
| Standalone rules | 51 | 126 | 4681 | 101 / 136 |
| Selected public APIs | 10 | 10 | 2723 | 26 / 52 |

The ten largest files contain 54281 lines.
Xref finds 55 compile, 418 export and 923 runtime edges.
Mutually dependent groups contain 47, 11, 4 files.

## Largest files

| File | Lines | Clauses | Branch forms | Outgoing edges | Commits |
| --- | ---: | ---: | ---: | ---: | ---: |
| `lib/preme/effects/vm.ex` | 9565 | 510 | 288 | 45 | 4 |
| `lib/preme/templates/slots.ex` | 7038 | 902 | 395 | 11 | 1 |
| `lib/preme/oracle/step_executor.ex` | 6998 | 668 | 398 | 24 | 0 |
| `lib/preme/stack.ex` | 5853 | 416 | 190 | 50 | 15 |
| `lib/preme/ir/validator.ex` | 5478 | 928 | 317 | 11 | 4 |
| `lib/preme/templates/matcher.ex` | 4552 | 540 | 208 | 14 | 0 |
| `lib/preme/oracle/checks.ex` | 4095 | 436 | 192 | 6 | 0 |
| `lib/preme/replacements.ex` | 3982 | 392 | 179 | 26 | 4 |
| `lib/preme/event_pipeline.ex` | 3849 | 281 | 138 | 27 | 2 |
| `lib/preme/layers.ex` | 2871 | 269 | 102 | 20 | 1 |

## Recent changes

50 non-merge commits touching lib, newest `d8594c0becfcb26d04fbdc58318287eda3f2f7ba`, oldest `7b570076de19251991731509c006da4a7607aa4b`.
Shallow history = false. Median current files touched per commit = 4.0. Maximum = 25.

| Most changed files | Commits | Branch forms | Outgoing edges |
| --- | ---: | ---: | ---: |
| `lib/preme/stack.ex` | 15 | 190 | 50 |
| `lib/preme/stack/cost_feasibility.ex` | 8 | 33 | 13 |
| `lib/preme/stack/cost_demands.ex` | 6 | 5 | 4 |
| `lib/preme/combat.ex` | 5 | 19 | 15 |
| `lib/preme/stack/cost_assignment.ex` | 5 | 5 | 10 |
| `lib/preme/stack/mana_rollback.ex` | 5 | 15 | 11 |
| `lib/preme/triggers/collection.ex` | 5 | 13 | 20 |
| `lib/preme/effects/vm.ex` | 4 | 288 | 45 |
| `lib/preme/ir/validator.ex` | 4 | 317 | 11 |
| `lib/preme/replacements.ex` | 4 | 179 | 26 |

### Repeated changes without a direct xref edge

* 5 commits touching `lib/preme/stack/cost_assignment.ex` and `lib/preme/stack/cost_feasibility.ex`
* 3 commits touching `lib/preme/special_actions.ex` and `lib/preme/stack/cost_demands.ex`
* 3 commits touching `lib/preme/stack.ex` and `lib/preme/stack/hand_plan.ex`

## Mutually dependent files

### 47 files

* `lib/preme/combat.ex`
* `lib/preme/effects/face_down.ex`
* `lib/preme/effects/library_actions.ex`
* `lib/preme/effects/library_choice.ex`
* `lib/preme/effects/optional_action.ex`
* `lib/preme/effects/permissions.ex`
* `lib/preme/effects/vm.ex`
* `lib/preme/engine.ex`
* `lib/preme/event_pipeline.ex`
* `lib/preme/event_pipeline/dredge.ex`
* `lib/preme/event_pipeline/graveyard_order.ex`
* `lib/preme/game_start.ex`
* `lib/preme/legal_actions.ex`
* `lib/preme/payment_constraints.ex`
* `lib/preme/payment_planner.ex`
* `lib/preme/payment_planner/capacity.ex`
* `lib/preme/payment_planner/choices.ex`
* `lib/preme/payment_planner/helpers.ex`
* `lib/preme/payment_planner/prober.ex`
* `lib/preme/payment_planner/resources.ex`
* `lib/preme/payment_planner/search.ex`
* `lib/preme/projection.ex`
* `lib/preme/projection/details.ex`
* `lib/preme/projection/events.ex`
* `lib/preme/projection/view.ex`
* `lib/preme/prompt.ex`
* `lib/preme/prompt/action_facts.ex`
* `lib/preme/prompt/announcement.ex`
* `lib/preme/prompt/choices.ex`
* `lib/preme/prompt/payment_resume.ex`
* `lib/preme/prompt/payment_spec.ex`
* `lib/preme/prompt/stack_context.ex`
* `lib/preme/replacements.ex`
* `lib/preme/sba.ex`
* `lib/preme/special_actions.ex`
* `lib/preme/stack.ex`
* `lib/preme/stack/activation_cost.ex`
* `lib/preme/stack/cancellation.ex`
* `lib/preme/stack/cast_cost.ex`
* `lib/preme/stack/cast_plans.ex`
* `lib/preme/stack/cost_assignment.ex`
* `lib/preme/stack/cost_events.ex`
* `lib/preme/stack/cost_feasibility.ex`
* `lib/preme/stack/object_cost_prompt.ex`
* `lib/preme/stack/target_announcement.ex`
* `lib/preme/triggers.ex`
* `lib/preme/turn.ex`

### 11 files

* `lib/preme/characteristics.ex`
* `lib/preme/game_state.ex`
* `lib/preme/ir/eval.ex`
* `lib/preme/layers.ex`
* `lib/preme/layers/base.ex`
* `lib/preme/layers/card_meta.ex`
* `lib/preme/layers/object_cache.ex`
* `lib/preme/lki.ex`
* `lib/preme/predicate.ex`
* `lib/preme/rule_effects.ex`
* `lib/preme/turn_history.ex`

### 4 files

* `lib/preme/templates/matcher.ex`
* `lib/preme/templates/slots.ex`
* `lib/preme/templates/subject_grammar.ex`
* `lib/preme/templates/subject_grammar/parser.ex`
