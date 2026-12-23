defmodule Preme.NestedUndoTest do
  use ExUnit.Case, async: true

  alias Preme.{CombatState, Engine}
  alias Preme.Stack.UndoDiff

  setup do
    card =
      struct!(Preme.CardDefinition,
        oracle_id: "undo",
        name: "Bear",
        layout: "normal",
        types: [:creature],
        power: 2,
        toughness: 2,
        supported?: true
      )

    player = %{battlefield: [%{card_def: card}]}

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 9,
        players: %{alice: player, bob: player}
      })

    %{state: state}
  end

  # The attack window belongs to turn progression and sequence numbers never rewind.
  test "restore each mutable turn history field", %{state: state} do
    fields =
      Map.from_struct(state.turn_history) |> Map.drop([:attack_window_closed?, :next_cast_seq])

    for {key, value} <- fields do
      changed =
        case value do
          %MapSet{} -> MapSet.new([1])
          %{} -> %{1 => 1}
          [] -> [%{seq: 1}]
          0 -> 1
          other -> flunk("add a mutation for TurnHistory.#{key} (#{inspect(other)})")
        end

      after_state = put_in(state.turn_history, Map.put(state.turn_history, key, changed))

      assert restore(state, after_state).turn_history == state.turn_history,
             "restore TurnHistory.#{key} in stack/undo_diff.ex"
    end
  end

  test "restore player resources", %{state: state} do
    # Mana has its own rollback. Identity, rules limits, turn and departure
    # bookkeeping cannot be reversed by cancelling a payment.
    excluded =
      ~w(id name starting_life mana_pool max_hand_size max_lands_per_turn upkeeps_begun lands_played_this_turn drew_from_empty_library? lost? conceded?)a

    changes = %{life: 18, counters: %{poison: 1}}
    assert_fields(state.players.alice, changes, excluded)

    for {key, value} <- changes do
      after_state = put_in(state.players.alice, Map.put(state.players.alice, key, value))

      assert restore(state, after_state).players == state.players,
             "restore Player.#{key} in stack/undo_diff.ex"
    end
  end

  test "restore attackers and blockers removed by payment", %{state: state} do
    # Declaration flags, attacked player history and damage step belong to combat progression.
    excluded =
      ~w(attackers_declared? attacked_players any_attacker_declared? blockers_declared? damage_step)a

    [a, b] = Map.keys(state.objects)

    changes = %{
      attackers: %{a => {:player, :bob}},
      attacker_defenders: %{a => :bob},
      blockers: %{b => [a]},
      blocked_by: %{a => [b]},
      blocked_attackers: MapSet.new([a]),
      had_first_strike_at_start: MapSet.new([a, b])
    }

    unblocked = %{
      attackers: changes.attackers,
      attacker_defenders: changes.attacker_defenders,
      unblocked_attackers: MapSet.new([a])
    }

    assert_fields(CombatState.new(), Map.merge(changes, unblocked), excluded)

    for attrs <- [changes, unblocked] do
      before = %{state | combat: struct!(CombatState, attrs)}
      assert restore(before, %{state | combat: CombatState.new()}).combat == before.combat
    end
  end

  defp assert_fields(record, changes, excluded) do
    fields = Map.drop(Map.from_struct(record), excluded)

    assert Map.keys(fields) |> Enum.sort() == Enum.sort(Map.keys(changes)),
           "classify #{inspect(record.__struct__)} fields #{inspect(MapSet.symmetric_difference(MapSet.new(Map.keys(fields)), MapSet.new(Map.keys(changes))))} in nested_undo_test.exs for stack/undo_diff.ex"

    for {key, value} <- changes, do: refute(Map.fetch!(fields, key) == value)
  end

  defp restore(before, changed), do: UndoDiff.restore(changed, UndoDiff.between(before, changed))
end
