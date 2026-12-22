defmodule Preme.Combat.BlockRequirementsTest do
  use ExUnit.Case, async: true
  alias Preme.Combat.BlockRequirements

  test "menace sets the same minimum for declaration and mandatory blocks" do
    for menace <- [true, false], limit <- [true, false], available <- 0..2 do
      keywords = MapSet.new(if menace, do: [:menace], else: [])
      minimum = BlockRequirements.minimum(keywords)
      ids = Enum.take([1, 2], available)

      group = %{
        aid: 3,
        eligible: MapSet.new(ids),
        max_one?: limit,
        min_needed: minimum,
        weight: 1
      }

      caps = Map.new(ids, &{&1, 1})
      can_block = if menace, do: available == 2 and not limit, else: available > 0
      assert BlockRequirements.satisfied?([group], caps, %{}) == not can_block

      for count <- 0..2 do
        assert BlockRequirements.valid_count?(keywords, count) == (not menace or count != 1)
      end
    end
  end

  test "all two-by-two eligibility graphs, blocker capacities, menace, and weights" do
    subsets = [[], [1], [2], [1, 2]]

    requirements =
      for eligible <- subsets, min <- 1..2, weight <- 1..2 do
        %{eligible: MapSet.new(eligible), min_needed: min, weight: weight}
      end

    for a <- requirements,
        b <- requirements,
        x <- [0, 1, 2, :infinity],
        y <- [0, 1, 2, :infinity] do
      reqs = [Map.put(a, :aid, 3), Map.put(b, :aid, 4)]
      caps = %{1 => x, 2 => y}
      # Independent enumeration includes unnecessary blocks. The optimized
      # solver considers minimal sets and collapses interchangeable blockers.
      declarations =
        for left <- subsets,
            right <- subsets,
            legal?(left, a),
            legal?(right, b),
            Enum.all?(caps, fn {id, cap} ->
              cap == :infinity or Enum.count([left, right], &(id in &1)) <= cap
            end) do
          score = if(left == [], do: 0, else: a.weight) + if right == [], do: 0, else: b.weight
          {%{3 => length(left), 4 => length(right)}, score}
        end

      best = declarations |> Enum.map(&elem(&1, 1)) |> Enum.max()

      for {counts, score} <- declarations do
        assert BlockRequirements.satisfied?(reqs, caps, counts) == (score == best)
      end
    end
  end

  test "identical blockers retain enough representatives to satisfy two menace requirements" do
    reqs = for id <- [5, 6], do: %{aid: id, weight: 1, min_needed: 2, eligible: MapSet.new(1..4)}
    refute BlockRequirements.satisfied?(reqs, Map.new(1..4, &{&1, 1}), %{5 => 2})
    assert BlockRequirements.satisfied?(reqs, Map.new(1..3, &{&1, 1}), %{5 => 2})
  end

  defp legal?([], _), do: true

  defp legal?(ids, req),
    do: length(ids) >= req.min_needed and Enum.all?(ids, &(&1 in req.eligible))
end
