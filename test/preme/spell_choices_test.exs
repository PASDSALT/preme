defmodule Preme.SpellChoicesTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, Engine, ManaPool, Stack, IR.Validator}
  import Preme.Test.CopyCost, only: [act: 2, reply: 2]

  @examples [
    {{:mana, %{G: 1}}, :pay},
    {{:sacrifice, :any, 1}, :sacrifice},
    {{:discard, :any, 1}, :discard},
    {{:discard_random, :any, 1}, :discard},
    {{:pay_life, 1}, :pay_life},
    {{:exile_from_graveyard, :any, 1}, :exile},
    {{:exile_permanent, :any, 1}, :exile},
    {{:return_to_hand, :any, 1}, :return},
    {{:reveal_from_hand, :any, 1}, :reveal},
    {{:add_counters_other, :any, "+1/+1", 1}, :put_counter},
    {{:remove_counters_among, :any, :any, 1}, :remove_counters},
    {{:remove_counters_among, :any, "+1/+1", 1}, :remove_counters}
  ]

  test "each spell cost has a payment example" do
    Preme.Test.ValidatorExamples.cover!(
      :validate_spell_cost_element,
      for({cost, _} <- @examples, do: [cost])
    )
  end

  for {cost, label} <- @examples do
    test "announce and pay #{inspect(cost)}" do
      cost = unquote(Macro.escape(cost))

      ability = %{
        kind: :additional_cost,
        id: {:line, 1},
        line: 1,
        choice: [%{cost: [cost]}, %{cost: [{:pay_life, 2}], id: :alternative}]
      }

      assert :ok = Validator.validate_ability(ability)

      card = %CardDefinition{
        name: "Body",
        oracle_id: "body",
        layout: "normal",
        types: [:creature],
        power: 2,
        toughness: 2,
        mana_cost: %{},
        mana_value: 0,
        supported?: true
      }

      spell = %{card | name: "Spell", oracle_id: "spell", abilities: [ability]}
      obj = %{card_def: card}

      board = %{
        hand: [%{card_def: spell}, obj],
        battlefield: [Map.put(obj, :counters, %{"+1/+1" => 1})],
        graveyard: [obj]
      }

      {:ok, s, _} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 9,
          players: %{alice: board, bob: %{}}
        })

      s = put_in(s.players.alice.mana_pool, ManaPool.add(ManaPool.new(), :G, 1))
      [id, _] = s.zones[{:hand, :alice}]
      s = act(s, {:cast_spell, id, %{using: :normal}})
      assert Enum.map(s.pending_prompt.options.choices, & &1.id) == [unquote(label), :alternative]
      assert reply(s, :alternative).players.alice.life == 18
      paid = reply(s, unquote(label)) |> complete()
      assert [_] = paid.zones.stack
      assert paid.players.alice.life == if(unquote(label) == :pay_life, do: 19, else: 20)
    end
  end

  defp complete(%{pending_prompt: nil} = s), do: s
  defp complete(%{pending_prompt: %{kind: :pay_mana}} = s), do: reply(s, :auto_pay) |> complete()

  defp complete(s) do
    {:ok, answer} = Stack.solve_pending_cost_prompt(s, s.pending_prompt)
    reply(s, answer) |> complete()
  end
end
