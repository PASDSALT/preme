defmodule Preme.FirstCombatWindowTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.Engine
  @moduletag :snapshot

  defp board(step) do
    lib = List.duplicate(entry("Island"), 4)

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: step,
        players: %{a: %{battlefield: [entry("Shu Farmer")], library: lib}, b: %{library: lib}}
      })

    [id] = s.zones.battlefield
    [action] = for {:activate_ability, ^id, _} = a <- Engine.legal_actions(s, :a), do: a
    {s, action}
  end

  defp advance(s) do
    {:ok, s, _} = checked_action(s, :a, :pass_priority)
    {:ok, s, _} = checked_action(s, :b, :pass_priority)
    s
  end

  defp closed(s, action) do
    refute action in Engine.legal_actions(s, :a)
    assert {:error, _} = checked_action(s, :a, action)
  end

  test "the controller may tap Shu Farmer in upkeep" do
    {s, action} = board(:upkeep)
    assert {:ok, s, _} = checked_action(s, :a, action)
    s = advance(s)
    assert s.players.a.life == 21
  end

  # CR 506.8a,g. Even an empty declaration closes the window.
  test "choosing no attackers closes the window immediately" do
    {s, action} = board(:beginning_of_combat)
    {:ok, s, _} = checked_action(s, :a, :pass_priority)

    {:awaiting_input, :a, %{kind: :declare_attackers}, s, _} =
      checked_action(s, :b, :pass_priority)

    {:ok, s, _} = checked_action(s, :a, {:respond, %{}})
    assert s.step == :declare_attackers
    closed(s, action)
  end

  # CR 506.8d,g. The restriction does not say "during combat".
  test "an extra combat following a combat with no attackers cannot reopen the window" do
    {s, action} = board(:beginning_of_combat)
    turn = s.turn_number
    s = put_in(s.turn_schedule.extra_phases_after, %{combat: [:combat]})
    {:ok, s, _} = checked_action(s, :a, :pass_priority)

    {:awaiting_input, :a, %{kind: :declare_attackers}, s, _} =
      checked_action(s, :b, :pass_priority)

    {:ok, s, _} = checked_action(s, :a, {:respond, %{}})
    s = advance(s)
    assert s.step == :end_of_combat
    s = advance(s)
    assert s.step == :beginning_of_combat
    assert s.turn_number == turn
    closed(s, action)
  end
end
