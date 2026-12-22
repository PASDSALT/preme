# PREME architecture observations

Library tree `4f841b85174a9bff01518f425fe6ff723347f8ea`. Test environment, Elixir 1.20.4, OTP 29.
See [measurement notes](complexity.md) for scope and interpretation. No thresholds apply.

| Source group | Files | Modules | Lines | Public signatures with specs |
| --- | ---: | ---: | ---: | ---: |
| Library | 284 | 363 | 159180 | 1042 / 1813 |
| Standalone rules | 54 | 55 | 3834 | 107 / 152 |
| Shared leaf support | 2 | 76 | 1142 | 4 / 7 |
| Selected public APIs | 10 | 10 | 2768 | 53 / 53 |

The ten largest files contain 54386 lines.
Xref finds 74 compile, 419 export and 934 runtime edges.
Mutually dependent groups contain 28, 11, 4 files.

## Largest files

| File | Lines | Clauses | Branch forms | Outgoing edges | Commits |
| --- | ---: | ---: | ---: | ---: | ---: |
| `lib/preme/effects/vm.ex` | 9723 | 525 | 290 | 47 | 4 |
| `lib/preme/templates/slots.ex` | 7000 | 902 | 395 | 13 | 2 |
| `lib/preme/oracle/step_executor.ex` | 6998 | 668 | 398 | 24 | 0 |
| `lib/preme/stack.ex` | 5804 | 417 | 188 | 52 | 17 |
| `lib/preme/ir/validator.ex` | 5477 | 928 | 317 | 11 | 5 |
| `lib/preme/templates/matcher.ex` | 4525 | 534 | 209 | 16 | 3 |
| `lib/preme/oracle/checks.ex` | 4095 | 436 | 192 | 6 | 0 |
| `lib/preme/replacements.ex` | 3984 | 392 | 180 | 27 | 6 |
| `lib/preme/event_pipeline.ex` | 3909 | 289 | 140 | 28 | 4 |
| `lib/preme/layers.ex` | 2871 | 269 | 102 | 21 | 3 |

## Recent changes

50 non-merge commits touching lib, newest `6fe8ffff9f5bbd9e9a8278d12f23b758c0eaa59f`, oldest `2ee2244052f907f60d43af96b6f364791248144c`.
Shallow history = false. Median current files touched per commit = 4.0. Maximum = 25.

| Most changed files | Commits | Branch forms | Outgoing edges |
| --- | ---: | ---: | ---: |
| `lib/preme/stack.ex` | 17 | 188 | 52 |
| `lib/preme/stack/cost_feasibility.ex` | 9 | 33 | 13 |
| `lib/preme/replacements.ex` | 6 | 180 | 27 |
| `lib/preme/special_actions.ex` | 6 | 47 | 24 |
| `lib/preme/stack/cost_demands.ex` | 6 | 5 | 4 |
| `lib/preme/ir/validator.ex` | 5 | 317 | 11 |
| `lib/preme/stack/cost_assignment.ex` | 5 | 5 | 10 |
| `lib/preme/stack/mana_rollback.ex` | 5 | 15 | 11 |
| `lib/preme/triggers/collection.ex` | 5 | 13 | 20 |
| `lib/preme/determinize.ex` | 4 | 5 | 6 |

### Repeated changes without a direct xref edge

* 5 commits touching `lib/preme/stack/cost_assignment.ex` and `lib/preme/stack/cost_feasibility.ex`
* 3 commits touching `lib/preme/card_store.ex` and `lib/preme/playtest/session.ex`
* 3 commits touching `lib/preme/special_actions.ex` and `lib/preme/stack/cost_demands.ex`
* 3 commits touching `lib/preme/stack.ex` and `lib/preme/stack/hand_plan.ex`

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
