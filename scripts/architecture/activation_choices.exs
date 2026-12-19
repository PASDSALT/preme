# Follow object prompts through completion and branch off invalid answers and cancellation.
defmodule ActivationChoices do
  alias Preme.{CardDefinition, CardStore, CombatState, Engine, Projection}
  alias Preme.Oracle.Setup

  def run do
    creature = {:type, :creature}
    tap = {:tap_objects, creature, 1}
    discard = {:discard, creature, 1}
    counter = {:add_counters_other, creature, "charge", 1}

    costs = [
      [tap],
      [discard],
      [counter],
      [{:discard, :any, 1}],
      [{:tap_objects, :any, 2}],
      [tap, counter, discard],
      [counter, counter],
      [{:reveal_from_hand, creature, 1}, discard],
      [tap, tap],
      [{:sacrifice, creature, 1}, tap],
      [{:tap_creatures_total_power, 2}],
      [{:tap_creatures_total_power, 0}],
      [{:return_unblocked_attacker, 1}]
    ]

    for mode <- [:activate_ability, :activate_mana_ability] do
      rows =
        for cost <- costs, paid? <- [false, true] do
          {state, id} = setup(mode, cost, paid?)
          result = Engine.handle_action(state, :alice, {mode, id, {:line, 1}})
          {cost, paid?, follow(result)}
        end

      digest = :crypto.hash(:sha256, :erlang.term_to_binary(rows, [:deterministic]))
      IO.puts("#{mode} #{length(rows)} #{Base.encode16(digest, case: :lower)}")
    end
  end

  defp follow({:awaiting_input, :alice, %{kind: :pay_mana}, state, _} = result) do
    answers =
      for answer <- [:cancel, %{pay: %{}}, %{pay: %{C: 1}, prefer_tags: :bad}],
          do: reply(state, answer)

    {result, answers, follow(reply(state, %{pay: %{C: 1}}))}
  end

  defp follow(
         {:awaiting_input, :alice, %{kind: :pay_cost_objects, options: opts}, state, _} = result
       ) do
    [first | _] = opts.candidates
    answers = for answer <- [:cancel, [], [first, first], [-1], :bad], do: reply(state, answer)
    picked = Enum.take(opts.candidates, Map.get(opts, :count, 1))
    {result, answers, follow(reply(state, picked))}
  end

  defp follow(result), do: result
  defp reply(state, answer), do: Engine.handle_action(state, :alice, {:respond, answer})

  defp setup(mode, cost, paid?) do
    effect =
      if mode == :activate_mana_ability,
        do: {:add_mana, :G, 1},
        else: {:change_life, :gain, :controller, 1}

    cost = if paid?, do: [{:mana, %{generic: 1}} | cost], else: cost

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
      power: 2,
      toughness: 2,
      abilities: [],
      supported?: true
    }

    alice = %{
      "filler" => 0,
      "battlefield" => [%{"source" => "Source"}, "Candidate", "Candidate"],
      "hand" => ["Candidate", "Candidate"]
    }

    scenario = %{"setup" => %{"alice" => alice, "bob" => %{"filler" => 0}}}
    {:ok, state, labels} = Setup.build(scenario, CardStore.new([source, token]))
    id = Map.fetch!(Projection.omniscient(state).entity_to_object, labels["source"])
    state = update_in(state.players.alice.mana_pool, &Preme.ManaPool.add(&1, :C, 1))
    attackers = state.zones.battlefield -- [id]
    combat = %CombatState{blockers_declared?: true, unblocked_attackers: MapSet.new(attackers)}
    {%{state | combat: combat}, id}
  end
end

ActivationChoices.run()
