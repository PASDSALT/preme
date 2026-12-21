defmodule Preme.Layers.DependencySolverTest do
  use ExUnit.Case, async: true
  alias Preme.Layers.DependencySolver

  test "all 4,096 loop-free directed graphs on four labeled effects" do
    nodes = [1, 2, 3, 4]
    edges = for i <- nodes, j <- nodes, i != j, do: {i, j}
    indexed = Enum.with_index(edges)

    for mask <- 0..4095 do
      graph =
        for {{i, j}, bit} <- indexed, Bitwise.band(mask, Bitwise.bsl(1, bit)) != 0, reduce: %{} do
          acc -> Map.update(acc, i, [j], &[j | &1])
        end

      # Independent reference. Each reachable vertex must have a path back.
      # A simple path in this graph takes at most three edges.
      reach =
        Map.new(nodes, fn node ->
          reachable =
            Enum.reduce(1..3, [node], fn _, seen ->
              Enum.uniq(seen ++ Enum.flat_map(seen, &Map.get(graph, &1, [])))
            end)

          {node, reachable}
        end)

      expected =
        for node <- nodes,
            Enum.all?(reach[node], &(node in reach[&1])),
            into: MapSet.new(),
            do: node

      assert DependencySolver.sink_scc_keys(nodes, graph) == expected, inspect(graph)
    end
  end
end
