# Adding a condition

Paths below start in `lib/preme/`. See also [Adding a filter](adding-a-filter.md),
[Adding an event](adding-an-event.md),
[Adding a question for several players](adding-a-multiplayer-question.md),
[Adding an effect shape](adding-an-effect-shape.md), and
[Adding an amount](adding-an-amount.md).

`Preme.Templates.ConditionGrammar` (`templates/condition_grammar.ex`) is the
single owner of all ten condition slots in `Preme.Templates.Slots`. Each
condition position declares one contract in `@position_contracts` (prefix,
allowed categories, allowed referents, explicit overlap exclusions, error tag,
sample IR, and sentence forms), and each condition rule is declared once with
one pattern generator (`rule_pattern/3`) driving both `regex_fragment/1` and
`parse/2`.

Parsing evaluates every rule enabled for a position without an order-dependent
fallback chain. Multiple matching rules fail loudly with
`{:error, {:ambiguous_condition, pos, rule_ids, raw}}`, and any IR referent
outside `contract.allowed_referents` fails closed with
`{:error, {:forbidden_condition_referent, pos, disallowed, raw}}`.

## 1. Worked example: a shared condition (`:graveyard_count`)

`"there are <N> or more cards in your graveyard"` (threshold) is defined once in
`templates/condition_grammar.ex` and shared across four sentence positions:

1. **Rule registration (`@parameterized_rules`):**
   ```elixir
   %{
     id: :graveyard_count,
     category: :game_state,
     referents: [],
     sample_phrase: "there are seven or more cards in your graveyard",
     positions: %{
       if_condition: %{},
       static_condition: %{},
       activation_condition: %{},
       sentence_if_condition: %{}
     }
   }
   ```
2. **Single grammar pattern (`rule_pattern/3`):**
   ```elixir
   defp rule_pattern(:graveyard_count, _opts, c),
     do: "there are " <> cap(@pos_num_frag, c) <> " or more cards in your graveyard"
   ```
   `c = false` emits the non-capturing alternation fragment for
   `Slots.compile_pattern/4`; `c = true` emits the anchored parser regex for
   `ConditionGrammar.parse/2`.
3. **Single IR constructor (`build_rule_ir/4`):**
   ```elixir
   defp build_rule_ir(:graveyard_count, [n_raw], _opts, _raw) do
     with {:ok, n} <- parse_pos_number(n_raw) do
       {:ok, {:cmp, :gte, {:count, {:objects_in, :your_graveyard, :card}}, n}}
     end
   end
   ```
4. **Position prefixes and limits stay in `@position_contracts`:**
   - `:if_condition` prepends `"if "` (intervening-if triggers, replacements,
     cost reductions, alternative costs, trailing atomic-clause `" if <cond>."`).
   - `:sentence_if_condition` prepends `"If "` (sentence-initial conditional
     clauses and copy-entry replacement).
   - `:static_condition` and `:activation_condition` take the bare phrase after
     `"As long as "` / `"as long as "` / `"unless "` / `"Activate only if "`.
   - Positions not listed in `positions` (`:while_condition`,
     `:self_dies_condition`, `:self_condition`, `:self_as_long_as_condition`,
     `:unless_condition`, `:opponent_hand_condition`) refuse the phrase
     explicitly instead of falling back across parsers.

## 2. Worked example: a justified refusal (`"you control a Swamp"` in `:static_condition`)

`"you control a Swamp"` is valid Magic wording and parses in
`:activation_condition` and `:sentence_if_condition`, yet `:static_condition`
deliberately refuses it with `{:error, {:unknown_creature_type_in_condition, "Swamp"}}`:

- **Why it is refused today:** `templates/abilities.yaml.in` already contains
  `static_singular_pt_as_long_as_control_basic_land_type`
  (`"{target:static_singular} gets {pt:pt_mod} as long as you control a {st:basic_land_type}."`),
  which compiles *Sedge Sliver*'s granted ability
  (`"This creature gets +1/+1 as long as you control a Swamp."`).
- **What happens if the exclusion is removed without retiring that template:**
  both `static_singular_pt_as_long_as_control_basic_land_type` and
  `static_pt_as_long_as` match the same line, turning *Sedge Sliver* into an
  ambiguous match.
- **How the contract records it:** `@position_contracts[:static_condition]`
  lists `:control_permanent_subtype` under `overlap_exclusions` naming
  `static_singular_pt_as_long_as_control_basic_land_type`, and
  `:control_single_permanent` sets `subtype_scope: :creature` for
  `:static_condition`.
- **Same rule for forbidden references:** `"that player has no cards in hand"`
  produces `:triggering_player`, which is legal only in
  `:opponent_hand_condition` (`allowed_referents: [:triggering_player]`). Static
  and activation positions forbid `:triggering_player` in both
  `ConditionGrammar` contracts and `IR.TriggerReferences` / `IR.Validator`.

## 3. Adding a new condition or widening an existing position

1. **Check IR support first.** If the condition introduces a new IR expression,
   update `ir/op.ex`, `ir/validator.ex` (`validate_cond_expr/4`),
   `ir/trigger_references.ex` (if context-dependent), `ir/eval.ex`, and
   `templates/decoder/expressions.ex` (`decode_cond_ir/1`).
2. **Declare the rule once in `templates/condition_grammar.ex`:**
   - Static literal wording goes in `@literal_rules` with `:id`, `:text`,
     `:category`, `:referents`, `:ir`, and `:positions`.
   - Parameterized wording goes in `@parameterized_rules`, one `rule_pattern/3`
     clause using `cap/2`, and one `build_rule_ir/4` clause.
   - Check `@position_contracts[pos].overlap_exclusions` before adding a
     position. Never widen a position over an excluded whole-line or prefix
     template until you compare both decoded IRs, retire the redundant template
     in `templates/*.yaml.in`, and verify zero multi-match lines across the full
     Vintage pool.
3. **Adding a brand-new condition position (rare):**
   - Add the atom to `@positions` and `@position_contracts` in
     `templates/condition_grammar.ex` and to `@slot_types` in
     `templates/slots.ex`.
   - `test/preme/condition_grammar_grid_test.exs` discovers every `*_condition`
     slot automatically and will fail until the new position is added to
     `@covered_positions`, `position_specs/0`, and every grid row.
4. **Update tests and manifests:**
   - Add representative accepted phrases, near misses, and explicit refusal
     classifications to `test/preme/condition_grammar_grid_test.exs`.
   - Add targeted contract/runtime regressions to
     `test/preme/condition_grammar_test.exs`.
   - Verify no mutation targets moved (`mix preme.mutations --check-plans`,
     including `scripts/vintage_activation_faults.json`).

## 4. Verification

```sh
MIX_ENV=test scripts/architecture/check.sh
mix test test/preme/condition_grammar_test.exs \
  test/preme/condition_grammar_grid_test.exs \
  test/preme/slot_manifest_test.exs \
  test/preme/slot_patterns_test.exs \
  test/preme/batch_h_tooling_test.exs
```

Follow the [card and release checks](adding-an-event.md#card-and-release-checks)
after changing grammar, support, or engine behavior.
