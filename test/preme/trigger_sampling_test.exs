defmodule Preme.TriggerSamplingTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardDefinition, Engine, Determinize, Events}

  test "waiting triggers track sampled slots without rewriting counts" do
    draw = %{
      kind: :spell,
      id: {:line, 1},
      line: 1,
      text: "Draw.",
      targets: [],
      effect: {:draw_cards, :controller, 1}
    }

    trigger = %{
      kind: :triggered,
      id: {:line, 1},
      line: 1,
      text: "Whenever.",
      event: :draws_card,
      filter: :controller,
      effect: {:change_life, :gain, :controller, 1},
      targets: [],
      condition: nil,
      source_zones: [:battlefield]
    }

    card = %CardDefinition{
      name: "Draw",
      oracle_id: "draw",
      layout: "normal",
      types: [:instant],
      mana_cost: %{},
      mana_value: 0,
      supported?: true,
      abilities: [draw]
    }

    watcher = %{
      card
      | name: "Watcher",
        oracle_id: "watcher",
        types: [:creature],
        power: 1,
        toughness: 1,
        abilities: [trigger]
    }

    lib = Enum.map(~w(Island Swamp Mountain Plains Forest), &entry/1)
    board = %{battlefield: [%{card_def: watcher}], hand: [%{card_def: card}], library: lib}

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 1,
        players: %{alice: board, bob: %{library: lib}}
      })

    [spell] = s.zones[{:hand, :alice}]
    {:ok, s, _} = Engine.handle_action(s, :alice, {:cast_spell, spell, %{using: :normal}})
    {:ok, s, _} = Engine.handle_action(s, :alice, :pass_priority)
    {:ok, s, _} = Engine.handle_action(s, :bob, :pass_priority)
    [t] = s.zones.stack
    [original] = s.zones[{:hand, :alice}]
    assert %Events.DrawCard{new_object_id: ^original} = s.objects[t].stack_data.triggering_event
    [first, second | _] = s.zones[{:library, :alice}]

    scry = %Events.ScryCompleted{
      player_id: :alice,
      top: [first],
      bottom: [second],
      looked_count: 2
    }

    seen =
      for seed <- 1..12 do
        {:ok, world} = Determinize.sample(s, :bob, seed)
        [id] = world.zones[{:hand, :alice}]
        ev = world.objects[t].stack_data.triggering_event
        assert ev.new_object_id == id
        assert ev.entity_id == world.objects[id].entity_id
        assert ev.draw_number == 1

        {:ok, world} =
          Determinize.sample(put_in(s.objects[t].stack_data.triggering_event, scry), :bob, seed)

        [a, b | _] = world.zones[{:library, :alice}]

        assert %Events.ScryCompleted{top: [^a], bottom: [^b], looked_count: 2} =
                 world.objects[t].stack_data.triggering_event

        id
      end

    assert Enum.any?(seen, &(&1 != original))
  end
end
