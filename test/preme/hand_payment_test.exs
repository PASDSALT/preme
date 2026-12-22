defmodule Preme.HandPaymentTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, Engine, Events, IR.Validator, Stack}

  defp cast(costs) do
    ability = %{kind: :additional_cost, id: {:line, 1}, line: 1, cost: costs}
    assert :ok = Validator.validate_ability(ability)

    card = %CardDefinition{
      oracle_id: "spell",
      name: "Spell",
      layout: "normal",
      mana_cost: %{generic: 0},
      mana_value: 0,
      types: [:creature],
      power: 2,
      toughness: 2,
      abilities: [ability],
      supported?: true
    }

    other = %{card | name: "Other", oracle_id: "other", abilities: []}

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :precombat_main,
        players: %{a: %{hand: [%{card_def: card}, %{card_def: other}]}, b: %{}}
      })

    [spell, only] = state.zones[{:hand, :a}]
    {only, Engine.handle_action(state, :a, {:cast_spell, spell})}
  end

  defp choose({:awaiting_input, :a, prompt, state, _}, id) do
    assert prompt.kind == :pay_cost_objects
    assert prompt.options.candidates == [id]
    assert {:ok, [^id]} = Stack.solve_pending_cost_prompt(state, prompt)
    Engine.handle_action(state, :a, {:respond, [id]})
  end

  test "a single card pays both reveal and discard in either declaration order" do
    reveal = {:reveal_from_hand, :card, 1}

    for kind <- [:discard, :discard_random],
        discard = {kind, :card, 1},
        costs <- [[reveal, discard], [discard, reveal]] do
      {only, first} = cast(costs)
      next = choose(first, only)
      assert {:ok, final, events} = if(kind == :discard, do: choose(next, only), else: next)
      assert final.zones[{:hand, :a}] == []
      assert [_] = final.zones[{:graveyard, :a}]
      assert [_] = final.zones.stack

      assert [%Events.CardsShown{}, %Events.DiscardCard{object_id: ^only}] =
               Enum.filter(
                 events,
                 &(is_struct(&1, Events.CardsShown) or is_struct(&1, Events.DiscardCard))
               )
    end
  end

  test "two reveals may name the same card and keep it in hand" do
    reveal = {:reveal_from_hand, :card, 1}
    {only, first} = cast([reveal, reveal])
    assert {:ok, final, events} = first |> choose(only) |> choose(only)
    assert final.zones[{:hand, :a}] == [only]
    assert Enum.count(events, &is_struct(&1, Events.CardsShown)) == 2
  end
end
