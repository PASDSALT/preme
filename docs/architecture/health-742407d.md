# PREME architecture observations

Library tree `24e52e4d4eb74c580937400fa97a5b3ff0cca3e8`. Test environment, Elixir 1.20.4, OTP 29.
See [measurement notes](complexity.md) for scope and interpretation. No thresholds apply.

| Source group | Files | Modules | Lines | Public signatures with specs |
| --- | ---: | ---: | ---: | ---: |
| Library | 280 | 359 | 158637 | 993 / 1788 |
| Standalone rules | 53 | 128 | 4757 | 101 / 148 |
| Selected public APIs | 10 | 10 | 2723 | 26 / 52 |

The ten largest files contain 54208 lines.
Xref finds 74 compile, 418 export and 924 runtime edges.
Mutually dependent groups contain 47, 11, 4 files.

## Largest files

| File | Lines | Clauses | Branch forms | Outgoing edges | Commits |
| --- | ---: | ---: | ---: | ---: | ---: |
| `lib/preme/effects/vm.ex` | 9566 | 510 | 288 | 46 | 4 |
| `lib/preme/templates/slots.ex` | 7000 | 902 | 395 | 13 | 2 |
| `lib/preme/oracle/step_executor.ex` | 6998 | 668 | 398 | 24 | 0 |
| `lib/preme/stack.ex` | 5836 | 416 | 190 | 50 | 16 |
| `lib/preme/ir/validator.ex` | 5477 | 928 | 317 | 11 | 5 |
| `lib/preme/templates/matcher.ex` | 4534 | 541 | 208 | 15 | 2 |
| `lib/preme/oracle/checks.ex` | 4095 | 436 | 192 | 6 | 0 |
| `lib/preme/replacements.ex` | 3982 | 392 | 179 | 27 | 5 |
| `lib/preme/event_pipeline.ex` | 3849 | 281 | 138 | 27 | 2 |
| `lib/preme/layers.ex` | 2871 | 269 | 102 | 21 | 3 |

## Recent changes

50 non-merge commits touching lib, newest `742407d43888d060025df21415ba616c7f250ee2`, oldest `1a0a6c4eb2c83b21f792efbbbe24a0db321d52b9`.
Shallow history = false. Median current files touched per commit = 4.0. Maximum = 25.

| Most changed files | Commits | Branch forms | Outgoing edges |
| --- | ---: | ---: | ---: |
| `lib/preme/stack.ex` | 16 | 190 | 50 |
| `lib/preme/stack/cost_feasibility.ex` | 9 | 33 | 13 |
| `lib/preme/stack/cost_demands.ex` | 6 | 5 | 4 |
| `lib/preme/ir/validator.ex` | 5 | 317 | 11 |
| `lib/preme/replacements.ex` | 5 | 179 | 27 |
| `lib/preme/special_actions.ex` | 5 | 47 | 23 |
| `lib/preme/stack/cost_assignment.ex` | 5 | 5 | 10 |
| `lib/preme/stack/mana_rollback.ex` | 5 | 15 | 11 |
| `lib/preme/triggers/collection.ex` | 5 | 13 | 20 |
| `lib/preme/effects/vm.ex` | 4 | 288 | 46 |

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
