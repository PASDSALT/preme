defmodule Preme.Stack.CostFeasibility do
  @moduledoc """
  Verifies simultaneous non-mana cost feasibility before payment opens, during
  open mana-payment windows (`before_mana/4`), and after each partial
  interactive cost selection (CR 118.3, CR 601.2h, CR 602.2b).

  Covers activated and mana abilities (`activation/6`,
  `remaining_activation/4`), spell casting (`spell/5`, `viable_sacrifices/5`),
  and special actions (`special_objects/5`). The pre-mana check
  (`before_mana/4`) intentionally checks only the board-sensitive subset of
  costs relevant while mana abilities are being activated; full feasibility is
  enforced once mana payment finishes. Also exposes shared life and
  self-exclusion helpers used across cost validation and event building.
  """

  alias Preme.Characteristics
  alias Preme.CostSolver
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.LKI
  alias Preme.Prompt
  alias Preme.Stack.CostCandidates
  alias Preme.Stack.DeparturePlan
  alias Preme.Stack.TapPlan
  alias Preme.Stack.HandPlan
  alias Preme.Stack.CostDemands
  alias Preme.Stack.CounterRemoval

  @doc """
  Verifies that all non-mana elements of an activated or mana ability `cost`
  can be paid simultaneously without resource conflicts.

  Checks summed life cost, summed energy cost, self-resource conflicts (at most
  one self-leaving cost per zone and no double-tapping self as both `:tap` and
  grantor), joint object demands across battlefield-leaving, hand, graveyard,
  counter-adding, and tap/crew costs, and joint counter removals. Returns `:ok`
  or `{:error, reason}`.
  """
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

  @doc """
  Checks whether a player at `life` can pay `amount` life (CR 119.4, CR 119.4b).

  A player needs at least `amount` life to pay a positive amount, but can
  always pay `0` life regardless of their current life total.
  """
  @spec can_pay_life?(integer(), integer()) :: boolean()
  defdelegate can_pay_life?(life, amount), to: Preme.LifePayment, as: :payable?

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

  @doc """
  Verifies joint feasibility of hand and zone-leaving object costs for a
  special action (such as turning a face-down permanent face up).

  Returns `:ok`, `{:error, :unpayable_cost}`, or
  `{:error, {:unsupported_cost_element, element}}`.
  """
  def special_objects(state, player_id, ctx, costs, chars) do
    with {:ok, hand, leaves} <- CostDemands.special(state, player_id, ctx, costs, chars) do
      if HandPlan.feasible?(hand) and CostSolver.disjoint_assignable?(leaves),
        do: :ok,
        else: {:error, :unpayable_cost}
    end
  end

  defp check_hand(state, player_id, obj, cost, excluded_leave, chars_map) do
    demands = CostDemands.activation_hand(state, player_id, obj, cost, excluded_leave, chars_map)

    if HandPlan.feasible?(demands),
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
    case CostDemands.tap_plan(state, player_id, obj, cost, excluded_tap, chars_map) do
      :multiple -> {:error, {:unsupported_cost_element, :multiple_tap_creatures_total_power}}
      plan -> if TapPlan.feasible?(plan), do: :ok, else: {:error, :unpayable_cost}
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

  @doc """
  Re-verifies joint feasibility of the remaining interactive and deferred
  random-discard object costs (`rest` plus any `:discard_random` in
  `pay_ctx.ability.cost`) after an activation cost choice is accepted,
  excluding already-committed `selected_cost_oids` and `selected_tap_oids`.
  """
  def remaining_activation(state, player_id, pay_ctx, rest) do
    remaining = HandPlan.remaining(rest, pay_ctx.ability.cost)

    if remaining == [] do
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
        remaining,
        {excluded_leave, excluded_tap},
        chars_map
      )
    end
  end

  @doc """
  Verifies joint feasibility of a spell's locked or remaining `non_mana_costs`.

  Enforces locked cost limits (`Preme.CostLimits.check/2`), validates supported
  spell cost forms, and checks simultaneous satisfiability across `:tap_objects`,
  summed `:pay_life` (against `available_life/3`), battlefield-leaving costs,
  hand costs, `:exile_from_graveyard`, `:add_counters_other`, and
  `:remove_counters_among` (subtracting already-removed counters). Accepts an
  optional precomputed `chars_map`.

  Returns `:ok` or `{:error, reason}`.
  """
  def spell(state, player_id, cast_ctx, non_mana_costs, chars_map \\ nil)

  def spell(_state, _player_id, _cast_ctx, [], _chars_map), do: :ok

  def spell(state, player_id, cast_ctx, non_mana_costs, chars_map)
      when is_list(non_mana_costs) do
    chars_map = chars_map || Characteristics.all(state)

    with :ok <- Preme.CostLimits.check(non_mana_costs, :locked),
         :ok <- check_supported_spell_non_mana_costs(non_mana_costs),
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
      available = available_life(state, player_id, cast_ctx)

      if can_pay_life?(available, needed),
        do: :ok,
        else: {:error, :unpayable_cost}
    end
  end

  @doc """
  Filters single-permanent sacrifice `candidates` to those that still leave a
  disjoint assignment for all remaining battlefield-leaving spell costs in
  `rest` (for example, when an earlier weaker sacrifice or casualty cost
  precedes a stricter sacrifice cost).
  """
  def viable_sacrifices(state, player_id, cast_ctx, candidates, rest) do
    demands =
      CostDemands.spell_leaves(state, player_id, cast_ctx, rest, Characteristics.all(state))

    DeparturePlan.viable(candidates, demands)
  end

  defp check_joint_battlefield_leaving_spell_costs(state, player_id, cast_ctx, costs, chars_map) do
    demands = CostDemands.spell_leaves(state, player_id, cast_ctx, costs, chars_map)
    if CostSolver.disjoint_assignable?(demands), do: :ok, else: {:error, :unpayable_cost}
  end

  defp check_joint_hand_spell_costs(state, player_id, cast_ctx, costs, chars_map) do
    demands = CostDemands.spell_hand(state, player_id, cast_ctx, costs, chars_map)
    if HandPlan.feasible?(demands), do: :ok, else: {:error, :unpayable_cost}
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
      plan =
        CounterRemoval.flow_inputs(
          state,
          player_id,
          source_oid,
          rc_costs,
          already_removed,
          chars_map
        )

      if Preme.Stack.CounterPlan.feasible?(plan),
        do: :ok,
        else: {:error, :unpayable_cost}
    end
  end

  @doc """
  Checks board-sensitive non-mana cost feasibility while a `:pay_mana` prompt
  is open (such as after mana abilities have tapped or sacrificed permanents).

  For spells, checks `:tap_objects`, battlefield-leaving costs, and
  `:add_counters_other`. For activated and mana abilities whose source still
  exists in `state.objects` or `state.lki`, checks self-resource conflicts and
  joint object demands. For special actions, checks battlefield-leaving costs.
  Returns `:ok` for all other prompts or missing sources.
  """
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
           ),
         :ok <-
           check_joint_battlefield_leaving_spell_costs(
             state,
             player_id,
             cast_ctx,
             non_mana,
             chars_map
           ) do
      check_spell_add_counters_other_costs(state, player_id, cast_ctx, non_mana, chars_map)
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

  def before_mana(
        state,
        player_id,
        %Prompt{
          continuation: {Preme.SpecialActions, :handle_pay_mana, %{action_ctx: action_ctx}}
        },
        snapshot
      ) do
    chars_map = if snapshot, do: snapshot.chars, else: Characteristics.all(state)

    bf_costs =
      action_ctx
      |> Map.get(:non_mana_costs, [])
      |> DeparturePlan.requirements()

    if bf_costs == [] do
      :ok
    else
      special_objects(state, player_id, action_ctx, bf_costs, chars_map)
    end
  end

  def before_mana(_state, _player_id, _prompt, _snapshot), do: :ok

  @doc """
  Returns `player_id`'s current life total minus any `:cost` life payments
  already reserved in `ctx.selected_cost_events`.
  """
  def available_life(state, player_id, ctx) do
    Map.fetch!(state.players, player_id).life - paid_life(ctx.selected_cost_events, player_id)
  end

  @doc """
  Sums negative `:cost` `%Preme.Events.LifeChange{}` amounts for `player_id`
  in `selected_events`.
  """
  def paid_life(selected_events, player_id) do
    Enum.reduce(selected_events, 0, fn
      %Events.LifeChange{player_id: ^player_id, delta: d, reason: :cost}, acc when d < 0 ->
        acc + -d

      _, acc ->
        acc
    end)
  end

  @doc """
  Returns a `MapSet` containing `src_oid` if `cost` already moves `:self` out
  of its current zone (`:sacrifice`, `:exile`, `:return_to_hand`, `:discard`,
  or `:exile_from_graveyard`), or an empty `MapSet` otherwise.
  """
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

  @doc """
  Returns a `MapSet` of object IDs already committed to tap by fixed cost
  elements in `ability` (`src_oid` when `:tap` is present, plus
  `ability.from_object_id` when `{:tap_object, :grantor}` is present).
  """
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

  @doc """
  Returns `true` when `cost` is a list containing the `:tap` self-tap symbol.
  """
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
         chars
       ) do
    with :ok <- check_leaving(state, player_id, obj, cost, leaving, chars),
         :ok <- check_hand(state, player_id, obj, cost, leaving, chars),
         :ok <- check_graveyard(state, player_id, obj, cost, leaving, chars),
         :ok <- check_add_counters(state, player_id, obj, cost, chars) do
      check_taps(state, player_id, obj, cost, tapping, chars)
    end
  end
end
