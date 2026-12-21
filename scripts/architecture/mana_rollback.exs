Code.require_file("release_projection.exs", __DIR__)

# Exercise real payment prompts and inspect the rollback tuple before cancelling.
defmodule ManaRollbackReplay do
  alias Preme.{CardDefinition, CardStore, CombatState, Engine, Stack}
  alias Preme.Architecture.ReleaseProjection, as: Projection
  alias Preme.Oracle.Setup

  def run do
    {state, ids} = setup()

    paths = [
      [],
      ["tap"],
      ["sac"],
      ["tap", "sac"],
      ["scry"],
      ["scry", "tap"],
      ["tap", "scry"],
      ["charge", "scry"],
      ["scry", "charge"],
      ["charge", "tap", "sac", "scry"],
      ["sac", "scry"],
      ["tap", "scry", "sac"],
      ["sac", "scry", "tap"],
      ["tap", "scry", "again"],
      ["scry", "sac", "again", "tap"]
    ]

    for {mode, action} <- [
          {:spell, {:cast_spell, ids["spell"]}},
          {:ability, {:activate_ability, ids["ability"], {:line, 1}}},
          {:special, {:special_action, ids["special"], :foretell}}
        ] do
      {:awaiting_input, :alice, %{kind: :pay_mana}, paying, _} =
        Engine.handle_action(state, :alice, action)

      rows =
        for path <- paths do
          pending =
            Enum.reduce(path, paying, fn key, st -> activate(st, ids[key], ids["top"]) end)

          {_, _, ctx} = pending.pending_prompt.continuation
          entries = Map.get(ctx, :mana_abilities_activated, [])
          true = length(entries) == length(path)
          rollback = Stack.reverse_mana_activations(pending, state, ctx)
          expected = if "scry" in path, do: :partial_rollback, else: :full_rollback
          ^expected = elem(rollback, 0)

          {:ok, restored, events} =
            result = Engine.handle_action(pending, :alice, {:respond, :cancel})

          views =
            for pid <- [:alice, :bob] do
              {Projection.for_player(restored, pid),
               Projection.filter_events(events, pending, restored, pid)}
            end

          {path, rollback, result, views}
        end

      record(mode, rows)
      if mode == :spell, do: dependencies(state, paying, ids)
    end
  end

  # Vary just the dependency records on two genuine activations. These inputs
  # exercise rollback decisions directly and need not be legal game histories.
  defp dependencies(state, paying, ids) do
    rows =
      for source <- ["tap", "charge", "sac"],
          dependency <- [:none, :spend, :counter, :untap, :moved, :created],
          saved <- [true, false] do
        pending = paying |> activate(ids[source], ids["top"]) |> activate(ids["scry"], ids["top"])
        {_, _, ctx} = pending.pending_prompt.continuation
        [later, earlier] = ctx.mana_abilities_activated
        oid = earlier.object_id
        diff = earlier.undo_diff
        later = if saved, do: later, else: %{later | after_state: nil}

        {first, last} =
          case dependency do
            :none ->
              {earlier, later}

            :spend ->
              [gain] = earlier.effect_mana_gains

              spend = %{
                player_id: :alice,
                allocation: gain.counts,
                prefer_tags: nil,
                spend_context: nil,
                spent_tags: []
              }

              {earlier, %{later | mana_spend: spend}}

            :counter ->
              {earlier, %{later | removed_counter_keys: MapSet.new([{oid, "charge"}])}}

            :untap ->
              changed = %{diff | object_tapped_changes: [{oid, true, false}]}
              {%{earlier | undo_diff: changed}, %{later | tapped_oids: MapSet.new([oid])}}

            :moved ->
              moved =
                case diff.moved_objects do
                  [%{new_oid: id}] -> id
                  [] -> oid
                end

              {earlier, %{later | object_id: moved}}

            :created ->
              changed = %{diff | created_objects: [{later.object_id, :battlefield}]}
              {%{earlier | undo_diff: changed}, later}
          end

        Stack.reverse_mana_activations(pending, state, %{
          ctx
          | mana_abilities_activated: [last, first]
        })
      end

    record(:dependencies, rows)
  end

  defp activate(state, id, top) do
    result = Engine.handle_action(state, :alice, {:activate_mana_ability, id, {:line, 1}})

    paid =
      case result do
        {:awaiting_input, :alice, %{kind: :scry}, choosing, _} ->
          Engine.handle_action(choosing, :alice, {:respond, %{top: [top], bottom: []}})

        other ->
          other
      end

    {:awaiting_input, :alice, %{kind: :pay_mana}, pending, _} = paid
    pending
  end

  defp setup do
    gain = {:change_life, :gain, :controller, 1}
    scry = {:seq, [{:scry, :controller, 1}, {:add_mana, :R, 1}]}

    cards = [
      card("spell", :instant, %{kind: :spell, effect: gain}, %{generic: 5}),
      card("special", :creature, %{kind: :foretell, cost: %{U: 1}}, %{U: 2}),
      card("ability", :artifact, %{kind: :activated, cost: [{:mana, %{generic: 5}}], effect: gain}),
      card("tap", :artifact, %{
        kind: :activated,
        cost: [:tap, {:pay_life, 1}],
        effect: {:add_mana, :U, 1}
      }),
      card("charge", :artifact, %{
        kind: :activated,
        cost: [{:add_counters, :self, "charge", 1}],
        effect: {:add_mana, :C, 1}
      }),
      card("sac", :creature, %{
        kind: :activated,
        cost: [{:sacrifice, :self}],
        effect: {:add_mana, :G, 1}
      }),
      card("scry", :artifact, %{kind: :activated, cost: [:tap], effect: scry}),
      card("again", :artifact, %{kind: :activated, cost: [:tap], effect: scry})
    ]

    alice = %{
      "filler" => 0,
      "hand" => [%{"spell" => "spell"}, %{"special" => "special"}],
      "battlefield" => Enum.map(~w(ability tap sac scry again charge), &%{&1 => &1}),
      "library" => [%{"top" => "tap"}]
    }

    scenario = %{"setup" => %{"alice" => alice, "bob" => %{"filler" => 0}}}
    {:ok, state, labels} = Setup.build(scenario, CardStore.new(cards))
    objects = Projection.omniscient(state).entity_to_object
    ids = Map.new(labels, fn {key, eid} -> {key, Map.fetch!(objects, eid)} end)
    attacker = ids["sac"]

    combat = %CombatState{
      attackers_declared?: true,
      any_attacker_declared?: true,
      attackers: %{attacker => {:player, :bob}},
      attacker_defenders: %{attacker => :bob}
    }

    {%{state | combat: combat}, ids}
  end

  defp card(name, type, ability, mana \\ nil) do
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

ManaRollbackReplay.run()
