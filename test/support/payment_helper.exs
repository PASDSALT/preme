defmodule Preme.Test.Payment do
  alias Preme.{Engine, CardDefinition}

  defp card(name, cost, effect) do
    ability = %{
      id: {:line, 1},
      line: 1,
      kind: :activated,
      source_zones: [:battlefield],
      cost: cost,
      targets: [],
      effect: effect
    }

    %{
      card_def: %CardDefinition{
        name: name,
        oracle_id: name,
        layout: "normal",
        types: [:artifact],
        abilities: [ability],
        supported?: true
      }
    }
  end

  def start(tap, departing, price) do
    cost = [{:mana, %{generic: price}}] ++ if(tap, do: [:tap], else: [])
    source = card("Life", cost, {:change_life, :gain, :controller, 1})
    mana = card("Mana", [:tap], {:add_mana_choice, [:C, :U], 1})

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b, :c],
        players: %{a: %{battlefield: [source, mana]}, b: %{}, c: %{}},
        step: :precombat_main
      })

    [id, m] = s.zones.battlefield
    # Model borrowed permanents. The payer controls both, but only owns some.
    s =
      case departing do
        :source -> put_in(s.objects[id].owner_id, :b)
        :mana -> put_in(s.objects[m].owner_id, :b)
        :neither -> s
      end

    {:awaiting_input, :a, _, paying, _} =
      Engine.handle_action(s, :a, {:activate_ability, id, {:line, 1}})

    {:awaiting_input, :a, _, nested, _} =
      Engine.handle_action(paying, :a, {:activate_mana_ability, m, {:line, 1}})

    {paying, nested}
  end
end
