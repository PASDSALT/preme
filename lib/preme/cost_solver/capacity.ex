defmodule Preme.CostSolver.Capacity do
  @moduledoc """
  Exact capacitated bipartite flow solver for simultaneous cost demands sharing
  finite resource buckets (CR 118.3, CR 122.1, CR 601.2h, CR 702.51a).

  Exposed through the `Preme.CostSolver` facade and called directly by
  `Preme.Stack.CounterPlan`. Used both for counter-removal costs shared across
  permanents and for convoke/pool/land/snow mana allocation.

  Multi-demand instances run an exact integer Ford-Fulkerson augmenting-path
  search after upfront per-demand and union-capacity bounds checks; single-demand
  instances take a direct greedy allocation fast path.
  """

  @typedoc "A demand `{count, bucket_keys}` requiring `count` total units drawn from `bucket_keys`."
  @type unit_demand :: {non_neg_integer(), [term()]}

  @doc """
  Returns `true` if every `{count, bucket_keys}` demand in `demands` can be
  simultaneously satisfied from `capacities` (`%{bucket_key => available_count}`),
  where multiple demands may share a bucket key up to its available capacity.
  """
  @spec capacitated_assignable?([unit_demand()], %{optional(term()) => non_neg_integer()}) ::
          boolean()
  def capacitated_assignable?(demands, capacities)
      when is_list(demands) and is_map(capacities) do
    match?({:ok, _}, find_capacitated_assignment(demands, capacities))
  end

  @doc """
  Finds an exact allocation satisfying every `{count, bucket_keys}` demand in
  `demands` from `capacities`.

  Duplicate bucket keys within a single demand are deduplicated. Returns
  `{:ok, allocations}` where each entry is a `%{bucket_key => taken}` map with
  positive values (or `%{}` for a `0`-count demand) in input demand order, or
  `:error` when unsatisfiable.
  """
  @spec find_capacitated_assignment([unit_demand()], %{optional(term()) => non_neg_integer()}) ::
          {:ok, [%{optional(term()) => pos_integer()}]} | :error
  def find_capacitated_assignment([], _capacities), do: {:ok, []}

  def find_capacitated_assignment([{count, buckets}], capacities)
      when is_integer(count) and count >= 0 and is_map(capacities) do
    uniq = Enum.uniq(buckets)
    allocate_single_capacitated(uniq, capacities, count)
  end

  def find_capacitated_assignment(demands, capacities)
      when is_list(demands) and is_map(capacities) do
    normalized = Enum.map(demands, fn {count, buckets} -> {count, Enum.uniq(buckets)} end)

    if capacitated_bounds_ok?(normalized, capacities) do
      solve_capacitated_flow(normalized, capacities)
    else
      :error
    end
  end

  # --- Capacitated bipartite flow (Ford-Fulkerson augmenting paths) ---

  defp allocate_single_capacitated(buckets, capacities, count) do
    {alloc, rem_need} =
      Enum.reduce_while(buckets, {%{}, count}, fn bucket, {acc, need} ->
        avail = Map.get(capacities, bucket, 0)

        cond do
          need <= 0 ->
            {:halt, {acc, 0}}

          avail > 0 ->
            take = min(avail, need)
            {:cont, {Map.put(acc, bucket, take), need - take}}

          true ->
            {:cont, {acc, need}}
        end
      end)

    if rem_need == 0, do: {:ok, [alloc]}, else: :error
  end

  defp capacitated_bounds_ok?(demands, capacities) do
    per_ok? =
      Enum.all?(demands, fn {count, buckets} ->
        avail = Enum.reduce(buckets, 0, fn b, acc -> acc + Map.get(capacities, b, 0) end)
        is_integer(count) and count >= 0 and avail >= count
      end)

    if per_ok? do
      total_need = Enum.reduce(demands, 0, fn {c, _}, acc -> acc + c end)

      total_cap =
        demands
        |> Enum.reduce(MapSet.new(), fn {_, bs}, acc ->
          Enum.reduce(bs, acc, &MapSet.put(&2, &1))
        end)
        |> Enum.reduce(0, fn b, acc -> acc + Map.get(capacities, b, 0) end)

      total_need <= total_cap
    else
      false
    end
  end

  defp solve_capacitated_flow(demands, capacities) do
    adj =
      demands
      |> Enum.with_index()
      |> Map.new(fn {{_count, buckets}, idx} -> {idx, buckets} end)

    # Residual network state: `rem_cap` tracks unused bucket capacity to the sink,
    # `flow` tracks `{demand_idx, bucket} => pushed_units`, and `bucket_in` indexes
    # demands currently pushing positive flow into each bucket for reverse traversal.
    net0 = %{rem_cap: capacities, flow: %{}, bucket_in: %{}}

    result =
      demands
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, net0}, fn {{count, _buckets}, idx}, {:ok, net} ->
        case push_demand_flow(idx, count, adj, net) do
          {:ok, next_net} -> {:cont, {:ok, next_net}}
          :error -> {:halt, :error}
        end
      end)

    case result do
      {:ok, final_net} ->
        allocs =
          demands
          |> Enum.with_index()
          |> Enum.map(&extract_demand_flow(&1, final_net.flow))

        {:ok, allocs}

      :error ->
        :error
    end
  end

  defp extract_demand_flow({{_count, buckets}, idx}, flow) do
    Enum.reduce(buckets, %{}, fn b, acc ->
      case Map.get(flow, {idx, b}, 0) do
        amt when amt > 0 -> Map.put(acc, b, amt)
        _ -> acc
      end
    end)
  end

  defp push_demand_flow(_idx, 0, _adj, net), do: {:ok, net}

  defp push_demand_flow(idx, need, adj, net) do
    case find_cap_path(idx, need, adj, net, MapSet.new([{:d, idx}])) do
      {:found, delta, path, sink_bucket} ->
        next_net = apply_cap_path(net, delta, path, sink_bucket)
        push_demand_flow(idx, need - delta, adj, next_net)

      {:not_found, _visited} ->
        :error
    end
  end

  defp find_cap_path(idx, cap_in, adj, net, visited) do
    buckets = Map.fetch!(adj, idx)

    Enum.reduce_while(buckets, {:not_found, visited}, fn bucket, {:not_found, vis} ->
      visit_cap_bucket(idx, bucket, cap_in, adj, net, vis)
    end)
  end

  defp visit_cap_bucket(idx, bucket, cap_in, adj, net, vis) do
    if MapSet.member?(vis, {:b, bucket}) do
      {:cont, {:not_found, vis}}
    else
      vis1 = MapSet.put(vis, {:b, bucket})
      rem_b = Map.get(net.rem_cap, bucket, 0)
      try_cap_bucket_sink_or_reverse(idx, bucket, cap_in, rem_b, adj, net, vis1)
    end
  end

  defp try_cap_bucket_sink_or_reverse(idx, bucket, cap_in, rem_b, _adj, _net, _vis)
       when rem_b > 0 do
    {:halt, {:found, min(cap_in, rem_b), [{:fwd, idx, bucket}], bucket}}
  end

  defp try_cap_bucket_sink_or_reverse(idx, bucket, cap_in, _rem_b, adj, net, vis) do
    case explore_bucket_reverse(idx, bucket, cap_in, adj, net, vis) do
      {:found, _, _, _} = found -> {:halt, found}
      {:not_found, vis2} -> {:cont, {:not_found, vis2}}
    end
  end

  defp explore_bucket_reverse(idx, bucket, cap_in, adj, net, visited) do
    feeders = Map.get(net.bucket_in, bucket, MapSet.new())

    Enum.reduce_while(feeders, {:not_found, visited}, fn d2, {:not_found, vis} ->
      try_reverse_feeder(idx, bucket, d2, cap_in, adj, net, vis)
    end)
  end

  defp try_reverse_feeder(idx, bucket, d2, cap_in, adj, net, vis) do
    rev_cap = Map.get(net.flow, {d2, bucket}, 0)

    if rev_cap > 0 and not MapSet.member?(vis, {:d, d2}) do
      recurse_reverse_feeder(idx, bucket, d2, min(cap_in, rev_cap), adj, net, vis)
    else
      {:cont, {:not_found, vis}}
    end
  end

  defp recurse_reverse_feeder(idx, bucket, d2, bottleneck, adj, net, vis) do
    vis1 = MapSet.put(vis, {:d, d2})

    case find_cap_path(d2, bottleneck, adj, net, vis1) do
      {:found, delta, sub_path, sink_b} ->
        {:halt, {:found, delta, [{:fwd, idx, bucket}, {:rev, d2, bucket} | sub_path], sink_b}}

      {:not_found, vis2} ->
        {:cont, {:not_found, vis2}}
    end
  end

  defp apply_cap_path(net, delta, path, sink_bucket) do
    {flow, bucket_in} =
      Enum.reduce(path, {net.flow, net.bucket_in}, fn
        {:fwd, d, b}, {fl, bi} ->
          next_amt = Map.get(fl, {d, b}, 0) + delta
          {Map.put(fl, {d, b}, next_amt), Map.update(bi, b, MapSet.new([d]), &MapSet.put(&1, d))}

        {:rev, d, b}, {fl, bi} ->
          next_amt = Map.get(fl, {d, b}, 0) - delta

          if next_amt > 0 do
            {Map.put(fl, {d, b}, next_amt), bi}
          else
            {Map.delete(fl, {d, b}), Map.update(bi, b, MapSet.new(), &MapSet.delete(&1, d))}
          end
      end)

    rem_cap = Map.update!(net.rem_cap, sink_bucket, &(&1 - delta))
    %{net | flow: flow, bucket_in: bucket_in, rem_cap: rem_cap}
  end
end
