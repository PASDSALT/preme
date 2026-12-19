defmodule Preme.VintageRampageReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Characteristics, Engine, Events, GameState, Templates}

  setup_all do
    lib = Templates.load!()
    scout = fn text -> creature(lib, text, 2, 4) end

    {:ok,
     rampage: Map.new(1..3, &{&1, scout.("Rampage #{&1}")}),
     twice: scout.("Rampage 1\nRampage 3"),
     trampler: scout.("Trample\nRampage 2"),
     guard: creature(lib, "", 1, 1),
     shared: creature(lib, Preme.TestText.line!(:extra_block), 1, 1),
     badger: creature(lib, Preme.TestText.line!(:block_boost), 1, 1),
     bounce: instant(lib, Preme.TestText.line!(:bounce_creature)),
     steal: instant(lib, Preme.TestText.line!(:steal_untap)),
     counter: instant(lib, "Counter target triggered ability."),
     frog:
       instant(
         lib,
         Preme.TestText.line!(:frog_change)
       )}
  end

  defp creature(lib, text, p, t) do
    fixture(lib, "Creature — Scout", text, %{"power" => to_string(p), "toughness" => to_string(t)})
  end

  defp instant(lib, text), do: fixture(lib, "Instant", text, %{})

  defp fixture(lib, type, text, other) do
    raw = %{
      "name" => type,
      "layout" => "normal",
      "type_line" => type,
      "mana_cost" => "{0}",
      "oracle_id" => type <> text,
      "oracle_text" => text
    }

    card = CardLoader.parse_card(Map.merge(raw, other), lib)
    assert card.supported?, inspect({text, card.unsupported_reason})
    %{card_def: card}
  end

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, next, evs} -> {next, evs}
      {:awaiting_input, _, _, next, evs} -> {next, evs}
      other -> flunk(inspect({s.step, pid, action, other}, limit: 10))
    end
  end

  defp pass(s) do
    live = Enum.reject(s.turn_order, &s.players[&1].lost?)

    Enum.reduce(live, {s, []}, fn _, {current, events} ->
      assert is_nil(current.pending_prompt)
      {next, evs} = act(current, current.priority_player_id, :pass_priority)
      {next, events ++ evs}
    end)
  end

  defp cast(s, id) do
    [spell | _] = s.zones[{:hand, :a}]
    {choose, _} = act(s, :a, {:cast_spell, spell})
    assert %{kind: :choose_targets, options: %{legal_targets: legal}} = choose.pending_prompt
    assert {:object, id} in legal
    {top, _} = act(choose, :a, {:respond, [{:object, id}]})
    {out, _} = pass(top)
    out
  end

  defp resolve(s) do
    assert [ability | rest] = s.zones.stack
    {out, events} = pass(s)
    assert %{object_id: ^ability, fizzled?: false} = single_event!(events, Events.ResolveAbility)
    assert out.zones.stack == rest
    out
  end

  defp stats(s, id, p, t) do
    current = Characteristics.get!(s, id)
    assert {current.power, current.toughness} == {p, t}
    assert s.objects[id].counters == %{}
  end

  defp block(s, id, defenders) do
    {stack, events} = act(s, :b, {:respond, Map.new(defenders, &{&1, id})})
    assert is_nil(stack.pending_prompt)

    if defenders == [] do
      refute Enum.any?(events, &is_struct(&1, Events.TriggerQueued))
      assert stack.zones.stack == []
    else
      assert %{source_object_id: ^id} = single_event!(events, Events.TriggerQueued)

      assert %{source_object_id: ^id, controller_id: :a, stack_object_id: oid} =
               single_event!(events, Events.TriggerStacked)

      assert stack.zones.stack == [oid]
    end

    stats(stack, id, 2, 4)
    stack
  end

  for n <- 1..3 do
    test "Rampage #{n} uses blockers left on resolution in all 15 histories", c do
      n = unquote(n)
      pair = List.duplicate(c.rampage[n], 2)

      {s, [id, idle], guards} =
        combat(pair, List.duplicate(c.guard, 4), 1, List.duplicate(c.bounce, 4))

      for b <- 0..4, removed <- 0..b do
        blockers = Enum.take(guards, b)
        stack = block(s, id, blockers)
        {early, late} = Enum.split(blockers, removed)
        before = Enum.reduce(early, stack, &cast(&2, &1))
        stats(before, id, 2, 4)
        assert MapSet.member?(before.combat.blocked_attackers, id) == b > 0
        done = if b == 0, do: before, else: resolve(before)
        gain = n * max(b - removed - 1, 0)
        stats(done, id, 2 + gain, 4 + gain)
        stats(done, idle, 2, 4)
        for guard <- guards -- early, do: stats(done, guard, 1, 1)

        if late != [] do
          later = cast(done, hd(late))
          stats(later, id, 2 + gain, 4 + gain)
        end
      end
    end
  end

  test "a shared blocker counts separately for each attacker, including between resolutions", c do
    {s, [a, b], [shared, x, y, z]} =
      combat([c.rampage[2], c.rampage[3]], [c.shared, c.guard, c.guard, c.guard], 2, [c.bounce])

    {order, _} = act(s, :b, {:respond, %{shared => [a, b], x => a, y => a, z => b}})

    assert %{kind: :order_triggers, options: %{triggers: [_, _] = triggers}} =
             order.pending_prompt

    ids = Map.new(triggers, &{&1.source_object_id, &1.id})

    for {first, last, ga, gb} <- [{a, b, 4, 0}, {b, a, 2, 3}] do
      {stack, _} = act(order, :a, {:respond, [ids[last], ids[first]]})
      assert [_, _] = stack.zones.stack
      partial = resolve(stack)
      stats(partial, last, 2, 4)
      done = partial |> cast(shared) |> resolve()
      stats(done, a, 2 + ga, 4 + ga)
      stats(done, b, 2 + gb, 4 + gb)
    end
  end

  test "two instances use distinct blocker counts and survive a saved ordering prompt", c do
    {s, [a], [x, y, z]} = combat([c.twice], List.duplicate(c.guard, 3), 1, [c.bounce])
    {order, _} = act(s, :b, {:respond, %{x => a, y => a, z => a}})

    assert %{kind: :order_triggers, options: %{triggers: [_, _] = triggers}} =
             order.pending_prompt

    assert {:ok, restored} = GameState.from_binary(GameState.to_binary(order))
    ids = Map.new(triggers, &{&1.line, &1.id})

    for {top, bottom, n, m} <- [{1, 2, 1, 3}, {2, 1, 3, 1}] do
      {stack, _} = act(restored, :a, {:respond, [ids[bottom], ids[top]]})
      assert [_, _] = stack.zones.stack
      partial = resolve(stack)
      stats(partial, a, 2 + 2 * n, 4 + 2 * n)
      done = partial |> cast(x) |> resolve()
      stats(done, a, 2 + 2 * n + m, 4 + 2 * n + m)
    end
  end

  test "a stolen blocker leaves combat while remaining on the battlefield", c do
    {s, [a], [x, y, z]} = combat([c.rampage[3]], List.duplicate(c.guard, 3), 1, [c.steal])
    changed = s |> block(a, [x, y, z]) |> cast(x)
    assert Characteristics.get!(changed, x).controller_id == :a
    assert x in changed.zones.battlefield
    refute Map.has_key?(changed.combat.blockers, x)
    stats(resolve(changed), a, 5, 7)
  end

  test "a vanished source does not give the bonus to its same-name neighbor", c do
    {s, [a, twin], guards} =
      combat(List.duplicate(c.rampage[2], 2), [c.guard, c.guard], 1, [c.bounce])

    changed = s |> block(a, guards) |> cast(a)
    refute a in changed.zones.battlefield
    done = resolve(changed)
    [returned] = done.zones[{:hand, :a}]
    assert done.objects[returned].entity_id == s.objects[a].entity_id
    assert returned != a
    stats(done, twin, 2, 4)
    assert done.zones.stack == []
  end

  test "losing Rampage while waiting preserves its trigger and modifies current base stats", c do
    {s, [a], guards} = combat([c.rampage[2]], [c.guard, c.guard], 1, [c.frog])
    changed = s |> block(a, guards) |> cast(a)
    stats(changed, a, 1, 1)
    refute {:rampage, 2} in Characteristics.get!(changed, a).keywords
    stats(resolve(changed), a, 3, 3)
  end

  test "countering the trigger leaves the blocked attacker unmodified", c do
    {s, [a], guards} = combat([c.rampage[2]], [c.guard, c.guard], 1, [c.counter])
    stack = block(s, a, guards)
    [id] = stack.zones.stack
    done = cast(stack, id)
    assert done.zones.stack == []
    stats(done, a, 2, 4)
  end

  test "Rampage on a blocking creature does not trigger", c do
    {s, [a], [x]} = combat([c.guard], [c.rampage[3]])
    {out, events} = act(s, :b, {:respond, %{x => a}})
    assert is_nil(out.pending_prompt)
    assert out.zones.stack == []
    refute Enum.any?(events, &is_struct(&1, Events.TriggerQueued))
  end

  test "the blocker's trigger resolves above the active attacker's single trigger", c do
    {s, [a], [x, y]} = combat([c.rampage[2]], [c.badger, c.guard])
    {stack, events} = act(s, :b, {:respond, %{x => a, y => a}})
    assert for(%Events.TriggerStacked{source_object_id: id} <- events, do: id) == [a, x]
    partial = resolve(stack)
    stats(partial, a, 2, 4)
    stats(partial, x, 3, 3)
    stats(resolve(partial), a, 4, 6)
  end

  test "trample spends the boosted power, the bonus lasts through postcombat and expires", c do
    {s, [a], [x, y, z]} = combat([c.trampler], List.duplicate(c.guard, 3))
    boosted = s |> block(a, [x, y, z]) |> resolve()
    stats(boosted, a, 6, 8)
    {pick, _} = pass(boosted)

    assert %{kind: :assign_combat_damage, options: %{attackers: %{^a => %{power: 6}}}} =
             pick.pending_prompt

    invalid = %{a => %{x => 1, y => 1, z => 1, {:player, :b} => 4}}
    assert {:error, _} = checked_action(pick, :a, {:respond, invalid})
    {damage, _} = act(pick, :a, {:respond, %{a => %{x => 1, y => 1, z => 1, {:player, :b} => 3}}})
    assert damage.players.b.life == 17
    assert damage.objects[a].damage_marked == 3
    assert damage.zones.battlefield == [a]

    assert %{kind: :order_graveyard_cards, player_id: :b, options: %{cards: ids}} =
             damage.pending_prompt

    assert length(ids) == 3
    {ordered, _} = act(damage, :b, {:respond, ids})
    {ending, _} = pass(ordered)
    {main, _} = pass(ending)
    assert main.phase == :postcombat_main
    stats(main, a, 6, 8)
    {end_step, _} = pass(main)
    stats(end_step, a, 6, 8)
    {next, _} = pass(end_step)
    assert next.active_player_id == :b
    stats(next, a, 2, 4)
    assert next.objects[a].damage_marked == 0
  end

  test "the defending player can leave before or after resolution", c do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b, :c],
               step: :beginning_of_combat,
               players: %{
                 a: %{battlefield: [c.rampage[2]]},
                 b: %{battlefield: [c.guard, c.guard]},
                 c: %{}
               }
             })

    [a, x, y] = s.zones.battlefield
    {ready, _} = pass(s)
    {attacking, _} = act(ready, :a, {:respond, %{a => {:player, :b}}})
    {declaring, _} = pass(attacking)
    stack = block(declaring, a, [x, y])
    {early, _} = act(stack, :b, :concede)
    stats(resolve(early), a, 2, 4)
    {late, _} = act(resolve(stack), :b, :concede)
    stats(late, a, 4, 6)
  end
end
