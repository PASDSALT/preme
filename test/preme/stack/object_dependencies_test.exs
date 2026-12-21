defmodule Preme.Stack.ObjectDependenciesTest do
  use ExUnit.Case, async: true
  alias Preme.Stack.ObjectDependencies

  # Compare one producer at index 1 with an independent model of which
  # resources the retained steps require. Index 0 predates the producer.
  @empty %{introduced: [], taps: [], counters: []}
  defp subsets([]), do: [[]]
  defp subsets([h | t]), do: for(rest <- subsets(t), prefix <- [[], [h]], do: prefix ++ rest)

  defp use_facts(source, taps, counters) do
    %{source: source, tapped: MapSet.new(taps), removed: MapSet.new(counters)}
  end

  test "a missing ID can be restored only before reversing its producer" do
    for status <- [
          :present,
          :missing,
          {:restored_by, 0},
          {:restored_by, 1},
          {:restored_by, 2},
          {:restored_by, 3}
        ],
        kept <- subsets([0, 2, 3]) do
      # Replay the reversed suffix in undo order.
      available =
        Enum.reduce([3, 2] -- kept, status == :present, fn i, exists ->
          exists or status == {:restored_by, i}
        end)

      changes = %{@empty | introduced: [{10, :present}, {11, status}]}
      assert ObjectDependencies.independent?(changes, 1, [], MapSet.new(kept)) == available
    end
  end

  test "costs on another object, counter kinds and order constrain only the affected changes" do
    uses = [
      {use_facts(10, [], []), [:object]},
      {use_facts(11, [10], []), [:object, :untap]},
      {use_facts(11, [], [{10, "a"}]), [:object, :a]},
      {use_facts(11, [], [{10, "b"}]), [:object, :b]},
      {use_facts(11, [11], [{11, "a"}]), []}
    ]

    for produced <- subsets([:object, :untap, :a, :b]),
        {u, a} <- uses,
        {v, b} <- uses,
        kept <- subsets([0, 2, 3]) do
      changes = %{
        introduced: if(:object in produced, do: [{10, :present}], else: []),
        taps: [{10, false, true}] ++ if(:untap in produced, do: [{10, true, false}], else: []),
        counters:
          [{10, "a", -1}, {10, "b", 0}] ++
            for(k <- [:a, :b], k in produced, do: {10, to_string(k), 1})
      }

      required = for {i, needs} <- [{2, a}, {3, b}], i in kept, n <- needs, do: n
      allowed = MapSet.disjoint?(MapSet.new(required), MapSet.new(produced))
      history = [{0, use_facts(10, [10], [{10, "a"}])}, {2, u}, {3, v}]
      assert ObjectDependencies.independent?(changes, 1, history, MapSet.new(kept)) == allowed
    end
  end
end
