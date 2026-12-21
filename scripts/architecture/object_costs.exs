Code.require_file("release_projection.exs", __DIR__)

# Differential fixtures for both activation paths, independent of the full card pool.
defmodule ObjectCosts do
  alias Preme.{CardDefinition, CardStore, Engine, Prompt}
  alias Preme.Architecture.ReleaseProjection, as: Projection
  alias Preme.Oracle.Setup

  def run do
    for mode <- [:activate_ability, :activate_mana_ability],
        cost <- [
          :return_to_hand,
          :sacrifice,
          :exile_permanent,
          :exile_from_graveyard,
          :reveal_from_hand
        ] do
      {state, id} = setup(mode, cost)
      action = {mode, id, {:line, 1}}
      result = Engine.handle_action(state, :alice, action)

      {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects, options: %{candidates: [oid]}},
       pending, _} = result

      answers =
        for answer <- [:cancel, [], [oid]] do
          reply = Engine.handle_action(pending, :alice, {:respond, answer})

          case answer do
            [] -> {:error, _} = reply
            _ -> {:ok, _, _} = reply
          end

          {answer, observe(pending, reply)}
        end

      {mode, cost, observe(state, result), answers}
    end
  end

  defp observe(before, {:awaiting_input, _, _, state, events} = result),
    do: {result, views(before, state, events)}

  defp observe(before, {:ok, state, events} = result),
    do: {result, views(before, state, events)}

  defp observe(_, {:error, _} = result), do: result

  defp views(before, state, events) do
    for player <- [:alice, :bob] do
      {Projection.for_player(state, player),
       Projection.filter_events(events, before, state, player)}
    end
  end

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
      cost: [{cost, {:type, :creature}, 1}],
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

for {mode, cost, _, _} = row <- ObjectCosts.run() do
  bytes = :erlang.term_to_binary(row, [:deterministic])
  IO.puts("#{mode} #{cost} #{Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)}")
end
