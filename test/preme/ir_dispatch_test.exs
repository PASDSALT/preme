defmodule Preme.IRDispatchTest do
  use ExUnit.Case, async: true

  defp collect_ops(tuple, acc) when is_tuple(tuple) do
    acc =
      if tuple_size(tuple) > 0 and is_atom(elem(tuple, 0)),
        do: Map.put_new(acc, elem(tuple, 0), tuple),
        else: acc

    collect_ops(Tuple.to_list(tuple), acc)
  end

  defp collect_ops(map, acc) when is_map(map), do: collect_ops(Map.values(map), acc)
  defp collect_ops(list, acc) when is_list(list), do: Enum.reduce(list, acc, &collect_ops/2)
  defp collect_ops(_, acc), do: acc

  test "each validated action reaches VM execution" do
    store = Preme.TestCardStore.default!()

    examples =
      store.by_name
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce(%{}, fn {_, card}, acc ->
        if card.supported?, do: collect_ops(card.abilities, acc), else: acc
      end)

    # Keyword expansion and legacy validator forms without a printed effect.
    examples =
      Map.merge(examples, %{
        become_renowned: {:become_renowned, :self},
        end_turn: :end_turn,
        myriad: {:myriad},
        sacrifice_by: {:sacrifice_by, :controller, :self},
        backup_resolve: {:backup_resolve, 1, :self},
        cascade: {:cascade, :controller},
        move_counter: {:move_counter, :self, :self, "+1/+1"},
        sacrifice_by_controller: {:sacrifice_by_controller, :self}
      })

    body = %{card_def: Map.fetch!(store.by_name, "Bear Cub")}
    board = %{battlefield: [body], hand: [body], library: [body, body, body], graveyard: [body]}

    {:ok, s, _} =
      Preme.Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 9,
        players: %{alice: board, bob: board}
      })

    s = %{s | predefined_tokens: Preme.CardStore.predefined_tokens(store)}
    [id, other] = s.zones.battlefield

    ctx = %{
      controller_id: :alice,
      source_object_id: id,
      source_entity_id: s.objects[id].entity_id,
      targets: %{0 => [{:object, other}]},
      x_value: 1,
      choices: %{}
    }

    for tag <- tags(parse("ir/validator"), :do_validate_effect, 0) do
      op = Map.fetch!(examples, tag)

      case Preme.Effects.VM.run(s, op, ctx) do
        {:ok, _, _} -> :ok
        {:awaiting_input, _, _, _, _} -> :ok
        err -> flunk("VM failed for #{inspect(op)}: #{inspect(err, limit: 8)}")
      end
    end
  end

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

    for {path, fun, index} <- @walkers do
      handled = MapSet.intersection(actions, walker_tags(parse(path), fun, index))
      changes = MapSet.symmetric_difference(handled, MapSet.new(Map.fetch!(@specific, fun)))
      assert MapSet.size(changes) == 0, "review #{inspect(changes)} in #{path}.ex #{fun}"
    end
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
