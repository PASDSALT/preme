defmodule Preme.CastPlansTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.Oracle.Setup
  alias Preme.Stack.CastPlans

  test "normal and alternative methods retain their order and are filtered before timing" do
    ability = %{id: {:line, 1}, line: 1, kind: :alternative_cost, cost: [{:mana, %{G: 1}}]}

    card = %CardDefinition{
      oracle_id: "sample",
      name: "Sample",
      types: [:sorcery],
      layout: "normal",
      mana_cost: %{generic: 2},
      mana_value: 2,
      supported?: true,
      abilities: [ability]
    }

    setup = %{"alice" => %{"hand" => ["Sample"], "filler" => 0}, "bob" => %{"filler" => 0}}
    {:ok, state, _} = Setup.build(%{"setup" => setup}, CardStore.new([card]))
    [oid] = state.zones[{:hand, :alice}]
    snapshot = Characteristics.snapshot(state)
    obj = state.objects[oid]
    chars = snapshot.chars[oid]

    assert {:ok,
            [
              %{using: :normal, base_mana: %{generic: 2}},
              %{using: :alternative, base_mana: %{G: 1}}
            ]} =
             CastPlans.available(state, :alice, obj, chars, %{snapshot: snapshot})

    other_turn = %{state | active_player_id: :bob}

    assert {:error, :unavailable_cast_method} =
             CastPlans.available(other_turn, :alice, obj, chars, %{using: :flashback})

    assert {:error, :sorcery_timing_not_active_player} =
             CastPlans.available(other_turn, :alice, obj, chars, %{using: :normal})
  end

  test "permission filters preserve both permission and flash sources by public object ID" do
    first = %{permission_source: %{object_id: 17, entity_id: 9}}
    second = %{flash_source: %{object_id: 17}}
    assert {:ok, [^first, ^second]} = CastPlans.filter_by_permission([first, %{}, second], 17)
    assert {:error, :unavailable_cast_permission} = CastPlans.filter_by_permission([first], 9)
    assert {:error, :invalid_cast_permission} = CastPlans.filter_by_permission([first], "17")
  end
end
