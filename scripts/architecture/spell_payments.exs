Code.require_file("release_projection.exs", __DIR__)

# Each answer starts from the same payment prompt. Hash the complete response,
# including event order, saved callbacks, state and both players' projections.
defmodule SpellPayments do
  alias Preme.{CardDefinition, CardStore, Engine, ManaPool, Prompt}
  alias Preme.Architecture.ReleaseProjection, as: Projection
  alias Preme.Oracle.Setup

  def run(keywords, cost) do
    ability = %{id: {:line, 1}, line: 1, kind: :keyword, keywords: keywords}

    spell = %CardDefinition{
      oracle_id: "spell",
      name: "Spell",
      types: [:artifact],
      layout: "normal",
      mana_cost: cost,
      mana_value: Enum.sum(Map.values(cost)),
      supported?: true,
      abilities: if(keywords == [], do: [], else: [ability])
    }

    helper = %{
      spell
      | oracle_id: "helper",
        name: "Helper",
        types: [:creature, :artifact],
        power: 1,
        toughness: 1,
        colors: [:green],
        abilities: []
    }

    named = fn name -> %{name => "Helper"} end

    alice = %{
      "hand" => [%{"s" => "Spell"}],
      "filler" => 0,
      "battlefield" => [named.("c"), named.("i")],
      "graveyard" => [named.("d")]
    }

    bob = %{"filler" => 0, "battlefield" => [named.("other")]}

    {:ok, state, labels} =
      Setup.build(%{"setup" => %{"alice" => alice, "bob" => bob}}, CardStore.new([spell, helper]))

    state =
      update_in(state.players[:alice].mana_pool, fn pool ->
        pool |> ManaPool.add(:G, 2) |> ManaPool.add_special(:G, 1, snow_source?: true)
      end)

    lookup = Projection.omniscient(state).entity_to_object

    [s, c, i, d, other] =
      for l <- ~w(s c i d other), do: Map.fetch!(lookup, Map.fetch!(labels, l))

    initial = Engine.handle_action(state, :alice, {:cast_spell, s})
    {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, paying, _} = initial

    answers = [
      :cancel,
      :auto_pay,
      %{pay: %{G: 3}},
      %{pay: %{}, convoke: [c], improvise: [i], delve: [d]},
      %{pay: %{G: 2}, convoke: [c]},
      %{pay: %{G: 2}, improvise: [i]},
      %{pay: %{G: 2}, delve: [d]},
      %{pay: %{G: 1}, convoke: [c], delve: [d]},
      %{pay: %{{:G, nil, true} => 1}, convoke: [c], delve: [d]},
      %{pay: %{{:G, nil, false} => 1}, convoke: [c], delve: [d]},
      %{pay: %{}, convoke: [other]},
      %{pay: %{}, improvise: [other]},
      %{pay: %{}, delve: [i]},
      %{pay: %{}, delve: [d, d]},
      %{pay: %{}, convoke: [c, c]},
      %{pay: %{}, improvise: [i, i]},
      %{pay: %{}, convoke: [c], improvise: [c]},
      %{pay: %{}, convoke: :bad},
      %{pay: %{}, delve: [:bad]},
      %{pay: %{G: 1}, delve: [d]}
    ]

    results =
      for answer <- answers do
        result = Engine.handle_action(paying, :alice, {:respond, answer})

        case result do
          {:ok, final, events} ->
            views =
              for pid <- [:alice, :bob],
                  do:
                    {Projection.for_player(final, pid),
                     Projection.filter_events(events, paying, final, pid)}

            {result, views}

          {:error, _} ->
            result
        end
      end

    bytes = :erlang.term_to_binary({initial, results}, [:deterministic])
    digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    count = Enum.count(results, &match?({{:ok, _, _}, _}, &1))
    IO.puts("#{inspect(keywords)} #{inspect(cost)} #{count}/#{length(results)} #{digest}")
  end
end

for keywords <- [[], [:convoke], [:improvise], [:delve], [:convoke, :improvise, :delve]],
    cost <- [%{generic: 3}, %{G: 1, generic: 2}, %{S: 1, generic: 2}] do
  SpellPayments.run(keywords, cost)
end
