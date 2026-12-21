defmodule Preme.VintageCompanySecondTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  @moduletag :snapshot

  # CR 506.5, 508.1c, 509.1b-c. Count creatures declared together,
  # even when their individual restrictions or assignments differ.
  test "two restricted attackers enable each other even though vigilance leaves one untapped" do
    {:ok, start, _} =
      Preme.Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :beginning_of_combat,
        players: %{a: %{battlefield: [entry("Trusty Companion"), entry("Loyal Pegasus")]}, b: %{}}
      })

    s = passes(start)
    [dog, pegasus] = s.zones.battlefield

    for id <- [dog, pegasus] do
      assert {:error, _} = checked_action(s, :a, {:respond, %{id => {:player, :b}}})
    end

    attacked = reply(s, %{dog => {:player, :b}, pegasus => {:player, :b}})
    refute attacked.objects[dog].tapped?
    assert attacked.objects[pegasus].tapped?
  end

  test "a flying and a ground blocker can supply company across different attackers" do
    {s, [crow, bear], [pegasus, mogg]} =
      combat(
        [entry("Storm Crow"), entry("Bear Cub")],
        [entry("Loyal Pegasus"), entry("Mogg Flunkies")],
        2
      )

    assert {:error, _} = checked_action(s, :b, {:respond, %{pegasus => crow}})
    assert {:error, _} = checked_action(s, :b, {:respond, %{pegasus => bear, mogg => crow}})
    assert {:ok, _, _} = checked_action(s, :b, {:respond, %{pegasus => crow, mogg => bear}})
  end

  test "two separate blockers satisfy company globally but menace still needs two on the Brute" do
    {s, [brute, bear], [dog, mogg]} =
      combat(
        [entry("Boggart Brute"), entry("Bear Cub")],
        [entry("Trusty Companion"), entry("Mogg Flunkies")],
        2
      )

    assert {:ok, _, _} = checked_action(s, :b, {:respond, %{dog => bear}})
    assert {:error, _} = checked_action(s, :b, {:respond, %{dog => bear, mogg => brute}})
    assert {:ok, _, _} = checked_action(s, :b, {:respond, %{dog => brute, mogg => brute}})
  end

  test "forced blocks cannot require a lone Flunkies but can require a mutually enabling pair" do
    {s, [protector], [mogg]} = combat([entry("Gaea's Protector")], [entry("Mogg Flunkies")])
    assert {:error, _} = checked_action(s, :b, {:respond, %{mogg => protector}})
    assert {:ok, _, _} = checked_action(s, :b, {:respond, %{}})

    {s, [protector], [mogg, pegasus]} =
      combat([entry("Gaea's Protector")], [entry("Mogg Flunkies"), entry("Loyal Pegasus")])

    assert {:error, _} = checked_action(s, :b, {:respond, %{}})

    assert {:ok, _, _} =
             checked_action(s, :b, {:respond, %{mogg => protector, pegasus => protector}})
  end

  # CR 506.4a. The surviving creature remains a blocker through damage.
  test "losing company after declaration does not stop Flunkies killing a Bear Cub" do
    {s, [bear], [mogg, pegasus]} =
      combat([entry("Bear Cub")], [entry("Mogg Flunkies"), entry("Loyal Pegasus")], 1, [
        stat_test_spell(-3)
      ])

    blocked = reply(s, %{mogg => bear, pegasus => bear})
    [spell] = blocked.zones[{:hand, :a}]
    after_spell = blocked |> act({:cast_spell, spell}) |> reply([{:object, pegasus}]) |> passes()
    refute pegasus in after_spell.zones.battlefield
    assert bear in after_spell.zones.battlefield
    damage = passes(after_spell)
    refute bear in damage.zones.battlefield
    assert mogg in damage.zones.battlefield
  end
end
