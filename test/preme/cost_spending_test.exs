defmodule Preme.CostSpendingTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, Engine, Events, Stack, Zones}

  @costs [
    {:mana, %{generic: 1}},
    :tap,
    {:pay_life, 1},
    {:pay_energy, 1},
    {:sacrifice, :self},
    {:exile, :self},
    {:return_to_hand, :self},
    {:tap_objects, :creature, 1},
    {:tap_creatures_total_power, 1},
    {:sacrifice, :creature, 1},
    {:return_to_hand, :creature, 1},
    {:exile_permanent, :creature, 1},
    {:exile_from_graveyard, :any, 1},
    {:discard, :any, 1},
    {:discard_random, :any, 1},
    :discard_hand,
    {:reveal_from_hand, :any, 1},
    {:add_counters, :self, "+1/+1", 1},
    {:remove_counters, :self, "+1/+1", 1},
    {:add_counters_other, :creature, "+1/+1", 1}
  ]

  for cost <- @costs, mana <- [true, false] do
    test "stack.ex pays #{inspect(cost)} for #{if mana, do: "mana", else: "ordinary"} activation" do
      check(unquote(Macro.escape(cost)), unquote(mana))
    end
  end

  test "stack/cost_events.ex reserves selected and random discards before discarding the hand" do
    alias Preme.Stack.CostEvents
    cost = [{:discard, :any, 1}, {:discard_random, :any, 1}, :discard_hand]

    card = %CardDefinition{
      oracle_id: "c",
      name: "Card",
      types: [:artifact],
      layout: "normal",
      supported?: true
    }

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 9,
        players: %{
          alice: %{hand: List.duplicate(%{card_def: card}, 3), battlefield: [%{card_def: card}]},
          bob: %{}
        }
      })

    ids = Zones.ids(s, {:hand, :alice})
    selected = CostEvents.discards([hd(ids)], :alice, false)
    source = s.objects[hd(s.zones.battlefield)]

    {_, [], events} =
      CostEvents.activation(s, :alice, source, %{cost: cost}, selected, fn _, _, _, _, _ -> [] end)

    assert Enum.sort(Enum.map(events, & &1.object_id)) == Enum.sort(ids)
  end

  defp check(cost, mana) do
    effect = if mana, do: {:add_mana, %{C: 1}, 1}, else: {:change_life, :gain, :controller, 1}

    ability = %{
      id: {:line, 1},
      kind: :activated,
      line: 1,
      cost: [cost],
      effect: effect,
      source_zones: [:battlefield]
    }

    source = %CardDefinition{
      oracle_id: "src",
      name: "Source",
      layout: "normal",
      types: [:artifact],
      abilities: [ability],
      supported?: true
    }

    other = %{
      card_def: %{
        source
        | oracle_id: "obj",
          name: "Object",
          types: [:creature],
          power: 1,
          toughness: 1,
          abilities: []
      }
    }

    alice = %{battlefield: [%{card_def: source}, other], hand: [other], graveyard: [other]}

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 9,
        players: %{alice: alice, bob: %{}}
      })

    id = Enum.find(s.zones.battlefield, &(s.objects[&1].base.name == "Source"))
    [creature] = s.zones.battlefield -- [id]
    s = put_in(s.players.alice.counters, %{"energy" => 1})
    s = put_in(s.objects[id].counters, %{"+1/+1" => 1})

    s = update_in(s.players.alice.mana_pool, &Preme.ManaPool.add(&1, :G, 1))

    {next, events} =
      finish(Engine.handle_action(s, :alice, {:activate_ability, id, ability.id}), [])

    if mana do
      assert next.players.alice.mana_pool.mana[:C] == 1
    else
      assert [_] = Zones.ids(next, :stack)
    end

    case cost do
      {:mana, _} -> assert Map.get(next.players.alice.mana_pool.mana, :G, 0) == 0
      :tap -> assert next.objects[id].tapped?
      {:pay_life, _} -> assert next.players.alice.life == 19
      {:pay_energy, _} -> assert Map.get(next.players.alice.counters, "energy", 0) == 0
      {:sacrifice, :self} -> moved(s, next, id, {:graveyard, :alice})
      {:return_to_hand, :self} -> moved(s, next, id, {:hand, :alice})
      {:exile, :self} -> moved(s, next, id, :exile)
      {:tap_objects, _, _} -> assert next.objects[creature].tapped?
      {:tap_creatures_total_power, _} -> assert next.objects[creature].tapped?
      {:sacrifice, _, _} -> moved(s, next, creature, {:graveyard, :alice})
      {:return_to_hand, _, _} -> moved(s, next, creature, {:hand, :alice})
      {:exile_permanent, _, _} -> moved(s, next, creature, :exile)
      {:exile_from_graveyard, _, _} -> moved(s, next, hd(s.zones[{:graveyard, :alice}]), :exile)
      {:reveal_from_hand, _, _} -> assert Enum.any?(events, &is_struct(&1, Events.CardsShown))
      {:add_counters, _, _, _} -> assert next.objects[id].counters["+1/+1"] == 2
      {:remove_counters, _, _, _} -> assert Map.get(next.objects[id].counters, "+1/+1", 0) == 0
      {:add_counters_other, _, _, _} -> assert next.objects[creature].counters["+1/+1"] == 1
      _ -> moved(s, next, hd(s.zones[{:hand, :alice}]), {:graveyard, :alice})
    end
  end

  defp moved(before, next, oid, zone) do
    assert Enum.any?(
             Zones.ids(next, zone),
             &(next.objects[&1].entity_id == before.objects[oid].entity_id)
           )
  end

  defp finish({:ok, state, events}, prior), do: {state, prior ++ events}

  defp finish({:awaiting_input, :alice, %{kind: :pay_mana}, state, events}, prior) do
    finish(Engine.handle_action(state, :alice, {:respond, :auto_pay}), prior ++ events)
  end

  defp finish({:awaiting_input, :alice, prompt, state, events}, prior) do
    assert {:ok, answer} = Stack.solve_pending_cost_prompt(state, prompt)
    finish(Engine.handle_action(state, :alice, {:respond, answer}), prior ++ events)
  end
end
