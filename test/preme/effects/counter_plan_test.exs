defmodule Preme.Effects.CounterPlanTest do
  use ExUnit.Case, async: true
  alias Preme.Division
  alias Preme.Effects.CounterPlan

  test "doubling and proliferating use exactly the kinds present before the batch" do
    for a <- 0..4, b <- 0..4, c <- 0..4 do
      counts = %{"z" => c, "a" => a, "m" => b}
      kinds = Enum.filter(["a", "m", "z"], &(counts[&1] != 0))
      assert CounterPlan.kinds(counts) == kinds
      assert CounterPlan.existing(counts, :each) == Enum.map(kinds, &{&1, counts[&1]})

      for kind <- ["a", "m", "z", "missing"] do
        expected = if kind in kinds, do: [{kind, counts[kind]}], else: []
        assert CounterPlan.existing(counts, kind) == expected
      end
    end
  end

  test "missing and negative amounts never cancel a positive entry of the same kind" do
    values = [:no_information, {:ok, -2}, {:ok, 0}, {:ok, 1}, {:ok, 3}]

    for a <- values, b <- values, c <- values do
      pairs = [{"x", a}, {"y", b}, {"x", c}]
      units = for {kind, {:ok, n}} <- pairs, n > 0, _ <- 1..n, do: kind
      assert CounterPlan.entering(pairs) == Enum.frequencies(units)
    end
  end

  test "divisions respect tagged identity and surviving order" do
    shares = %{{:player, 1} => 2, {:object, 1} => 3, {:object, 2} => 1}

    assert Division.remaining([object: 2, object: 3, object: 1], shares) ==
             [{{:object, 2}, 1}, {{:object, 1}, 3}]
  end
end
