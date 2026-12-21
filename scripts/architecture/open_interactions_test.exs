# Run explicitly against the cycle 36 reference. Three of six cases should fail.
defmodule Preme.OpenInteractionsTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Effects.VM, Engine, IR.Validator}
  alias Preme.Test.Branch

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  defp game do
    players = %{
      a: %{
        hand: [free("Unsummon"), entry("Shivan Dragon"), free("Greenwheel Liberator")],
        battlefield: Enum.map(["Lotus Petal", "Lotus Petal", "Bear Cub"], &entry/1)
      },
      b: %{}
    }

    {:ok, state, _} =
      Engine.from_setup(%{turn_order: [:a, :b], step: :precombat_main, players: players})

    [first, second, cub] = state.zones.battlefield
    [bounce, dragon, liberator] = state.zones[{:hand, :a}]

    {Branch.start(state),
     %{
       first: first,
       second: second,
       cub: cub,
       bounce: bounce,
       dragon: dragon,
       liberator: liberator
     }}
  end

  defp activate(branch, id) do
    ability =
      Enum.find(
        Characteristics.get!(branch.state, id).abilities,
        &Characteristics.mana_ability?/1
      )

    Branch.act(branch, :a, {:activate_mana_ability, id, ability.id})
  end

  defp pass_both(branch),
    do: branch |> Branch.act(:a, :pass_priority) |> Branch.act(:b, :pass_priority)

  test "the next instruction sees the outer binding again" do
    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        step: :precombat_main,
        players: %{a: %{}, b: %{}}
      })

    gain = {:change_life, :gain, :controller, {:var_int, :n}}
    effect = {:let_int, :n, 2, {:seq, [{:let_int, :n, 3, gain}, gain]}}
    assert :ok = Validator.validate_effect(effect)
    assert {:ok, out, _} = VM.run(s, effect, %{controller_id: :a})
    assert out.players.a.life - s.players.a.life == 5
  end

  test "a filtered watcher receives the matching counter event in either order" do
    ab = %{
      id: {:line, 1},
      line: 1,
      kind: :triggered,
      event: :counters_put,
      counter_kind: "+1/+1",
      filter: {:predicate, {:and, [:permanent, {:type, :creature}]}},
      effect: {:change_life, :gain, :controller, :triggering_event_amount}
    }

    assert :ok = Validator.validate_ability(ab)

    c = %Preme.CardDefinition{
      layout: :normal,
      oracle_id: "probe",
      name: "Probe",
      types: [:creature],
      power: 1,
      toughness: 1,
      abilities: [ab],
      supported?: true
    }

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        step: :precombat_main,
        players: %{a: %{battlefield: [%{card_def: c}]}, b: %{}}
      })

    [oid] = s.zones.battlefield

    evs =
      for {k, n} <- [{"charge", 1}, {"+1/+1", 3}],
          do: %Preme.Events.AddCounter{object_id: oid, amount: n, kind: k, by_player_id: :a}

    for events <- [Enum.reverse(evs), evs] do
      {out, _} = Preme.EventPipeline.apply_all(s, events)
      assert [trigger] = out.pending_triggers
      assert %{kind: "+1/+1", amount: 3} = trigger.triggering_event
    end
  end

  defp observation(s, ids) do
    %{
      next_counters: counters(Branch.start(s), ids),
      battlefield: s.zones.battlefield,
      mana: s.players.a.mana_pool,
      hand: s.zones[{:hand, :a}],
      departures: s.turn_history.permanent_departures
    }
  end

  defp counters(branch, ids) do
    out = branch |> Branch.act(:a, {:cast_spell, ids.liberator}) |> pass_both()
    [id] = out.state.zones.battlefield -- [ids.first, ids.second, ids.cub]
    Map.get(out.state.objects[id].counters, "+1/+1", 0)
  end

  for keep <- [:first, :second], prior <- [false, true] do
    test "keeping the #{keep} sacrifice agrees with paying only that one, prior departure #{prior}" do
      {start, ids} = game()

      before =
        if unquote(prior) do
          start
          |> Branch.act(:a, {:cast_spell, ids.bounce})
          |> Branch.reply([{:object, ids.cub}])
          |> pass_both()
        else
          start
        end

      paying = Branch.act(before, :a, {:cast_spell, ids.dragon})
      retained = Map.fetch!(ids, unquote(keep))
      color = if retained == ids.first, do: :G, else: :R
      cancel = {:cancel, keep: [retained]}
      single = paying |> activate(retained) |> Branch.reply(color) |> Branch.reply(cancel)

      both =
        paying
        |> activate(ids.first)
        |> Branch.reply(:G)
        |> activate(ids.second)
        |> Branch.reply(:R)
        |> Branch.reply(cancel)

      assert counters(single, ids) == 2
      Branch.assert_same(both, single, &observation(&1, ids))
    end
  end
end
