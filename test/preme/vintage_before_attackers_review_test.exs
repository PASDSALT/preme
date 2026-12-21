defmodule Preme.VintageBeforeAttackersReviewTest do
  use ExUnit.Case, async: true
  @moduletag :snapshot
  alias Preme.Engine
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]

  defp start(step, names, foes \\ []) do
    library = List.duplicate(entry("Island"), 5)
    player = fn cards -> %{battlefield: Enum.map(cards, &entry/1), library: library} end

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: step,
        players: %{a: player.(names), b: player.(foes)}
      })

    {s, s.zones.battlefield}
  end

  defp action(id), do: {:activate_ability, id, {:line, 1}}

  defp denied(s, player, id) do
    refute action(id) in Engine.legal_actions(s, player)
    assert {:error, _} = checked_action(s, player, action(id))
  end

  test "priority before main permits activation" do
    for step <- [:upkeep, :draw] do
      {s, [id]} = start(step, ["Shu Farmer"])
      assert action(id) in Engine.legal_actions(s, :a)
      done = s |> act(action(id)) |> passes()
      assert done.players.a.life == s.players.a.life + 1
    end
  end

  test "another activation can respond at beginning of combat" do
    {s, [one, two]} = start(:beginning_of_combat, ["Shu Farmer", "Shu Farmer"])
    first = act(s, action(one))
    assert first.objects[one].tapped?
    denied(first, :a, one)
    assert action(two) in Engine.legal_actions(first, :a)
    both = act(first, action(two))
    assert [_, _] = both.zones.stack
    assert both.players.a.life == s.players.a.life
    done = both |> passes() |> passes()
    assert done.players.a.life == s.players.a.life + 2
  end

  test "priority changes hands but the active player's window does not" do
    {s, [mine, theirs]} = start(:precombat_main, ["Shu Farmer"], ["Shu Farmer"])
    assert action(mine) in Engine.legal_actions(s, :a)
    other = act(s, :pass_priority)
    assert other.priority_player_id == :b
    denied(other, :b, theirs)
  end

  test "declaring zero attackers closes the window through second main" do
    {s, [id]} = start(:beginning_of_combat, ["Shu Farmer"])
    assert action(id) in Engine.legal_actions(s, :a)
    late = s |> passes() |> reply(%{})
    assert late.step == :declare_attackers
    denied(late, :a, id)
    main = late |> passes() |> passes()
    assert main.phase == :postcombat_main
    denied(main, :a, id)
  end

  test "holding back a creature does not extend its window" do
    {s, [id, other]} = start(:beginning_of_combat, ["Shu Farmer", "Shu Farmer"])
    late = s |> passes() |> reply(%{other => {:player, :b}})
    refute late.objects[id].tapped?
    denied(late, :a, id)
  end

  test "target choice can be cancelled before sacrifice, damage waits for resolution" do
    {s, [id]} = start(:beginning_of_combat, ["Goblin Firestarter"])
    prompt = act(s, action(id))
    assert prompt.pending_prompt.kind == :choose_targets
    assert reply(prompt, :cancel) == s
    paid = reply(prompt, [{:player, :b}])
    refute id in paid.zones.battlefield
    assert paid.players.b.life == s.players.b.life
    assert passes(paid).players.b.life == s.players.b.life - 1
  end
end
