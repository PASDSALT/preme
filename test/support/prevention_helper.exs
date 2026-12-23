defmodule PreventionProbe do
  alias Preme.{
    CardDefinition,
    Engine,
    Projection,
    ReplacementEffect,
    EventPipeline,
    Events,
    IR.Validator
  }

  def finish(state, events, _ctx), do: {:ok, state, events}

  defp attacker(n, text?) do
    ability = %{
      kind: :triggered,
      id: :watch,
      line: 1,
      event: {:damage, {:either, :any}},
      filter: :self,
      effect: {:change_life, :gain, :controller, n}
    }

    ability =
      case text? do
        true -> Map.put(ability, :text, "Gain #{n} life")
        :equal -> Map.put(ability, :text, "Gain life")
        false -> ability
      end

    :ok = Validator.validate_ability(ability)

    card = %CardDefinition{
      oracle_id: "watch-#{n}",
      name: "Watch #{n}",
      layout: "normal",
      mana_cost: %{generic: 2},
      mana_value: 2,
      colors: [],
      supertypes: [],
      types: [:creature],
      subtypes: ["Bear"],
      power: 2,
      toughness: 2,
      abilities: [ability],
      supported?: true
    }

    %{card_def: card, label: "watch-#{n}"}
  end

  def apply_batch(text?, order) do
    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :bob,
        step: :declare_attackers,
        players: %{
          alice: %{name: "Alice", life: 20, battlefield: []},
          bob: %{name: "Bob", life: 20, battlefield: Enum.map([1, 2], &attacker(&1, text?))}
        }
      })

    ids = Projection.omniscient(state).entity_to_object

    batch =
      for n <- order do
        %Events.DealDamage{
          source_id: ids[labels["watch-#{n}"]],
          target: {:player, :alice},
          amount: 2,
          combat?: true
        }
      end

    shield = %ReplacementEffect{
      id: 1,
      kind: :prevention,
      controller_id: :alice,
      source_object_id: nil,
      source_entity_id: nil,
      source_name: "Mending Hands",
      text: "Prevent the next 3 damage that would be dealt to Alice this turn.",
      pattern: {:damage, %{to: {:player, :alice}}},
      modification: {:prevent_up_to, 3},
      remaining: 3,
      duration: :until_end_of_turn
    }

    EventPipeline.apply_all_and_continue(
      %{state | replacement_effects: [shield]},
      batch,
      {__MODULE__, :finish, %{}},
      []
    )
  end
end
