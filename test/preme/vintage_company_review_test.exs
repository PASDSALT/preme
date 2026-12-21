defmodule Preme.VintageCompanyReviewTest do
  use ExUnit.Case, async: true
  @moduletag :snapshot
  import Preme.Test.Vintage
  alias Preme.Engine

  test "a second opponent counts and an idle ally does not" do
    lib = List.duplicate(entry("Island"), 6)

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b, :c],
        active_player_id: :a,
        step: :beginning_of_combat,
        players: %{
          a: %{
            battlefield:
              Enum.map(["Trusty Companion", "Jackal Familiar", "Grizzly Bears"], &entry/1),
            library: lib
          },
          b: %{library: lib},
          c: %{library: lib}
        }
      })

    [v, j, g] = s.zones.battlefield
    {:ok, s, _} = checked_action(s, :a, :pass_priority)
    {:ok, s, _} = checked_action(s, :b, :pass_priority)

    {:awaiting_input, :a, %{kind: :declare_attackers}, s, _} =
      checked_action(s, :c, :pass_priority)

    for id <- [v, j] do
      assert {:error, _} = checked_action(s, :a, {:respond, %{id => {:player, :b}}})
    end

    assert {:ok, _, _} = checked_action(s, :a, {:respond, %{g => {:player, :b}}})

    assert {:ok, out, _} =
             checked_action(s, :a, {:respond, %{v => {:player, :b}, j => {:player, :c}}})

    refute out.objects[v].tapped?
    assert out.objects[j].tapped?
  end

  test "count declared blockers across attackers while still enforcing flying" do
    {s, [air, ground], [p, j]} =
      combat(
        [entry("Wind Drake"), entry("Grizzly Bears")],
        [entry("Loyal Pegasus"), entry("Jackal Familiar")],
        2
      )

    rejected(s, %{p => air})
    rejected(s, %{p => ground, j => air})
    accepted(s, %{p => air, j => ground})
    accepted(s, %{p => ground, j => ground})
  end

  test "attack restriction leaves a solitary block legal" do
    {s, [a], [b]} = combat([entry("Grizzly Bears")], [entry("Bonded Construct")])
    accepted(s, %{b => a})
  end

  test "joint feasibility determines compulsory blocks" do
    attacker = entry("Gaea's Protector")
    blocker = entry("Ember Beast")
    {s, [a], [b]} = combat([attacker], [blocker])
    rejected(s, %{b => a})
    accepted(s, %{})
    {s, [a], [b, c]} = combat([attacker], [blocker, blocker])
    rejected(s, %{})
    accepted(s, %{b => a, c => a})
  end

  defp accepted(s, map) do
    assert {:ok, _, _} = checked_action(s, :b, {:respond, map})
  end

  defp rejected(s, map) do
    assert {:error, _} = checked_action(s, :b, {:respond, map})
  end
end
