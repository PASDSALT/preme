defmodule Preme.Test.Payment do
  alias Preme.{Engine, CardDefinition}

  def card(name, cost, effect) do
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

    interrupt(s, {:activate_ability, id, {:line, 1}}, m)
  end

  def from_hand(kind) do
    mana = card("Mana", [:tap], {:add_mana_choice, [:C, :U], 1})

    hand = %{
      card_def: %CardDefinition{
        name: "Artifact",
        oracle_id: "artifact",
        layout: "normal",
        types: [:artifact],
        mana_cost: %{generic: 1},
        mana_value: 1,
        supported?: true,
        abilities: [%{id: {:line, 1}, line: 1, kind: :foretell, cost: %{U: 1}}]
      }
    }

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b, :c],
        players: %{a: %{hand: [hand], battlefield: [mana]}, b: %{}, c: %{}},
        step: :precombat_main
      })

    [id] = s.zones[{:hand, :a}]

    action =
      case kind do
        :spell -> {:cast_spell, id}
        :foretell -> {:special_action, id, :foretell}
      end

    interrupt(s, action, hd(s.zones.battlefield))
  end

  defp interrupt(s, action, m) do
    {:awaiting_input, :a, _, paying, _} = Engine.handle_action(s, :a, action)

    {:awaiting_input, :a, _, nested, _} =
      Engine.handle_action(paying, :a, {:activate_mana_ability, m, {:line, 1}})

    {paying, nested}
  end

  def activate(state, {oid, color}) do
    {:awaiting_input, :a, p, payment, _} =
      Engine.handle_action(state, :a, {:activate_mana_ability, oid, {:line, 1}})

    finish(Engine.handle_action(payment, :a, {:respond, p.id, %{pay: %{color => 1}}}))
  end

  def activate(state, oid) when is_integer(oid) do
    finish(Engine.handle_action(state, :a, {:activate_mana_ability, oid, {:line, 1}}))
  end

  def activate(state, :leave), do: finish(Engine.handle_action(state, :b, :concede))

  defp finish(result) do
    case result do
      {:ok, next, _} -> next
      {:awaiting_input, :a, %{kind: :pay_mana}, next, _} -> next
    end
  end

  def game(sources) do
    main = card("Life", [{:mana, %{generic: 4}}], {:change_life, :gain, :controller, 1})

    {:ok, start, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b, :c],
        players: %{a: %{battlefield: [main | sources]}, b: %{}, c: %{}},
        step: :precombat_main
      })

    [ability | ids] = start.zones.battlefield

    {:awaiting_input, :a, p, paying, _} =
      Engine.handle_action(start, :a, {:activate_ability, ability, {:line, 1}})

    {start, ids, p, paying}
  end
end
