# Replay actual payments, including pending object selections and the next RNG state.
defmodule CostEventsReplay do
  alias Preme.{CardDefinition, CardStore, Engine, Events, Projection}
  alias Preme.Oracle.Setup

  def run do
    random = {:discard_random, :any, 1}
    filtered = {:discard_random, {:type, :creature}, 1}
    self = {:discard, :self}
    hand = :discard_hand

    costs = [
      [hand, random, self],
      [self, filtered, hand],
      [random, self, filtered],
      [self, random],
      [hand, self],
      [hand, random],
      [filtered, random, hand],
      [random, random],
      [{:discard_random, :any, 4}],
      [hand],
      [{:discard, :any, 1}, random, hand],
      [{:discard, :any, 1}, filtered],
      [{:sacrifice, :self}, :tap, {:pay_life, 2}, random],
      [{:return_to_hand, :self}, :tap, {:pay_life, 1}],
      [{:exile, :self}, {:add_counters, :self, "charge", 1}, :tap]
    ]

    for mode <- [:activate_ability, :activate_mana_ability] do
      rows =
        for seed <- [0, 1, 17, 91, 1701], cost <- costs do
          {state, source} = setup(mode, cost, seed)
          initial = Engine.handle_action(state, :alice, {mode, source, {:line, 1}})

          {after_state, events, responses} = finish(initial)
          ids = for %Events.DiscardCard{object_id: id} <- events, do: id
          true = length(ids) == length(Enum.uniq(ids))
          {seed, cost, ids, after_state.rng, events, responses}
        end

      record(
        mode,
        "order",
        Enum.map(rows, fn {seed, cost, ids, rng, events, _} ->
          {seed, cost, ids, rng, events}
        end)
      )

      record(
        mode,
        "responses",
        Enum.map(rows, fn {_, _, _, _, _, responses} -> responses end)
      )
    end
  end

  defp finish({:ok, state, events} = response), do: {state, events, [response]}

  defp finish({:awaiting_input, :alice, prompt, state, events} = response) do
    answer =
      case prompt do
        %{kind: :pay_cost_objects, options: %{candidates: [id | _]}} -> [id]
        %{kind: :order_graveyard_cards, options: %{cards: cards}} -> cards
      end

    {final, more, rest} = finish(Engine.handle_action(state, :alice, {:respond, answer}))
    {final, events ++ more, [response | rest]}
  end

  defp record(mode, name, rows) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(rows, [:deterministic]))
    IO.puts("#{mode} #{name} #{length(rows)} #{Base.encode16(digest, case: :lower)}")
  end

  defp setup(mode, cost, seed) do
    effect =
      if mode == :activate_mana_ability,
        do: {:add_mana, %{C: 2}, 1},
        else: {:change_life, :gain, :controller, 1}

    in_hand = {:discard, :self} in cost

    ability = %{
      id: {:line, 1},
      line: 1,
      kind: :activated,
      targets: [],
      source_zones: if(in_hand, do: [:hand], else: [:battlefield]),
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

    src = %{"source" => "Source"}
    cards = List.duplicate("Candidate", 4)

    alice = %{
      "filler" => 0,
      "battlefield" => if(in_hand, do: [], else: [src]),
      "hand" => if(in_hand, do: [src | cards], else: cards),
      "graveyard" => ["Candidate"]
    }

    scenario = %{"seed" => seed, "setup" => %{"alice" => alice, "bob" => %{"filler" => 0}}}
    {:ok, state, labels} = Setup.build(scenario, CardStore.new([source, token]))
    {state, Map.fetch!(Projection.omniscient(state).entity_to_object, labels["source"])}
  end
end

CostEventsReplay.run()
