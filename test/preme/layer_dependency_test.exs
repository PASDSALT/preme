defmodule Preme.Layers.DependencyTest do
  use ExUnit.Case, async: true

  alias Preme.Layers.Dependency

  defp effect(key, timestamp, depends_on) do
    %{
      key: key,
      timestamp: timestamp,
      source_object_id: nil,
      ability_index: 0,
      depends_on: depends_on
    }
  end

  defp evaluator do
    %{
      apply: fn eff, working, started ->
        {working ++ [eff.key], Map.put(started, eff.key, working)}
      end,
      snapshot: fn working, started, eff ->
        # Only real applications may change which effects have started.
        refute Map.has_key?(started, eff.key)
        eff.depends_on in working
      end
    }
  end

  test "simulation orders a dependency chain without committing hypothetical effects" do
    effects = [effect(:a, 1, :b), effect(:b, 2, :c), effect(:c, 3, nil)]

    assert {[:c, :b, :a], %{a: [:c, :b], b: [:c], c: []}} ==
             Dependency.apply_group(evaluator(), :layer4, effects, [], %{})
  end

  test "a cycle competes with independent effects by timestamp" do
    effects = [effect(:a, 3, :b), effect(:b, 1, :a), effect(:c, 2, nil)]
    assert %{key: :b} = Dependency.next(evaluator(), :layer4, effects, [], %{})
    assert {[:b, :c, :a], _} = Dependency.apply_group(evaluator(), :layer4, effects, [], %{})
  end

  test "dependency-free groups preserve ties and bypass simulation" do
    eval = %{evaluator() | snapshot: fn _, _, _ -> flunk("unexpected simulation") end}
    effects = [effect(:b, 2, nil), effect(:a, 2, nil), effect(:c, 1, nil)]
    assert {[:c, :b, :a], _} = Dependency.apply_group(eval, :layer7c, effects, [], %{})
  end
end
