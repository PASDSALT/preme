# Compare complete responses to synthetic activations, including the first error.
defmodule ActivationCosts do
  alias Preme.{CardDefinition, CardStore, Engine, Projection}
  alias Preme.Oracle.Setup

  def run do
    failures = [
      :tap,
      {:tap_object, :grantor},
      {:discard, :self},
      {:exile_from_graveyard, :self},
      {:pay_life, 21},
      {:pay_energy, 1},
      {:loyalty, -1},
      {:remove_counters, :self, "charge", 1},
      {:sacrifice, :any, 3},
      :unknown_cost
    ]

    conflicts = [
      [{:pay_life, 11}, {:pay_life, 11}],
      [{:discard, :any, 1}, {:discard_random, :any, 1}],
      [{:sacrifice, :self}, {:return_to_hand, :self}],
      [{:tap_objects, {:type, :creature}, 1}, {:tap_creatures_total_power, 1}]
    ]

    boundaries =
      [
        :unpayable,
        :reveal_self_from_hand,
        :discard_hand,
        {:mana, :card_mana_cost},
        {:pay_energy, 0},
        {:pay_life, 0},
        {:loyalty, 0},
        {:add_counters, :self, "charge", 1},
        {:add_counters, :self, "charge", 0},
        {:remove_counters, :self, "charge", 0},
        {:exile, :self},
        {:return_to_hand, :self},
        {:sacrifice, :self},
        {:tap_creatures_total_power, 0},
        {:tap_creatures_total_power, 2},
        {:return_unblocked_attacker, 1},
        {:add_counters_other, :any, "charge", 3}
      ] ++
        for kind <- [
              :tap_objects,
              :sacrifice,
              :return_to_hand,
              :exile_permanent,
              :exile_from_graveyard,
              :reveal_from_hand,
              :discard,
              :discard_random
            ],
            n <- [0, 1, 3],
            do: {kind, {:type, :creature}, n}

    for mode <- [:activate_ability, :activate_mana_ability] do
      pairs = for x <- failures, y <- failures, x != y, do: [x, y]

      joint =
        for cost <- conflicts,
            suffix <- [[], [{:pay_energy, 1}], [:unknown_cost]],
            do: cost ++ suffix

      record(mode, :pairs, pairs, true)
      record(mode, :joint, joint, false)
      record(mode, :boundaries, Enum.map(boundaries, &[&1]), false)
    end
  end

  defp record(mode, group, examples, tapped) do
    rows =
      for cost <- examples do
        {state, source} = setup(mode, cost)
        state = put_in(state.objects[source].tapped?, tapped)
        result = activate(state, {mode, source, {:line, 1}}, cost)
        if group != :boundaries, do: {:error, _} = result
        {cost, result}
      end

    digest = :crypto.hash(:sha256, :erlang.term_to_binary(rows, [:deterministic]))
    IO.puts("#{mode} #{group} #{length(rows)} #{Base.encode16(digest, case: :lower)}")
  end

  # t07 accepts this synthetic count during validation and fails building events.
  defp activate(state, action, [{:discard_random, _, 0}]) do
    Engine.handle_action(state, :alice, action)
  rescue
    error in FunctionClauseError ->
      {:raised, FunctionClauseError, error.module, error.function, error.arity}
  end

  defp activate(state, action, _cost), do: Engine.handle_action(state, :alice, action)

  defp setup(mode, cost) do
    effect =
      if mode == :activate_mana_ability,
        do: {:add_mana, %{C: 2}, 1},
        else: {:change_life, :gain, :controller, 1}

    ability = %{
      id: {:line, 1},
      line: 1,
      kind: :activated,
      targets: [],
      source_zones: [:battlefield],
      cost: cost,
      effect: effect
    }

    source = %CardDefinition{
      oracle_id: "source",
      name: "Source",
      layout: "normal",
      types: [:artifact],
      abilities: [ability],
      supported?: true
    }

    token = %CardDefinition{
      oracle_id: "candidate",
      name: "Candidate",
      layout: "normal",
      types: [:creature],
      power: 1,
      toughness: 1,
      abilities: [],
      supported?: true
    }

    alice = %{
      "filler" => 0,
      "battlefield" => [%{"source" => "Source"}, "Candidate"],
      "hand" => ["Candidate"],
      "graveyard" => ["Candidate"]
    }

    scenario = %{"setup" => %{"alice" => alice, "bob" => %{"filler" => 0}}}
    {:ok, state, labels} = Setup.build(scenario, CardStore.new([source, token]))
    {state, Map.fetch!(Projection.omniscient(state).entity_to_object, labels["source"])}
  end
end

ActivationCosts.run()
