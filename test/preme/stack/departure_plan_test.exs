defmodule Preme.Stack.DeparturePlanTest do
  use ExUnit.Case, async: true
  alias Preme.Stack.DeparturePlan

  test "the first assignment and single-object offers agree with every complete payment" do
    pools = [[], [1], [2], [3], [1, 2], [1, 3], [2, 3], [1, 2, 3]]

    for a <- pools, b <- pools, c <- pools do
      solutions = for x <- a, y <- b, z <- c, x != y, x != z, y != z, do: x
      rest = [{1, b}, {1, c}]
      assert DeparturePlan.viable(a, rest) == Enum.uniq(solutions)

      case DeparturePlan.answer({1, a}, rest) do
        :error -> assert solutions == []
        {:ok, [x]} -> assert x in solutions
      end
    end
  end

  test "only battlefield departures compete here" do
    leaves = [{:return_to_hand, :any, 2}, {:sacrifice, :other, 1}, {:exile_permanent, :self, 1}]

    costs =
      [{:tap_objects, :any, 1} | leaves] ++
        [{:discard, :any, 1}, {:exile_from_graveyard, :any, 1}, {:return_unblocked_attacker, 1}]

    assert DeparturePlan.requirements(costs) == leaves ++ [{:return_unblocked_attacker, :any, 1}]
    assert DeparturePlan.answer({2, [1, 2, 3]}, [{1, [1]}]) == {:ok, [2, 3]}
  end
end
