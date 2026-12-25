# Sentence modifiers and wrapper scope

Paths below start in `lib/preme/`. For conditions, see [Adding a condition](adding-a-condition.md); for amounts, see [Adding an amount](adding-an-amount.md); for noun filters, see [Adding a filter](adding-a-filter.md).

## Ownership boundary

`Preme.Templates.SentenceModifiers` (`templates/sentence_modifiers.ex`) is the single owner for **ordinary sentence-level optional and conditional wrappers**:

1. **Modifier recognition and continuation-mode admission** (`recognize_prefixes/2`, `recognize_trailing_if/5`, `mode_allowed?/2`).
2. **Body and sentence delimiting** (`delimit_trailing_if/1`, `split_first_sentence/1`, `delimit_single_sentence/1`).
3. **Clause, precedence, target, and referent admissibility** (`admit_atomic_clause/3`, `admit_targets/2`, `resolve_trailing_if_cond/4`).
4. **IR assembly, validation, and template-ID decoration** (`assemble_ir/3`, `wrap_and_validate/4`, `decorate_template_id/2`, `strip_prefix_decoration/1`, `strip_wrapper_decorations/1`).

Callers supply the existing domain owners without duplicating modifier decisions:

* `Preme.Templates.Matcher` supplies clause-pattern matching, target-slot extraction, anaphora context, and sentence chaining, and delegates both ordinary matching (`match_ordinary_prefix_modifiers/5`, `match_atomic_modifier/5`, trailing `" if "` in `match_connector_rest/7`) and ambiguity diagnostics (`clause_wrapper_continuations/2`, `diagnose_compound_clause/4`) to `SentenceModifiers`.
* `Preme.Templates.Slots` / `Preme.Templates.ConditionGrammar` remain the single owner of `:if_condition` parsing.
* `Preme.IR.Validator` validates every assembled wrapper IR against the outer valid target-slot set.
* `Preme.IR.EffectScope` classifies every ordinary wrapper (`:may`, `:if`, outer-scope `:may_pay_cost`) as `:transparent`, distinct from `:nested_ability` (reflexive triggers, delayed triggers) and `:isolated` (replacement effects).

## Ordinary modifiers owned by `SentenceModifiers`

| Kind | Surface | Allowed `prev_mode` | Body scope | Targets | IR & tag |
|---|---|---|---|---|---|
| `:may` | `"You may "` / `"you may "` | Any except `:after_and_non_controller` and `{:after_and_singular_player, _}` | Single period-terminated clause (`continuation_mode: :any`, `targets: []`, no explicit `may_<id>`) | Outer slot targets allowed (CR 603.5 / 608.2d); static YAML `targets:` refused | `{:may, :controller, op}` (or CR 118.12a `unless` inversion into `if_not_paid` with `bind_players?: false`); `"may:" <> id` |
| `:if_kicked` | `"If {SELF} was kicked, "` (excluding `"instead "` and `" instead."`) | `:start`, `:sentence` | Single period-terminated clause (`continuation_mode: :any`, `targets: []`) | **Zero new targets** (`specs == []`, CR 601.2c); anaphora to prior sentence targets allowed | `{:if, {:paid_cost?, :kicker}, op, nil}`; `"if_kicked:" <> id` |
| `:trailing_if` | `"<clause> if <cond>."` | `:start`, `:sentence` | Period-stripped single clause (`compiled_no_dot`), condition via `:if_condition` | Outer targets allowed; `"if it was kicked"` binds singular kickable spell/permanent target (`{:paid_cost?, :kicker, {:slot, id}}`) or targetless `{SELF}` without non-self refs | `{:if, cond_expr, op, nil}`; `id <> ":if"` |
| `:then_sentence` | `"Then "` (excluding `"if "` and `"you may "`) | `:sentence` only | Transitions to `:after_then` continuation | Inherited by following clause | None (mode transition only) |

### Accepted examples vs refused neighbors

* **`"you may"`**
  * Accepted: `"When {SELF} enters, you may destroy target artifact or enchantment."` (`may:destroy_permanent`, 1 outer target `:t1`), `"When {SELF} enters, you may draw a card. Scry 1."` (only `"draw a card."` wrapped; `"Scry 1."` runs unconditionally), `"When {SELF} enters, you may counter target spell unless its controller pays {2}."` (CR 118.12a `unless` inversion).
  * Refused: `"When {SELF} enters, you may draw a card and scry 1."` (compound body), `"When {SELF} enters, each opponent discards a card and you may draw a card."` (`:after_and_non_controller`), `"When {SELF} enters, you may exile target player's graveyard."` (static YAML `targets:`).
* **`"If {SELF} was kicked, "`**
  * Accepted: `"Return target creature to its owner's hand. If {SELF} was kicked, draw a card."` (`if_kicked:draw_card_singular`), `"Target creature gets +3/+0 until end of turn. If {SELF} was kicked, that creature gains lifelink until end of turn."` (anaphora to prior `:t1`).
  * Refused: `"If {SELF} was kicked, destroy target creature."` (new target would need `{:if_kicked, 1, 0}`), `"If {SELF} was kicked, draw a card and scry 1."` (compound body), `"If {SELF} was kicked, instead draw a card."` / `"If {SELF} was kicked, draw a card instead."` (self-replacement), `"When {SELF} enters, if {SELF} was kicked, draw a card."` (lowercase).
* **Trailing `" if <cond>."`**
  * Accepted: `"Counter target spell if it was kicked."` (`{:paid_cost?, :kicker, {:slot, :t1}}`), `"Surveil 3 if you have no cards in hand. Then draw three cards."` (`surveil:if` + unconditional `draw_cards_plural`).
  * Refused: `"Target player draws a card if it was kicked."` (non-kickable player target), `"Destroy up to two target creatures if it was kicked."` (multi-target `"it"`), `"Draw a card and scry 1 if you attacked this turn."` (compound sentence), `"Draw a card if you attacked this turn if you control an artifact."` (double trailing `if`).

## What stays explicit outside ordinary wrappers (and why)

Do **not** collapse the following specialized cases into `SentenceModifiers`; their target timing, binding, cost execution, or CR 614 semantics differ:

1. **Optional-cost `"You may <cost>. If you do, <sentence>."`** (explicit in `Matcher`, reusing `SentenceModifiers.sentence_initial_mode?/1` and `SentenceModifiers.delimit_single_sentence/1`): parses 5 optional cost forms (`may_pay_mana`, `may_pay_energy`, `may_discard`, `may_discard_random`, `may_sacrifice`), flags `introduced_object?: true` when the cost introduces an object so `"it"` cannot misbind to `{SELF}`, allows a full compound single sentence inside `if_paid` in the outer target scope (CR 118.12 / 608.2c), and rejects multi-sentence bodies loudly.
2. **Reflexive payment triggers (`"When you do, {body:reflexive_body}"`)** (`templates/clauses.yaml.in`: `may_pay_mana_when_you_do`, `may_pay_energy_when_you_do`, `may_pay_x_when_you_do`, `may_sacrifice_when_you_do`): CR 603.12 nested abilities (`EffectScope` `:nested_ability`) whose targets are chosen only *after* payment when the reflexive trigger is put on the stack.
3. **Bound-X, life-payment, and multi-sentence `"If you do"` templates** (`may_pay_x_create_creature_tokens` with `bind_x?: true`, `may_pay_life_draw_card`, `may_sacrifice_other_creature_counter_exile_play`, `may_exile_nonland_mv_lte_from_hand_plot`, `reveal_hand_put_all_lands_discard_hand`): distinct variable binding or multi-sentence conditional scope.
4. **Post-move inspection (`"If it's/was a <type/subtype> card, <sentence>."`)** (explicit in `Matcher`, reusing `SentenceModifiers.split_first_sentence/1`): wraps the *preceding* `{:move_zone, ...}` in `{:let, :moved, prev_op, {:if, {:moved_matches?, ...}, body, nil}}` and runs any trailing sentences unconditionally.
5. **Self-replacement and replacement `"... instead"` templates** (`templates/clauses.yaml.in` and `templates/abilities.yaml.in`: `deal_damage_kicked`, `grant_keywords_kicked_any_number` with `{:if_kicked, {:range, 0, :infinity}, 1}`, `create_token_copy_kicked`, `destroy_mass_if_kicked_instead`, `morbid_modify_pt_eot`, `draw_x_or_if_x_gte_instead`, `dies_exile_instead`, `static_pt_instead_as_long_as`): CR 614.15 / CR 614 modify or replace the preceding sentence's value, target count, or event rather than conditionally appending an independent effect.
6. **Causative / idiomatic `may_*` and leading `if_cond_*` YAML clauses** (`may_have_*`, `may_gain_life`, `may_copy_it_new_targets`, `if_cond_draw_card_singular`, `if_cond_gain_life`, `if_cond_scry`, `if_cond_surveil`): distinct surface syntax (`"You may have X do Y"` vs `"X does Y"`, omitted `"you"` in `"You may gain N life"`, or `:sentence_if_condition` slots).
