defmodule Preme.VintageAttackingTokensTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Engine, Events}

  # CR 508.4a, 800.4b. The opponent left after the copy was accepted.
  # The surviving player still creates the token. It enters outside combat.
  test "conceding during a destination choice removes both stale destinations" do
    {choice, source} = attack([:a, :b, :c], [:c])
    pending = answer(choice, true)
    assert_destination(pending, :c)
    {out, _} = act(pending, :c, :concede)
    assert_cleanup(out, source, 0)
  end

  test "an accepted copy survives a concession before the next opponent's yes or no" do
    {choice, source} = attack([:a, :b, :c, :d], [])
    pending = answer(choice, true)
    {lost, _} = act(pending, :c, :concede)
    assert %{kind: :confirm_may, options: %{opponent_id: :d}} = lost.pending_prompt
    assert_cleanup(answer(lost, false), source, 0)
    assert_cleanup(answer(lost, true), source, 1)
  end

  test "the first destination can disappear while a second one is being chosen" do
    {choice, source} = attack([:a, :b, :c, :d], [:c, :d])
    first = choice |> answer(true) |> answer(true)
    [player, walker] = assert_destination(first, :c)

    for pick <- [player, walker] do
      second = answer(first, pick)
      assert_destination(second, :d)
      {lost, _} = act(second, :c, :concede)
      assert_destination(lost, :d)
      assert_cleanup(answer(lost, {:player, :d}), source, 1)
    end
  end

  defp assert_destination(state, opponent) do
    assert %{
             kind: :choose_option,
             player_id: :a,
             options: %{reason: :myriad_attack, opponent_id: ^opponent, options: choices}
           } =
             state.pending_prompt

    assert [{:player, ^opponent}, {:object, id}] = choices
    assert state.objects[id].controller_id == opponent
    choices
  end

  defp attack(seats, walkers) do
    jace = Map.put(entry("Jace Beleren"), :counters, %{"loyalty" => 3})

    players =
      Map.new(seats, fn p ->
        field =
          cond do
            p == :a -> [entry("Warchief Giant")]
            p in walkers -> [jace]
            true -> []
          end

        {p, %{battlefield: field}}
      end)

    assert {:ok, s, _} =
             Engine.from_setup(%{turn_order: seats, players: players, step: :beginning_of_combat})

    [source | _] = s.zones.battlefield
    {s, _} = pass_round(s)
    {choice, _} = s |> answer(%{source => {:player, :b}}) |> pass_round()
    assert %{kind: :confirm_may, options: %{opponent_id: :c}} = choice.pending_prompt
    {choice, source}
  end

  defp assert_cleanup(s, source, extra) do
    assert is_nil(s.pending_prompt)
    assert s.zones.stack == []
    assert s.players.c.lost?
    copies = Enum.filter(s.zones.battlefield, &(s.objects[&1].kind == :token))
    assert length(copies) == 1 + extra

    for id <- copies do
      assert %{owner_id: :a, controller_id: :a, tapped?: true} = s.objects[id]
    end

    assert s.combat.attackers[source] == {:player, :b}

    assert Map.keys(s.combat.attackers) |> Enum.sort() ==
             Enum.sort(Map.keys(s.combat.attacker_defenders))

    assert Enum.sort(Map.values(s.combat.attacker_defenders)) == [:b] ++ List.duplicate(:d, extra)
    assert Enum.count(copies, &Map.has_key?(s.combat.attackers, &1)) == extra
    ending = reach_end(s, 24)
    assert [_] = ending.zones.stack
    assert ending.players.b.life == 15
    if extra > 0, do: assert(ending.players.d.life == 15)
    {out, evs} = pass_round(ending)
    exiles = for %Events.MoveZone{object_id: id, from: :battlefield, to: :exile} <- evs, do: id
    assert Enum.sort(exiles) == Enum.sort(copies)
    assert source in out.zones.battlefield
  end

  defp reach_end(%{step: :end_of_combat} = state, _), do: state
  defp reach_end(_, 0), do: flunk("Did not reach end of combat")

  defp reach_end(s, n) do
    next =
      case s.pending_prompt do
        %{kind: :declare_blockers, player_id: p} -> elem(act(s, p, {:respond, %{}}), 0)
        nil -> elem(act(s, s.priority_player_id, :pass_priority), 0)
      end

    reach_end(next, n - 1)
  end

  defp pass_round(s) do
    left = Enum.reject(s.turn_order, &s.players[&1].lost?)

    Enum.reduce(left, {s, []}, fn _, {state, _} ->
      act(state, state.priority_player_id, :pass_priority)
    end)
  end

  defp answer(s, pick), do: elem(act(s, :a, {:respond, pick}), 0)

  defp act(s, p, action) do
    case checked_action(s, p, action) do
      {:ok, next, events} -> {next, events}
      {:awaiting_input, _, _, next, events} -> {next, events}
      other -> flunk(inspect({action, other}, limit: 6))
    end
  end
end
