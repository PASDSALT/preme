defmodule Preme.Combat.BlockCompanyTest do
  use ExUnit.Case, async: true
  alias Preme.Combat.BlockRequirements

  test "all pair graphs, company flags and one-block limits with two demands and optional menace" do
    subsets = [[], [1], [2], [1, 2]]

    for x <- subsets,
        y <- subsets,
        z <- subsets,
        restricted <- subsets,
        limits <- subsets,
        capacity <- [1, 2, 3, :infinity] do
      groups =
        for {id, eligible, min, weight} <- [{3, x, 1, 1}, {4, y, 1, 2}, {5, z, 2, 0}] do
          %{
            aid: id,
            eligible: MapSet.new(eligible),
            min_needed: min,
            weight: weight,
            max_one?: (id - 2) in limits
          }
        end

      compare(groups, %{1 => capacity, 2 => 1}, MapSet.new(restricted))
    end
  end

  test "a compulsory menace attack can conflict with a single-block limit" do
    for required <- [0, 1, 2],
        restricted <- [[], [1], [1, 2]],
        cap <- [1, 2],
        limit <- [true, false] do
      groups = [
        %{aid: 3, eligible: MapSet.new([1, 2]), min_needed: 2, weight: required, max_one?: limit},
        %{aid: 4, eligible: MapSet.new([1]), min_needed: 1, weight: 1, max_one?: true}
      ]

      compare(groups, %{1 => cap, 2 => 1}, MapSet.new(restricted))
    end
  end

  # Enumerate complete declarations by blocker, independently of the
  # production search over minimal sets for each attacker.
  defp compare(groups, caps, restricted) do
    choices = fn id ->
      groups
      |> Enum.filter(&(id in &1.eligible))
      |> Enum.map(& &1.aid)
      |> Enum.reduce([[]], fn aid, acc -> acc ++ Enum.map(acc, &[aid | &1]) end)
      |> Enum.filter(&(caps[id] == :infinity or length(&1) <= caps[id]))
    end

    first = choices.(1)
    second = choices.(2)

    legal =
      for a <- first,
          b <- second,
          not (a != [] and b == [] and 1 in restricted),
          not (b != [] and a == [] and 2 in restricted),
          counts = Enum.frequencies(a ++ b),
          Enum.all?(groups, fn g ->
            n = Map.get(counts, g.aid, 0)
            (n == 0 or n >= g.min_needed) and (n <= 1 or not g.max_one?)
          end) do
        score =
          for g <- groups, g.aid in a or g.aid in b, reduce: 0 do
            sum -> sum + g.weight
          end

        {counts, score}
      end

    best = legal |> Enum.map(&elem(&1, 1)) |> Enum.max()

    for {counts, score} <- Enum.uniq(legal) do
      assert BlockRequirements.satisfied?(groups, caps, counts, restricted) == (score == best),
             inspect({groups, caps, counts, restricted, score, best})
    end
  end
end
