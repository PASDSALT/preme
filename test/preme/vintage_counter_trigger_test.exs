defmodule Preme.VintageCounterTriggerTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, Engine, EventPipeline, Events, IR.Eval, IR.Validator, Triggers}
  alias Preme.Test.Branch

  defp creature(abilities) do
    %CardDefinition{
      layout: :normal,
      oracle_id: "probe",
      name: "Probe",
      types: [:creature],
      power: 1,
      toughness: 1,
      abilities: abilities,
      supported?: true
    }
  end

  defp game(opts \\ %{}) do
    ab =
      Map.merge(
        %{
          id: {:line, 1},
          line: 1,
          kind: :triggered,
          event: :counters_put,
          counter_kind: "+1/+1",
          filter: {:predicate, {:and, [:permanent, {:type, :creature}]}},
          effect: {:change_life, :gain, :controller, :triggering_event_amount}
        },
        opts
      )

    assert :ok = Validator.validate_ability(ab)

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        step: :precombat_main,
        players: %{a: %{battlefield: [%{card_def: creature([ab])}]}, b: %{}}
      })

    [oid] = state.zones.battlefield
    {state, oid}
  end

  defp put(oid, kind, n, player \\ :a),
    do: %Events.AddCounter{object_id: oid, kind: kind, amount: n, by_player_id: player}

  def done(state, _ctx, events), do: {:ok, state, events}

  defp resolve_state(state) do
    {:ok, stacked, _} = Triggers.flush_pending(state, [], {__MODULE__, :done, %{}})
    start = Branch.start(stacked)
    result = start |> Branch.act(:a, :pass_priority) |> Branch.act(:b, :pass_priority)
    Branch.assert_replay(start, result)
    assert result.state.zones.stack == []
    result.state
  end

  defp resolve(state) do
    resolve_state(state).players.a.life - state.players.a.life
  end

  test "a filtered watcher resolves the matching amount in either order" do
    {state, oid} = game()
    good = put(oid, "+1/+1", 3)
    other = put(oid, "charge", 1)

    for events <- [[good, other], [other, good]] do
      {out, _} = EventPipeline.apply_all(state, events)

      assert [%{triggering_subject: {:object, ^oid}, triggering_event: ^good}] =
               out.pending_triggers

      assert resolve(out) == 3
    end
  end

  test "the same placement must satisfy kind and placer" do
    {state, oid} = game(%{by_you?: true})
    misses = [put(oid, "+1/+1", 2, :b), put(oid, "charge", 1)]
    {out, _} = EventPipeline.apply_all(state, misses)
    assert out.pending_triggers == []
    good = put(oid, "+1/+1", 4)
    {out, _} = EventPipeline.apply_all(state, misses ++ [good])
    assert [%{triggering_event: ^good}] = out.pending_triggers
    assert resolve(out) == 4
  end

  test "one match per batch even with an alternative matcher and multiple eligible placements" do
    {state, oid} =
      game(%{
        event: {:any_of, [:counters_put, {:damage, {:either, :self}}]},
        counter_kind: nil,
        filter: :self
      })

    first = put(oid, "charge", 2)
    second = put(oid, "+1/+1", 3)
    {out, _} = EventPipeline.apply_all(state, [first, second])
    assert [%{triggering_event: ^first}] = out.pending_triggers
    {later, _} = EventPipeline.apply_all(out, [second])
    assert length(later.pending_triggers) == 2
    hit = %Events.DealDamage{source_id: oid, target: {:object, oid}, amount: 1}
    {damaged, _} = EventPipeline.apply_all(resolve_state(out), [hit, hit])
    assert resolve(damaged) == 2
  end

  test "each entering token has its own subject and counter amount" do
    {state, _} = game(%{by_you?: true})

    tokens = %Events.CreateToken{
      controller_id: :a,
      token_def: creature([]),
      amount: 2,
      enters_with_counters: %{"charge" => 1, "+1/+1" => 4}
    }

    {out, events} = EventPipeline.apply_all(state, [tokens])
    ids = for %Events.CreateToken{object_ids: [id]} <- events, do: id
    assert length(ids) == 2

    assert Enum.sort(Enum.map(out.pending_triggers, & &1.triggering_subject)) ==
             Enum.sort(Enum.map(ids, &{:object, &1}))

    for trigger <- out.pending_triggers do
      {:object, id} = trigger.triggering_subject

      assert %{
               amount: 4,
               kind: "+1/+1",
               by_player_id: :a,
               event: %Events.CreateToken{object_ids: [^id]}
             } = trigger.triggering_event
    end

    {opponent, _} = EventPipeline.apply_all(state, [%{tokens | controller_id: :b}])
    assert opponent.pending_triggers == []
  end

  test "entry through a zone change uses the new object and resolves the selected amount" do
    {state, oid} = game(%{by_you?: true})
    move = %Events.MoveZone{object_id: oid, to: {:hand, :a}}
    {away, moved} = EventPipeline.apply_all(state, [move])
    [hand_id] = for %Events.MoveZone{new_object_id: id} <- moved, do: id

    enter = %Events.MoveZone{
      object_id: hand_id,
      x_value: 7,
      meta: %{entry_copy_payments: %{squad: 2}},
      to: :battlefield,
      controller_id: :a,
      enters_with_counters: %{"charge" => 1, "+1/+1" => 3}
    }

    {out, _} = EventPipeline.apply_all(away, [enter])
    [new_id] = out.zones.battlefield

    assert [
             %{
               triggering_subject: {:object, ^new_id},
               x_value: 7,
               triggering_event: %{event: %Events.MoveZone{new_object_id: ^new_id}}
             }
           ] = out.pending_triggers

    [trigger] = out.pending_triggers
    assert {:ok, 2} = Eval.eval_int_checked(out, {:entry_copy_count, :squad}, trigger)
    assert resolve(out) == 3
  end

  test "interleaved placements stay with their own permanent" do
    {state, oid} = game()

    {with_token, events} =
      EventPipeline.apply_all(state, [
        %Events.CreateToken{controller_id: :b, token_def: creature([])}
      ])

    [other] = for %Events.CreateToken{object_ids: [id]} <- events, do: id
    mine = put(oid, "+1/+1", 3)
    theirs = put(other, "+1/+1", 2)
    {out, _} = EventPipeline.apply_all(with_token, [put(oid, "charge", 1), theirs, mine])

    assert Enum.sort(Enum.map(out.pending_triggers, & &1.triggering_event)) ==
             Enum.sort([mine, theirs])
  end

  test "a mixed player trigger resolves both a life loss and a counter addition" do
    {state, _} =
      game(%{
        event: {:any_of, [:life_lost, :player_counters_added]},
        filter: :opponent,
        counter_kind: nil
      })

    for {event, n} <- [
          {%Events.LifeChange{player_id: :b, delta: -3, new_life: 17}, 3},
          {%Events.AddPlayerCounter{player_id: :b, kind: "poison", amount: 2}, 2}
        ] do
      {out, _} = EventPipeline.apply_all(state, [event])
      assert [%{triggering_subject: {:player, :b}}] = out.pending_triggers
      assert resolve(out) == n
    end
  end

  test "an amount reference must be available from every alternative" do
    ab = %{
      id: {:line, 1},
      line: 1,
      kind: :triggered,
      filter: :self,
      event: {:any_of, [:counters_put, :enters_battlefield]},
      effect: {:change_life, :gain, :controller, :triggering_event_amount}
    }

    assert {:error, {:invalid_triggering_event_amount_context, _}} =
             Validator.validate_ability(ab)

    damage = %{
      ab
      | event: {:any_of, [:counters_put, {:damage, {:either, :self}}]},
        effect: {:change_life, :gain, :controller, :triggering_damage_amount}
    }

    assert {:error, {:invalid_triggering_damage_amount_context, _}} =
             Validator.validate_ability(damage)
  end
end
