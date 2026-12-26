defmodule Preme.Stack.CounterRemoval do
  @moduledoc """
  Queries battlefield permanents with removable counters for
  `{:remove_counters_among, pred, counter_kind, count}` costs (CR 122.1,
  CR 601.2h), accounting for counters already reserved by earlier cost events
  in the same payment, and builds `Preme.Stack.CounterPlan` inputs for joint
  feasibility checks (`Preme.Stack.CostFeasibility`) and automatic prompt
  answers (`Preme.Stack.CostAssignment`).

  `Preme.Stack` checks the required total and orders the resulting
  `%Preme.Events.RemoveCounter{}` events.
  """

  alias Preme.Characteristics
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.Predicate
  alias Preme.Predicate.Facts

  @doc """
  Finds battlefield permanents matching `pred` that still have at least one
  removable counter matching `counter_kind` (`:any` or a counter-name binary)
  after subtracting removals already recorded in `cast_ctx.selected_cost_events`.

  Controller restrictions are governed by `pred` rather than assumed
  implicitly. Returns `[%{object_id: oid, counters: %{kind => remaining}, available: total}]`
  in battlefield order.
  """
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
    facts =
      Facts.payment(state,
        chars_map: chars_map,
        controller_id: player_id,
        source_object_id: source_oid
      )

    lookup = %{
      state: state,
      chars_map: facts.chars_map,
      pred: Predicate.normalize(pred),
      counter_kind: counter_kind,
      already_removed: removed,
      facts: facts
    }

    state.zones
    |> Map.get(:battlefield, [])
    |> Enum.flat_map(&counter_removal_candidate(&1, lookup))
  end

  @doc """
  Aggregates `%Preme.Events.RemoveCounter{}` events in `cost_events` into a
  `%{{object_id, kind} => total_amount}` map of counters already reserved.
  """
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
           {Map.get(lookup.state.objects, oid), Map.get(lookup.chars_map, oid)},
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
             Facts.object_context(lookup.facts, obj)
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

  @doc """
  Validates a player-submitted counter-removal `allocation` against
  `candidates` and `kind`. See `Preme.Stack.CounterPlan.validate/3`.
  """
  defdelegate validate(allocation, candidates, kind), to: Preme.Stack.CounterPlan

  # Delegates bucket construction to `Preme.Stack.CounterPlan.buckets/2`.
  @doc false
  defdelegate buckets(candidates), to: Preme.Stack.CounterPlan

  @doc false
  defdelegate buckets(candidates, capacities), to: Preme.Stack.CounterPlan

  @doc """
  Compiles a list of `{:remove_counters_among, pred, kind, n}` cost elements
  into a `Preme.Stack.CounterPlan.t()` against the current board and
  `already_removed` reservations.
  """
  def flow_inputs(state, player_id, source_oid, rc_costs, already_removed, chars_map) do
    offers =
      for {:remove_counters_among, pred, kind, n} <- rc_costs do
        {n, available(state, player_id, source_oid, pred, kind, already_removed, chars_map)}
      end

    Preme.Stack.CounterPlan.new(offers)
  end
end
