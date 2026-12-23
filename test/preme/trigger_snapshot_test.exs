defmodule Preme.TriggerSnapshotTest do
  use ExUnit.Case

  alias Preme.{
    GameObject,
    GameState,
    Player,
    CardDefinition,
    Zones,
    EventPipeline,
    Events,
    Triggers
  }

  defp initial(ab, ids) do
    assert :ok == Preme.IR.Validator.validate_ability(ab)
    players = Map.new([1, 2], &{&1, %Player{id: &1, name: "P#{&1}"}})

    objects =
      Map.new(ids, fn id ->
        abs = if id == 101, do: [ab], else: []

        base = %CardDefinition{
          name: "Creature#{id}",
          layout: "normal",
          oracle_id: "creature#{id}",
          types: [:creature],
          power: 2,
          toughness: 2,
          abilities: abs,
          supported?: true
        }

        {id,
         %GameObject{
           object_id: id,
           entity_id: id,
           owner_id: 1,
           controller_id: 1,
           zone: :battlefield,
           timestamp: id,
           base: base,
           definition_id: base.oracle_id
         }}
      end)

    %GameState{
      players: players,
      objects: objects,
      turn_order: [1, 2],
      active_player_id: 1,
      seed: 1,
      rng: GameState.init_rng(1),
      zones: Map.put(Zones.init([1, 2]), :battlefield, ids)
    }
  end

  defp ability(event),
    do: %{
      kind: :triggered,
      id: 1,
      line: 1,
      event: event,
      filter: :self,
      targets: [],
      effect: {:draw_cards, :controller, 1}
    }

  defp death(id),
    do: %Events.MoveZone{object_id: id, from: :battlefield, to: {:graveyard, 1}, reason: :destroy}

  def done(state, _, events), do: {state, events}

  for {label, ids, op, n, expected} <- [
        {"control, unchanged truth", [101, 102], :gte, 1, 1},
        {"control, false throughout", [101], :gte, 2, 0},
        {"last creature dies while controller has one creature", [101], :gte, 1, 1},
        {"death cannot retroactively enable the trigger", [101, 102], :eq, 1, 0}
      ] do
    test "CR 603.10a trigger-time predicate " <> label do
      cond_expr =
        {:any_player_satisfies, :any_player,
         {:controls_count_cmp, {:type, :creature}, unquote(op), unquote(n)}}

      state = initial(Map.put(ability(:dies), :trigger_condition, cond_expr), unquote(ids))

      assert Triggers.evaluate_condition(state, cond_expr, %{
               controller_id: 1,
               source_object_id: 101
             }) == (unquote(expected) == 1)

      {s, events} = EventPipeline.apply_event(state, death(101))
      assert Map.has_key?(s.lki, 101)
      {placed, _} = Triggers.flush_pending(s, events, {__MODULE__, :done, %{}})

      assert {length(s.pending_triggers), length(Zones.ids(placed, :stack))} ==
               {unquote(expected), unquote(expected)}
    end
  end

  test "departure and return observe separate identities but check losses on the live board" do
    before = initial(ability({:any_of, [:leaves_battlefield, :enters_battlefield]}), [101])
    before = put_in(before.objects[101].controller_id, 2)
    returned = %{before.objects[101] | object_id: 103, controller_id: 1, timestamp: 103}

    live = %{
      before
      | objects: %{103 => returned},
        zones: Map.put(before.zones, :battlefield, [103])
    }

    leave = %Events.MoveZone{from: :battlefield, to: :exile, object_id: 101, new_object_id: 102}
    enter = %Events.MoveZone{from: :exile, to: :battlefield, object_id: 102, new_object_id: 103}

    for lost? <- [true, false] do
      after_state = put_in(live.players[2].lost?, lost?)
      {out, _} = Triggers.collect(before, [leave, enter], after_state)
      by_source = Map.new(out.pending_triggers, &{&1.source_object_id, &1})
      assert %{controller_id: 1, source_entity_id: 101} = by_source[103]

      if lost? do
        assert length(out.pending_triggers) == 1
        refute by_source[101]
      else
        assert length(out.pending_triggers) == 2
        %{chars: chars, rules: rules} = Preme.Characteristics.snapshot(out)

        for viewer <- [1, 2] do
          summary = fn id ->
            Preme.Projection.Details.render_trigger_summary(
              out,
              chars,
              rules,
              by_source[id],
              viewer
            )
          end

          assert %{source_object_id: nil, source_name: "Creature101"} = summary.(101)
          assert %{source_object_id: 103, source_name: "Creature101"} = summary.(103)
        end

        assert %{
                 controller_id: 2,
                 source_entity_id: 101
               } = by_source[101]
      end
    end
  end

  test "simultaneous deaths check the same battlefield and keep the intervening condition" do
    condition =
      {:any_player_satisfies, :any_player, {:controls_count_cmp, {:type, :creature}, :eq, 2}}

    ab = Map.put(ability(:dies), :condition, condition)

    for order <- [[101, 102], [102, 101]] do
      state = initial(ab, order)
      {after_deaths, _} = EventPipeline.apply_all(state, Enum.map(order, &death/1))
      assert [%{condition: ^condition}] = after_deaths.pending_triggers

      refute Triggers.evaluate_condition(after_deaths, condition, %{
               controller_id: 1,
               source_object_id: 101
             })
    end
  end

  test "CR 603.2c a single death matching two branches still names one event and subject" do
    for matcher <- [:dies, :leaves_battlefield, {:any_of, [:dies, :leaves_battlefield]}] do
      {s, _} = EventPipeline.apply_event(initial(ability(matcher), [101]), death(101))
      assert length(s.pending_triggers) == 1, inspect({matcher, length(s.pending_triggers)})
    end
  end

  for {label, event, starting, counts, expected} <- [
        {"one event removes both", :last_time_counter_removed, 2, [2], 1},
        {"two removals leave one", :last_time_counter_removed, 3, [1, 1], 0},
        {"ordinary time triggers count each counter", :time_counter_removed, 2, [1, 1], 2},
        {"simultaneous split removal only removes the last counter once",
         :last_time_counter_removed, 2, [1, 1], 1}
      ] do
    test "CR 702 time counters " <> label do
      starting = unquote(starting)
      state = initial(ability(unquote(event)), [101])
      state = put_in(state.objects[101].counters, %{"time" => starting})

      removals =
        for amount <- unquote(counts),
            do: %Events.RemoveCounter{object_id: 101, kind: "time", amount: amount}

      {s, evs} = EventPipeline.apply_all(state, removals)
      assert Map.get(s.objects[101].counters, "time", 0) == starting - 2
      assert length(s.pending_triggers) == unquote(expected)

      if unquote(expected) == 1 do
        {placed, _} = Triggers.flush_pending(s, evs, {__MODULE__, :done, %{}})
        assert length(Zones.ids(placed, :stack)) == 1
      end
    end
  end

  test "each departure is distinct even when two alternatives match" do
    ab = %{
      ability({:any_of, [:leaves_battlefield, :dies]})
      | filter: {:predicate, {:type, :creature}}
    }

    {state, _} = EventPipeline.apply_all(initial(ab, [101, 102]), [death(101), death(102)])

    assert Enum.sort(Enum.map(state.pending_triggers, & &1.triggering_subject)) == [
             {:object, 101},
             {:object, 102}
           ]
  end

  test "the second draw is still one draw across overlapping alternatives" do
    ab = %{ability({:any_of, [:draws_card, {:nth_card_drawn, 2}]}) | filter: :controller}
    s = initial(ab, [101, 102, 103]) |> in_zone([102, 103], {:library, 1})

    Enum.reduce(1..2, s, fn n, state ->
      {next, _} = EventPipeline.apply_event(state, %Events.DrawCard{player_id: 1})
      assert length(next.pending_triggers) == n
      next
    end)
  end

  test "the first-cycle limit applies to a card's own trigger" do
    ab = Map.merge(ability(:cycled), %{source_zones: [:graveyard], first_time_each_turn?: true})
    s = initial(ab, [101, 102]) |> in_zone([101, 102], {:hand, 1})
    s = put_in(s.objects[102].base.abilities, [ab])

    Enum.reduce([101, 102], s, fn id, state ->
      {next, _} =
        EventPipeline.apply_event(state, %Events.DiscardCard{
          player_id: 1,
          object_id: id,
          reason: :cycling
        })

      assert length(next.pending_triggers) == 1
      next
    end)
  end

  defp in_zone(state, ids, zone) do
    zones = state.zones |> Map.put(zone, ids) |> Map.update!(:battlefield, &(&1 -- ids))
    Enum.reduce(ids, %{state | zones: zones}, fn id, s -> put_in(s.objects[id].zone, zone) end)
  end

  test "one or more energy is counted once per recipient in a batch only" do
    ab = Map.merge(ability(:player_counters_added), %{filter: :any, counter_kind: "energy"})
    s = initial(ab, [101])

    gains =
      for {pid, n} <- [{1, 1}, {2, 2}, {1, 2}],
          do: %Events.AddPlayerCounter{
            player_id: pid,
            by_player_id: pid,
            kind: "energy",
            amount: n
          }

    {batch, events} = EventPipeline.apply_all(s, gains)
    assert Enum.filter(events, &is_struct(&1, Events.AddPlayerCounter)) == gains

    assert Enum.sort(
             for t <- batch.pending_triggers,
                 do: {t.triggering_subject, t.triggering_event.amount}
           ) == [{{:player, 1}, 3}, {{:player, 2}, 2}]

    separate = Enum.reduce(gains, s, fn e, acc -> elem(EventPipeline.apply_event(acc, e), 0) end)
    assert separate.players == batch.players
    assert length(separate.pending_triggers) == 3
  end

  test "damage matches keep hit positions, live limits and recipient-before-source totals" do
    hit = ability({:damage, {:combat, :player}})
    limited = Map.merge(hit, %{id: 2, max_triggers_per_turn: 1})
    tap = %{ability(:becomes_tapped) | id: 3}
    total = %{ability({:damage, {:either, :any}}) | id: 4}
    hurt = %{ability({:damage, {:either, :self}}) | id: 5}

    for ab <- [limited, tap, total, hurt],
        do: assert(:ok == Preme.IR.Validator.validate_ability(ab))

    state = initial(hit, [101, 102])
    state = put_in(state.objects[101].base.abilities, [hit, limited, tap, total])
    state = put_in(state.objects[102].base.abilities, [hurt])
    first = %Events.DealDamage{source_id: 101, target: {:player, 2}, amount: 1, combat?: true}

    events = [
      first,
      %Events.TapPermanent{object_id: 101, player_id: 1},
      first,
      %{first | target: {:object, 102}}
    ]

    {out, _} = EventPipeline.apply_all(state, events)

    queued =
      for t <- out.pending_triggers, do: {t.ability_id, Map.get(t.triggering_event, :amount)}

    assert queued == [{1, 1}, {2, 1}, {3, nil}, {1, 1}, {5, 1}, {4, 3}]
  end

  test "IR event registry and occurrence definitions agree for every ordinary atom" do
    atoms = Preme.IR.TriggerReferences.base_events() -- [:state_trigger]
    compound = [:damage, :nth_card_drawn, :attacks_with_count, :step_begins]
    assert Enum.sort(atoms ++ compound) == Enum.sort(Triggers.Definition.matchers())
  end

  test "IR rejects mixed units before scheduling in either order" do
    damage =
      for a <- [{:damage, {:either, :any}}, {:damage, {:combat, :any}}],
          b <- [{:damage, {:combat, :player}}, {:damage, {:combat, :creature}}],
          do: [a, b]

    departures = for a <- [:dies, :leaves_battlefield, :sacrificed], do: [a, :sacrificed_batch]

    combat = [
      [:blocks, :blocks_creature],
      [:becomes_blocked, :becomes_blocked_by],
      [:attacks, {:attacks_with_count, 2}]
    ]

    for pair <- damage ++ departures ++ combat,
        arms <- [pair, Enum.reverse(pair), [:becomes_tapped | pair]] do
      assert {:error, {:ambiguous_trigger_grouping, ^arms}} =
               Preme.IR.Validator.validate_ability(ability({:any_of, arms}))
    end
  end

  test "Archfiend of Ifnir ruling, April 18 2017, one trigger per discard including cycling" do
    for arms <- [[:cycled, :discards_card], [:discards_card, :cycled]] do
      ab = %{ability({:any_of, arms}) | filter: :controller}
      cycle = %{ability(:cycled) | id: 2, filter: :controller}
      state = initial(ab, [101, 102, 103, 104]) |> in_zone([102, 103, 104], {:hand, 1})
      state = put_in(state.objects[101].base.abilities, [ab, cycle])

      discards =
        for {id, reason} <- [{102, :cycling}, {103, :effect}, {104, :cycling}],
            do: %Events.DiscardCard{player_id: 1, object_id: id, reason: reason}

      {out, events} = EventPipeline.apply_all(state, discards)
      assert Enum.count(events, &is_struct(&1, Events.CardCycled)) == 2
      assert Enum.map(out.pending_triggers, & &1.ability_id) == [1, 2, 1, 1, 2]

      assert for(
               %{
                 ability_id: 1,
                 triggering_event: %Events.DiscardCard{} = ev,
                 triggering_subject: {:object, id}
               } <- out.pending_triggers,
               id == ev.new_object_id,
               do: ev.object_id
             ) == [102, 103, 104]
    end
  end

  test "leaving observer sees each sacrifice and the first move per controller in order" do
    ab = %{ability(:sacrificed_batch) | filter: {:predicate, :any}}
    single = %{ability({:any_of, [:dies, :sacrificed]}) | id: 2, filter: {:predicate, :any}}
    state = initial(ab, [101, 102, 103])
    state = put_in(state.objects[101].base.abilities, [ab, single])
    state = put_in(state.objects[102].controller_id, 2)
    moves = for id <- [102, 101, 103], do: %{death(id) | reason: :sacrifice}
    {out, _} = EventPipeline.apply_all(state, moves)

    assert for(
             t <- out.pending_triggers,
             do: {t.ability_id, t.triggering_subject, t.triggering_event.object_id}
           ) ==
             [
               {2, {:object, 102}, 102},
               {2, {:object, 101}, 101},
               {2, {:object, 103}, 103},
               {1, {:player, 2}, 102},
               {1, {:player, 1}, 101}
             ]
  end
end
