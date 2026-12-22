defmodule Preme.Stack.CounterRemoval do
  @moduledoc """
  Finds removable counters after earlier cost selections and validates allocations.
  Stack checks the required total and orders the resulting events.
  """

  alias Preme.Characteristics
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.Predicate

  def candidates(
        state,
        player_id,
        pred,
        counter_kind,
        cast_ctx,
        chars_map \\ nil
      ) do
    available(
      state,
      player_id,
      cast_ctx.spell_id,
      pred,
      counter_kind,
      already_removed(cast_ctx.selected_cost_events),
      chars_map || Characteristics.all(state)
    )
  end

  defp available(state, player_id, source_oid, pred, counter_kind, removed, chars_map) do
    lookup = %{
      objects: state.objects,
      chars_map: chars_map,
      pred: pred,
      counter_kind: counter_kind,
      already_removed: removed,
      base_ctx: %{controller_id: player_id, source_object_id: source_oid}
    }

    state.zones
    |> Map.get(:battlefield, [])
    |> Enum.flat_map(&counter_removal_candidate(&1, lookup))
  end

  def already_removed(cost_events) do
    Enum.reduce(cost_events, %{}, fn
      %Events.RemoveCounter{object_id: oid, kind: k, amount: amt}, acc ->
        Map.update(acc, {oid, k}, amt, &(&1 + amt))

      _, acc ->
        acc
    end)
  end

  defp counter_removal_candidate(oid, lookup) do
    with {%GameObject{} = obj, %Characteristics{} = chars} <-
           {Map.get(lookup.objects, oid), Map.get(lookup.chars_map, oid)},
         avail_map =
           available_counters_for_removal(
             oid,
             obj.counters || %{},
             lookup.counter_kind,
             lookup.already_removed
           ),
         total_avail = avail_map |> Map.values() |> Enum.sum(),
         true <- total_avail > 0,
         true <-
           Predicate.matches_object?(
             chars,
             lookup.pred,
             Predicate.context_for_object(obj, lookup.base_ctx)
           ) do
      [%{object_id: oid, counters: avail_map, available: total_avail}]
    else
      _ -> []
    end
  end

  defp available_counters_for_removal(oid, counters, counter_kind, already_removed) do
    Enum.reduce(counters, %{}, fn {k, n}, acc ->
      rem_n = n - Map.get(already_removed, {oid, k}, 0)

      if (counter_kind == :any or counter_kind == k) and rem_n > 0 do
        Map.put(acc, k, rem_n)
      else
        acc
      end
    end)
  end

  defdelegate validate(allocation, candidates, kind), to: Preme.Stack.CounterPlan
  defdelegate buckets(candidates), to: Preme.Stack.CounterPlan
  defdelegate buckets(candidates, capacities), to: Preme.Stack.CounterPlan

  def flow_inputs(state, player_id, source_oid, rc_costs, already_removed, chars_map) do
    offers =
      for {:remove_counters_among, pred, kind, n} <- rc_costs do
        {n, available(state, player_id, source_oid, pred, kind, already_removed, chars_map)}
      end

    Preme.Stack.CounterPlan.new(offers)
  end
end
