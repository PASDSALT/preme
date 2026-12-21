Code.require_file("release_projection.exs", __DIR__)

# Compare every resumed prompt, cancellation and player view with the original engine.
defmodule NestedPayments do
  alias Preme.{CardDefinition, CardStore, Engine, ManaPool}
  alias Preme.Architecture.ReleaseProjection, as: Projection
  alias Preme.Oracle.Setup

  def run do
    {state, ids} = setup()

    actions = [
      {:spell, {:cast_spell, ids["spell"]}},
      {:ability, {:activate_ability, ids["ability"], {:line, 1}}},
      {:special, {:special_action, ids["special"], :foretell}},
      {:mana, activate(ids["outer"])}
    ]

    for {kind, action} <- actions do
      paths = [
        [],
        ["tap"],
        ["scry"],
        ["sac"],
        ["sac", "tap"],
        ["tap", "scry"],
        ["scry", "tap"],
        ["scry", "again"],
        ["tap", "scry", "again"]
      ]

      rows =
        for prefix <- [[], ["prior"]], path <- paths, answer <- answers(path) do
          outer = state |> payment(action) |> produce(ids, prefix)
          inner = outer |> payment(activate(ids["inner"])) |> produce(ids, path)
          {resumed, trace} = respond(inner, answer)
          true = resumed.pending_prompt.id == outer.pending_prompt.id

          if kind == :spell do
            true = outer.pending_prompt.options.mana_of_any_type?
            true = resumed.pending_prompt.options.mana_of_any_type? == "sac" not in path
          end

          {final, cancel} = respond(resumed, :cancel)
          nil = final.pending_prompt
          {prefix, path, answer, trace, cancel}
        end

      record(kind, rows)
    end
  end

  defp answers([]), do: [:cancel]
  defp answers([key | _]), do: [:cancel, %{pay: %{if(key == "tap", do: :U, else: :R) => 1}}]

  defp respond(before, answer) do
    result = Engine.handle_action(before, :alice, {:respond, answer})

    {state, events} =
      case result do
        {:ok, state, events} -> {state, events}
        {:awaiting_input, :alice, %{kind: :pay_mana}, state, events} -> {state, events}
      end

    views =
      for pid <- [:alice, :bob] do
        {Projection.for_player(state, pid), Projection.filter_events(events, before, state, pid)}
      end

    {state, {result, views}}
  end

  defp activate(id), do: {:activate_mana_ability, id, {:line, 1}}

  defp payment(state, action) do
    {:awaiting_input, :alice, %{kind: :pay_mana}, pending, _} =
      Engine.handle_action(state, :alice, action)

    pending
  end

  defp produce(state, ids, keys) do
    Enum.reduce(keys, state, fn key, st ->
      case Engine.handle_action(st, :alice, activate(ids[key])) do
        {:awaiting_input, :alice, %{kind: :scry}, choosing, _} ->
          payment(choosing, {:respond, %{top: [ids["top"]], bottom: []}})

        {:awaiting_input, :alice, %{kind: :pay_mana}, pending, _} ->
          pending
      end
    end)
  end

  defp setup do
    gain = {:change_life, :gain, :controller, 1}
    scry = {:seq, [{:scry, :controller, 1}, {:add_mana, :R, 1}]}

    permission = %{
      id: {:line, 2},
      line: 2,
      kind: :static,
      filter: {:player, :you},
      modifications: [{:rule, {:spend_any_mana, {:and, [:spell, {:type, :instant}]}}}]
    }

    source = ability("sac", [{:sacrifice, :self}], scry)

    cards = [
      %{source | abilities: source.abilities ++ [permission]},
      card("spell", :instant, %{kind: :spell, effect: gain}, %{generic: 5}),
      card("special", :creature, %{kind: :foretell, cost: %{U: 1}}, %{U: 2}),
      ability("ability", [{:mana, %{generic: 5}}], gain),
      ability("outer", [{:mana, %{generic: 3}}], {:add_mana, :B, 1}),
      ability("inner", [{:mana, %{generic: 1}}], {:add_mana, :G, 1}),
      ability("tap", [:tap], {:add_mana, :U, 1}),
      ability("prior", [:tap], {:add_mana, :C, 1}),
      ability("scry", [:tap], scry),
      ability("again", [:tap], scry)
    ]

    alice = %{
      "filler" => 0,
      "hand" => [%{"spell" => "spell"}, %{"special" => "special"}],
      "battlefield" => Enum.map(~w(ability outer inner tap prior scry again sac), &%{&1 => &1}),
      "library" => [%{"top" => "tap"}]
    }

    scenario = %{"setup" => %{"alice" => alice, "bob" => %{"filler" => 0}}}
    {:ok, state, labels} = Setup.build(scenario, CardStore.new(cards))
    objects = Projection.omniscient(state).entity_to_object
    ids = Map.new(labels, fn {key, eid} -> {key, Map.fetch!(objects, eid)} end)

    state =
      update_in(
        state.players.alice.mana_pool,
        &ManaPool.add_restricted(&1, :W, %{spell: {:type, :instant}})
      )

    {state, ids}
  end

  defp ability(name, cost, effect),
    do: card(name, :artifact, %{kind: :activated, cost: cost, effect: effect}, nil)

  defp card(name, type, ability, mana) do
    %CardDefinition{
      oracle_id: name,
      name: name,
      layout: "normal",
      types: [type],
      mana_cost: mana,
      power: if(type == :creature, do: 1),
      toughness: if(type == :creature, do: 1),
      abilities: [Map.merge(%{id: {:line, 1}, line: 1, targets: []}, ability)],
      supported?: true
    }
  end

  defp record(name, rows) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(rows, [:deterministic]))
    IO.puts("#{name} #{length(rows)} #{Base.encode16(digest, case: :lower)}")
  end
end

NestedPayments.run()
