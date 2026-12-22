# Verify the validator and runtime guard agree even for manually constructed cards.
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
  {:error, {:unsupported_cost_element, ^cost}} = Validator.validate_ability(ability)
  {:error, {:unsupported_cost_element, ^cost}} = result
  IO.inspect({kind, cost, :rejected})
end
