defmodule Preme.Effects.DamagePlanTest do
  use ExUnit.Case, async: true
  alias Preme.Effects.DamagePlan

  test "divided hits keep only the original shares of surviving references" do
    targets = [{:object, 1}, {:player, 1}, {:object, 2}]

    for a <- [nil, -1, 0, 1, 2, 1.5],
        b <- 0..3,
        c <- 0..3,
        x <- [true, false],
        y <- [true, false],
        z <- [true, false] do
      shares = Map.new(Enum.zip(targets, [a, b, c]))
      live = for {ref, true} <- Enum.zip(targets, [x, y, z]), do: ref

      expected =
        for {ref, n} <- Enum.zip(targets, [a, b, c]), ref in live, n in [1, 2, 3], do: {9, ref, n}

      assert DamagePlan.divided(9, live, shares) == expected
    end
  end

  test "each source retains its identity and hits players before objects" do
    refs = [object: 5, player: :a, player: :b, object: 3, player: :a]

    assert DamagePlan.uniform([2, 1], refs, [:c, :b, :a], 3) == [
             {2, {:player, :b}, 3},
             {2, {:player, :a}, 3},
             {2, {:object, 5}, 3},
             {2, {:object, 3}, 3},
             {1, {:player, :b}, 3},
             {1, {:player, :a}, 3},
             {1, {:object, 5}, 3},
             {1, {:object, 3}, 3}
           ]

    assert DamagePlan.uniform([], refs, [:a], 2) == []
  end

  test "fights emit positive hits, with a single double hit for self-fight" do
    for a <- -2..5, b <- -2..5 do
      hits = DamagePlan.fight({1, a}, {2, b})

      assert Enum.all?(hits, fn {source, {:object, target}, amount} ->
               amount > 0 and source + target == 3 and source != target
             end)

      assert Enum.map(hits, &elem(&1, 2)) == Enum.filter([a, b], &(&1 > 0))
      self_hits = if a > 0, do: [{1, {:object, 1}, 2 * a}], else: []
      assert DamagePlan.fight({1, a}, {1, a}) == self_hits
    end

    assert DamagePlan.fight({1, nil}, {2, 3}) == [{2, {:object, 1}, 3}]
  end
end
