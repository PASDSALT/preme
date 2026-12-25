# Adding an effect shape

Paths below start in `lib/preme/`. See also [Adding a filter](adding-a-filter.md),
[Adding an event](adding-an-event.md),
[Adding a question for several players](adding-a-multiplayer-question.md),
[Adding a condition](adding-a-condition.md), and
[Adding an amount](adding-an-amount.md).

`Preme.IR.EffectShape` (`ir/effect_shape.ex`) is the single executable description
of every effect IR shape accepted by `Preme.IR.Validator`, keyed by tag, arity,
and structural variant. `Validator` rejects any unclassified shape, so a new
action cannot silently drift across walkers.

## 1. Describe the shape once in `ir/effect_shape.ex`

Add one entry in `Preme.IR.EffectShape`:

- **Simple leaves** go in `@leaf_specs` with `{key, players_spec, player_policy, introduces_object?, optional_legality, opts}`:
  - `key`: `{tag, tuple_size}` for tuple ops or `{atom, :atom}` for bare atoms.
  - `players_spec` & `player_policy`: where bindable player-subject arguments live
    (`:none`, `{:arg, idx}`, `{:args, indices}`, or a nested extractor) and how
    `PlayerBinding` rewrites them (`:standard`, `:explicit_only` for two-player
    chooser/victim ops that must never implicitly rebind `:controller`, or
    `:implicit_sacrifice`).
  - `introduces_object?`: `true` when the action creates, reveals, moves, draws,
    or chooses objects that make a following anaphoric pronoun (`"it"`) ambiguous
    in `Preme.Templates.Matcher`.
  - `optional_legality`: explicit decision for `{:may, ...}` offers:
    `:always_possible`, `{:slot_object, idx}` (requires target slot `idx` to
    resolve), or `:custom` (handled by a specialized `guard_legal?/4` clause in
    `Preme.Effects.OptionalAction`). Never rely on a silent default.
  - `opts`: set `costs_arg` (the tuple index of the cost list, authoritative for
    `payment_costs/1` and `Matcher.introduces_object_op?/1`) and
    `non_effect_data` when the op carries payment costs, payment alternatives
    (such as `unless_player_acts`, which leaves `costs_arg` unset so
    `payment_costs/1` returns `[]`), or non-effect option maps (such as
    `move_zone` entry modifications or `add_mana` spend options).
- **Combinators, action wrappers, and separate-ability boundaries** add their key
  to `@structured_shape_keys` and declare one `shape_spec/1` clause returning
  `%{descriptor: ..., children: ..., players: ..., costs_arg: ...}`:
  - `children` gives the single ordered child-location and flow spec for
    immediate child effects within the enclosing ability (`:none`,
    `{:sequential_list, idx}`, `{:sequential, [idx, ...]}`,
    `{:branch, [idx, ...]}`, `{:branch_map, idx, [key, ...]}`, or
    `{:optional, idx}`). `child_flow/1`, `immediate_children/1`,
    `map_immediate_children/2`, and `leading_child/1` (for `:combinator` shapes
    with sequential children) all derive from this one declaration, preserving
    branch order, absent map keys, explicit `nil`, and unrelated map fields.
  - `players` and `costs_arg` likewise drive `players/1`, `map_players/2`, and
    `payment_costs/1` directly.
  - `separate_abilities/1` is the only additional clause needed when a shape
    introduces a separate ability where the current ability ends
    (`:delayed_trigger`, `:reflexive_trigger`, `:tracked_mana_trigger`,
    `:emblem_ability`, `:granted_ability`, `:token_ability`). Keep
    `children: :none` for those boundaries.
  - `counts_as_action?`: `false` for pure combinators (`:seq`, `:if`, `:may`,
    `:let*`), `true` for wrappers that perform an action themselves
    (`:may_pay_cost`, `:remove_counter_if_you_do`) and for all leaves and
    separate-ability boundaries.
  - `propagates_player_binding?`: `true` for immediate-child wrappers that share
    the enclosing player scope, `false` for payer-scoping wrappers (`:may`,
    `:may_pay_cost`) and boundaries.

These nine functions read `EffectShape` automatically with no per-op lists:

1. `Preme.IR.Op.reachable_ops/1`
2. `Preme.Effects.PlayerBinding.bind/4`
3. `Preme.Effects.PlayerBinding.explicit_payer?/2`
4. `Preme.Characteristics` hand source-zone walk
5. `Preme.Characteristics` graveyard source-zone walk
6. `Preme.Templates.RuntimeSemantics.walk_effect_ops/1`
7. `Preme.Templates.Matcher.introduces_object_op?/1`
8. `Preme.Effects.OptionalAction.leading/2` (and `action_steps/1`)
9. `Preme.Effects.OptionalAction.guard_legal?/4` (slot-object and always-possible decisions)

## 2. What still needs custom logic in its owner

`EffectShape` only describes argument positions, child flow, and ability
boundaries. Implement domain-specific rules in their owning modules:

- **IR type, scope, and validation:** add the type in `ir/op.ex`, scope
  classification in `ir/effect_scope.ex` (and `map_outer_ability/2` if it is a
  new `:nested_ability` boundary, plus the partition in
  `test/preme/architecture_ratchets_test.exs`), and structural validation in
  `ir/validator.ex` (`do_validate_effect/3`).
- **Execution:** implement `step/6` in `effects/vm.ex` (using
  `Preme.Effects.EachPlayer` for multiplayer choices and
  `Preme.Effects.LibraryActions` for library manipulation).
- **Specialized optional-action legality:** if you chose
  `optional_legality: :custom`, add `guard_legal?/4` (and any non-guarded
  fallback for the same op) plus `do_effective_may_guard/1` in
  `effects/optional_action.ex`. If the op can be the leading action of a `{:may, ...}`
  prompt, add its display label in `projection/descriptions.ex`
  (`describe_may_action/1`).
- **Specialized zone-inference leaves or costs:** if a leaf action moves `:self`
  into or out of `:hand` or `:graveyard`, update `op_puts_self_in_zone?/2` or
  the cost disposition helpers in `characteristics.ex`.
- **Operation-level runtime defaults:** if the op has defaulted options that
  `MeaningDump` should surface, add `inspect_op_defaults/1` in
  `templates/runtime_semantics.ex`.
- **Specialized static scans:** update `effect_could_add_mana?/1` in
  `characteristics.ex` (if it produces mana), `known_production_op?/1` in
  `legal_actions.ex`, `op_has_unlinked_exile?/1` in `templates/dry_run.ex` (if
  it exiles), and `op_subject_is_controller?/1` in `templates/matcher.ex` (if
  bare-verb clauses use controller subject inference).
- **Template authoring:** add YAML decoding in
  `templates/decoder/instructions.ex` and clauses in `templates/*.yaml.in`.

## 3. Verification

Run:

```sh
scripts/architecture/check.sh
mix test test/preme/effects/effect_shape_test.exs \
  test/preme/effect_shape_integration_test.exs \
  test/preme/effect_scope_integration_test.exs \
  test/preme/ir_dispatch_test.exs \
  test/preme/player_binding_shapes_test.exs \
  test/preme/random_discard_binding_test.exs
```

Follow the [card and release checks](adding-an-event.md#card-and-release-checks)
after changing grammar, support, or engine behavior.
