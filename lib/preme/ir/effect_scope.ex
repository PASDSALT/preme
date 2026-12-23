defmodule Preme.IR.EffectScope do
  @moduledoc """
  Single owner for nested IR scope boundaries (CR 114, CR 603.3d, CR 603.7,
  CR 603.12).

  Classifies every effect-position construct and boundary operand into one of
  four scope kinds:

    * `{:nested_ability, parts}` — introduces an independent ability with its
      own target-slot and trigger scope (delayed triggers, reflexive triggers,
      granted abilities, emblems, custom token specs, copy exceptions, tracked
      mana triggers).
    * `{:isolated, parts}` — stays in the enclosing ability's target-slot
      scope, but carries static or future-evaluated sub-expressions that cannot
      reference outer trigger referents (mana restrictions/options, continuous
      or replacement filters, move-zone entry effects, static rules,
      characteristic-defining abilities, protection/hexproof qualities).
    * `:transparent` — ordinary effect evaluated directly in the enclosing
      scope.
    * `:unknown` — rejected in effect position by `Preme.IR.Validator`.
      Generic IR walkers also traverse non-effect operands (subjects,
      predicates, values), which have no effect-level classification.

  Callers keep their traversal policy explicit:
    * `Preme.TargetSpec` stops target-slot remapping at `:nested_ability` via
      `map_outer_ability/2`.
    * `Preme.IR.TriggerReferences` validates `:outer` in the enclosing trigger
      context and `:isolated` with no trigger referents.
    * `Preme.Triggers.EventObject`, `Preme.Characteristics`, and
      `Preme.Templates.Matcher` inspect `:outer` without crossing into nested
      or isolated sub-expressions.
  """

  @typedoc """
  Partition of a scope-boundary construct's direct subterms into `:outer`
  (evaluated in the enclosing ability's context) and `:isolated` (evaluated
  without outer trigger referents).
  """
  @type parts :: %{outer: [term()], isolated: [term()]}

  @typedoc """
  Scope classification returned by `classify/1` for an IR term.
  """
  @type classification ::
          {:nested_ability, parts()} | {:isolated, parts()} | :transparent | :unknown

  @isolated_rule_tags [
    :cant_be_blocked_by,
    :can_block_only,
    :cant_block_attackers,
    :cant_be_countered_filter,
    :conditional_flash,
    :spend_any_mana
  ]

  @doc """
  Classifies an IR `term` as `{:nested_ability, parts}`, `{:isolated, parts}`,
  `:transparent`, or `:unknown`.

  Acts as the canonical scope boundary table for `Preme.IR.Validator`,
  `Preme.IR.TriggerReferences`, `Preme.Triggers.EventObject`,
  `Preme.Characteristics`, and `Preme.Templates.Matcher`. Does not validate
  operand types or arity-internal shapes; callers run full structural
  validation separately.
  """
  @spec classify(term()) :: classification()
  # --- Nested ability boundaries (independent target slots & trigger scope) ---
  def classify({:create_delayed_trigger, %{tracked_subject: subj}}),
    do: {:nested_ability, %{outer: [subj], isolated: []}}

  def classify({:create_delayed_trigger, _spec}),
    do: {:nested_ability, %{outer: [], isolated: []}}

  def classify({:layer6, {:grant_ability, _ab}}),
    do: {:nested_ability, %{outer: [], isolated: []}}

  def classify({:create_emblem, subj, _inner_ab}),
    do: {:nested_ability, %{outer: [subj], isolated: []}}

  def classify({:add_mana_tracked, _m, mult, _spec}),
    do: {:nested_ability, %{outer: [mult], isolated: []}}

  def classify({:may_pay_cost, payer, cost, {:reflexive_trigger, _body}}),
    do: {:nested_ability, %{outer: [payer, cost], isolated: []}}

  def classify({:queue_reflexive_trigger, _body}),
    do: {:nested_ability, %{outer: [], isolated: []}}

  def classify({:custom, _spec, kws}),
    do: {:nested_ability, %{outer: [], isolated: [kws]}}

  def classify({:copy_of, obj_subj, exc}) when is_map(exc),
    do: {:nested_ability, %{outer: [obj_subj], isolated: [Map.get(exc, :add_keywords, [])]}}

  def classify({:copy_of, obj_subj, _exc}),
    do: {:nested_ability, %{outer: [obj_subj], isolated: []}}

  # --- Isolated scopes (same target-slot scope, no outer trigger referents) ---
  def classify({tag, _m, mult, opts})
      when tag in [:add_mana, :add_mana_choice] and is_map(opts),
      do: {:isolated, %{outer: [mult], isolated: [opts]}}

  def classify({:register_effect, :continuous, %{unclaimed_next_spell_filter: pf} = spec}) do
    isolated = if Map.has_key?(spec, :filter), do: [spec.filter, pf], else: [pf]

    {:isolated,
     %{outer: [Map.drop(spec, [:filter, :unclaimed_next_spell_filter])], isolated: isolated}}
  end

  def classify({:register_effect, :continuous, %{filter: filter} = spec}),
    do: {:isolated, %{outer: [Map.delete(spec, :filter)], isolated: [filter]}}

  def classify({:register_effect, :continuous, %{target: subj, modifications: mods}}),
    do: {:isolated, %{outer: [subj, mods], isolated: []}}

  def classify({:register_effect, :continuous, spec}) when is_map(spec),
    do: {:isolated, %{outer: [Map.delete(spec, :filter)], isolated: []}}

  def classify({:register_effect, :replacement, %{affected: subj} = spec}) do
    isolated =
      [:pattern, :modification]
      |> Enum.filter(&Map.has_key?(spec, &1))
      |> Enum.map(&Map.fetch!(spec, &1))

    {:isolated, %{outer: [subj], isolated: isolated}}
  end

  def classify({:register_effect, :prevention, spec}) when is_map(spec) do
    party = Map.get(spec, :to) || Map.get(spec, :from)
    outer = if Map.has_key?(spec, :amount), do: [party, spec.amount], else: [party]
    {:isolated, %{outer: outer, isolated: []}}
  end

  def classify({:move_zone, subj, dest, %{effects: effects} = opts})
      when is_list(effects) and effects != [] do
    {:isolated, %{outer: [subj, dest, Map.delete(opts, :effects)], isolated: [effects]}}
  end

  def classify({:rule, {tag, %{filter: pf}}})
      when tag in [:play_permission, :cost_reduction, :cost_increase],
      do: {:isolated, %{outer: [], isolated: [pf]}}

  def classify({:rule, {tag, pred}}) when tag in @isolated_rule_tags,
    do: {:isolated, %{outer: [], isolated: [pred]}}

  def classify({:rule, {:cant_block_object, subj}}),
    do: {:isolated, %{outer: [subj], isolated: []}}

  def classify({:rule, _}),
    do: {:isolated, %{outer: [], isolated: []}}

  def classify({tag, quality}) when tag in [:hexproof_from, :protection],
    do: {:isolated, %{outer: [], isolated: [quality]}}

  def classify({:layer6, {:grant_protection, preds, :exempt_self}}),
    do: {:isolated, %{outer: [], isolated: [preds]}}

  def classify({:layer7c, {:modify_pt_scaled, _pt, count_expr}}),
    do: {:isolated, %{outer: [], isolated: [count_expr]}}

  def classify({:layer7a, {tag, val_expr}}) when tag in [:set_pt_cda, :set_cda_power],
    do: {:isolated, %{outer: [], isolated: [val_expr]}}

  def classify({:layer7a, {:set_pt_cda_pair, p_expr, t_expr}}),
    do: {:isolated, %{outer: [], isolated: [p_expr, t_expr]}}

  # --- Transparent effects (evaluated directly in the enclosing scope) ---
  def classify({tag, _, _}) when tag in [:add_mana, :add_mana_choice], do: :transparent
  def classify({:may_pay_cost, _, _, branch}) when is_map(branch), do: :transparent
  def classify({:move_zone, _, _, opts}) when is_map(opts), do: :transparent

  def classify(:end_turn), do: :transparent

  def classify({tag})
      when tag in [
             :encore_create_tokens,
             :myriad,
             :proliferate,
             :put_self_onto_bf_tapped_and_attacking,
             :station_add_charge_counters
           ],
      do: :transparent

  def classify({tag, _})
      when tag in [
             :attach_self,
             :become_renowned,
             :cascade,
             :choose_keep_per_type_and_sacrifice,
             :counter_stack_object,
             :deal_damage_batch,
             :destroy,
             :discard_hand,
             :living_swap,
             :lose_game,
             :lose_unspent_mana,
             :mobilize,
             :phase_out,
             :regenerate,
             :reveal_hand,
             :sacrifice,
             :sacrifice_by_controller,
             :seq,
             :skip_next_untap_mass_player,
             :tap,
             :tap_mana_lands,
             :unearth_return,
             :untap,
             :win_game
           ],
      do: :transparent

  def classify({tag, _, _})
      when tag in [
             :add_extra_phase,
             :attach,
             :backup_resolve,
             :choose_color_and_grant_protection,
             :choose_keep_per_type_and_sacrifice,
             :cloak,
             :copy_spell,
             :counter_and_suspend,
             :cumulative_upkeep,
             :deal_damage,
             :destroy,
             :discard_cards,
             :discard_cards_random,
             :double_counters,
             :double_power,
             :draw_cards,
             :exile_and_suspend,
             :exile_top,
             :exile_until,
             :explore,
             :fight,
             :investigate,
             :manifest_dread,
             :may,
             :mill,
             :retarget,
             :sacrifice_by,
             :scry,
             :shuffle_zone_into_library,
             :skip_next_untap,
             :skip_next_untap_mass,
             :surveil
           ],
      do: :transparent

  def classify({tag, _, _, _})
      when tag in [
             :cast_from_objects,
             :change_life,
             :choose_and_sacrifice,
             :choose_and_untap,
             :choose_exile_from_hand_and_plot,
             :counter_unless_pays,
             :create_token,
             :deal_damage_from,
             :grant_play_permission,
             :if,
             :let,
             :let_int,
             :let_objects,
             :manifest,
             :move_counter,
             :reveal_hand_and_choose_discard,
             :reveal_hand_and_choose_exile,
             :reveal_until_and_move,
             :search_library,
             :unless_player_acts
           ],
      do: :transparent

  def classify({tag, _, _, _, _})
      when tag in [
             :create_token,
             :look_top_and_pick,
             :look_top_and_pile_split,
             :modify_counters,
             :modify_player_counters,
             :move_random_card,
             :remove_counter_if_you_do
           ],
      do: :transparent

  def classify({tag, _, _, _, _, _}) when tag in [:choose_and_move], do: :transparent

  def classify(_), do: :unknown

  @doc """
  Maps `fun` over direct children within the enclosing ability's scope,
  rewriting outer arguments of `:nested_ability` boundaries (such as
  `tracked_subject`, emblem recipient, copy source subject, tracked-mana
  multiplier, and reflexive-trigger payer/cost) while leaving nested ability
  bodies, structs, and scalar leaves untouched.

  Used by `Preme.TargetSpec` to remap target-slot identifiers without crossing
  into independent nested abilities.
  """
  @spec map_outer_ability(term(), (term() -> term())) :: term()
  def map_outer_ability({:create_delayed_trigger, %{tracked_subject: subj} = spec}, fun),
    do: {:create_delayed_trigger, %{spec | tracked_subject: fun.(subj)}}

  def map_outer_ability({:create_delayed_trigger, _spec} = term, _fun), do: term
  def map_outer_ability({:layer6, {:grant_ability, _ab}} = term, _fun), do: term
  def map_outer_ability({:copy_of, obj_subj, exc}, fun), do: {:copy_of, fun.(obj_subj), exc}

  def map_outer_ability({:create_emblem, subj, inner_ab}, fun),
    do: {:create_emblem, fun.(subj), inner_ab}

  def map_outer_ability({:add_mana_tracked, m, mult, spec}, fun),
    do: {:add_mana_tracked, m, fun.(mult), spec}

  def map_outer_ability({:may_pay_cost, payer, cost, {:reflexive_trigger, body}}, fun),
    do: {:may_pay_cost, fun.(payer), fun.(cost), {:reflexive_trigger, body}}

  def map_outer_ability({:queue_reflexive_trigger, _body} = term, _fun), do: term
  def map_outer_ability({:custom, _spec, _kws} = term, _fun), do: term

  def map_outer_ability(tuple, fun) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.map(fun) |> List.to_tuple()
  end

  def map_outer_ability(list, fun) when is_list(list), do: Enum.map(list, fun)
  def map_outer_ability(%_{} = struct, _fun), do: struct

  def map_outer_ability(map, fun) when is_map(map) do
    Map.new(map, fn {k, v} -> {k, fun.(v)} end)
  end

  def map_outer_ability(other, _fun), do: other
end
