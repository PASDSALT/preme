# PREME architecture observations

Library tree `5d3bd75dd321dc6db2612faf46666e2153bceb8c`. Test environment, Elixir 1.20.4, OTP 29.
See [measurement notes](complexity.md) for scope and interpretation. No thresholds apply.

| Source group | Files | Modules | Lines | Public signatures with specs |
| --- | ---: | ---: | ---: | ---: |
| Library | 284 | 363 | 159716 | 1043 / 1816 |
| Standalone rules | 54 | 55 | 3848 | 107 / 152 |
| Shared leaf support | 2 | 76 | 1142 | 4 / 7 |
| Selected public APIs | 10 | 10 | 2918 | 53 / 53 |

The ten largest files contain 54553 lines.
Xref finds 74 compile, 419 export and 939 runtime edges.
Mutually dependent groups contain 28, 11, 4 files.

## Largest files

| File | Lines | Clauses | Branch forms | Outgoing edges | Commits |
| --- | ---: | ---: | ---: | ---: | ---: |
| `lib/preme/effects/vm.ex` | 9775 | 533 | 293 | 47 | 6 |
| `lib/preme/oracle/step_executor.ex` | 7012 | 668 | 399 | 25 | 1 |
| `lib/preme/templates/slots.ex` | 7000 | 902 | 395 | 13 | 2 |
| `lib/preme/stack.ex` | 5835 | 418 | 188 | 52 | 17 |
| `lib/preme/ir/validator.ex` | 5478 | 928 | 317 | 11 | 6 |
| `lib/preme/templates/matcher.ex` | 4492 | 533 | 209 | 17 | 4 |
| `lib/preme/oracle/checks.ex` | 4095 | 436 | 192 | 6 | 0 |
| `lib/preme/event_pipeline.ex` | 4011 | 301 | 142 | 28 | 6 |
| `lib/preme/replacements.ex` | 3984 | 390 | 180 | 29 | 7 |
| `lib/preme/layers.ex` | 2871 | 269 | 102 | 21 | 3 |

## Recent changes

50 non-merge commits touching lib, newest `4eab29a3e6c5677207b4bec0c61b277a55d31095`, oldest `887829b7559c6d1e2f803fc61dc6622b7a220a87`.
Shallow history = false. Median current files touched per commit = 4.0. Maximum = 25.

| Most changed files | Commits | Branch forms | Outgoing edges |
| --- | ---: | ---: | ---: |
| `lib/preme/stack.ex` | 17 | 188 | 52 |
| `lib/preme/stack/cost_feasibility.ex` | 10 | 35 | 13 |
| `lib/preme/replacements.ex` | 7 | 180 | 29 |
| `lib/preme/special_actions.ex` | 7 | 47 | 24 |
| `lib/preme/determinize.ex` | 6 | 8 | 6 |
| `lib/preme/effects/vm.ex` | 6 | 293 | 47 |
| `lib/preme/event_pipeline.ex` | 6 | 142 | 28 |
| `lib/preme/ir/validator.ex` | 6 | 317 | 11 |
| `lib/preme/stack/cost_assignment.ex` | 6 | 6 | 10 |
| `lib/preme/stack/cost_demands.ex` | 6 | 5 | 4 |

### Repeated changes without a direct xref edge

* 6 commits touching `lib/preme/stack/cost_assignment.ex` and `lib/preme/stack/cost_feasibility.ex`
* 3 commits touching `lib/preme/determinize.ex` and `lib/preme/effects/vm.ex`
* 3 commits touching `lib/preme/determinize.ex` and `lib/preme/event_pipeline.ex`
* 3 commits touching `lib/preme/effects/vm.ex` and `lib/preme/engine.ex`
* 3 commits touching `lib/preme/engine.ex` and `lib/preme/triggers.ex`
* 3 commits touching `lib/preme/game_start.ex` and `lib/preme/sba.ex`
* 3 commits touching `lib/preme/game_start.ex` and `lib/preme/stack.ex`
* 3 commits touching `lib/preme/game_start.ex` and `lib/preme/triggers.ex`
* 3 commits touching `lib/preme/special_actions.ex` and `lib/preme/stack/cost_demands.ex`
* 3 commits touching `lib/preme/stack.ex` and `lib/preme/stack/hand_plan.ex`
* 3 commits touching `lib/preme/triggers.ex` and `lib/preme/turn.ex`

## Mutually dependent files

### 28 files

* `lib/preme/combat.ex`
* `lib/preme/effects/face_down.ex`
* `lib/preme/effects/library_actions.ex`
* `lib/preme/effects/optional_action.ex`
* `lib/preme/effects/permissions.ex`
* `lib/preme/effects/vm.ex`
* `lib/preme/engine.ex`
* `lib/preme/event_pipeline.ex`
* `lib/preme/event_pipeline/dredge.ex`
* `lib/preme/game_start.ex`
* `lib/preme/legal_actions.ex`
* `lib/preme/payment_planner.ex`
* `lib/preme/payment_planner/capacity.ex`
* `lib/preme/payment_planner/choices.ex`
* `lib/preme/payment_planner/helpers.ex`
* `lib/preme/payment_planner/prober.ex`
* `lib/preme/payment_planner/resources.ex`
* `lib/preme/payment_planner/search.ex`
* `lib/preme/prompt/announcement.ex`
* `lib/preme/prompt/payment_resume.ex`
* `lib/preme/replacements.ex`
* `lib/preme/sba.ex`
* `lib/preme/special_actions.ex`
* `lib/preme/stack.ex`
* `lib/preme/stack/cancellation.ex`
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
