defmodule Preme.CostSolver.Matching do
  @moduledoc """
  Exact unit-capacity bipartite matching solvers for simultaneous pairwise-disjoint
  non-mana cost assignments (CR 118.3, CR 601.2h, CR 602.2b, CR 702.122a).

  Exposed through the `Preme.CostSolver` facade and called directly by
  `Preme.Stack.TapPlan`, `Preme.Stack.HandPlan`, and `Preme.Stack.DeparturePlan`.
  Provides two exact solvers over pre-filtered candidate lists:

  - Unweighted disjoint matching (`disjoint_assignable?/1`,
    `find_disjoint_assignment/1`) via Kuhn's DFS augmenting-path algorithm for
    simultaneous tap, sacrifice, discard, exile, or return-to-hand costs.
  - Minimum-weight tap-plus-crew matching (`tap_with_crew_assignable?/3`,
    `find_tap_with_crew_assignment/3`) via BFS augmenting paths exploiting the
    transversal-matroid property: minimizing total power consumed by fixed tap
    slots maximizes remaining creature power available for crew.
  """

  @typedoc "A demand `{count, candidates}` requiring `count` distinct objects from `candidates`."
  @type unit_demand :: {non_neg_integer(), [term()]}

  @doc """
  Returns `true` if every `{count, candidates}` demand in `demands` can be
  simultaneously satisfied using pairwise-disjoint candidates.
  """
  @spec disjoint_assignable?([unit_demand()]) :: boolean()
  def disjoint_assignable?(demands) when is_list(demands) do
    match?({:ok, _}, find_disjoint_assignment(demands))
  end

  @doc """
  Finds a pairwise-disjoint assignment satisfying every `{count, candidates}`
  demand in `demands`, preserving input demand order and candidate ordering
  within each demand, or returns `:error` when unsatisfiable.
  """
  @spec find_disjoint_assignment([unit_demand()]) :: {:ok, [[term()]]} | :error
  def find_disjoint_assignment([]), do: {:ok, []}

  def find_disjoint_assignment([{count, cands}]) when is_integer(count) and count >= 0 do
    uniq = Enum.uniq(cands)
    if length(uniq) >= count, do: {:ok, [Enum.take(uniq, count)]}, else: :error
  end

  def find_disjoint_assignment(demands) when is_list(demands) do
    normalized = Enum.map(demands, fn {count, cands} -> {count, Enum.uniq(cands)} end)

    if disjoint_bounds_ok?(normalized) do
      solve_unit_bipartite(normalized)
    else
      :error
    end
  end

  @doc """
  Returns `true` if every `{count, candidates}` tap demand and a crew-style
  `min_crew_power` total-power demand over `crew_powers` (`%{oid => power}`)
  can be simultaneously satisfied using pairwise-disjoint untapped permanents
  (CR 702.122a).
  """
  @spec tap_with_crew_assignable?(
          [unit_demand()],
          %{optional(term()) => integer()},
          non_neg_integer()
        ) :: boolean()
  def tap_with_crew_assignable?(tap_demands, crew_powers, min_crew_power)
      when is_list(tap_demands) and is_map(crew_powers) and is_integer(min_crew_power) and
             min_crew_power >= 0 do
    match?({:ok, _, _}, find_tap_with_crew_assignment(tap_demands, crew_powers, min_crew_power))
  end

  @doc """
  Finds a pairwise-disjoint assignment satisfying every `{count, candidates}`
  tap demand while leaving unmatched creatures in `crew_powers` whose total
  power is at least `min_crew_power` (CR 702.122a).

  Returns `{:ok, tap_assignments, crew_oids}` (with `crew_oids == []` when
  `min_crew_power == 0`) or `:error` if no simultaneous assignment exists.
  """
  @spec find_tap_with_crew_assignment(
          [unit_demand()],
          %{optional(term()) => integer()},
          non_neg_integer()
        ) :: {:ok, [[term()]], [term()]} | :error
  def find_tap_with_crew_assignment(tap_demands, _crew_powers, 0) when is_list(tap_demands) do
    case find_disjoint_assignment(tap_demands) do
      {:ok, assigns} -> {:ok, assigns, []}
      :error -> :error
    end
  end

  def find_tap_with_crew_assignment([], crew_powers, min_crew_power)
      when is_map(crew_powers) and is_integer(min_crew_power) and min_crew_power > 0 do
    case pick_crew_oids(crew_powers, MapSet.new(), min_crew_power) do
      {:ok, crew_oids} -> {:ok, [], crew_oids}
      :error -> :error
    end
  end

  def find_tap_with_crew_assignment(tap_demands, crew_powers, min_crew_power)
      when is_list(tap_demands) and is_map(crew_powers) and is_integer(min_crew_power) and
             min_crew_power > 0 do
    normalized = Enum.map(tap_demands, fn {count, cands} -> {count, Enum.uniq(cands)} end)

    if disjoint_bounds_ok?(normalized) do
      solve_min_weight_tap_and_crew(normalized, crew_powers, min_crew_power)
    else
      :error
    end
  end

  # --- Unit-capacity bipartite matching (Kuhn's augmenting path) ---

  defp disjoint_bounds_ok?(demands) do
    per_ok? =
      Enum.all?(demands, fn {count, cands} ->
        is_integer(count) and count >= 0 and length(cands) >= count
      end)

    if per_ok? do
      total_need = Enum.reduce(demands, 0, fn {c, _}, acc -> acc + c end)

      union_size =
        demands
        |> Enum.reduce(MapSet.new(), fn {_, cands}, acc ->
          Enum.reduce(cands, acc, &MapSet.put(&2, &1))
        end)
        |> MapSet.size()

      total_need <= union_size
    else
      false
    end
  end

  defp demand_graph(demands) do
    adj =
      demands
      |> Enum.with_index()
      |> Map.new(fn {{_count, cands}, idx} -> {idx, cands} end)

    slots =
      demands
      |> Enum.with_index()
      |> Enum.flat_map(fn
        {{0, _cands}, _idx} -> []
        {{count, _cands}, idx} -> Enum.map(1..count, &{idx, &1})
      end)

    {adj, slots}
  end

  defp solve_unit_bipartite(demands) do
    {adj, slots} = demand_graph(demands)

    result =
      Enum.reduce_while(slots, {:ok, %{}}, fn slot, {:ok, match_by_cand} ->
        case augment_unit(slot, adj, match_by_cand, %{}) do
          {:found, updated} -> {:cont, {:ok, updated}}
          {:not_found, _visited} -> {:halt, :error}
        end
      end)

    case result do
      {:ok, match_by_cand} -> {:ok, extract_unit_assignments(demands, match_by_cand)}
      :error -> :error
    end
  end

  defp augment_unit({idx, _} = slot, adj, match_by_cand, visited) do
    cands = Map.fetch!(adj, idx)

    Enum.reduce_while(cands, {:not_found, visited}, fn cand, {:not_found, vis} ->
      try_augment_unit_cand(slot, cand, adj, match_by_cand, vis)
    end)
  end

  defp try_augment_unit_cand(slot, cand, adj, match_by_cand, vis) do
    if Map.has_key?(vis, cand) do
      {:cont, {:not_found, vis}}
    else
      vis1 = Map.put(vis, cand, true)
      assign_or_recurse_unit(slot, cand, adj, match_by_cand, vis1)
    end
  end

  defp assign_or_recurse_unit(slot, cand, adj, match_by_cand, vis) do
    case Map.get(match_by_cand, cand) do
      nil ->
        {:halt, {:found, Map.put(match_by_cand, cand, slot)}}

      other_slot ->
        case augment_unit(other_slot, adj, match_by_cand, vis) do
          {:found, updated} -> {:halt, {:found, Map.put(updated, cand, slot)}}
          {:not_found, vis2} -> {:cont, {:not_found, vis2}}
        end
    end
  end

  defp extract_unit_assignments(demands, match_by_cand) do
    by_idx =
      Enum.reduce(match_by_cand, %{}, fn {cand, {idx, _}}, acc ->
        Map.update(acc, idx, MapSet.new([cand]), &MapSet.put(&1, cand))
      end)

    demands
    |> Enum.with_index()
    |> Enum.map(fn {{_count, cands}, idx} ->
      chosen = Map.get(by_idx, idx, MapSet.new())
      Enum.filter(cands, &MapSet.member?(chosen, &1))
    end)
  end

  # --- Min-weight bipartite matching for combined tap_objects and crew ---

  defp solve_min_weight_tap_and_crew(demands, crew_powers, min_crew_power) do
    {adj, slots} = demand_graph(demands)

    result =
      Enum.reduce_while(slots, {:ok, %{}}, fn slot, {:ok, match_by_cand} ->
        case augment_min_weight_unit(slot, adj, match_by_cand, crew_powers) do
          {:ok, updated} -> {:cont, {:ok, updated}}
          :error -> {:halt, :error}
        end
      end)

    with {:ok, match_by_cand} <- result,
         used_oids = MapSet.new(Map.keys(match_by_cand)),
         {:ok, crew_oids} <- pick_crew_oids(crew_powers, used_oids, min_crew_power) do
      {:ok, extract_unit_assignments(demands, match_by_cand), crew_oids}
    else
      _ -> :error
    end
  end

  # Transversal-matroid property: all internal edges have weight 0 and every
  # unmatched candidate `c` has sink weight `max(power(c), 0)`. One BFS from
  # `start_slot` finds every reachable unmatched candidate; augmenting to the
  # lowest-weight reachable unmatched candidate preserves minimum total weight.
  defp augment_min_weight_unit(start_slot, adj, match_by_cand, crew_powers) do
    queue = :queue.in(start_slot, :queue.new())
    bfs_state = %{parent: %{}, visited_cands: MapSet.new(), best: nil}

    case bfs_min_weight(queue, adj, match_by_cand, crew_powers, bfs_state) do
      nil ->
        :error

      {_weight, best_cand, parent} ->
        {:ok, apply_parent_augmentation(best_cand, parent, match_by_cand)}
    end
  end

  defp bfs_min_weight(queue, adj, match_by_cand, crew_powers, bfs_state) do
    case :queue.out(queue) do
      {:empty, _} ->
        bfs_state.best

      {{:value, {idx, _} = slot}, rest_q} ->
        cands = Map.fetch!(adj, idx)

        {next_q, next_state} =
          Enum.reduce(cands, {rest_q, bfs_state}, fn cand, {q, st} ->
            visit_min_weight_cand(slot, cand, match_by_cand, crew_powers, q, st)
          end)

        bfs_min_weight(next_q, adj, match_by_cand, crew_powers, next_state)
    end
  end

  defp visit_min_weight_cand(slot, cand, match_by_cand, crew_powers, q, st) do
    if MapSet.member?(st.visited_cands, cand) do
      {q, st}
    else
      parent = Map.put(st.parent, cand, slot)
      st1 = %{st | parent: parent, visited_cands: MapSet.put(st.visited_cands, cand)}
      advance_min_weight_cand(cand, match_by_cand, crew_powers, q, st1)
    end
  end

  defp advance_min_weight_cand(cand, match_by_cand, crew_powers, q, st) do
    case Map.get(match_by_cand, cand) do
      nil ->
        weight = max(Map.get(crew_powers, cand, 0), 0)
        {q, %{st | best: pick_lighter_candidate(st.best, {weight, cand, st.parent})}}

      next_slot ->
        {:queue.in(next_slot, q), st}
    end
  end

  defp pick_lighter_candidate(nil, candidate), do: candidate
  defp pick_lighter_candidate({best_w, _, _}, {w, _, _} = cand) when w < best_w, do: cand
  defp pick_lighter_candidate(existing, _cand), do: existing

  defp apply_parent_augmentation(cand, parent, match_by_cand) do
    slot = Map.fetch!(parent, cand)

    prev_cand =
      Enum.find_value(match_by_cand, fn
        {c, ^slot} -> c
        _ -> nil
      end)

    updated = Map.put(match_by_cand, cand, slot)

    case prev_cand do
      nil -> updated
      c -> apply_parent_augmentation(c, parent, updated)
    end
  end

  # Exclude non-positive power creatures (cannot increase total toward a positive
  # `min_crew_power`) and greedily pick highest-power creatures first for a minimal witness.
  defp pick_crew_oids(crew_powers, excluded_oids, min_crew_power) do
    {chosen, sum} =
      crew_powers
      |> Enum.reject(fn {oid, p} -> MapSet.member?(excluded_oids, oid) or p <= 0 end)
      |> Enum.sort_by(fn {oid, p} -> {-p, oid} end)
      |> Enum.reduce_while({[], 0}, fn {oid, p}, {acc, total} ->
        next_acc = [oid | acc]
        next_total = total + p

        if next_total >= min_crew_power,
          do: {:halt, {next_acc, next_total}},
          else: {:cont, {next_acc, next_total}}
      end)

    if sum >= min_crew_power and chosen != [], do: {:ok, Enum.reverse(chosen)}, else: :error
  end
end
