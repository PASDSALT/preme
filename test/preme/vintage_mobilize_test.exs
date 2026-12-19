defmodule Preme.VintageMobilizeTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events}

  for {name, n, power} <- [
        {"Bone-Cairn Butcher", 2, 4},
        {"Dalkovan Packbeasts", 3, 0},
        {"Dragonback Lancer", 1, 3},
        {"Nightblade Brigade", 1, 1},
        {"Reigning Victor", 1, 3},
        {"Shock Brigade", 1, 1},
        {"Venerated Stormsinger", 1, 3},
        {"Zurgo's Vanguard", 1, 3}
      ] do
    test "#{name} creates #{n} attacking Warriors and sacrifices them at the next end step" do
      name = unquote(name)
      n = unquote(n)
      {ready, [id, neighbor]} = ready(name, [:a, :b])
      {stack, ev} = answer(ready, %{id => {:player, :b}})
      assert %{source_object_id: ^id} = single_event!(ev, Events.TriggerStacked)
      assert stack.zones.battlefield == [id, neighbor]
      {combat, ev} = passes(stack)
      refute Enum.any?(ev, &is_struct(&1, Events.DeclareAttackers))
      ids = for %Events.CreateToken{object_ids: tokens} <- ev, token <- tokens, do: token
      assert length(ids) == n
      assert combat.zones.battlefield == [id, neighbor | ids]
      assert combat.objects[id].tapped? == (name != "Dalkovan Packbeasts")
      assert Characteristics.get!(combat, id).power == unquote(power)
      assert Enum.uniq(Enum.map(ids, &combat.objects[&1].meta.move_batch_id)) |> length() == 1

      for token <- ids do
        assert %{
                 tapped?: true,
                 kind: :token,
                 controller_id: :a,
                 base: %{
                   name: "Warrior Token",
                   power: 1,
                   toughness: 1,
                   colors: [:red],
                   types: [:creature],
                   subtypes: ["Warrior"]
                 }
               } = combat.objects[token]

        assert combat.combat.attackers[token] == {:player, :b}
        assert combat.combat.attacker_defenders[token] == :b

        assert :deathtouch in Characteristics.get!(combat, token).keywords ==
                 (name == "Bone-Cairn Butcher")
      end

      assert [%{tracked_object_ids: ^ids, event: {:step_begins, :end_step}}] =
               combat.delayed_triggers

      end_step = reach_end(combat, 28)
      assert end_step.players.b.life == 20 - unquote(power) - n
      assert end_step.zones.battlefield == [id, neighbor | ids]
      assert [_] = end_step.zones.stack
      {done, ev} = passes(end_step)

      exits =
        for %Events.MoveZone{reason: :sacrifice, object_id: oid, to: {:graveyard, :a}} <- ev,
            do: oid

      assert Enum.sort(exits) == ids
      assert done.zones.battlefield == [id, neighbor]
      assert done.delayed_triggers == []

      if name == "Venerated Stormsinger" do
        assert %{source_object_id: ^id} = single_event!(ev, Events.TriggerStacked)
        {drained, _} = passes(done)
        assert drained.players.b.life == done.players.b.life - 1
      end
    end
  end

  test "Warriors may split between the same defender as the attacker and other opponents" do
    {ready, [id, _]} = ready("Dalkovan Packbeasts", [:a, :b, :c, :d])
    {stack, _} = answer(ready, %{id => {:player, :c}})
    {pending, _} = passes(stack)

    {done, events} =
      Enum.reduce([:d, :c, :b], {pending, []}, fn pid, {ask, ev} ->
        assert %{
                 kind: :choose_option,
                 player_id: :a,
                 options: %{reason: :mobilize_attack, options: choices}
               } = ask.pending_prompt

        assert choices == [{:player, :b}, {:player, :c}, {:player, :d}]
        assert ask.zones.battlefield == stack.zones.battlefield
        refute Enum.any?(ev, &is_struct(&1, Events.CreateToken))
        assert {:error, _} = checked_action(ask, :a, {:respond, {:player, :a}})
        answer(ask, {:player, pid})
      end)

    assert [x, y, z] =
             for(%Events.CreateToken{object_ids: tokens} <- events, token <- tokens, do: token)

    assert done.combat.attacker_defenders == %{id => :c, x => :d, y => :c, z => :b}
    assert [%{tracked_object_ids: [^x, ^y, ^z]}] = done.delayed_triggers
  end

  defp ready(name, seats) do
    players =
      Map.new(seats, &{&1, %{}}) |> Map.put(:a, %{battlefield: [entry(name), entry("Bear Cub")]})

    assert {:ok, s, _} =
             Engine.from_setup(%{step: :beginning_of_combat, turn_order: seats, players: players})

    {ready, _} = passes(s)
    {ready, s.zones.battlefield}
  end

  defp reach_end(%{step: :end_step} = s, _), do: s

  defp reach_end(s, n) when n > 0 do
    {out, _} = if s.pending_prompt, do: answer(s, %{}), else: act(s, :pass_priority)
    reach_end(out, n - 1)
  end

  defp passes(s),
    do: Enum.reduce(s.turn_order, {s, []}, fn _, {st, _} -> act(st, :pass_priority) end)

  defp answer(s, answer), do: act(s, {:respond, answer})

  defp act(s, action) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id

    case checked_action(s, pid, action) do
      {:ok, out, ev} -> {out, ev}
      {:awaiting_input, _, _, out, ev} -> {out, ev}
      other -> flunk(inspect({action, other}, limit: 6))
    end
  end
end
