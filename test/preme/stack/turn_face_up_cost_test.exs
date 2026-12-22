defmodule Preme.TurnFaceUpCostTest do
  use ExUnit.Case, async: true
  alias Preme.TurnFaceUpCost

  test "only payable cost forms pass the special action boundary" do
    for kind <- [
          :sacrifice,
          :return_to_hand,
          :exile_permanent,
          :exile_from_graveyard,
          :discard,
          :reveal_from_hand
        ] do
      assert :ok = TurnFaceUpCost.check({kind, :any, 1})
    end

    assert :ok = TurnFaceUpCost.check({:mana, %{X: 1}})
    assert :ok = TurnFaceUpCost.check({:pay_life, 2})

    for unsupported <- [
          {:discard_random, :card, 1},
          {:add_counters_other, :any, "+1/+1", 1},
          {:remove_counters_among, :any, :any, 1},
          {:unknown, :any, 1}
        ] do
      assert {:error, {:unsupported_cost_element, ^unsupported}} =
               TurnFaceUpCost.check(unsupported)
    end
  end
end
