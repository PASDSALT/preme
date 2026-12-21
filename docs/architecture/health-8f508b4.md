# PREME architecture observations

Library tree `ecf8c60c802961bc43bac87f36aea8db36c49d11`. Test environment, Elixir 1.20.4, OTP 29.
See [measurement notes](complexity.md) for scope and interpretation. No thresholds apply.

| Source group | Files | Modules | Lines | Public signatures with specs |
| --- | ---: | ---: | ---: | ---: |
| Library | 244 | 323 | 158163 | 936 / 1663 |
| Standalone rules | 23 | 23 | 1445 | 45 / 52 |
| Selected public APIs | 10 | 10 | 2709 | 26 / 52 |

The ten largest files contain 54520 lines.
Xref finds 41 compile, 393 export and 834 runtime edges.
Mutually dependent groups contain 47, 11, 4 files.

## Largest files

| File | Lines | Clauses | Branch forms | Outgoing edges | Commits |
| --- | ---: | ---: | ---: | ---: | ---: |
| `lib/preme/effects/vm.ex` | 9565 | 510 | 288 | 45 | 9 |
| `lib/preme/templates/slots.ex` | 7066 | 903 | 396 | 10 | 0 |
| `lib/preme/oracle/step_executor.ex` | 6998 | 668 | 398 | 24 | 0 |
| `lib/preme/stack.ex` | 5880 | 417 | 186 | 48 | 9 |
| `lib/preme/ir/validator.ex` | 5520 | 932 | 316 | 8 | 3 |
| `lib/preme/templates/matcher.ex` | 4552 | 540 | 208 | 14 | 0 |
| `lib/preme/oracle/checks.ex` | 4095 | 436 | 192 | 6 | 0 |
| `lib/preme/replacements.ex` | 4066 | 402 | 180 | 23 | 0 |
| `lib/preme/event_pipeline.ex` | 3907 | 285 | 140 | 25 | 0 |
| `lib/preme/layers.ex` | 2871 | 269 | 102 | 20 | 0 |

## Recent changes

50 non-merge commits touching lib, newest `8f508b4415ac89cdd3c502c5c5336fb5af9cbd72`, oldest `712185e0ddc9955ebd060c8a38e9cdf4f0655112`.
Shallow history = false. Median current files touched per commit = 2.0. Maximum = 9.

| Most changed files | Commits | Branch forms | Outgoing edges |
| --- | ---: | ---: | ---: |
| `lib/preme/effects/vm.ex` | 9 | 288 | 45 |
| `lib/preme/stack.ex` | 9 | 186 | 48 |
| `lib/preme/combat.ex` | 8 | 19 | 15 |
| `lib/preme/stack/mana_rollback.ex` | 7 | 14 | 11 |
| `lib/preme/effects/optional_action.ex` | 5 | 20 | 13 |
| `lib/preme/triggers/collection.ex` | 5 | 69 | 21 |
| `lib/preme/playtest/attempt.ex` | 4 | 2 | 3 |
| `lib/preme/playtest/reproducer.ex` | 4 | 27 | 7 |
| `lib/preme/playtest/runner.ex` | 4 | 60 | 17 |
| `lib/preme/prompt/announcement.ex` | 4 | 2 | 7 |

### Repeated changes without a direct xref edge

* 4 commits touching `lib/preme/playtest/reproducer.ex` and `lib/preme/playtest/runner.ex`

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
