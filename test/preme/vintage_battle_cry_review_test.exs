defmodule Preme.VintageBattleCryReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Characteristics, Engine, Events, Projection, Templates}
  alias Preme.Oracle.PlainDataCheck

  setup_all do
    lib = Templates.load!()

    scout = fn text ->
      fixture(lib, "Creature — Scout", text, %{"power" => "2", "toughness" => "2"})
    end

    walker = fixture(lib, "Planeswalker", "", %{"loyalty" => "6"})

    {:ok,
     vigilant: scout.("Vigilance"),
     shrouded: scout.("Shroud"),
     twice: scout.("Battle cry\nBattle cry"),
     copies: scout.("Myriad\nBattle cry"),
     walker: Map.put(walker, :counters, %{"loyalty" => 6}),
     bounce: fixture(lib, "Instant", Preme.TestText.line!(:bounce_creature)),
     steal: fixture(lib, "Instant", Preme.TestText.line!(:steal_untap)),
     counter: fixture(lib, "Instant", "Counter target triggered ability.")}
  end

  defp fixture(lib, type, text, extra \\ %{}) do
    raw = %{
      "layout" => "normal",
      "name" => type,
      "oracle_id" => type <> text,
      "mana_cost" => "{0}",
      "type_line" => type,
      "oracle_text" => text
    }

    card = CardLoader.parse_card(Map.merge(raw, extra), lib)
    assert card.supported?, inspect({text, card.unsupported_reason})
    %{card_def: card}
  end

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, next, events} -> {next, events}
      {:awaiting_input, _, _, next, events} -> {next, events}
      other -> flunk(inspect({s.step, pid, action, other}, limit: 10))
    end
  end

  defp answer(s, value) do
    assert %{id: id, player_id: player} = s.pending_prompt
    act(s, player, {:respond, id, value})
  end

  defp pass(s) do
    for pid <- s.turn_order, not s.players[pid].lost?, reduce: {s, []} do
      {cur, events} ->
        assert is_nil(cur.pending_prompt)
        {next, evs} = act(cur, cur.priority_player_id, :pass_priority)
        {next, events ++ evs}
    end
  end

  defp start(field, opts) do
    players = %{
      a: %{battlefield: field},
      b: %{battlefield: opts[:defense] || [], hand: List.wrap(opts[:spell])}
    }

    players = if opts[:third], do: Map.put(players, :c, %{}), else: players

    assert {:ok, s, _} =
             Engine.from_setup(%{
               players: players,
               turn_order: Enum.sort(Map.keys(players)),
               active_player_id: :a,
               step: :beginning_of_combat
             })

    {ready, _} = pass(s)
    assert %{kind: :declare_attackers, player_id: :a} = ready.pending_prompt
    {ready, ready.zones.battlefield}
  end

  defp attack(s, ids), do: answer(s, Map.new(ids, &{&1, {:player, :b}}))

  defp view(s, pid) do
    v = Projection.for_player(s, pid)
    assert :ok == PlainDataCheck.check_projection(v, pid)
    v
  end

  defp options(s) do
    assert %{kind: :order_triggers, player_id: :a, options: %{triggers: [_, _] = ts}} =
             view(s, :a).pending_prompt

    ts
  end

  defp order(s, [_, _] = sequence) do
    ids = Map.new(options(s), &{&1.source_object_id, &1.id})
    assert Enum.sort(Map.keys(ids)) == Enum.sort(sequence)
    answer(s, Enum.map(Enum.reverse(sequence), &ids[&1]))
  end

  defp order(s, _), do: {s, []}

  defp resolve(s) do
    assert [id | rest] = s.zones.stack
    {out, evs} = pass(s)
    assert is_nil(out.pending_prompt)
    assert out.zones.stack == rest
    assert %{object_id: ^id, fizzled?: false} = single_event!(evs, Events.ResolveAbility)
    refute Enum.any?(evs, &is_struct(&1, Events.AddCounter))
    out
  end

  defp check(s, id, bonus) do
    assert id in s.zones.battlefield
    chars = Characteristics.get!(s, id)
    assert {chars.power, chars.toughness} == {2 + bonus, 2}
    assert s.objects[id].counters == %{}
  end

  defp model(s, field, attackers, resolved) do
    for id <- field do
      bonus = if id in attackers, do: Enum.count(resolved, &(&1 != id)), else: 0
      check(s, id, bonus)
    end
  end

  defp wardriver, do: entry("Goblin Wardriver")

  test "all 16 declarations with two identical sources, vigilance, shroud and both orders", c do
    {ready, [x, y, v, h, _] = field} =
      start([wardriver(), wardriver(), c.vigilant, c.shrouded],
        defense: [wardriver()]
      )

    for source <- [x, y] do
      assert :battle_cry in Characteristics.get!(ready, source).keywords
      card = Enum.find(view(ready, :b).battlefield, &(&1.object_id == source))
      assert %{abilities: [%{kind: :triggered}]} = card
    end

    for sources <- [[], [x], [y], [x, y], [y, x]], others <- [[], [v], [h], [v, h]] do
      attackers = sources ++ others
      {initial, evs} = attack(ready, attackers)
      {stack, more} = order(initial, sources)
      assert is_nil(stack.pending_prompt)
      assert length(stack.zones.stack) == length(sources)

      stacked =
        for %Events.TriggerStacked{source_object_id: id, controller_id: :a} <- evs ++ more, do: id

      assert Enum.reverse(stacked) == sources
      refute stack.objects[v].tapped?
      model(stack, field, attackers, [])

      for pid <- [:a, :b] do
        refs = Map.new(view(stack, pid).stack, &{&1.object_id, &1.stack_info.source.object_id})
        assert Enum.map(stack.zones.stack, &refs[&1]) == sources
      end

      for source <- sources, reduce: {stack, []} do
        {s, prev} ->
          next = resolve(s)
          model(next, field, attackers, [source | prev])
          {next, [source | prev]}
      end
    end
  end

  test "two instances on one attacker resolve independently and either can be countered", c do
    {s, [source, ally]} = start([c.twice, c.vigilant], spell: c.counter)
    {pending, _} = attack(s, [source, ally])
    [x, y] = options(pending)
    assert x.id != y.id

    for ids <- [[x.id, y.id], [y.id, x.id]] do
      {stack, _} = answer(pending, ids)
      assert [upper, lower] = stack.zones.stack
      first = resolve(stack)
      check(first, ally, 1)
      final = resolve(first)
      check(final, ally, 2)
      check(final, source, 0)

      for id <- [upper, lower] do
        remaining = interrupt(stack, id)
        assert remaining.zones.stack == stack.zones.stack -- [id]
        check(remaining, ally, 0)
        check(resolve(remaining), ally, 1)
      end
    end
  end

  defp interrupt(s, id) do
    {priority, _} = act(s, :a, :pass_priority)
    [spell] = priority.zones[{:hand, :b}]
    {choice, _} = act(priority, :b, {:cast_spell, spell})
    assert %{kind: :choose_targets} = choice.pending_prompt
    {top, _} = answer(choice, [{:object, id}])
    {changed, _} = pass(top)
    changed
  end

  for response <- [:bounce, :steal], target <- [:source, :ally] do
    test "#{response} the #{target} in response to one trigger", c do
      {s, [source, ally, third] = ids} =
        start([wardriver(), c.vigilant, c.shrouded],
          spell: Map.fetch!(c, unquote(response))
        )

      {stack, _} = attack(s, ids)
      id = Map.fetch!(%{source: source, ally: ally}, unquote(target))
      changed = interrupt(stack, id)
      refute Map.has_key?(changed.combat.attackers, id)
      out = resolve(changed)
      model(out, out.zones.battlefield, ids -- [id], [source])
      check(out, third, 1)
    end
  end

  test "an ally changing control after resolution keeps the bonus", c do
    {s, [_, ally] = ids} = start([wardriver(), c.vigilant], spell: c.steal)
    {stack, _} = attack(s, ids)
    stolen = stack |> resolve() |> interrupt(ally)
    assert Characteristics.get!(stolen, ally).controller_id == :b
    refute Map.has_key?(stolen.combat.attackers, ally)
    check(stolen, ally, 1)
  end

  defp advance(s, step, remaining \\ 35)
  defp advance(%{step: step} = s, step, _), do: s
  defp advance(_, step, 0), do: flunk("Did not reach #{step}")

  defp advance(s, step, remaining) do
    {out, _} =
      case s.pending_prompt do
        nil -> act(s, s.priority_player_id, :pass_priority)
        %{kind: :declare_blockers} -> answer(s, %{})
        p -> flunk("Unexpected #{p.kind}")
      end

    advance(out, step, remaining - 1)
  end

  test "damage to two opponents and a planeswalker, through end step and cleanup", c do
    {s, [source, ally, third, walker]} =
      start([wardriver(), c.vigilant, c.shrouded], third: true, defense: [c.walker])

    {stack, _} =
      answer(s, %{source => {:player, :c}, ally => {:object, walker}, third => {:player, :b}})

    done = stack |> resolve() |> advance(:end_step)
    assert done.players.b.life == 17
    assert done.players.c.life == 18
    assert done.objects[walker].counters["loyalty"] == 3
    for id <- [ally, third], do: check(done, id, 1)
    fresh = advance(done, :upkeep)
    assert fresh.active_player_id == :b
    for id <- [ally, third], do: check(fresh, id, 0)
  end

  test "a Myriad copy enters attacking, misses declaration, and benefits only if already present",
       c do
    {s, [source, ally] = ids} = start([c.copies, c.vigilant], third: true)
    {order, _} = attack(s, ids)
    [t, u] = options(order)
    refute t.text == u.text

    for triggers <- [[t.id, u.id], [u.id, t.id]], reduce: [] do
      cases ->
        {stack, _} = answer(order, triggers)
        assert [_, _] = stack.zones.stack
        {first, _} = pass(stack)

        {choice, bonus} =
          if first.pending_prompt do
            check(first, ally, 0)
            {first, 1}
          else
            check(first, ally, 1)
            {elem(pass(first), 0), 0}
          end

        assert %{kind: :confirm_may, options: %{reason: :myriad, opponent_id: :c}} =
                 choice.pending_prompt

        {made, evs} = answer(choice, true)
        refute Enum.any?(evs, &is_struct(&1, Events.TriggerQueued))
        assert [copy] = made.zones.battlefield -- ids
        assert made.combat.attackers[copy] == {:player, :c}
        assert :battle_cry in Characteristics.get!(made, copy).keywords
        check(made, copy, 0)
        out = if bonus == 1, do: resolve(made), else: made
        assert out.zones.stack == []
        check(out, source, 0)
        check(out, ally, 1)
        check(out, copy, bonus)
        [bonus | cases]
    end
    |> Enum.sort()
    |> then(&assert &1 == [0, 1])
  end
end
