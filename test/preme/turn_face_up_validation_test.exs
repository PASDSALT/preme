defmodule Preme.TurnFaceUpValidationTest do
  use ExUnit.Case, async: true
  alias Preme.IR.Validator

  @abilities [%{kind: :morph}, %{kind: :morph, megamorph?: true}, %{kind: :disguise}]
  defp validate(ability, cost) do
    Validator.validate_ability(Map.merge(ability, %{id: {:line, 1}, line: 1, cost: cost}))
  end

  test "reject spell-only elements anywhere in a turn-face-up cost without restricting spells" do
    mana = {:mana, %{generic: 1}}

    for element <- [
          {:discard_random, :card, 1},
          {:add_counters_other, :any, "+1/+1", 1},
          {:remove_counters_among, :any, :any, 1},
          {:remove_counters_among, :any, "+1/+1", 1}
        ],
        costs <- [[element], [mana, element], [element, mana]] do
      assert :ok = validate(%{kind: :additional_cost}, costs)

      for ability <- @abilities do
        assert {:error, {:unsupported_cost_element, ^element}} = validate(ability, costs)
      end
    end
  end

  test "supported costs retain spell syntax and duplicate checks" do
    for ability <- @abilities do
      for cost <- [
            {:mana, %{X: 1}},
            {:pay_life, 1},
            {:discard, :card, 1},
            {:reveal_from_hand, :card, 1},
            {:sacrifice, :any, 1},
            {:return_to_hand, :any, 1},
            {:exile_permanent, :any, 1},
            {:exile_from_graveyard, :card, 1}
          ] do
        assert :ok = validate(ability, [cost])
      end

      for invalid <- [
            [],
            nil,
            [{:pay_life, 1} | :invalid],
            [{:discard, :card, 0}],
            [{:pay_life, 1}, {:pay_life, 1}]
          ] do
        assert {:error, _} = expected = Validator.validate_spell_cost_list(invalid)
        assert validate(ability, invalid) == expected
      end
    end
  end
end
