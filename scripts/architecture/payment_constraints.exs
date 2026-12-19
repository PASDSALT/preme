# Run through the same public functions in t07 and the candidate.
defmodule PaymentConstraintsReplay do
  alias Preme.{CardDefinition, CardStore, Layers, LKI, SpecialActions, Stack}
  alias Preme.Oracle.Setup

  def run do
    card = %CardDefinition{
      oracle_id: "c",
      name: "Creature",
      layout: "normal",
      types: [:creature],
      power: 2,
      toughness: 2,
      abilities: [],
      supported?: true
    }

    alice = %{
      "filler" => 0,
      "battlefield" => List.duplicate("Creature", 3),
      "hand" => ["Creature"],
      "graveyard" => ["Creature"]
    }

    bob = %{"filler" => 0, "battlefield" => ["Creature"]}

    {:ok, state, _} =
      Setup.build(%{"setup" => %{"alice" => alice, "bob" => bob}}, CardStore.new([card]))

    [source, grantor, tapped] =
      Enum.filter(state.zones.battlefield, &(state.objects[&1].controller_id == :alice))

    state = %{
      state
      | combat: %Preme.CombatState{
          blockers_declared?: true,
          unblocked_attackers: MapSet.new([grantor])
        }
    }

    state = put_in(state.objects[tapped].tapped?, true)
    state = put_in(state.objects[grantor].counters, %{"charge" => 2})
    snap = Layers.evaluate_snapshot(state)
    lki = LKI.from_object(state.objects[source], snap.chars[source])

    gone = %{
      state
      | objects: Map.delete(state.objects, source),
        lki: Map.put(state.lki, source, lki),
        zones: Map.update!(state.zones, :battlefield, &List.delete(&1, source))
    }

    partial = %{snap | chars: Map.drop(snap.chars, [source, grantor])}
    sources = [{state, source}, {state, nil}, {state, 999}, {gone, source}]

    costs = [
      [],
      [:tap],
      [{:tap_object, :grantor}],
      [{:tap_object, :grantor}, :tap],
      [{:loyalty, -1}],
      [{:loyalty, 1}],
      [{:remove_counters, :self, "charge", 1}],
      [{:add_counters, :self, "charge", 1}],
      [:reveal_self_from_hand],
      [{:return_to_hand, :self}],
      [{:exile, :self}],
      [{:sacrifice, :self}],
      [{:discard, :self}],
      [{:exile_from_graveyard, :self}],
      [{:pay_life, 1}]
    ]

    constraints =
      for id <- [source, nil],
          cost <- costs,
          from <- [nil, grantor, source],
          opts <- [%{}, %{source_requires_untapped?: true}] do
        Stack.ability_self_cost_constraints(id, %{cost: cost, from_object_id: from}, cost, opts)
      end

    record("self", constraints)

    objects =
      for kind <- [
            :tap_objects,
            :sacrifice,
            :return_to_hand,
            :exile_permanent,
            :discard,
            :discard_random,
            :reveal_from_hand,
            :exile_from_graveyard
          ],
          pred <- [:any, :self, :other],
          do: [{kind, pred, 1}]

    groups =
      objects ++
        [
          [],
          [{:tap_creatures_total_power, 2}],
          [{:add_counters_other, :any, "charge", 1}],
          [{:remove_counters_among, :any, :any, 1}],
          [{:remove_counters_among, :any, "missing", 1}],
          [{:return_unblocked_attacker, 1}],
          [{:tap_objects, :any, 0}, {:discard, :any, -1}, :unknown],
          [
            {:tap_objects, :any, 1},
            {:tap_creatures_total_power, 2},
            {:discard, :any, 1},
            {:sacrifice, :other, 1},
            {:remove_counters_among, :any, "charge", 1}
          ]
        ]

    conflicts =
      for {st, id} <- sources,
          view <- [nil, snap, partial],
          pid <- [:alice, :bob],
          group <- groups do
        result =
          if view,
            do: Stack.non_mana_cost_conflict_oids(st, pid, id, group, view),
            else: Stack.non_mana_cost_conflict_oids(st, pid, id, group)

        ctx = %{object_id: id, action_ctx: %{non_mana_costs: group}}
        ^result = SpecialActions.conflict_oids(st, pid, ctx, view)
        result
      end

    record("conflicts", conflicts)

    entry = %{
      players: MapSet.new([:alice]),
      filter: :any,
      controller_id: :alice,
      source_object_id: grantor
    }

    any_type = %{snap | rules: %{snap.rules | mana_of_any_type_spells: [entry]}}

    contexts =
      for {st, id} <- sources,
          view <- [nil, snap, partial, any_type],
          pid <- [:alice, :bob],
          fallback <- [nil, %{kind: :spell, chars: nil, saved: true}],
          plan <- [false, true] do
        {Stack.spell_spend_context(st, pid, id, fallback, view),
         Stack.ability_spend_context(st, pid, id, view),
         Stack.live_spell_mana_of_any_type?(st, pid, id, plan, view)}
      end

    record("spending", contexts)
  end

  defp record(name, rows) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(rows, [:deterministic]))
    IO.puts("#{name} #{length(rows)} #{Base.encode16(digest, case: :lower)}")
  end
end

PaymentConstraintsReplay.run()
