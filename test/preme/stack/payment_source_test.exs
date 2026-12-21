defmodule Preme.Stack.PaymentSourceTest do
  use ExUnit.Case, async: true
  alias Preme.Stack.PaymentSource

  @independent [
    {:mana, %{generic: 1}},
    {:pay_life, 2},
    {:tap_object, :grantor},
    {:sacrifice, :creature, 1}
  ]
  @present [{:discard, :self}, {:exile_from_graveyard, :self}, :reveal_self_from_hand]
  @controlled [
    :tap,
    {:sacrifice, :self},
    {:exile, :self},
    {:return_to_hand, :self},
    {:remove_counters, :self, "charge", 1},
    {:add_counters, :self, "charge", 1},
    {:loyalty, 1}
  ]
  @costs @independent ++ @present ++ @controlled

  test "the strictest requirement wins regardless of cost order" do
    assert PaymentSource.requirement([]) == :last_known

    for a <- @costs, b <- @costs, c <- @costs do
      costs = [a, b, c]

      expected =
        cond do
          Enum.any?(@controlled, &(&1 in costs)) -> :controlled
          Enum.all?(costs, &(&1 in @independent)) -> :last_known
          true -> :present
        end

      assert PaymentSource.requirement(costs) == expected
    end
  end
end
