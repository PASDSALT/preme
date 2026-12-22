defmodule Preme.ManaTest do
  use ExUnit.Case, async: true

  alias Preme.Characteristics
  alias Preme.ManaCost
  alias Preme.ManaPool

  test "ManaCost parses Scryfall strings, computes mana value and card colors" do
    assert {:ok, %{generic: 3, G: 3}} = ManaCost.parse("{3}{G}{G}{G}")
    assert ManaCost.mana_value(%{generic: 3, G: 3}) == 6
    assert ManaCost.colors(%{generic: 3, G: 3}) == [:green]

    assert {:ok, %{{:hybrid, :W, :G} => 1}} = ManaCost.parse("{G/W}")
    assert ManaCost.mana_value(%{{:hybrid, :W, :G} => 1}) == 1
    assert ManaCost.colors(%{{:hybrid, :W, :G} => 1}) == [:white, :green]

    assert {:ok, %{X: 1, R: 1}} = ManaCost.parse("{X}{R}")
    assert ManaCost.mana_value(%{X: 1, R: 1}) == 1
    assert ManaCost.mana_value(%{X: 1, R: 1}, x_value: 3) == 4
    assert ManaCost.substitute_x(%{X: 1, R: 1}, 3) == %{generic: 3, R: 1}

    assert {:error, {:unsupported_mana_symbol, "W/P"}} = ManaCost.parse("{W/P}")
    assert {:ok, %{S: 1}} = ManaCost.parse("{S}")
  end

  test "ManaPool validates payments, unambiguous payments, and splits" do
    pool = ManaPool.from_map(%{G: 1, W: 1, C: 1})

    assert ManaPool.can_pay?(pool, %{generic: 1, G: 1})
    refute ManaPool.can_pay?(pool, %{G: 2})
    assert :ambiguous = ManaPool.unambiguous_payment(pool, %{generic: 1, G: 1})

    choices = ManaPool.payment_choices(pool, %{generic: 1, G: 1})
    assert length(choices) == 2
    assert %{G: 1, W: 1} in choices
    assert %{G: 1, C: 1} in choices

    assert {:ok, %{G: 1, W: 1}} =
             ManaPool.validate_payment(pool, %{generic: 1, G: 1}, %{G: 1, W: 1})

    assert {:error, :mana_allocation_wrong_total} =
             ManaPool.validate_payment(pool, %{G: 1}, %{G: 1, W: 1})

    assert {:ok, after_spend} = ManaPool.spend(pool, %{G: 1, C: 1})
    assert ManaPool.non_zero_map(after_spend) == %{W: 1}
  end

  test "ManaPool enforces CR 107.4e hybrid mana and fails closed on unsubstituted :X" do
    {:ok, gw} = ManaCost.parse("{G/W}")
    black_pool = ManaPool.from_map(%{B: 1})
    green_pool = ManaPool.from_map(%{G: 1})
    both_pool = ManaPool.from_map(%{G: 1, W: 1})

    refute ManaPool.can_pay?(black_pool, gw)
    assert {:error, :insufficient_mana} = ManaPool.unambiguous_payment(black_pool, gw)

    assert {:error, :mana_allocation_does_not_satisfy_cost} =
             ManaPool.validate_payment(black_pool, gw, %{B: 1})

    assert ManaPool.payment_choices(black_pool, gw) == []

    assert ManaPool.can_pay?(green_pool, gw)
    assert {:ok, %{G: 1}} = ManaPool.unambiguous_payment(green_pool, gw)
    assert {:ok, %{G: 1}} = ManaPool.validate_payment(green_pool, gw, %{G: 1})

    assert :ambiguous = ManaPool.unambiguous_payment(both_pool, gw)
    choices = ManaPool.payment_choices(both_pool, gw)
    assert MapSet.new(choices) == MapSet.new([%{G: 1}, %{W: 1}])

    {:ok, xr} = ManaCost.parse("{X}{R}")
    refute ManaPool.can_pay?(ManaPool.from_map(%{R: 5}), xr)

    assert {:error, :unsubstituted_x_in_cost} =
             ManaPool.validate_payment(ManaPool.from_map(%{R: 1}), xr, %{R: 1})
  end

  test "CR 605.1a structural mana-ability check derives status from targets, cost, and effect" do
    valid = %{
      id: :m1,
      kind: :activated,
      targets: [],
      cost: [:tap],
      effect: {:add_mana, :G}
    }

    assert Characteristics.mana_ability?(valid)
    refute Characteristics.mana_ability?(%{valid | targets: [:creature]})
    refute Characteristics.mana_ability?(%{valid | effect: {:gain_life, 3}})
    refute Characteristics.mana_ability?(%{valid | cost: [{:loyalty, 1}]})
    refute Characteristics.mana_ability?(%{valid | cost: [:tap, :mill]})
    refute Characteristics.mana_ability?(%{valid | effect: [{:add_mana, :G}, :draw_card]})
    refute Characteristics.mana_ability?(%{valid | kind: :triggered})
  end

  test "mana choices preserve input order and allow repeated types" do
    assert ManaPool.type_combinations([], 0) == [[]]
    assert ManaPool.type_combinations([], 1) == []

    assert ManaPool.type_combinations([:G, :U, :C], 2) ==
             [[:G, :G], [:G, :U], [:G, :C], [:U, :U], [:U, :C], [:C, :C]]
  end

  test "overlapping hybrids retain the first occurrence of each payment" do
    cost = %{{:hybrid, :W, :U} => 1, {:hybrid, :U, :B} => 1, {:hybrid, :W, :B} => 1}
    # ManaCost orders the three groups by their symbol tuples.
    choices = for x <- [:U, :B], y <- [:W, :B], z <- [:W, :U], do: Enum.frequencies([x, y, z])
    actual = ManaCost.expand_hybrid_costs(cost)
    assert actual == Enum.uniq(choices)
    assert length(actual) == 7

    for payment <- actual do
      assert ManaPool.can_pay?(ManaPool.from_map(payment), cost)
    end

    refute ManaPool.can_pay?(ManaPool.from_map(%{W: 3}), cost)

    assert ManaCost.expand_hybrid_2_costs(%{{:hybrid, :W, :U} => 1, {:hybrid_2, :W} => 1}) ==
             [%{{:hybrid, :W, :U} => 1, W: 1}, %{{:hybrid, :W, :U} => 1, generic: 2}]
  end
end
