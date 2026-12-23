defmodule Preme.PaymentPlanner.Flow do
  @moduledoc """
  Pure integer-capacitated directed flow network for `Preme.PaymentPlanner.D1Solver`.

  Provides two exact polynomial-time algorithms over the same residual graph:

    * `max_flow/4` — Edmonds-Karp (BFS shortest augmenting paths) for exact
      feasibility (Max-Flow Min-Cut and Integrality theorems).
    * `min_cost_max_flow/4` — Successive Shortest Augmenting Path (SSAP) with
      Johnson vertex potentials and Dijkstra for globally minimum-cost integral
      payments (initial forward edge costs are non-negative, so `π = 0` is
      immediately feasible).

  ## Edge-pairing invariant

  `add_edge/6` allocates edges in consecutive pairs: even `edge_id`s are
  original forward edges and `id + 1` is the paired residual reverse edge with
  capacity `0` and negated cost. `positive_forward_edges/1` relies on this
  parity invariant to filter forward edges in deterministic insertion order.
  """

  @typedoc "Arbitrary Erlang term identifying a vertex in the flow network."
  @type node_id :: term()

  @typedoc "Sequential edge identifier; even IDs are forward edges, odd IDs are reverse edges."
  @type edge_id :: non_neg_integer()

  @typedoc "Directed edge record stored in the residual graph."
  @type edge :: %{
          id: edge_id(),
          from: node_id(),
          to: node_id(),
          cap: non_neg_integer(),
          flow: integer(),
          cost: integer(),
          rev: edge_id(),
          meta: term()
        }

  @typedoc "Residual flow network with adjacency lists, edge table, and next edge ID."
  @type t :: %__MODULE__{
          adj: %{optional(node_id()) => [edge_id()]},
          edges: %{optional(edge_id()) => edge()},
          next_id: edge_id()
        }

  defstruct adj: %{}, edges: %{}, next_id: 0

  @doc "Creates an empty directed flow network."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Adds a directed edge `from -> to` with integer capacity `cap >= 0`,
  non-negative integer unit cost `cost >= 0`, and optional metadata `meta`,
  together with its residual reverse edge. Zero-capacity edges are skipped.
  """
  @spec add_edge(t(), node_id(), node_id(), non_neg_integer(), non_neg_integer(), term()) :: t()
  def add_edge(%__MODULE__{} = graph, from, to, cap, cost \\ 0, meta \\ nil)
      when is_integer(cap) and cap >= 0 and is_integer(cost) and cost >= 0 do
    if cap == 0 do
      graph
    else
      fwd_id = graph.next_id
      rev_id = fwd_id + 1

      fwd = %{
        id: fwd_id,
        from: from,
        to: to,
        cap: cap,
        flow: 0,
        cost: cost,
        rev: rev_id,
        meta: meta
      }

      rev = %{
        id: rev_id,
        from: to,
        to: from,
        cap: 0,
        flow: 0,
        cost: -cost,
        rev: fwd_id,
        meta: nil
      }

      edges =
        graph.edges
        |> Map.put(fwd_id, fwd)
        |> Map.put(rev_id, rev)

      adj =
        graph.adj
        |> Map.update(from, [fwd_id], &[fwd_id | &1])
        |> Map.update(to, [rev_id], &[rev_id | &1])

      %{graph | adj: adj, edges: edges, next_id: rev_id + 1}
    end
  end

  @doc """
  Computes an exact integral maximum flow from `source` to `sink` using
  Edmonds-Karp, stopping early once `limit` units of flow are reached.
  """
  @spec max_flow(t(), node_id(), node_id(), non_neg_integer() | :infinity) ::
          {non_neg_integer(), t()}
  def max_flow(%__MODULE__{} = graph, source, sink, limit \\ :infinity) do
    do_max_flow(graph, source, sink, limit, 0)
  end

  @doc """
  Computes a globally minimum-cost integral flow of value `target_flow` from
  `source` to `sink` using SSAP with Johnson potentials and Dijkstra.

  Returns `{:ok, target_flow, final_graph}` when `target_flow` is reached, or
  `{:infeasible, max_reached, final_graph}` otherwise.
  """
  @spec min_cost_max_flow(t(), node_id(), node_id(), non_neg_integer()) ::
          {:ok, non_neg_integer(), t()} | {:infeasible, non_neg_integer(), t()}
  def min_cost_max_flow(%__MODULE__{} = graph, _source, _sink, 0), do: {:ok, 0, graph}

  def min_cost_max_flow(%__MODULE__{} = graph, source, sink, target_flow)
      when is_integer(target_flow) and target_flow > 0 do
    do_ssap(graph, source, sink, target_flow, 0, %{})
  end

  @doc """
  Returns all original forward edges (inserted via `add_edge/6`) carrying
  positive flow, sorted by ascending `id` (insertion order).
  """
  @spec positive_forward_edges(t()) :: [edge()]
  def positive_forward_edges(%__MODULE__{edges: edges}) do
    edges
    |> Enum.flat_map(fn
      {id, %{flow: flow} = edge} when rem(id, 2) == 0 and flow > 0 -> [edge]
      _ -> []
    end)
    |> Enum.sort_by(& &1.id)
  end

  # --- Edmonds-Karp ---

  defp do_max_flow(graph, _source, _sink, limit, acc) when limit != :infinity and acc >= limit do
    {acc, graph}
  end

  defp do_max_flow(graph, source, sink, limit, acc) do
    case bfs_augmenting_path(graph, source, sink) do
      {:ok, parent_edge} ->
        rem_cap = if limit == :infinity, do: :infinity, else: limit - acc
        delta = path_bottleneck(graph, parent_edge, source, sink, rem_cap)
        next_graph = augment_path(graph, parent_edge, source, sink, delta)
        do_max_flow(next_graph, source, sink, limit, acc + delta)

      :none ->
        {acc, graph}
    end
  end

  defp bfs_augmenting_path(graph, source, sink) do
    queue = :queue.in(source, :queue.new())
    visited = MapSet.new([source])
    bfs_loop(graph, sink, queue, visited, %{})
  end

  defp bfs_loop(graph, sink, queue, visited, parent_edge) do
    case :queue.out(queue) do
      {:empty, _} ->
        :none

      {{:value, u}, rest_q} ->
        # Adjacency lists prepend on insert; reverse to preserve deterministic edge order.
        adj_ids = graph.adj |> Map.get(u, []) |> Enum.reverse()
        expand_bfs_neighbors(graph, sink, adj_ids, rest_q, visited, parent_edge)
    end
  end

  defp expand_bfs_neighbors(graph, sink, [], queue, visited, parent_edge) do
    bfs_loop(graph, sink, queue, visited, parent_edge)
  end

  defp expand_bfs_neighbors(graph, sink, [eid | rest], queue, visited, parent_edge) do
    edge = Map.fetch!(graph.edges, eid)
    v = edge.to

    if edge.cap - edge.flow > 0 and not MapSet.member?(visited, v) do
      next_parent = Map.put(parent_edge, v, eid)

      if v == sink do
        {:ok, next_parent}
      else
        expand_bfs_neighbors(
          graph,
          sink,
          rest,
          :queue.in(v, queue),
          MapSet.put(visited, v),
          next_parent
        )
      end
    else
      expand_bfs_neighbors(graph, sink, rest, queue, visited, parent_edge)
    end
  end

  # --- SSAP with Johnson Potentials + Dijkstra ---

  defp do_ssap(graph, _source, _sink, target_flow, acc, _potentials) when acc >= target_flow do
    {:ok, acc, graph}
  end

  defp do_ssap(graph, source, sink, target_flow, acc, potentials) do
    {dist, parent_edge} = dijkstra(graph, source, potentials)

    if Map.has_key?(dist, sink) do
      next_potentials =
        Enum.reduce(dist, potentials, fn {v, d}, pot ->
          Map.put(pot, v, Map.get(pot, v, 0) + d)
        end)

      delta = path_bottleneck(graph, parent_edge, source, sink, target_flow - acc)
      next_graph = augment_path(graph, parent_edge, source, sink, delta)
      do_ssap(next_graph, source, sink, target_flow, acc + delta, next_potentials)
    else
      {:infeasible, acc, graph}
    end
  end

  defp dijkstra(graph, source, potentials) do
    pq = :gb_sets.singleton({0, source})
    dijkstra_loop(graph, potentials, pq, %{source => 0}, %{})
  end

  defp dijkstra_loop(graph, potentials, pq, dist, parent_edge) do
    if :gb_sets.is_empty(pq) do
      {dist, parent_edge}
    else
      {{d_u, u}, rest_pq} = :gb_sets.take_smallest(pq)
      expand_dijkstra_node(graph, potentials, u, d_u, rest_pq, dist, parent_edge)
    end
  end

  defp expand_dijkstra_node(graph, potentials, u, d_u, rest_pq, dist, parent_edge) do
    # Skip stale priority-queue entries superseded by a shorter distance to `u`.
    if d_u > Map.get(dist, u) do
      dijkstra_loop(graph, potentials, rest_pq, dist, parent_edge)
    else
      p_u = Map.get(potentials, u, 0)
      adj_ids = graph.adj |> Map.get(u, []) |> Enum.reverse()

      {next_pq, next_dist, next_parent} =
        Enum.reduce(adj_ids, {rest_pq, dist, parent_edge}, fn eid, acc ->
          relax_edge(graph, potentials, eid, d_u, p_u, acc)
        end)

      dijkstra_loop(graph, potentials, next_pq, next_dist, next_parent)
    end
  end

  defp relax_edge(graph, potentials, eid, d_u, p_u, {pq, dist, parent_edge} = acc) do
    edge = Map.fetch!(graph.edges, eid)

    if edge.cap - edge.flow > 0 do
      v = edge.to
      reduced = edge.cost + p_u - Map.get(potentials, v, 0)
      cand_d = d_u + reduced

      case Map.fetch(dist, v) do
        {:ok, cur_d} when cand_d >= cur_d ->
          acc

        _ ->
          {
            :gb_sets.add({cand_d, v}, pq),
            Map.put(dist, v, cand_d),
            Map.put(parent_edge, v, eid)
          }
      end
    else
      acc
    end
  end

  # --- Path Augmentation ---

  defp path_bottleneck(graph, parent_edge, source, sink, limit) do
    do_bottleneck(graph, parent_edge, source, sink, limit)
  end

  defp do_bottleneck(_graph, _parent_edge, source, source, acc), do: acc

  defp do_bottleneck(graph, parent_edge, source, v, acc) do
    eid = Map.fetch!(parent_edge, v)
    edge = Map.fetch!(graph.edges, eid)
    res = edge.cap - edge.flow
    next_acc = if acc == :infinity, do: res, else: min(acc, res)
    do_bottleneck(graph, parent_edge, source, edge.from, next_acc)
  end

  defp augment_path(graph, parent_edge, source, sink, delta) do
    do_augment(graph, parent_edge, source, sink, delta)
  end

  defp do_augment(graph, _parent_edge, source, source, _delta), do: graph

  defp do_augment(graph, parent_edge, source, v, delta) do
    eid = Map.fetch!(parent_edge, v)
    edge = Map.fetch!(graph.edges, eid)
    rev_edge = Map.fetch!(graph.edges, edge.rev)

    edges =
      graph.edges
      |> Map.put(eid, %{edge | flow: edge.flow + delta})
      |> Map.put(edge.rev, %{rev_edge | flow: rev_edge.flow - delta})

    do_augment(%{graph | edges: edges}, parent_edge, source, edge.from, delta)
  end
end
