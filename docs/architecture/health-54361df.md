# PREME architecture observations

Library tree `da117ee82714b37a04d61dbc9f53029dfe2ce699`. Test environment, Elixir 1.20.4, OTP 29.
See [measurement notes](complexity.md) for scope and interpretation. No thresholds apply.

| Source group | Files | Modules | Lines | Public signatures with specs |
| --- | ---: | ---: | ---: | ---: |
| Library | 285 | 364 | 160853 | 1048 / 1829 |
| Standalone rules | 55 | 56 | 3940 | 113 / 158 |
| Shared leaf support | 2 | 76 | 1142 | 4 / 7 |
| Selected public APIs | 10 | 10 | 2949 | 53 / 53 |

The ten largest files contain 55044 lines.
Xref finds 74 compile, 420 export and 942 runtime edges.
Mutually dependent groups contain 27, 11, 4 files.

## Largest files

| File | Lines | Clauses | Branch forms | Outgoing edges | Commits |
| --- | ---: | ---: | ---: | ---: | ---: |
| `lib/preme/effects/vm.ex` | 9889 | 535 | 293 | 47 | 9 |
| `lib/preme/oracle/step_executor.ex` | 7012 | 668 | 399 | 25 | 1 |
| `lib/preme/templates/slots.ex` | 7000 | 902 | 395 | 13 | 2 |
| `lib/preme/stack.ex` | 5854 | 421 | 189 | 52 | 19 |
| `lib/preme/ir/validator.ex` | 5478 | 928 | 317 | 11 | 6 |
| `lib/preme/templates/matcher.ex` | 4492 | 533 | 209 | 17 | 4 |
| `lib/preme/event_pipeline.ex` | 4212 | 307 | 153 | 29 | 8 |
| `lib/preme/oracle/checks.ex` | 4095 | 436 | 192 | 6 | 0 |
| `lib/preme/replacements.ex` | 4094 | 405 | 187 | 30 | 9 |
| `lib/preme/effects/library_actions.ex` | 2918 | 134 | 65 | 14 | 4 |

## Recent changes

50 non-merge commits touching lib, newest `54361dffecb0261bd5393197a735a6aec748c741`, oldest `f240966bb73922798ed0044c8acfbcab130cffc3`.
Shallow history = false. Median current files touched per commit = 4.0. Maximum = 25.

| Most changed files | Commits | Branch forms | Outgoing edges |
| --- | ---: | ---: | ---: |
| `lib/preme/stack.ex` | 19 | 189 | 52 |
| `lib/preme/stack/cost_feasibility.ex` | 10 | 35 | 13 |
| `lib/preme/effects/vm.ex` | 9 | 293 | 47 |
| `lib/preme/replacements.ex` | 9 | 187 | 30 |
| `lib/preme/event_pipeline.ex` | 8 | 153 | 29 |
| `lib/preme/special_actions.ex` | 7 | 47 | 24 |
| `lib/preme/ir/validator.ex` | 6 | 317 | 11 |
| `lib/preme/stack/cost_assignment.ex` | 6 | 6 | 10 |
| `lib/preme/stack/cost_demands.ex` | 6 | 5 | 4 |
| `lib/preme/determinize.ex` | 5 | 8 | 6 |

### Repeated changes without a direct xref edge

* 6 commits touching `lib/preme/stack/cost_assignment.ex` and `lib/preme/stack/cost_feasibility.ex`
* 4 commits touching `lib/preme/combat.ex` and `lib/preme/effects/vm.ex`
* 4 commits touching `lib/preme/effects/vm.ex` and `lib/preme/engine.ex`
* 4 commits touching `lib/preme/effects/vm.ex` and `lib/preme/replacements.ex`
* 4 commits touching `lib/preme/engine.ex` and `lib/preme/triggers.ex`
* 3 commits touching `lib/preme/combat.ex` and `lib/preme/effects/library_actions.ex`
* 3 commits touching `lib/preme/combat.ex` and `lib/preme/engine.ex`
* 3 commits touching `lib/preme/combat.ex` and `lib/preme/stack.ex`
* 3 commits touching `lib/preme/combat.ex` and `lib/preme/triggers.ex`
* 3 commits touching `lib/preme/determinize.ex` and `lib/preme/effects/vm.ex`
* 3 commits touching `lib/preme/determinize.ex` and `lib/preme/event_pipeline.ex`
* 3 commits touching `lib/preme/effects/library_actions.ex` and `lib/preme/engine.ex`
* 3 commits touching `lib/preme/effects/library_actions.ex` and `lib/preme/replacements.ex`
* 3 commits touching `lib/preme/effects/library_actions.ex` and `lib/preme/stack.ex`
* 3 commits touching `lib/preme/effects/library_actions.ex` and `lib/preme/triggers.ex`
* 3 commits touching `lib/preme/effects/vm.ex` and `lib/preme/playtest/session.ex`
* 3 commits touching `lib/preme/effects/vm.ex` and `lib/preme/triggers.ex`
* 3 commits touching `lib/preme/event_pipeline.ex` and `lib/preme/playtest/session.ex`
* 3 commits touching `lib/preme/game_start.ex` and `lib/preme/sba.ex`
* 3 commits touching `lib/preme/game_start.ex` and `lib/preme/stack.ex`
* 3 commits touching `lib/preme/game_start.ex` and `lib/preme/triggers.ex`
* 3 commits touching `lib/preme/playtest/session.ex` and `lib/preme/replacements.ex`
* 3 commits touching `lib/preme/special_actions.ex` and `lib/preme/stack/cost_demands.ex`
* 3 commits touching `lib/preme/stack.ex` and `lib/preme/stack/hand_plan.ex`
* 3 commits touching `lib/preme/triggers.ex` and `lib/preme/turn.ex`

## Mutually dependent files

### 27 files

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
