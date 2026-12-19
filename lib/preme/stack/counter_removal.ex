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
    lookup = %{
      objects: state.objects,
      chars_map: chars_map || Characteristics.all(state),
      pred: pred,
      counter_kind: counter_kind,
      already_removed: already_removed(cast_ctx.selected_cost_events),
      base_ctx: %{controller_id: player_id, source_object_id: cast_ctx.spell_id}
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

  def validate(allocation, candidates, counter_kind) do
    cands_by_oid = Map.new(candidates, fn c -> {c.object_id, c} end)

    Enum.reduce_while(allocation, {:ok, 0, []}, fn {oid, spec}, {:ok, sum, triples} ->
      accumulate_counter_removal_entry(oid, spec, cands_by_oid, counter_kind, sum, triples)
    end)
  end

  defp accumulate_counter_removal_entry(oid, spec, cands_by_oid, counter_kind, sum, triples) do
    with %{counters: avail_map} <- Map.get(cands_by_oid, oid),
         {:ok, kind_pairs} <- normalize_object_counter_removal(spec, avail_map, counter_kind) do
      added_sum = Enum.reduce(kind_pairs, 0, fn {_k, a}, acc -> acc + a end)
      new_triples = Enum.map(kind_pairs, fn {k, a} -> {oid, k, a} end)
      {:cont, {:ok, sum + added_sum, new_triples ++ triples}}
    else
      _ -> {:halt, :error}
    end
  end

  defp normalize_object_counter_removal(kind_map, avail_map, _counter_kind)
       when is_map(kind_map) and not is_struct(kind_map) do
    Enum.reduce_while(kind_map, {:ok, []}, fn {k, amt}, {:ok, acc} ->
      avail = Map.get(avail_map, k, 0)

      cond do
        not is_binary(k) -> {:halt, :error}
        not (is_integer(amt) and amt >= 0 and amt <= avail) -> {:halt, :error}
        amt == 0 -> {:cont, {:ok, acc}}
        true -> {:cont, {:ok, [{k, amt} | acc]}}
      end
    end)
  end

  defp normalize_object_counter_removal(amt, avail_map, counter_kind)
       when is_integer(amt) and amt >= 0 do
    cond do
      amt == 0 ->
        {:ok, []}

      is_binary(counter_kind) and amt <= Map.get(avail_map, counter_kind, 0) ->
        {:ok, [{counter_kind, amt}]}

      counter_kind == :any and map_size(avail_map) == 1 ->
        [{only_k, avail}] = Map.to_list(avail_map)
        if amt <= avail, do: {:ok, [{only_k, amt}]}, else: :error

      true ->
        :error
    end
  end

  defp normalize_object_counter_removal(_other, _avail_map, _counter_kind), do: :error

  def flow_inputs(
        state,
        player_id,
        source_oid,
        rc_costs,
        already_removed,
        chars_map
      ) do
    base_ctx = %{controller_id: player_id, source_object_id: source_oid}
    bf_oids = Map.get(state.zones, :battlefield, [])

    {demands_rev, capacities} =
      Enum.reduce(rc_costs, {[], %{}}, fn {:remove_counters_among, pred, counter_kind, count},
                                          {d_acc, cap_acc} ->
        lookup = %{
          objects: state.objects,
          chars_map: chars_map,
          pred: pred,
          counter_kind: counter_kind,
          already_removed: already_removed,
          base_ctx: base_ctx
        }

        cands = Enum.flat_map(bf_oids, &counter_removal_candidate(&1, lookup))
        {buckets, next_caps} = buckets(cands, cap_acc)
        {[{count, buckets} | d_acc], next_caps}
      end)

    {Enum.reverse(demands_rev), capacities}
  end

  def buckets(cands, cap_acc \\ %{}) do
    {buckets_rev, next_caps} =
      Enum.reduce(cands, {[], cap_acc}, fn %{object_id: oid, counters: c_map}, acc ->
        add_object_counter_buckets(oid, c_map, acc)
      end)

    {Enum.reverse(buckets_rev), next_caps}
  end

  defp add_object_counter_buckets(oid, c_map, {bs, caps}) do
    Enum.reduce(c_map, {bs, caps}, fn {k, avail}, {b_in, c_in} ->
      key = {oid, k}
      {[key | b_in], Map.put(c_in, key, avail)}
    end)
  end
end
