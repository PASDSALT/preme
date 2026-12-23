defmodule Preme.IRDispatchTest do
  use ExUnit.Case, async: true

  # Extract only dispatch heads and their guards. A use of an op in a body
  # (or a catch-all handler) is not evidence that the evaluator accepts it.
  test "validated IR has a runtime dispatch clause" do
    validator = parse("ir/validator")
    eval = parse("ir/eval")
    vm = parse("effects/vm")

    for {check, runtime, function, file} <- [
          {:do_validate_effect, vm, :step, "effects/vm"},
          {:validate_cond_expr, eval, :eval_bool_checked, "ir/eval"},
          {:validate_value_expr, eval, :eval_int_checked, "ir/eval"},
          {:validate_subject_expr, eval, :do_resolve_refs, "ir/eval"}
        ] do
      accepted = tags(validator, check, 0)
      implemented = tags(runtime, function, 1)
      missing = MapSet.difference(accepted, implemented)
      assert MapSet.size(accepted) > 10, "no usable #{check} inventory in ir/validator.ex"

      assert MapSet.size(missing) == 0,
             "add #{inspect(MapSet.to_list(missing))} to #{file}.ex #{function} (checked #{MapSet.size(accepted)})"
    end
  end

  @walkers [
    {"ir/op", :reachable_ops, 0},
    {"effects/player_binding", :do_bind_may_players, 0},
    {"effects/player_binding", :explicit_payer?, 0},
    {"effects/optional_action", :leading, 0},
    {"effects/optional_action", :guard_legal?, 1},
    {"characteristics", :walk_hand_effect, 0},
    {"characteristics", :walk_gy_effect, 0},
    {"templates/runtime_semantics", :walk_effect_ops, 0},
    {"templates/matcher", :introduces_object_op?, 0}
  ]

  defp walker_tags(ast, :introduces_object_op?, _) do
    {_, tags} =
      Macro.prewalk(ast, [], fn
        {:@, _, [{:object_introducing_op_tags, _, [{_, _, [values]}]}]} = node, acc ->
          {node, values ++ acc}

        {:defp, _, [{:introduces_object_op?, _, _}, body]} = node, acc ->
          {_, found} =
            Macro.prewalk(body, acc, fn
              {:->, _, [[{:when, _, [arg, guard]}], _]} = branch, a ->
                {branch, extract(arg, guard, %{}) ++ a}

              {:->, _, [[arg], _]} = branch, a ->
                {branch, extract(arg, nil, %{}) ++ a}

              branch, a ->
                {branch, a}
            end)

          {node, found}

        node, acc ->
          {node, acc}
      end)

    MapSet.new(tags)
  end

  defp walker_tags(ast, :guard_legal?, i),
    do: MapSet.union(tags(ast, :guard_legal?, i), tags(ast, :empty_slot_object_subject, 0))

  defp walker_tags(ast, f, i), do: tags(ast, f, i)

  # These clauses need a special case. The remaining reviewed actions are
  # leaves for reachable_ops / walk_effect_ops, do not change the inferred
  # source zone, use the default argument position or need no leading guard.
  # Delayed and reflexive triggers run separately from their creating effect.
  # unless_player_acts contains choices, not an executable child effect.
  @actions ~w(
    add_extra_phase add_mana add_mana_choice add_mana_tracked attach attach_self
    backup_resolve become_renowned cascade cast_from_objects change_life choose_and_move
    choose_and_sacrifice choose_and_untap choose_color_and_grant_protection
    choose_exile_from_hand_and_plot choose_keep_per_type_and_sacrifice cloak copy_spell
    counter_and_suspend counter_stack_object counter_unless_pays create_delayed_trigger
    create_emblem create_token cumulative_upkeep deal_damage deal_damage_batch
    deal_damage_from destroy discard_cards discard_cards_random discard_hand double_counters
    double_power draw_cards encore_create_tokens end_turn exile_and_suspend exile_top
    exile_until explore fight grant_play_permission if investigate let let_int let_objects
    living_swap look_top_and_pick look_top_and_pile_split lose_game lose_unspent_mana
    manifest manifest_dread may may_pay_cost mill mobilize modify_counters
    modify_player_counters move_counter move_random_card move_zone myriad phase_out
    proliferate put_self_onto_bf_tapped_and_attacking queue_reflexive_trigger regenerate
    register_effect remove_counter_if_you_do retarget reveal_hand
    reveal_hand_and_choose_discard reveal_hand_and_choose_exile reveal_until_and_move
    sacrifice sacrifice_by sacrifice_by_controller scry search_library seq
    shuffle_zone_into_library skip_next_untap skip_next_untap_mass
    skip_next_untap_mass_player station_add_charge_counters surveil tap tap_mana_lands
    unearth_return unless_player_acts untap win_game
  )a
  @costs ~w(
    add_counters add_counters_other discard discard_hand discard_random exile
    exile_from_graveyard exile_permanent loyalty mana pay_energy pay_life remove_counters
    return_to_hand return_unblocked_attacker reveal_from_hand reveal_self_from_hand
    sacrifice tap tap_creatures_total_power tap_object tap_objects unpayable
  )a
  @specific %{
    reachable_ops: ~w(
      end_turn if let let_int let_objects may may_pay_cost remove_counter_if_you_do seq
    )a,
    do_bind_may_players: ~w(
      backup_resolve cast_from_objects change_life choose_and_move choose_and_sacrifice
      choose_and_untap choose_exile_from_hand_and_plot choose_keep_per_type_and_sacrifice
      cloak counter_unless_pays create_emblem create_token deal_damage deal_damage_batch
      deal_damage_from destroy discard_cards discard_cards_random discard_hand draw_cards
      exile_top grant_play_permission if investigate let let_int let_objects
      look_top_and_pick look_top_and_pile_split lose_game lose_unspent_mana manifest
      manifest_dread may may_pay_cost mill modify_player_counters proliferate regenerate
      reveal_hand reveal_hand_and_choose_discard reveal_hand_and_choose_exile
      reveal_until_and_move sacrifice sacrifice_by scry search_library seq
      shuffle_zone_into_library skip_next_untap_mass_player station_add_charge_counters
      surveil tap_mana_lands unearth_return unless_player_acts win_game
    )a,
    explicit_payer?: ~w(
      change_life deal_damage_batch deal_damage_from if let let_int let_objects
      modify_player_counters reveal_hand_and_choose_discard reveal_hand_and_choose_exile
      seq
    )a,
    leading: ~w(
      let let_int let_objects seq
    )a,
    guard_legal?: ~w(
      attach attach_self choose_and_move choose_and_sacrifice counter_and_suspend
      counter_stack_object deal_damage deal_damage_from destroy discard_cards
      discard_cards_random double_counters double_power exile_and_suspend exile_until
      explore mill modify_counters move_counter move_zone regenerate register_effect
      sacrifice sacrifice_by skip_next_untap tap untap
    )a,
    walk_hand_effect: ~w(
      create_delayed_trigger if let let_int let_objects may may_pay_cost move_zone
      remove_counter_if_you_do seq
    )a,
    walk_gy_effect: ~w(
      create_delayed_trigger if let let_int let_objects may may_pay_cost move_zone
      remove_counter_if_you_do seq
    )a,
    walk_effect_ops: ~w(
      add_mana_tracked create_delayed_trigger create_emblem create_token if let let_int
      let_objects may may_pay_cost queue_reflexive_trigger register_effect
      remove_counter_if_you_do seq
    )a,
    introduces_object_op?: ~w(
      cast_from_objects choose_and_move choose_and_sacrifice choose_and_untap
      choose_exile_from_hand_and_plot choose_keep_per_type_and_sacrifice cloak copy_spell
      counter_unless_pays create_emblem create_token discard_cards discard_hand draw_cards
      exile_top if investigate let let_int let_objects look_top_and_pick
      look_top_and_pile_split manifest manifest_dread may may_pay_cost mill
      remove_counter_if_you_do reveal_hand reveal_hand_and_choose_discard
      reveal_hand_and_choose_exile reveal_until_and_move search_library seq
      unless_player_acts
    )a
  }

  test "each effect has a reviewed default or a specific walker clause" do
    actions = tags(parse("ir/validator"), :do_validate_effect, 0)
    delta = MapSet.symmetric_difference(actions, MapSet.new(@actions))

    assert MapSet.size(delta) == 0,
           "Review #{inspect(delta)} in each @walkers file in ir_dispatch_test.exs"

    for {path, fun, index} <- @walkers do
      handled = MapSet.intersection(actions, walker_tags(parse(path), fun, index))
      changes = MapSet.symmetric_difference(handled, MapSet.new(Map.fetch!(@specific, fun)))
      assert MapSet.size(changes) == 0, "review #{inspect(changes)} in #{path}.ex #{fun}"
    end
  end

  test "a new cost needs a payment and assignment witness" do
    accepted = tags(parse("ir/validator"), :validate_cost_element, 0)
    delta = MapSet.symmetric_difference(accepted, MapSet.new(@costs))

    assert MapSet.size(delta) == 0,
           "exercise #{inspect(delta)} in cost_pair_test.exs, stack/cost_events.ex and stack/cost_assignment.ex"
  end

  defp parse(file), do: File.read!("lib/preme/#{file}.ex") |> Code.string_to_quoted!()

  defp tags(ast, function, index) do
    {_, attrs} =
      Macro.prewalk(ast, %{}, fn
        {:@, _, [{name, _, [values]}]} = node, acc when is_list(values) ->
          {node, Map.put(acc, name, values)}

        node, acc ->
          {node, acc}
      end)

    {_, tags} =
      Macro.prewalk(ast, MapSet.new(), fn
        {defn, _, [head, _]} = node, acc when defn in [:def, :defp] ->
          {call, guard} =
            case head do
              {:when, _, [call, guard]} -> {call, guard}
              _ -> {head, nil}
            end

          case call do
            {^function, _, args} ->
              arg = Enum.at(args, index)
              values = extract(arg, guard, attrs)
              {node, MapSet.union(acc, MapSet.new(values))}

            _ ->
              {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    tags
  end

  defp extract([{:|, _, [first, _]}], guard, attrs), do: extract(first, guard, attrs)

  defp extract({:=, _, [a, b]}, guard, attrs),
    do: extract(a, guard, attrs) ++ extract(b, guard, attrs)

  defp extract({:{}, _, [tag | _]}, guard, attrs), do: extract(tag, guard, attrs)
  defp extract({tag, _}, guard, attrs), do: extract(tag, guard, attrs)
  defp extract(tag, _, _) when is_atom(tag), do: [tag]

  defp extract({var, _, nil}, guard, attrs) do
    {_, tags} =
      Macro.prewalk(guard, [], fn
        {:==, _, [{^var, _, _}, value]} = node, acc when is_atom(value) ->
          {node, [value | acc]}

        {:in, _, [{^var, _, _}, values]} = node, acc when is_list(values) ->
          {node, values ++ acc}

        {:in, _, [{^var, _, _}, {:@, _, [{name, _, _}]}]} = node, acc ->
          {node, Map.fetch!(attrs, name) ++ acc}

        {:is_boolean, _, [{^var, _, _}]} = node, acc ->
          {node, [true, false | acc]}

        {:is_integer, _, [{^var, _, _}]} = node, acc ->
          {node, [:integer_literal | acc]}

        node, acc ->
          {node, acc}
      end)

    tags
  end

  defp extract(_, _, _), do: []
end
