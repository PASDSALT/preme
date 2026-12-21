defmodule Preme.Test.TargetAnnouncement do
  alias Preme.{CardDefinition, Engine, TargetSpec}

  def start(kind) do
    ability = %{
      kind: kind,
      id: {:line, 1},
      line: 1,
      targets: [
        %TargetSpec{id: :t1, filter: :player},
        %TargetSpec{id: :t2, filter: :player, count: {:range, 1, 2}, divide: 3}
      ],
      effect: {:deal_damage, {:slot, :t2}, {:divided, :t2}}
    }

    ability =
      if kind == :activated, do: Map.put(ability, :cost, [{:mana, %{generic: 1}}]), else: ability

    card = %CardDefinition{
      name: "Test",
      oracle_id: "test",
      layout: "normal",
      types: [if(kind == :spell, do: :instant, else: :artifact)],
      mana_cost: %{generic: 1},
      mana_value: 1,
      abilities: [ability],
      supported?: true
    }

    zone = if kind == :spell, do: :hand, else: :battlefield

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b, :c],
        players: %{a: %{zone => [%{card_def: card}]}, b: %{}, c: %{}},
        step: :precombat_main
      })

    action =
      if kind == :spell,
        do: {:cast_spell, hd(s.zones[{:hand, :a}])},
        else: {:activate_ability, hd(s.zones.battlefield), {:line, 1}}

    {:awaiting_input, :a, _, state, _} = Engine.handle_action(s, :a, action)
    state
  end
end
