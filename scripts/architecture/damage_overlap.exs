# MIX_ENV=test mix run scripts/architecture/damage_overlap.exs
# Diagnostic only. Do not freeze the current trigger count as a rules expectation.
alias Preme.{CardDefinition, Engine, EventPipeline, Events, IR.Validator}

for total <- [:deals_damage, :deals_combat_damage],
    {recipient, target} <- [
      deals_combat_damage_to_player: {:player, :b},
      deals_combat_damage_to_creature: {:object, 2}
    ],
    split? <- [false, true] do
  ability = %{
    kind: :triggered,
    id: :watch,
    line: 1,
    event: {:any_of, [total, recipient]},
    filter: :self,
    effect: {:change_life, :gain, :controller, :triggering_damage_amount}
  }

  :ok = Validator.validate_ability(ability)

  source = %CardDefinition{
    oracle_id: "source",
    name: "Source",
    layout: "normal",
    types: [:creature],
    power: 3,
    toughness: 3,
    abilities: [ability],
    supported?: true
  }

  other = %{source | name: "Recipient", oracle_id: "recipient", abilities: []}

  {:ok, state, _} =
    Engine.from_setup(%{
      turn_order: [:a, :b],
      players: %{
        a: %{battlefield: [%{card_def: source}]},
        b: %{battlefield: [%{card_def: other}]}
      }
    })

  [1, 2] = state.zones.battlefield
  first = %Events.DealDamage{source_id: 1, combat?: true, target: target, amount: 1}
  second_target = if target == {:player, :b}, do: {:object, 2}, else: {:player, :b}
  hits = if split?, do: [first, %{first | target: second_target, amount: 2}], else: [first]
  {result, _} = EventPipeline.apply_all(state, hits)

  queued =
    for trigger <- result.pending_triggers do
      event = trigger.triggering_event

      {if(is_struct(event, Events.DealDamage), do: :hit, else: :total),
       trigger.triggering_subject, event.amount}
    end

  IO.inspect({total, recipient, length(hits), queued}, width: 150)
end
