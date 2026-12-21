defmodule Preme.Review.Event40 do
  use ExUnit.Case

  alias Preme.{
    CardDefinition,
    Effects.VM,
    Engine,
    EventPipeline,
    Events,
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

  # The expected grouping for simultaneous noncombat hits needs rules adjudication.
  @tag :interpretation
  test "simultaneous split damage and sequential control" do
    s = board(:deals_damage, :self, {:change_life, :gain, :controller, :triggering_damage_amount})

    events =
      for i <- [2, 3], do: %Events.DealDamage{source_id: 1, target: {:object, i}, amount: i}

    amounts = fn t -> Enum.map(t.pending_triggers, & &1.triggering_event.amount) end
    seq = Enum.reduce(events, s, fn e, t -> elem(EventPipeline.apply_event(t, e), 0) end)
    assert amounts.(seq) == [2, 3]
    {combat, _} = EventPipeline.apply_all(s, Enum.map(events, &%{&1 | combat?: true}))
    assert amounts.(combat) == [5]
    {split, _} = EventPipeline.apply_all(s, events)
    assert amounts.(split) == [5]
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
end
