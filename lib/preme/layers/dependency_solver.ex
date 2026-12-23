defmodule Preme.Layers.DependencySolver do
  @moduledoc """
  CR 613.8a–c dependency-graph sink-SCC solver and dependency-free fast-path
  classifier for `Preme.Layers.Dependency`.

  Dependency edges are oriented `a -> b` when effect `a` depends on effect `b`.
  `sink_scc_keys/2` runs Kosaraju's algorithm to return the union of all sink strongly
  connected components (SCCs with no outgoing dependency edges outside the component).
  Both independent effects (singleton sink SCCs) and minimal dependency loops (cyclic
  sink SCCs) are returned together so the caller can break ties in CR 613.7 timestamp
  order (CR 613.8b).
  """

  @doc """
  Returns `true` when `effects` for `layer` can be applied directly in CR 613.7 timestamp
  order without running CR 613.8 pairwise dependency simulation.

  Returns `true` for:

    * empty or singleton effect lists in any layer;
    * `:layer7c` groups with no effect `:condition`, no power/toughness `:stat_cmp`
      filter predicates, and no `{:layer7c, {:modify_pt_scaled, _, _}}` modifications;
    * `:layer6` groups with no effect `:condition`, no `:keyword` filter predicates, and
      only keyword- or protection-granting `:layer6` modifications (`:grant_keyword`,
      `:grant_protection`, `:grant_protection_chosen_color`).

  Returns `false` for all other layers and groups.
  """
  @spec dependency_free_group?(atom(), [map()]) :: boolean()
  def dependency_free_group?(_layer, []), do: true
  def dependency_free_group?(_layer, [_single]), do: true

  def dependency_free_group?(:layer7c, effects) do
    not any_condition?(effects) and
      not any_pt_filter?(effects) and
      not any_scaled_pt_mod?(effects)
  end

  def dependency_free_group?(:layer6, effects) do
    not any_condition?(effects) and
      not any_keyword_filter?(effects) and
      Enum.all?(effects, fn eff ->
        eff.modifications
        |> Enum.filter(&(elem(&1, 0) == :layer6))
        |> Enum.all?(fn
          {:layer6, {:grant_keyword, _}} -> true
          {:layer6, {:grant_protection, _, _}} -> true
          {:layer6, {:grant_protection_chosen_color, _}} -> true
          _ -> false
        end)
      end)
  end

  def dependency_free_group?(_layer, _effects), do: false

  @doc """
  Computes the union of all sink strongly connected components of the directed graph
  `(nodes, deps)` using Kosaraju's two-pass DFS.

  `deps` maps each node key `u` to the list of node keys `u` depends on (`u -> v`).
  A component is a sink SCC when every outgoing edge from its members stays within the
  component.
  """
  @spec sink_scc_keys([term()], %{optional(term()) => [term()]}) :: MapSet.t(term())
  def sink_scc_keys(nodes, deps) do
    {order, _visited} =
      Enum.reduce(nodes, {[], MapSet.new()}, fn node, {acc_ord, acc_vis} ->
        if MapSet.member?(acc_vis, node) do
          {acc_ord, acc_vis}
        else
          dfs_finish(node, deps, acc_vis, acc_ord)
        end
      end)

    rev_deps = reverse_graph(nodes, deps)

    {sccs, _visited2} =
      Enum.reduce(order, {[], MapSet.new()}, fn node, {acc_sccs, acc_vis} ->
        if MapSet.member?(acc_vis, node) do
          {acc_sccs, acc_vis}
        else
          {comp, next_vis} = dfs_component(node, rev_deps, acc_vis, MapSet.new())
          {[comp | acc_sccs], next_vis}
        end
      end)

    sccs
    |> Enum.filter(&sink_scc?(&1, deps))
    |> Enum.reduce(MapSet.new(), &MapSet.union/2)
  end

  defp any_condition?(effects), do: Enum.any?(effects, &(Map.get(&1, :condition) != nil))

  defp any_pt_filter?(effects) do
    Enum.any?(
      effects,
      &filter_any?(Map.get(&1, :filter), fn
        {:stat_cmp, stat, _, _} when stat in [:power, :toughness] -> true
        _ -> false
      end)
    )
  end

  defp any_scaled_pt_mod?(effects) do
    Enum.any?(effects, fn eff ->
      Enum.any?(
        Map.get(eff, :modifications, []),
        &match?({:layer7c, {:modify_pt_scaled, _, _}}, &1)
      )
    end)
  end

  defp any_keyword_filter?(effects) do
    Enum.any?(
      effects,
      &filter_any?(Map.get(&1, :filter), fn
        {:keyword, _} -> true
        _ -> false
      end)
    )
  end

  defp filter_any?({op, fs}, pred_fn) when op in [:and, :or] and is_list(fs) do
    not List.improper?(fs) and Enum.any?(fs, &filter_any?(&1, pred_fn))
  end

  defp filter_any?({:not, f}, pred_fn), do: filter_any?(f, pred_fn)
  defp filter_any?(node, pred_fn), do: pred_fn.(node)

  defp dfs_finish(node, deps, visited, order) do
    visited = MapSet.put(visited, node)

    {next_order, next_visited} =
      Enum.reduce(Map.get(deps, node, []), {order, visited}, fn nxt, {ord, vis} ->
        if MapSet.member?(vis, nxt), do: {ord, vis}, else: dfs_finish(nxt, deps, vis, ord)
      end)

    {[node | next_order], next_visited}
  end

  defp dfs_component(node, rev_deps, visited, comp) do
    visited = MapSet.put(visited, node)
    comp = MapSet.put(comp, node)

    Enum.reduce(Map.get(rev_deps, node, []), {comp, visited}, fn nxt, {c, vis} ->
      if MapSet.member?(vis, nxt), do: {c, vis}, else: dfs_component(nxt, rev_deps, vis, c)
    end)
  end

  defp reverse_graph(nodes, deps) do
    init = Map.new(nodes, &{&1, []})

    Enum.reduce(deps, init, fn {u, targets}, acc ->
      Enum.reduce(targets, acc, fn v, inner ->
        Map.update(inner, v, [u], &[u | &1])
      end)
    end)
  end

  defp sink_scc?(comp, deps) do
    Enum.all?(comp, fn u ->
      Enum.all?(Map.get(deps, u, []), &MapSet.member?(comp, &1))
    end)
  end
end
