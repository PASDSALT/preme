# Diagnostic for the gap between IR admission and special action execution.
alias Preme.{CardDefinition, Engine, IR.Validator}

for kind <- [:morph, :disguise],
    cost <- [
      {:discard_random, :card, 1},
      {:add_counters_other, :any, "+1/+1", 1},
      {:remove_counters_among, :any, :any, 1}
    ] do
  ability = %{kind: kind, id: {:line, 1}, line: 1, cost: [cost]}

  card = %CardDefinition{
    oracle_id: "card",
    name: "Card",
    layout: "normal",
    mana_cost: %{generic: 1},
    mana_value: 1,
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
      players: %{
        a: %{battlefield: [%{card_def: card}, %{card_def: other}], hand: [%{card_def: other}]},
        b: %{}
      }
    })

  [oid, second] = state.zones.battlefield

  state =
    update_in(state.objects[oid], fn obj ->
      %{obj | face_down?: true, meta: %{obj.meta | face_down_kind: kind}}
    end)

  state = put_in(state.objects[second].counters, %{"+1/+1" => 1})
  result = Engine.handle_action(state, :a, {:special_action, oid, :turn_face_up, %{using: kind}})
  IO.inspect({kind, Validator.validate_ability(ability), result}, limit: 14)
end
