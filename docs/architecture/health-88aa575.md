# PREME architecture observations

Library tree `01185798e457045fd34ab90f949fefcadfe80a72`. Test environment, Elixir 1.20.4, OTP 29.
See [measurement notes](complexity.md) for scope and interpretation. No thresholds apply.

| Source group | Files | Modules | Lines | Public signatures with specs |
| --- | ---: | ---: | ---: | ---: |
| Library | 270 | 349 | 158776 | 971 / 1742 |
| Standalone rules | 44 | 119 | 4184 | 83 / 116 |
| Selected public APIs | 10 | 10 | 2723 | 26 / 52 |

The ten largest files contain 54471 lines.
Xref finds 51 compile, 432 export and 888 runtime edges.
Mutually dependent groups contain 47, 11, 4 files.

## Largest files

| File | Lines | Clauses | Branch forms | Outgoing edges | Commits |
| --- | ---: | ---: | ---: | ---: | ---: |
| `lib/preme/effects/vm.ex` | 9565 | 510 | 288 | 45 | 5 |
| `lib/preme/templates/slots.ex` | 7066 | 903 | 396 | 10 | 0 |
| `lib/preme/oracle/step_executor.ex` | 6998 | 668 | 398 | 24 | 0 |
| `lib/preme/stack.ex` | 5866 | 416 | 185 | 49 | 11 |
| `lib/preme/ir/validator.ex` | 5527 | 933 | 318 | 10 | 3 |
| `lib/preme/templates/matcher.ex` | 4552 | 540 | 208 | 14 | 0 |
| `lib/preme/oracle/checks.ex` | 4095 | 436 | 192 | 6 | 0 |
| `lib/preme/replacements.ex` | 4024 | 398 | 182 | 24 | 2 |
| `lib/preme/event_pipeline.ex` | 3907 | 285 | 140 | 25 | 0 |
| `lib/preme/layers.ex` | 2871 | 269 | 102 | 20 | 0 |

## Recent changes

50 non-merge commits touching lib, newest `88aa57569bb4175cb62ecfa2e154172fecb25599`, oldest `6405bb3c1551a91878fabcd1bcd1a3e0a226ff18`.
Shallow history = false. Median current files touched per commit = 2.5. Maximum = 22.

| Most changed files | Commits | Branch forms | Outgoing edges |
| --- | ---: | ---: | ---: |
| `lib/preme/stack.ex` | 11 | 185 | 49 |
| `lib/preme/combat.ex` | 8 | 19 | 15 |
| `lib/preme/stack/mana_rollback.ex` | 6 | 15 | 11 |
| `lib/preme/effects/vm.ex` | 5 | 288 | 45 |
| `lib/preme/triggers/collection.ex` | 5 | 13 | 20 |
| `lib/preme/playtest/attempt.ex` | 4 | 2 | 3 |
| `lib/preme/playtest/reproducer.ex` | 4 | 27 | 7 |
| `lib/preme/playtest/runner.ex` | 4 | 60 | 17 |
| `lib/preme/prompt/announcement.ex` | 4 | 2 | 7 |
| `lib/preme/stack/cost_demands.ex` | 4 | 5 | 3 |

### Repeated changes without a direct xref edge

* 4 commits touching `lib/preme/playtest/reproducer.ex` and `lib/preme/playtest/runner.ex`
* 3 commits touching `lib/preme/stack/cost_assignment.ex` and `lib/preme/stack/cost_feasibility.ex`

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
