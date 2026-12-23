defmodule Preme.TriggerContractTest do
  use ExUnit.Case

  alias Preme.{
    CardDefinition,
    Effects.VM,
    Engine,
    EventPipeline,
    Events,
    IR.TriggerReferences,
    IR.Validator,
    Stack,
    Triggers,
    Zones
  }

  defp board(event, filter, effect) do
    ab = %{kind: :triggered, id: :watch, line: 1, event: event, filter: filter, effect: effect}
    assert :ok = Validator.validate_ability(ab)

    [a, b, c, d] =
      for i <- 1..4,
          do: %{
            card_def: %CardDefinition{
              oracle_id: "id#{i}",
              name: "card#{i}",
              layout: "normal",
              types: [:creature],
              power: 5,
              toughness: 5,
              abilities: if(i == 1, do: [ab], else: []),
              supported?: true
            }
          }

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        players: %{a: %{battlefield: [a], hand: [d]}, b: %{battlefield: [b, c]}}
      })

    assert [1, 2, 3] = s.zones.battlefield
    assert [4] = Zones.ids(s, {:hand, :a})
    s
  end

  def done(s, _, _), do: s

  defp placed(s, event) do
    {t, _} = Triggers.collect(s, [event], s)
    resolve_pending(t)
  end

  defp resolve_pending(t) do
    assert [_] = t.pending_triggers
    u = Triggers.flush_pending(t, [], {__MODULE__, :done, %{}})
    oid = Zones.top(u, :stack)
    sd = u.objects[oid].stack_data
    {_, v, _} = Stack.resolve_top(u, [])
    {sd, v}
  end

  test "exploring player's reference survives placement" do
    effect = {:change_life, :gain, :triggering_player, 2}
    filter = {:predicate, :any}
    s = board(:turned_face_up, filter, effect)
    {sd, v} = placed(s, %Events.TurnedFaceUp{object_id: 2, player_id: :b})
    assert {sd.triggering_player_id, v.players.b.life} == {:b, 22}
    t = board(:explores, filter, effect)
    op = {:explore, :self, 1}
    assert :ok = Validator.validate_effect(op)
    assert {:ok, after_explore, events} = VM.run(t, op, %{source_object_id: 2, controller_id: :b})

    assert Enum.any?(
             events,
             &match?(%Events.ExploreCompleted{object_id: 2, controller_id: :b}, &1)
           )

    {sd, v} = resolve_pending(after_explore)
    assert {sd.triggering_player_id, v.players.b.life} == {:b, 22}
  end

  test "foretold card reference survives placement" do
    effect = {:move_zone, :triggering_object, :hand, %{from: :exile}}
    t = board(:foretold, :controller, effect)

    {u, events} =
      EventPipeline.apply_event(t, %Events.MoveZone{
        object_id: 4,
        from: {:hand, :a},
        to: :exile,
        controller_id: :a,
        reason: :foretell
      })

    [new_id] = Zones.ids(u, :exile)
    assert Enum.any?(events, &match?(%Events.CardForetold{object_id: ^new_id, player_id: :a}, &1))
    {sd, v} = resolve_pending(u)
    assert {sd.triggering_object_id, Zones.ids(v, {:hand, :a}) != []} == {new_id, true}
  end

  test "batch sacrifice with no unique object must reject singular reference" do
    ab = %{
      kind: :triggered,
      id: :watch,
      line: 1,
      event: :sacrificed_batch,
      filter: {:predicate, :any},
      effect: {:move_zone, :triggering_object, :hand, %{from: :graveyard}}
    }

    assert :ok = Validator.validate_ability(%{ab | event: :sacrificed})
    t = board(ab.event, ab.filter, {:change_life, :gain, :triggering_player, 1})

    {u, _} =
      EventPipeline.apply_all(
        t,
        for i <- [2, 3] do
          %Events.MoveZone{
            object_id: i,
            from: :battlefield,
            to: {:graveyard, :b},
            reason: :sacrifice
          }
        end
      )

    {sd, v} = resolve_pending(u)

    assert {sd.triggering_player_id, sd.triggering_object_id,
            length(Zones.ids(v, {:graveyard, :b}))} == {:b, nil, 2}

    assert v.players.b.life == 21
    assert {:error, _} = Validator.validate_ability(ab)
  end

  test "investigation names the player even when multiple Clues are created" do
    for ids <- [[], [2], [2, 3]] do
      s = board(:investigate, :opponent, {:change_life, :gain, :triggering_player, 1})
      {sd, v} = placed(s, %Events.Investigate{player_id: :b, object_ids: ids})
      assert {sd.triggering_player_id, sd.triggering_object_id, v.players.b.life} == {:b, nil, 21}
    end

    assert {:error, {:invalid_triggering_object_context, _}} =
             Validator.validate_ability(%{
               kind: :triggered,
               id: :watch,
               line: 1,
               event: :investigate,
               filter: :any,
               effect: {:destroy, :triggering_object}
             })
  end

  test "ceasing to exist uses the departing permanent's controller" do
    s =
      board(:leaves_battlefield, {:predicate, :any}, {:change_life, :gain, :triggering_player, 1})

    {t, _} = EventPipeline.apply_event(s, %Events.CeaseToExist{object_id: 2})
    {sd, v} = resolve_pending(t)
    assert {sd.triggering_object_id, sd.triggering_player_id, v.players.b.life} == {2, :b, 21}
  end

  @attack %Events.DeclareAttackers{player_id: :a, attackers: %{1 => {:player, :b}}}
  @block %Events.DeclareBlockers{player_id: :b, blockers: %{2 => [1]}}
  @draw %Events.DrawCard{player_id: :b, draw_number: 2}
  @time %Events.RemoveCounter{object_id: 1, kind: "time"}
  @hit %Events.DealDamage{source_id: 1, target: {:object, 2}, amount: 2, combat?: true}
  @pred {:predicate, :any}

  # Each row names the actual object and player the ability may use.
  # Keep these expectations independent of the validator's event declarations.
  @cases [
    {:attacks, :self, @attack, 1, :b},
    {:attacks_alone, :self, @attack, 1, nil},
    {{:attacks_with_count, 1}, :controller, @attack, nil, :a},
    {:blocks, @pred, @block, 2, nil},
    {:becomes_blocked, :self, @block, 1, nil},
    {:blocks_creature, @pred, @block, 1, nil},
    {:becomes_blocked_by, :self, @block, 2, nil},
    {{:damage, {:combat, :creature}}, :self, @hit, 2, nil},
    {{:damage, {:combat, :player}}, :self, %{@hit | target: {:player, :b}}, 1, :b},
    {{:damage, {:either, :any}}, :self, %{@hit | combat?: false}, 1, nil},
    {{:damage, {:combat, :any}}, :self, @hit, 1, nil},
    {{:damage, {:either, :self}}, :self, %{@hit | source_id: 2, target: {:object, 1}}, 1, nil},
    {:life_gained, :any, %Events.LifeChange{player_id: :b, delta: 1, new_life: 21}, nil, :b},
    {:life_lost, :any, %Events.LifeChange{player_id: :b, delta: -1, new_life: 19}, nil, :b},
    {:draws_card, :any, @draw, nil, :b},
    {{:nth_card_drawn, 2}, :any, @draw, nil, :b},
    {{:step_begins, :upkeep}, :any, %Events.StepChanged{phase: :beginning, step: :upkeep}, nil,
     :a},
    {:activates_nonmana_ability, :any,
     %Events.ActivateAbility{
       player_id: :b,
       source_object_id: 2,
       ability_id: :foo,
       stack_object_id: 3
     }, nil, :b},
    {:cast_spell, :any, %Events.CastSpell{player_id: :b, object_id: 2}, 2, :b},
    {:becomes_targeted, :self,
     %Events.BecomesTargeted{target_ref: {:object, 1}, stack_object_id: 3, controller_id: :b}, 3,
     :b},
    {:becomes_tapped, @pred, %Events.TapPermanent{player_id: :b, object_id: 2, changed?: true}, 2,
     nil},
    {:becomes_untapped, @pred,
     %Events.UntapPermanent{player_id: :b, object_id: 2, changed?: true}, 2, nil},
    {:counters_put, @pred, %Events.AddCounter{object_id: 2, kind: "+1/+1"}, 2, nil},
    {:player_counters_added, :any, %Events.AddPlayerCounter{player_id: :b, kind: "energy"}, nil,
     :b},
    {:discards_card, :any, %Events.DiscardCard{player_id: :b, object_id: 7, new_object_id: 3}, 3,
     :b},
    {:cycled, :any, %Events.CardCycled{player_id: :b, object_id: 7, new_object_id: 3}, 3, :b},
    {:became_plotted, :self, %Events.BecamePlotted{player_id: :a, object_id: 1}, 1, :a},
    {:time_counter_removed, :self, @time, 1, nil},
    {:last_time_counter_removed, :self, @time, 1, nil},
    {:enters_battlefield, @pred,
     %Events.MoveZone{from: :exile, to: :battlefield, object_id: 7, new_object_id: 2}, 2, nil}
  ]

  for event <- [:dies, :sacrificed, :leaves_battlefield] do
    test "#{event} uses the old identity and controller" do
      s = board(unquote(event), @pred, {:change_life, :gain, :triggering_player, 1})

      {t, _} =
        EventPipeline.apply_event(s, %Events.MoveZone{
          object_id: 2,
          from: :battlefield,
          to: {:graveyard, :b},
          reason: :sacrifice
        })

      {sd, v} = resolve_pending(t)
      assert {sd.triggering_object_id, sd.triggering_player_id, v.players.b.life} == {2, :b, 21}
    end
  end

  test "each registered event has expectations and alternatives guarantee only shared references" do
    expected =
      for {event, _, _, oid, pid} <- @cases, into: %{}, do: {event, {oid != nil, pid != nil}}

    expected =
      Map.merge(expected, %{
        dies: {true, true},
        sacrificed: {true, true},
        leaves_battlefield: {true, true},
        foretold: {true, true},
        explores: {true, true},
        turned_face_up: {true, true},
        investigate: {false, true},
        sacrificed_batch: {false, true},
        state_trigger: {false, false}
      })
      |> Map.put({:damage, {:noncombat, :opponent}}, {false, false})

    assert MapSet.new(TriggerReferences.base_events()) ==
             MapSet.new(Enum.filter(Map.keys(expected), &is_atom/1))

    for {event, refs} <- expected, do: assert_refs(event, refs)
    alternatives = Map.delete(expected, :state_trigger)

    sources = [
      {:damage, {:combat, :player}},
      {:damage, {:combat, :any}},
      {:damage, {:either, :any}}
    ]

    recipients = [{:damage, {:combat, :creature}}, {:damage, {:either, :self}}]

    for {a, {ao, ap}} <- alternatives, {b, {bo, bp}} <- alternatives, a != b do
      roles_disagree = (a in sources and b in recipients) or (b in sources and a in recipients)
      assert_refs({:any_of, [a, b]}, {ao and bo and not roles_disagree, ap and bp})
    end
  end

  defp assert_refs(event, expected) do
    refs = TriggerReferences.trigger_event_refs(event)

    assert {event, refs.allow_object?, refs.allow_player?} ==
             {event, elem(expected, 0), elem(expected, 1)}
  end

  for {event, filter, payload, oid, pid} <- @cases do
    test "references for #{inspect(event)}" do
      check_references(unquote(Macro.escape({event, filter, payload, oid, pid})))
    end
  end

  defp check_references({event, filter, payload, oid, pid}) do
    effect = {:change_life, :gain, if(pid, do: :triggering_player, else: :controller), 1}
    s = board(event, filter, effect)
    {sd, v} = placed(s, payload)
    if is_integer(oid), do: assert(sd.triggering_object_id == oid)
    if pid, do: assert(sd.triggering_player_id == pid)
    assert v.players[pid || :a].life == 21
  end
end
