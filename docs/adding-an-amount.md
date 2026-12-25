# Adding an amount

Paths below start in `lib/preme/`. See also [Adding a filter](adding-a-filter.md),
[Adding an event](adding-an-event.md),
[Adding a question for several players](adding-a-multiplayer-question.md),
[Adding an effect shape](adding-an-effect-shape.md), and
[Adding a condition](adding-a-condition.md).

`Preme.Templates.AmountGrammar` (`templates/amount_grammar.ex`) is the single
owner of the amount slots in `Preme.Templates.Slots` (`:dynamic_value` and
`:for_each_value`). Each amount position declares one contract in
`@position_contracts` (surface style, allowed categories, allowed referents,
explicit overlap exclusions, error tag, sample IR, and sentence forms), and
each semantic amount is declared once in `@rules` with explicit per-position
surfaces and one shared IR constructor.

Distinct surfaces such as `"the number of creatures you control"` and
`"each creature you control"` share one canonical rule and IR builder without
making those wordings interchangeable across sentences. Parsing evaluates every
rule enabled for a position without an order-dependent fallback chain. Multiple
matching rules fail loudly with
`{:error, {:ambiguous_amount, pos, rule_ids, raw}}`, and any IR referent
outside `contract.allowed_referents` fails closed with
`{:error, {:forbidden_amount_referent, pos, disallowed, raw}}`.

## 1. Worked example: a shared/new rule (`:controlled_permanent_type`)

Counting permanents of a card type you control is declared once in
`templates/amount_grammar.ex` and exposed with position-appropriate wording:

1. **Canonical rule registration (`@rules`):**
   ```elixir
   %{
     id: :controlled_permanent_type,
     category: :battlefield_count,
     referents: [],
     surfaces: %{
       dynamic_value: %{
         kind: :literal,
         text: "the number of creatures you control",
         noun: "creature",
         case_insensitive?: true,
         closed_table?: true
       },
       for_each_value: %{
         kind: :parameterized,
         sample_phrase: "each creature you control"
       }
     }
   }
   ```
2. **Single pattern definition for parameterized surfaces (`rule_pattern/3`):**
   ```elixir
   defp rule_pattern(:controlled_permanent_type, _surface, c),
     do: "each " <> cap(@permanent_noun_frag, c) <> " you control"
   ```
   `c = false` emits the non-capturing alternation fragment for
   `Slots.compile_pattern/4`; `c = true` emits the anchored parser regex for
   `AmountGrammar.parse/2`. Literal surfaces derive both regex escaping and
   matching directly from `surface.text`.
3. **Single IR constructor (`build_rule_ir/4` + shared helper):**
   ```elixir
   defp build_literal_ir(:controlled_permanent_type, %{noun: noun}),
     do: {:ok, count_controlled_permanent(noun)}

   defp build_rule_ir(:controlled_permanent_type, [noun], _surface, _raw),
     do: {:ok, count_controlled_permanent(noun)}
   ```
   Both `"the number of creatures you control"` (`:dynamic_value`) and
   `"each creature you control"` (`:for_each_value`) emit the exact same IR
   `{:count, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}`,
   while swapped surfaces (`"each creature you control"` in `:dynamic_value` or
   `"the number of creatures you control"` in `:for_each_value`) are refused at
   `:slot_regex`.

To add a brand-new semantic amount (for example, counting nonland permanents
you control), check IR support first (`ir/op.ex`, `ir/validator.ex`,
`ir/eval.ex`, `templates/decoder/expressions.ex`), verify zero overlap against
competing templates, add one entry to `@rules` naming only the positions and
surfaces it should accept, implement its `build_rule_ir/4` clause (plus
`rule_pattern/3` if parameterized), and add grid and contract test rows.

## 2. Worked example: a deliberate refusal (`"the number of lands you control"` in `:dynamic_value`)

`"the number of lands you control"` is valid Magic wording whose meaning is
already constructed by `:controlled_permanent_type` (`"each land you control"`
in `:for_each_value`), yet `:dynamic_value` deliberately refuses it with
`{:error, {:invalid_dynamic_value, "the number of lands you control"}}`:

- **Why it is refused today:** `templates/abilities.yaml.in` contains
  `cda_pt_lands_you_control`
  (`"{SELF}'s power and toughness are each equal to the number of lands you control."`)
  and `templates/clauses.yaml.in` contains `deal_damage_to_target_equal_to_lands`
  (`"{SELF} deals damage to {target:damage_subject} equal to the number of lands you control."`).
- **What happens if `:dynamic_value` accepts `"the number of lands you control"`
  without retiring those templates:** both `cda_pt_lands_you_control` and
  `cda_pt_dynamic` (and both `deal_damage_to_target_equal_to_lands` and
  `self_deals_damage_equal_to_dynamic`) match the same lines, causing multi-match
  ambiguity failures across cards with those abilities.
- **How the contract records it:** `@position_contracts[:dynamic_value]` lists
  `:controlled_lands` under `overlap_exclusions` naming both competing template
  IDs, and `:controlled_permanent_type` restricts its `:dynamic_value` surface
  to `"the number of creatures you control"`.
- **Same rule for other overlaps and forbidden referents:**
  - `:for_each_value` deliberately excludes `"each {st:permanent_subtype} you control"`
    (`gain_n_life_per_subtype`), `"each creature on the battlefield"`
    (`self_cost_reduction_for_each_creature_bf`), and `"each other creature you control"`
    (`gain_n_life_per_other_creature_you_control`).
  - `:for_each_value` sets `allowed_referents: []`, so any rule emitting
    `:self`, `:other`, `:that_player`, or `:snow_mana_spent` fails closed with
    `{:error, {:forbidden_amount_referent, :for_each_value, disallowed, raw}}`.
  - Unsupported sentence shapes (such as `"Draw cards equal to ..."` and
    `"Draw X cards, where X is ..."`) are refused at the sentence-template stage
    rather than by `AmountGrammar`; widening a sentence requires its own
    template and rules review.

## 3. Adding a new amount position or widening an existing position

1. **Widening an existing position:** check
   `@position_contracts[pos].overlap_exclusions` first. Never widen a position
   over an excluded whole-line or clause template until you compare complete
   decoded IRs, retire the redundant template in `templates/*.yaml.in`, and
   verify zero multi-match lines across the full Vintage pool.
2. **Adding a brand-new amount position (rare):**
   - Add the atom to `@positions` and `@position_contracts` in
     `templates/amount_grammar.ex` and to `@slot_types` in
     `templates/slots.ex`.
   - `test/preme/amount_grammar_grid_test.exs` discovers every `*_value` slot
     and every `AmountGrammar.positions/0` entry automatically and will fail
     until the new position is covered in `@covered_positions` and the grid.
3. **Update tests and manifests:**
   - Add representative accepted phrases, refusal stage assertions, and YAML
     decoder parity rows to `test/preme/amount_grammar_grid_test.exs`.
   - Add targeted contract/overlap regressions to
     `test/preme/amount_grammar_test.exs`.
   - Verify mutation plans stay intact (`mix preme.mutations --check-plans`).

## 4. Verification

```sh
MIX_ENV=test scripts/architecture/check.sh
mix test test/preme/amount_grammar_test.exs \
  test/preme/amount_grammar_grid_test.exs \
  test/preme/slot_manifest_test.exs \
  test/preme/slot_patterns_test.exs \
  test/preme/batch_h_tooling_test.exs
```

Follow the [card and release checks](adding-an-event.md#card-and-release-checks)
after changing grammar, support, or engine behavior.
