defmodule Preme.Stack.HandPlanTest do
  use ExUnit.Case, async: true
  alias Preme.Stack.HandPlan

  test "only noninteractive random demands return to the unpaid suffix" do
    discard = {:discard, :card, 1}
    reveal = {:reveal_from_hand, :card, 1}
    random = {:discard_random, :card, 1}

    assert HandPlan.remaining([reveal], [discard, random, reveal, random]) == [
             reveal,
             random,
             random
           ]

    assert HandPlan.remaining([], [discard, random]) == [random]
  end

  test "an answer extends to two discards and a reveal over every three-card pool" do
    pools = [[], [1], [2], [3], [1, 2], [1, 3], [2, 3], [1, 2, 3]]

    for a <- pools, b <- pools, c <- pools, route <- [:spell, :activation] do
      solutions =
        for x <- a, y <- b, z <- c, x != y, route == :activation or z not in [x, y], do: {x, y, z}

      discard = {:discard, 1, a}
      random = {:discard, 1, b}
      reveal = {:reveal_from_hand, 1, c}
      assert HandPlan.feasible?(route, [discard, random, reveal]) == (solutions != [])

      for {first, rest, pos} <- [{discard, [reveal, random], 0}, {reveal, [discard, random], 2}] do
        case HandPlan.answer(route, first, rest) do
          :error -> assert solutions == []
          {:ok, [id]} -> assert Enum.any?(solutions, &(elem(&1, pos) == id))
        end
      end
    end
  end

  test "a single reveal requires distinct cards even when consecutive reveals can reuse them" do
    reveal = {:reveal_from_hand, 1, [1]}
    assert HandPlan.feasible?(:activation, [reveal, reveal])
    refute HandPlan.feasible?(:spell, [reveal, reveal])
    refute HandPlan.feasible?(:activation, [{:reveal_from_hand, 2, [1, 1]}])
  end
end
