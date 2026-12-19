defmodule Preme.Stack.CostFeasibility do
  @moduledoc """
  Checks joint non-mana costs before payment and after partial selections.
  The pre-mana check intentionally considers only a subset of costs.
  """

  alias Preme.Characteristics
  alias Preme.CostSolver
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.LKI
  alias Preme.Prompt
  alias Preme.Stack.CostCandidates
  alias Preme.Stack.CostDemands
  alias Preme.Stack.CounterRemoval

  def activation(state, player_id, obj, ability, cost, chars_map) do
    excluded_leave = excluded_leavers(obj.object_id, cost)
    excluded_tap = excluded_taps(obj.object_id, ability)

    with :ok <- check_total_life_cost(state, player_id, cost),
         :ok <- check_total_energy_cost(state, player_id, cost),
         :ok <- check_self_resource_conflicts(obj.object_id, ability, cost),
         :ok <-
           check_objects(state, player_id, obj, cost, {excluded_leave, excluded_tap}, chars_map) do
      check_joint_activation_counters(state, player_id, obj, cost, chars_map)
    end
  end

  defp check_total_life_cost(state, player_id, cost) do
    total_life =
      Enum.reduce(cost, 0, fn
        {:pay_life, n}, acc when is_integer(n) and n > 0 -> acc + n
        _, acc -> acc
      end)

    player = Map.fetch!(state.players, player_id)
    if can_pay_life?(player.life, total_life), do: :ok, else: {:error, :insufficient_life}
  end

  @doc "CR 119.4, 119.4b: a player needs that much life to pay it, but can always pay 0 life."
  @spec can_pay_life?(integer(), integer()) :: boolean()
  def can_pay_life?(life, amount), do: amount <= 0 or life >= amount

  defp check_total_energy_cost(state, player_id, cost) do
    total_energy =
      Enum.reduce(cost, 0, fn
        {:pay_energy, n}, acc when is_integer(n) and n > 0 -> acc + n
        _, acc -> acc
      end)

    player = Map.fetch!(state.players, player_id)
    avail = Map.get(player.counters, "energy", 0)
    if total_energy > 0 and avail < total_energy, do: {:error, :insufficient_energy}, else: :ok
  end

  defp check_self_resource_conflicts(src_oid, ability, cost) do
    bf_leaves = Enum.count(cost, &battlefield_leave_self_cost?/1)
    gy_leaves = Enum.count(cost, &(&1 == {:exile_from_graveyard, :self}))

    double_self_tap? =
      :tap in cost and {:tap_object, :grantor} in cost and
        Map.get(ability, :from_object_id) == src_oid

    if bf_leaves > 1 or gy_leaves > 1 or double_self_tap? do
      {:error, :unpayable_cost}
    else
      :ok
    end
  end

  defp check_leaving(
         state,
         player_id,
         obj,
         cost,
         excluded_leave,
         chars_map
       ) do
    demands = CostDemands.leaves(state, player_id, obj, cost, excluded_leave, chars_map)

    if CostSolver.disjoint_assignable?(demands), do: :ok, else: {:error, :unpayable_cost}
  end

  defp check_hand(state, player_id, obj, cost, excluded_leave, chars_map) do
    discard_demands = CostDemands.discards(state, player_id, obj, cost, excluded_leave, chars_map)

    # CR 701.20b / CR 601.2h: Revealing a card doesn't move it out of hand, so reveal costs
    # are not mutually exclusive with discard/discard_random costs (the card can be revealed
    # before being discarded).
    reveals_ok? =
      Enum.all?(cost, fn
        {:reveal_from_hand, p, n} when is_integer(n) and n > 0 ->
          length(CostCandidates.discard(state, player_id, obj, p, MapSet.new(), chars_map)) >=
            n

        _ ->
          true
      end)

    if reveals_ok? and CostSolver.disjoint_assignable?(discard_demands),
      do: :ok,
      else: {:error, :unpayable_cost}
  end

  defp check_graveyard(
         state,
         player_id,
         obj,
         cost,
         excluded_leave,
         chars_map
       ) do
    gy_demands = CostDemands.graveyard(state, player_id, obj, cost, excluded_leave, chars_map)

    if CostSolver.disjoint_assignable?(gy_demands), do: :ok, else: {:error, :unpayable_cost}
  end

  defp check_add_counters(state, player_id, obj, cost, chars_map) do
    ok? =
      Enum.all?(cost, fn
        {:add_counters_other, pred, _ck, count} when is_integer(count) and count > 0 ->
          cands =
            CostCandidates.controlled_permanents(
              state,
              player_id,
              obj,
              pred,
              MapSet.new(),
              chars_map
            )

          length(cands) >= count

        _ ->
          true
      end)

    if ok?, do: :ok, else: {:error, :unpayable_cost}
  end

  defp check_taps(state, player_id, obj, cost, excluded_tap, chars_map) do
    tap_demands = CostDemands.taps(state, player_id, obj, cost, excluded_tap, chars_map)

    case CostDemands.crew_power(cost) do
      {:ok, nil} ->
        if CostSolver.disjoint_assignable?(tap_demands), do: :ok, else: {:error, :unpayable_cost}

      {:ok, crew_power} ->
        crew_powers =
          state
          |> CostCandidates.crew(player_id, obj.object_id, excluded_tap, chars_map)
          |> Map.new(&{&1.object_id, &1.power})

        if CostSolver.tap_with_crew_assignable?(tap_demands, crew_powers, crew_power),
          do: :ok,
          else: {:error, :unpayable_cost}

      :multiple ->
        {:error, {:unsupported_cost_element, :multiple_tap_creatures_total_power}}
    end
  end

  defp check_joint_activation_counters(state, player_id, obj, cost, chars_map) do
    fixed_claims =
      Enum.reduce(cost, %{}, fn
        {:remove_counters, :self, kind, n}, acc
        when is_binary(kind) and is_integer(n) and n > 0 ->
          Map.update(acc, {obj.object_id, kind}, n, &(&1 + n))

        {:loyalty, delta}, acc when is_integer(delta) and delta < 0 ->
          Map.update(acc, {obj.object_id, "loyalty"}, -delta, &(&1 - delta))

        _, acc ->
          acc
      end)

    fixed_ok? =
      Enum.all?(fixed_claims, fn {{_oid, kind}, need} ->
        Map.get(obj.counters || %{}, kind, 0) >= need
      end)

    if fixed_ok? do
      check_joint_remove_counters_among(
        state,
        player_id,
        obj.object_id,
        cost,
        fixed_claims,
        chars_map
      )
    else
      {:error, :insufficient_counters}
    end
  end

  def remaining_activation(state, player_id, pay_ctx, rest) do
    random_discards =
      Enum.filter(pay_ctx.ability.cost, &match?({:discard_random, _, _}, &1))

    if rest == [] and random_discards == [] do
      :ok
    else
      src_obj = CostCandidates.source(state, pay_ctx.source_oid)
      chars_map = Characteristics.all(state)
      excluded_leave = Map.get(pay_ctx, :selected_cost_oids, MapSet.new())
      excluded_tap = Map.get(pay_ctx, :selected_tap_oids, MapSet.new())

      check_objects(
        state,
        player_id,
        src_obj,
        rest,
        {excluded_leave, excluded_tap},
        chars_map,
        random_discards
      )
    end
  end

  def spell(state, player_id, cast_ctx, non_mana_costs, chars_map \\ nil)

  def spell(_state, _player_id, _cast_ctx, [], _chars_map), do: :ok

  def spell(state, player_id, cast_ctx, non_mana_costs, chars_map)
      when is_list(non_mana_costs) do
    chars_map = chars_map || Characteristics.all(state)

    with :ok <- check_supported_spell_non_mana_costs(non_mana_costs),
         :ok <-
           check_joint_spell_object_costs(
             state,
             player_id,
             cast_ctx,
             non_mana_costs,
             :tap_objects,
             chars_map
           ),
         :ok <- check_spell_life_costs(state, player_id, cast_ctx, non_mana_costs),
         :ok <-
           check_joint_battlefield_leaving_spell_costs(
             state,
             player_id,
             cast_ctx,
             non_mana_costs,
             chars_map
           ),
         :ok <-
           check_joint_hand_spell_costs(
             state,
             player_id,
             cast_ctx,
             non_mana_costs,
             chars_map
           ),
         :ok <-
           check_joint_spell_object_costs(
             state,
             player_id,
             cast_ctx,
             non_mana_costs,
             :exile_from_graveyard,
             chars_map
           ),
         :ok <-
           check_spell_add_counters_other_costs(
             state,
             player_id,
             cast_ctx,
             non_mana_costs,
             chars_map
           ) do
      already_removed = CounterRemoval.already_removed(cast_ctx.selected_cost_events)

      check_joint_remove_counters_among(
        state,
        player_id,
        cast_ctx.spell_id,
        non_mana_costs,
        already_removed,
        chars_map
      )
    end
  end

  defp check_supported_spell_non_mana_costs(costs) do
    Enum.reduce_while(costs, :ok, fn
      {:pay_life, n}, :ok when is_integer(n) and n > 0 ->
        {:cont, :ok}

      {kind, _pred, count}, :ok
      when kind in [
             :tap_objects,
             :sacrifice,
             :discard,
             :discard_random,
             :return_to_hand,
             :exile_from_graveyard,
             :exile_permanent,
             :reveal_from_hand
           ] and is_integer(count) and count >= 0 ->
        {:cont, :ok}

      {:add_counters_other, _pred, ck, count}, :ok
      when is_binary(ck) and is_integer(count) and count > 0 ->
        {:cont, :ok}

      {:remove_counters_among, _pred, ck, count}, :ok
      when (ck == :any or is_binary(ck)) and is_integer(count) and count > 0 ->
        {:cont, :ok}

      other, :ok ->
        {:halt, {:error, {:unsupported_cost_element, other}}}
    end)
  end

  defp check_spell_life_costs(state, player_id, cast_ctx, costs) do
    needed =
      Enum.reduce(costs, 0, fn
        {:pay_life, n}, acc when is_integer(n) and n > 0 -> acc + n
        _, acc -> acc
      end)

    if needed == 0 do
      :ok
    else
      player = Map.fetch!(state.players, player_id)
      already_paid = paid_life(cast_ctx.selected_cost_events, player_id)
      if player.life - already_paid >= needed, do: :ok, else: {:error, :unpayable_cost}
    end
  end

  # A weaker Casualty cost may precede a stronger one. Offer a single
  # sacrifice only if the remaining costs still have a disjoint assignment.
  def viable_sacrifices(state, player_id, cast_ctx, candidates, rest) do
    chars_map = Characteristics.all(state)

    Enum.filter(candidates, fn oid ->
      selected = MapSet.put(cast_ctx.selected_cost_oids, oid)
      next = %{cast_ctx | selected_cost_oids: selected}
      check_joint_battlefield_leaving_spell_costs(state, player_id, next, rest, chars_map) == :ok
    end)
  end

  defp check_joint_battlefield_leaving_spell_costs(state, player_id, cast_ctx, costs, chars_map) do
    demands =
      Enum.flat_map(costs, fn
        {k, pred, count}
        when k in [:sacrifice, :return_to_hand, :exile_permanent] and is_integer(count) and
               count > 0 ->
          [{count, CostCandidates.spell(state, player_id, k, pred, cast_ctx, chars_map)}]

        _ ->
          []
      end)

    if CostSolver.disjoint_assignable?(demands), do: :ok, else: {:error, :unpayable_cost}
  end

  defp check_joint_hand_spell_costs(state, player_id, cast_ctx, costs, chars_map) do
    demands =
      Enum.flat_map(costs, fn
        {k, pred, count}
        when k in [:discard, :discard_random, :reveal_from_hand] and is_integer(count) and
               count > 0 ->
          c_kind = if k == :reveal_from_hand, do: :reveal_from_hand, else: :discard
          [{count, CostCandidates.spell(state, player_id, c_kind, pred, cast_ctx, chars_map)}]

        _ ->
          []
      end)

    if CostSolver.disjoint_assignable?(demands), do: :ok, else: {:error, :unpayable_cost}
  end

  defp check_spell_add_counters_other_costs(state, player_id, cast_ctx, costs, chars_map) do
    ok? =
      Enum.all?(costs, fn
        {:add_counters_other, pred, _ck, count} when is_integer(count) and count > 0 ->
          cands =
            CostCandidates.spell(
              state,
              player_id,
              :add_counters_other,
              pred,
              cast_ctx,
              chars_map
            )

          length(cands) >= count

        _ ->
          true
      end)

    if ok?, do: :ok, else: {:error, :unpayable_cost}
  end

  defp check_joint_spell_object_costs(state, player_id, cast_ctx, costs, kind, chars_map) do
    demands = CostDemands.spell(state, player_id, cast_ctx, costs, kind, chars_map)

    if CostSolver.disjoint_assignable?(demands), do: :ok, else: {:error, :unpayable_cost}
  end

  defp check_joint_remove_counters_among(
         state,
         player_id,
         source_oid,
         costs,
         already_removed,
         chars_map
       ) do
    rc_costs = CostDemands.counters(costs)

    if rc_costs == [] do
      :ok
    else
      {demands, capacities} =
        CounterRemoval.flow_inputs(
          state,
          player_id,
          source_oid,
          rc_costs,
          already_removed,
          chars_map
        )

      if CostSolver.capacitated_assignable?(demands, capacities),
        do: :ok,
        else: {:error, :unpayable_cost}
    end
  end

  def before_mana(
        state,
        player_id,
        %Prompt{continuation: {Preme.Stack, :handle_pay_mana, %{cast_ctx: cast_ctx}}},
        snapshot
      ) do
    chars_map = if snapshot, do: snapshot.chars, else: Characteristics.all(state)
    non_mana = Map.get(cast_ctx, :non_mana_costs, [])

    with :ok <-
           check_joint_spell_object_costs(
             state,
             player_id,
             cast_ctx,
             non_mana,
             :tap_objects,
             chars_map
           ) do
      check_joint_spell_object_costs(state, player_id, cast_ctx, non_mana, :sacrifice, chars_map)
    end
  end

  def before_mana(
        state,
        player_id,
        %Prompt{continuation: {Preme.Stack, fun, %{source_oid: src_oid, ability: ability}}},
        snapshot
      )
      when fun in [:handle_activate_pay_mana, :handle_mana_ability_pay_mana] do
    cost = Map.get(ability, :cost, [])
    chars_map = if snapshot, do: snapshot.chars, else: Characteristics.all(state)

    case Map.get(state.objects, src_oid) || Map.get(state.lki, src_oid) do
      %struct{} = obj when struct in [GameObject, LKI] ->
        excluded_leave = excluded_leavers(obj.object_id, cost)
        excluded_tap = excluded_taps(obj.object_id, ability)

        with :ok <- check_self_resource_conflicts(obj.object_id, ability, cost) do
          check_objects(state, player_id, obj, cost, {excluded_leave, excluded_tap}, chars_map)
        end

      nil ->
        :ok
    end
  end

  def before_mana(_state, _player_id, _prompt, _snapshot), do: :ok

  def paid_life(selected_events, player_id) do
    Enum.reduce(selected_events, 0, fn
      %Events.LifeChange{player_id: ^player_id, delta: d, reason: :cost}, acc when d < 0 ->
        acc + -d

      _, acc ->
        acc
    end)
  end

  def excluded_leavers(src_oid, cost) when is_list(cost) do
    if Enum.any?(
         cost,
         &(battlefield_leave_self_cost?(&1) or &1 == {:exile_from_graveyard, :self})
       ),
       do: MapSet.new([src_oid]),
       else: MapSet.new()
  end

  defp battlefield_leave_self_cost?({:sacrifice, :self}), do: true
  defp battlefield_leave_self_cost?({:exile, :self}), do: true
  defp battlefield_leave_self_cost?({:return_to_hand, :self}), do: true
  defp battlefield_leave_self_cost?({:discard, :self}), do: true
  defp battlefield_leave_self_cost?(_), do: false

  def excluded_taps(src_oid, ability) when is_map(ability) do
    cost = Map.get(ability, :cost, [])
    base = if taps_self?(cost), do: MapSet.new([src_oid]), else: MapSet.new()

    if {:tap_object, :grantor} in cost do
      case Map.get(ability, :from_object_id) do
        oid when is_integer(oid) -> MapSet.put(base, oid)
        _ -> base
      end
    else
      base
    end
  end

  def taps_self?(cost) when is_list(cost) do
    :tap in cost
  end

  def taps_self?(_), do: false

  defp check_objects(
         state,
         player_id,
         obj,
         cost,
         {leaving, tapping},
         chars,
         random_discards \\ []
       ) do
    with :ok <- check_leaving(state, player_id, obj, cost, leaving, chars),
         :ok <- check_hand(state, player_id, obj, cost ++ random_discards, leaving, chars),
         :ok <- check_graveyard(state, player_id, obj, cost, leaving, chars),
         :ok <- check_add_counters(state, player_id, obj, cost, chars) do
      check_taps(state, player_id, obj, cost, tapping, chars)
    end
  end
end
