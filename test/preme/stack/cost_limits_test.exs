defmodule Preme.CostLimitsTest do
  use ExUnit.Case, async: true
  alias Preme.{CostLimits, LifePayment}

  test "error precedence belongs to the validation context and not the written order" do
    pairs = [
      {{:pay_life, 1}, :duplicate_pay_life_cost},
      {{:loyalty, 1}, :duplicate_loyalty_cost},
      {{:mana, %{}}, :duplicate_mana_cost},
      {{:exile, :self}, :duplicate_exile_self_cost},
      {{:discard_random, :card, 1}, :duplicate_discard_random_cost},
      {:tap, :duplicate_tap_cost}
    ]

    for {ctx, skip} <- [
          text: [:duplicate_loyalty_cost],
          ir: [:duplicate_exile_self_cost],
          locked: Enum.map(pairs, &elem(&1, 1)) -- [:duplicate_discard_random_cost]
        ],
        subset <- 0..63 do
      included =
        for {pair, i} <- Enum.with_index(pairs),
            Bitwise.band(subset, Bitwise.bsl(1, i)) != 0,
            do: pair

      errors = for {_, tag} <- included, tag not in skip, do: tag
      costs = Enum.map(included, &elem(&1, 0))
      assert CostLimits.check(costs, ctx) == :ok

      for repeated <- [costs ++ costs, Enum.reverse(costs ++ costs)] do
        expected = if errors == [], do: :ok, else: {:error, {List.last(errors), repeated}}
        assert CostLimits.check(repeated, ctx) == expected
      end
    end
  end

  test "zero is always payable and a positive payment may use the entire remaining balance" do
    for balance <- -3..5, reserved <- 0..5, amount <- 0..5 do
      assert LifePayment.payable?(balance - reserved, amount) ==
               (amount == 0 or reserved + amount <= balance)
    end
  end
end
