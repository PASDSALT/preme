# PREME architecture observations

Library tree `a87ff18a4bdc0edebdaa2ee84efaa99782b81d4d`. Test environment, Elixir 1.20.4, OTP 29.
See [measurement notes](complexity.md) for scope and interpretation. No thresholds apply.

| Source group | Files | Modules | Lines | Public signatures with specs |
| --- | ---: | ---: | ---: | ---: |
| Library | 273 | 352 | 158840 | 979 / 1755 |
| Standalone rules | 47 | 122 | 4554 | 91 / 127 |
| Selected public APIs | 10 | 10 | 2723 | 26 / 52 |

The ten largest files contain 54476 lines.
Xref finds 53 compile, 432 export and 896 runtime edges.
Mutually dependent groups contain 47, 11, 4 files.

## Largest files

| File | Lines | Clauses | Branch forms | Outgoing edges | Commits |
| --- | ---: | ---: | ---: | ---: | ---: |
| `lib/preme/effects/vm.ex` | 9565 | 510 | 288 | 45 | 5 |
| `lib/preme/templates/slots.ex` | 7066 | 903 | 396 | 10 | 0 |
| `lib/preme/oracle/step_executor.ex` | 6998 | 668 | 398 | 24 | 0 |
| `lib/preme/stack.ex` | 5871 | 418 | 186 | 50 | 12 |
| `lib/preme/ir/validator.ex` | 5527 | 933 | 318 | 10 | 3 |
| `lib/preme/templates/matcher.ex` | 4552 | 540 | 208 | 14 | 0 |
| `lib/preme/oracle/checks.ex` | 4095 | 436 | 192 | 6 | 0 |
| `lib/preme/replacements.ex` | 4024 | 398 | 182 | 24 | 2 |
| `lib/preme/event_pipeline.ex` | 3907 | 285 | 140 | 25 | 0 |
| `lib/preme/layers.ex` | 2871 | 269 | 102 | 20 | 0 |

## Recent changes

50 non-merge commits touching lib, newest `901e73618ba2cfdbcdd6bc245b1e703cbe177be1`, oldest `e1b671548d829c861af0467a4b21635e55cbb038`.
Shallow history = false. Median current files touched per commit = 2.5. Maximum = 22.

| Most changed files | Commits | Branch forms | Outgoing edges |
| --- | ---: | ---: | ---: |
| `lib/preme/stack.ex` | 12 | 186 | 50 |
| `lib/preme/combat.ex` | 7 | 19 | 15 |
| `lib/preme/stack/cost_feasibility.ex` | 7 | 33 | 11 |
| `lib/preme/effects/vm.ex` | 5 | 288 | 45 |
| `lib/preme/stack/cost_assignment.ex` | 5 | 5 | 10 |
| `lib/preme/stack/cost_demands.ex` | 5 | 6 | 4 |
| `lib/preme/stack/mana_rollback.ex` | 5 | 15 | 11 |
| `lib/preme/triggers/collection.ex` | 5 | 13 | 20 |
| `lib/preme/triggers/damage_batch.ex` | 4 | 2 | 0 |
| `lib/preme/determinize.ex` | 3 | 6 | 7 |

### Repeated changes without a direct xref edge

* 5 commits touching `lib/preme/stack/cost_assignment.ex` and `lib/preme/stack/cost_feasibility.ex`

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
