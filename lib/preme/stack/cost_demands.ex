defmodule Preme.Stack.CostDemands do
  @moduledoc """
  Builds ordered demands for feasibility checks and automatic assignments.
  Each object demand pairs a required count with eligible object IDs.
  """

  alias Preme.Stack.CostCandidates
  require Preme.Stack.DeparturePlan, as: DeparturePlan
  alias Preme.Stack.TapPlan
  require Preme.TurnFaceUpCost, as: TurnFaceUpCost

  def leaves(state, player_id, obj, cost, excluded_leave, chars_map) do
    Enum.map(DeparturePlan.requirements(cost), fn
      {:return_unblocked_attacker, _, count} ->
        {count, CostCandidates.unblocked_attackers(state, player_id, excluded_leave, chars_map)}

      {_, pred, count} ->
        {count,
         CostCandidates.controlled_permanents(
           state,
           player_id,
           obj,
           pred,
           excluded_leave,
           chars_map
         )}
    end)
  end

  def spell_leaves(state, player_id, ctx, costs, chars) do
    for {kind, pred, n} <- DeparturePlan.requirements(costs), DeparturePlan.battlefield(kind) do
      {n, CostCandidates.spell(state, player_id, kind, pred, ctx, chars)}
    end
  end

  def special(state, player_id, ctx, costs, chars) do
    Enum.reduce_while(costs, {:ok, [], []}, fn
      {:pay_life, _}, acc ->
        {:cont, acc}

      {kind, pred, n}, {:ok, hand, leaves} when TurnFaceUpCost.hand(kind) ->
        ids = CostCandidates.special_action(state, player_id, kind, pred, ctx, chars)
        {:cont, {:ok, [{kind, n, ids} | hand], leaves}}

      {kind, pred, n}, {:ok, hand, leaves}
      when TurnFaceUpCost.leaving(kind) ->
        ids = CostCandidates.special_action(state, player_id, kind, pred, ctx, chars)
        {:cont, {:ok, hand, [{n, ids} | leaves]}}

      other, _ ->
        {:halt, {:error, {:unsupported_cost_element, other}}}
    end)
    |> case do
      {:ok, hand, leaves} -> {:ok, Enum.reverse(hand), Enum.reverse(leaves)}
      error -> error
    end
  end

  def activation_hand(state, player_id, obj, costs, excluded, chars) do
    hand(costs, fn kind, pred ->
      blocked = if kind == :reveal_from_hand, do: MapSet.new(), else: excluded
      CostCandidates.discard(state, player_id, obj, pred, blocked, chars)
    end)
  end

  def spell_hand(state, player_id, ctx, costs, chars) do
    hand(costs, &CostCandidates.spell(state, player_id, &1, &2, ctx, chars))
  end

  defp hand(costs, candidates) do
    for {k, pred, n} <- costs,
        k in [:discard, :discard_random, :reveal_from_hand],
        is_integer(n) and n > 0 do
      kind = if k == :reveal_from_hand, do: k, else: :discard
      {kind, n, candidates.(kind, pred)}
    end
  end

  def graveyard(state, player_id, obj, cost, excluded_leave, chars_map) do
    for {:exile_from_graveyard, pred, count} <- cost, is_integer(count) and count > 0 do
      {count, CostCandidates.graveyard(state, player_id, obj, pred, excluded_leave, chars_map)}
    end
  end

  @doc """
  Gather outstanding taps on one board. A pending offer already has its
  candidates and powers frozen. Rebuild only the remaining demands.
  """
  def tap_plan(state, player_id, obj, cost, excluded, chars, current \\ nil) do
    taps = taps(state, player_id, obj, cost, excluded, chars)

    case crew_power(cost) do
      {:ok, nil} ->
        TapPlan.new(taps, nil, current)

      {:ok, n} ->
        crew =
          state
          |> CostCandidates.crew(player_id, obj.object_id, excluded, chars)
          |> TapPlan.crew(n)

        TapPlan.new(taps, crew, current)

      :multiple ->
        :multiple
    end
  end

  defp taps(state, player_id, obj, cost, excluded_tap, chars_map) do
    for {:tap_objects, pred, count} <- cost, is_integer(count) and count > 0 do
      {count, CostCandidates.tap(state, player_id, obj, pred, excluded_tap, chars_map)}
    end
  end

  def spell(state, player_id, cast_ctx, costs, kind, chars_map) do
    kind = if kind == :tap, do: :tap_objects, else: kind

    for {^kind, pred, count} <- costs, is_integer(count) and count > 0 do
      {count, CostCandidates.spell(state, player_id, kind, pred, cast_ctx, chars_map)}
    end
  end

  def counters(costs) do
    Enum.filter(costs, fn
      {:remove_counters_among, _pred, ck, count}
      when (ck == :any or is_binary(ck)) and is_integer(count) and count > 0 ->
        true

      _ ->
        false
    end)
  end

  defp crew_power(cost) do
    case for({:tap_creatures_total_power, n} <- cost, is_integer(n) and n > 0, do: n) do
      [] -> {:ok, nil}
      [crew_power] -> {:ok, crew_power}
      _multiple -> :multiple
    end
  end
end
