defmodule Preme.Stack.RollbackPlanTest do
  use ExUnit.Case, async: true
  alias Preme.Stack.RollbackPlan

  defp subsets([]), do: [[]]
  defp subsets([h | t]), do: for(rest <- subsets(t), prefix <- [[], [h]], do: prefix ++ rest)
  defp entry(i), do: %{object_id: i, undo_diff: %{}}

  test "retaining actions also keeps exactly their transitive prerequisites" do
    ids = [0, 1, 2, 3]
    indexed = Enum.with_index(Enum.map(ids, &entry/1))
    edges = for consumer <- ids, producer <- ids, producer < consumer, do: {consumer, producer}

    for dependencies <- subsets(edges), requested <- subsets(ids) do
      valid = fn _, remaining ->
        Enum.all?(dependencies, fn {child, parent} ->
          child not in remaining or parent in remaining
        end)
      end

      expected =
        for id <- requested,
            required <- ancestors(id, dependencies),
            into: MapSet.new(),
            do: required

      assert RollbackPlan.retained(indexed, requested, nil, valid) == expected
    end
  end

  defp ancestors(id, dependencies) do
    [
      id
      | Enum.flat_map(
          for({^id, parent} <- dependencies, do: parent),
          &ancestors(&1, dependencies)
        )
    ]
  end

  test "retry the complete interrupted group once its intervening child can be removed" do
    indexed =
      Enum.with_index([
        Map.put(entry(1), :prefix_of, 9),
        entry(2),
        Map.put(entry(1), :prefix_of, 9),
        entry(3),
        Map.put(entry(1), :group, 9)
      ])

    # Both children need the parent's prefix. They can themselves be undone.
    valid = fn _, remaining ->
      assert 0 in remaining == 2 in remaining
      assert 0 in remaining == 4 in remaining
      0 in remaining or (1 not in remaining and 3 not in remaining)
    end

    assert RollbackPlan.retained(indexed, [], nil, valid) == MapSet.new()
    assert RollbackPlan.retained(indexed, [2], nil, valid) == MapSet.new([0, 1, 2, 4])
    assert RollbackPlan.retained(indexed, [1], nil, valid) == MapSet.new([0, 2, 4])
  end

  test "a saved snapshot excludes its suffix, but cannot remove an earlier entry without undo data" do
    indexed =
      Enum.with_index([%{object_id: 0}, %{object_id: 1, reversible?: false}, %{object_id: 2}])

    never = fn _, _ -> flunk("no reversible entry in the snapshot") end
    assert RollbackPlan.retained(indexed, [], 1, never) == MapSet.new([0, 1])
    assert RollbackPlan.retained(indexed, [], nil, never) == MapSet.new([0, 1, 2])
  end
end
