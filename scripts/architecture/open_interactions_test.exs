# Run explicitly. Both synthetic cases still fail after the rollback repair.
defmodule Preme.OpenInteractionsTest do
  use ExUnit.Case, async: true
  alias Preme.{Effects.VM, Engine, IR.Validator}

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
end
