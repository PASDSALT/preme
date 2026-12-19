defmodule Preme.VintageFogReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Engine, Events, GameState, Projection, Replacements, Templates}
  alias Preme.Oracle.PlainDataCheck

  setup_all do
    lib = Templates.load!()

    body = fn p, text ->
      fixture(lib, "Creature — Scout", text, %{"power" => to_string(p), "toughness" => "7"})
    end

    walker = fixture(lib, "Planeswalker", "", %{"loyalty" => "6"})

    {:ok,
     fast: body.(2, "Double strike\nLifelink"),
     slow: body.(3, ""),
     guard: body.(1, ""),
     trampler: body.(5, "Trample"),
     walker: Map.put(walker, :counters, %{"loyalty" => 6}),
     finite:
       fixture(
         lib,
         "Instant",
         Preme.TestText.line!(:prevent_two),
         %{}
       )}
  end

  defp fixture(lib, type, text, extra) do
    raw = %{
      "name" => type,
      "layout" => "normal",
      "oracle_id" => type <> text,
      "type_line" => type,
      "oracle_text" => text,
      "mana_cost" => "{0}"
    }

    card = CardLoader.parse_card(Map.merge(raw, extra), lib)
    assert card.supported?, inspect({text, card.unsupported_reason})
    %{card_def: card}
  end

  defp free(name) do
    spell = card(name)
    assert spell.supported?
    %{card_def: %{spell | mana_cost: %{}, mana_value: 0}}
  end

  defp setup_game(players) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: :beginning_of_combat,
               active_player_id: :a,
               players: players,
               turn_order: Enum.sort(Map.keys(players))
             })

    {s, s.zones.battlefield}
  end

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, out, evs} -> {out, evs}
      {:awaiting_input, _, _, out, evs} -> {out, evs}
      other -> flunk(inspect({s.step, pid, action, other}, limit: 12))
    end
  end

  defp pass(s) do
    for pid <- s.turn_order, not s.players[pid].lost?, reduce: {s, []} do
      {cur, events} ->
        assert is_nil(cur.pending_prompt)
        {out, evs} = act(cur, cur.priority_player_id, :pass_priority)
        {out, events ++ evs}
    end
  end

  defp answer(s, value) do
    assert %{id: id, player_id: pid} = s.pending_prompt
    act(s, pid, {:respond, id, value})
  end

  defp priority(%{priority_player_id: pid} = s, pid), do: s

  defp priority(s, pid) do
    assert pid in s.turn_order and not s.players[pid].lost?
    {next, _} = act(s, s.priority_player_id, :pass_priority)
    assert next.step == s.step
    priority(next, pid)
  end

  defp cast(s, pid, target \\ nil) do
    [spell | _] = s.zones[{:hand, pid}]
    {pending, _} = s |> priority(pid) |> act(pid, {:cast_spell, spell})

    if target do
      assert %{kind: :choose_targets} = pending.pending_prompt
      {stack, _} = answer(pending, [target])
      stack
    else
      assert is_nil(pending.pending_prompt)
      assert [_ | _] = pending.zones.stack
      pending
    end
  end

  defp fog(s, pid) do
    stack = cast(s, pid)
    assert stack.replacement_effects == s.replacement_effects
    {out, evs} = pass(stack)

    assert %{effect: %{kind: :prevention, controller_id: ^pid, duration: :until_end_of_turn}} =
             single_event!(evs, Events.RegisterReplacementEffect)

    assert out.zones.stack == s.zones.stack
    out
  end

  defp attack(s, assignments) do
    {ready, _} = pass(s)
    assert %{kind: :declare_attackers} = ready.pending_prompt
    {attacking, _} = answer(ready, assignments)
    {blockers, _} = pass(attacking)
    assert %{kind: :declare_blockers} = blockers.pending_prompt
    blockers
  end

  defp block(s, assignments) do
    {out, _} = answer(s, assignments)
    out
  end

  defp damage(evs) do
    for %Events.DealDamage{source_id: oid, target: t, amount: n, combat?: true} <- evs,
        do: {oid, t, n}
  end

  defp at(s, t, t), do: fog(s, :a)
  defp at(s, _, _), do: s

  test "five resolution timings across both damage steps with and without a blocker", c do
    {s, [fast, slow, guard]} =
      setup_game(%{
        a: %{battlefield: [c.fast, c.slow], hand: [free("Fog")]},
        b: %{battlefield: [c.guard]}
      })

    for timing <- [:early, :blocked, :between, :late, :never], blocked <- [false, true] do
      target = if blocked, do: {:object, guard}, else: {:player, :b}
      assignments = if blocked, do: %{guard => fast}, else: %{}

      start =
        s
        |> at(timing, :early)
        |> attack(%{fast => {:player, :b}, slow => {:player, :b}})
        |> block(assignments)
        |> at(timing, :blocked)

      {first, first_events} = pass(start)
      assert first.combat.damage_step == :first_strike
      fast_hit = {fast, target, 2}
      hits = if timing in [:early, :blocked], do: [], else: [fast_hit]
      assert damage(first_events) == hits
      assert first.players.a.life == 20 + 2 * length(hits)
      {regular, second_events} = first |> at(timing, :between) |> pass()
      assert regular.combat.damage_step == :regular
      unshielded = timing in [:late, :never]
      exchange = if blocked, do: [{guard, {:object, fast}, 1}], else: []
      expected = if unshielded, do: [fast_hit, {slow, {:player, :b}, 3} | exchange], else: []
      assert Enum.sort(damage(second_events)) == Enum.sort(expected)
      done = at(regular, timing, :late)
      all = hits ++ expected
      given = for {^fast, _, n} <- all, do: n
      lost = for {_, {:player, :b}, n} <- all, do: n
      assert done.players.a.life == 20 + Enum.sum(given)
      assert done.players.b.life == 20 - Enum.sum(lost)
      assert done.objects[guard].damage_marked == if(blocked, do: Enum.sum(given), else: 0)
      assert done.objects[fast].damage_marked == if(blocked and unshielded, do: 1, else: 0)
    end
  end

  test "one spell covers two defenders and a planeswalker, including damage from a third source",
       c do
    {s, [x, y, z, pw]} =
      setup_game(%{
        a: %{battlefield: [c.slow, c.slow, c.slow]},
        b: %{battlefield: [c.walker]},
        c: %{},
        d: %{hand: [free("Darkness")]}
      })

    pending =
      s |> fog(:d) |> attack(%{x => {:player, :b}, y => {:object, pw}, z => {:player, :c}})

    first = block(pending, %{})
    assert %{kind: :declare_blockers} = first.pending_prompt
    {out, evs} = first |> block(%{}) |> pass()
    assert out.step == :combat_damage
    assert damage(evs) == []
    assert out.players.b.life == 20
    assert out.players.c.life == 20
    assert out.objects[pw].counters["loyalty"] == 6
  end

  test "trample still needs a lethal assignment and both sides survive", c do
    {s, [x, y]} =
      setup_game(%{
        a: %{battlefield: [c.trampler]},
        b: %{battlefield: [entry("Bear Cub")], hand: [free("Holy Day")]}
      })

    {pending, _} = s |> attack(%{x => {:player, :b}}) |> block(%{y => x}) |> fog(:b) |> pass()
    assert %{kind: :assign_combat_damage, player_id: :a} = pending.pending_prompt
    bad = %{x => %{y => 1, {:player, :b} => 4}}
    assert {:error, _} = checked_action(pending, :a, {:respond, bad})
    {out, evs} = answer(pending, %{x => %{y => 2, {:player, :b} => 3}})
    assert damage(evs) == []
    assert out.zones.battlefield == [x, y]
    assert out.objects[x].damage_marked == 0
    assert out.objects[y].damage_marked == 0
    assert out.players.b.life == 20
  end

  test "a spell's controller leaving before or after resolution", c do
    {s, [x]} =
      setup_game(%{a: %{battlefield: [c.slow]}, b: %{}, c: %{hand: [free("Root Snare")]}})

    stack = cast(s, :c)
    {early, _} = act(stack, :c, :concede)
    {resolved, _} = pass(stack)
    {late, _} = act(resolved, :c, :concede)

    for {state, total} <- [{early, 17}, {late, 20}] do
      assert state.players.c.lost?
      assert state.zones.stack == []
      {out, _} = state |> attack(%{x => {:player, :b}}) |> block(%{}) |> pass()
      assert out.players.b.life == total
    end
  end

  test "countering the spell leaves all damage intact", c do
    {s, [x]} =
      setup_game(%{
        a: %{battlefield: [c.slow], hand: [free("Counterspell")]},
        b: %{hand: [free("Fog")]}
      })

    top = cast(s, :b)
    assert [id] = top.zones.stack
    {resolved, _} = top |> cast(:a, {:object, id}) |> pass()
    assert resolved.zones.stack == []
    assert resolved.replacement_effects == []
    {out, evs} = resolved |> attack(%{x => {:player, :b}}) |> block(%{}) |> pass()
    assert damage(evs) == [{x, {:player, :b}, 3}]
    assert out.players.b.life == 17
  end

  test "combat and unpreventable flags, amount and recipient vary independently in each batch",
       c do
    {s, [x, y, pw]} =
      setup_game(%{
        a: %{battlefield: [c.slow]},
        b: %{battlefield: [c.guard, c.walker], hand: [free("Fog")]}
      })

    resolved = fog(s, :b)
    assert {:ok, saved} = GameState.from_binary(GameState.to_binary(resolved))

    for n <- [1, 4, 101], dest <- [{:player, :a}, {:player, :b}, {:object, y}, {:object, pw}] do
      batch =
        for combat <- [true, false], cannot <- [false, true] do
          %Events.DealDamage{
            source_id: x,
            target: dest,
            amount: n,
            combat?: combat,
            unpreventable?: cannot
          }
        end

      for events <- [batch, Enum.reverse(batch)] do
        expected = Enum.reject(events, &(&1.combat? and not &1.unpreventable?))
        assert {:done, ^expected} = Replacements.plan_batch(saved, events)
      end
    end
  end

  test "a finite shield can be used first or preserved for the next noncombat spell", c do
    {s, [x]} =
      setup_game(%{
        a: %{battlefield: [c.slow], hand: [free("Fog"), free("Lightning Bolt")]},
        b: %{hand: [c.finite]}
      })

    {armed, _} = s |> cast(:b, {:player, :b}) |> pass()
    {pending, _} = armed |> fog(:a) |> attack(%{x => {:player, :b}}) |> block(%{}) |> pass()
    assert %{kind: :choose_replacement, player_id: :b} = pending.pending_prompt
    assert {:ok, saved} = GameState.from_binary(GameState.to_binary(pending))
    view = Projection.for_player(saved, :b)
    assert :ok == PlainDataCheck.check_projection(view, :b)
    assert %{options: %{candidates: [_, _] = choices}} = view.pending_prompt
    assert Enum.sort(Enum.map(choices, & &1.source_name)) == ["Fog", "Instant"]

    for candidate <- choices do
      {after_hit, evs} = answer(saved, candidate.id)
      assert is_nil(after_hit.pending_prompt)
      assert damage(evs) == []
      assert after_hit.players.b.life == 20
      {out, bolts} = after_hit |> cast(:a, {:player, :b}) |> pass()
      loss = if candidate.source_name == "Fog", do: 1, else: 3
      assert out.players.b.life == 20 - loss
      assert %{amount: ^loss, combat?: false} = single_event!(bolts, Events.DealDamage)
    end
  end

  test "the next turn's attack is unprotected", c do
    {s, [x, y]} =
      setup_game(%{
        a: %{battlefield: [c.slow], hand: [free("Fog")]},
        b: %{battlefield: [c.guard], library: [entry("Forest")]}
      })

    {current, _} = s |> fog(:a) |> attack(%{x => {:player, :b}}) |> block(%{}) |> pass()
    assert current.players.b.life == 20
    next = Enum.reduce(1..7, current, fn _, cur -> elem(pass(cur), 0) end)
    assert next.active_player_id == :b
    assert next.step == :beginning_of_combat
    assert next.replacement_effects == []
    {damage, evs} = next |> attack(%{y => {:player, :a}}) |> block(%{}) |> pass()
    assert damage.players.a.life == 19
    assert damage(evs) == [{y, {:player, :a}, 1}]
  end
end
