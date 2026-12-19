defmodule Preme.VintageMobilizeReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Characteristics, Engine, Events, GameState, Templates}

  setup_all do
    lib = Templates.load!()

    scouts =
      Map.new(1..3, fn n ->
        text = "Vigilance\nMobilize #{n}"
        {n, fixture(lib, "Creature — Scout", text, %{"power" => "2", "toughness" => "3"})}
      end)

    walker = fixture(lib, "Planeswalker", "", %{"loyalty" => "6"})

    {:ok,
     scouts: scouts,
     walker: Map.put(walker, :counters, %{"loyalty" => 6}),
     bounce: fixture(lib, "Instant", Preme.TestText.line!(:bounce_creature)),
     steal: fixture(lib, "Instant", Preme.TestText.line!(:steal_untap)),
     counter: fixture(lib, "Instant", "Counter target triggered ability.")}
  end

  defp fixture(lib, type, text, extra \\ %{}) do
    raw = %{
      "name" => type,
      "layout" => "normal",
      "oracle_id" => type <> text,
      "mana_cost" => "{0}",
      "type_line" => type,
      "oracle_text" => text
    }

    card = CardLoader.parse_card(Map.merge(raw, extra), lib)
    assert card.supported?, inspect({type, text, card.unsupported_reason})
    %{card_def: card}
  end

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, out, evs} -> {out, evs}
      {:awaiting_input, _, _, out, evs} -> {out, evs}
      other -> flunk(inspect({s.step, pid, action, other}, limit: 10))
    end
  end

  defp answer(s, value), do: act(s, s.pending_prompt.player_id, {:respond, value})

  defp pass_round(s) do
    for pid <- s.turn_order, not s.players[pid].lost?, reduce: {s, []} do
      {state, events} ->
        assert is_nil(state.pending_prompt)
        {next, evs} = act(state, state.priority_player_id, :pass_priority)
        {next, events ++ evs}
    end
  end

  defp attack(c, n, opts) do
    seats = Keyword.get(opts, :seats, [:a, :b])
    active = Keyword.get(opts, :active, :a)
    hand = if opts[:spell], do: [opts[:spell]], else: []
    others = if opts[:double], do: [entry("Doubling Season")], else: []
    walkers = opts[:walkers] || []

    players =
      Map.new(seats, fn p ->
        field = if p in walkers, do: [c.walker, entry("Bear Cub")], else: []

        if p == active,
          do: {p, %{battlefield: [c.scouts[n], c.scouts[n]] ++ others ++ field}},
          else: {p, %{battlefield: field, hand: hand}}
      end)

    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: seats,
               active_player_id: active,
               players: players,
               step: :beginning_of_combat
             })

    [source | _] = Enum.filter(s.zones.battlefield, &(s.objects[&1].controller_id == active))
    {ready, _} = pass_round(s)
    assert %{kind: :declare_attackers, player_id: ^active} = ready.pending_prompt

    defender =
      if opts[:walker], do: {:object, walker(s, :b)}, else: {:player, opts[:defender] || :b}

    {stack, events} = answer(ready, %{source => defender})
    assert [id] = stack.zones.stack

    assert %{stack_object_id: ^id, source_object_id: ^source, controller_id: ^active} =
             single_event!(events, Events.TriggerStacked)

    refute Enum.any?(events, &is_struct(&1, Events.CreateToken))
    refute stack.objects[source].tapped?
    {stack, source}
  end

  defp walker(s, player) do
    [id] =
      Enum.filter(s.zones.battlefield, fn id ->
        obj = s.objects[id]
        obj.controller_id == player and :planeswalker in obj.base.types
      end)

    id
  end

  defp choose(s, opts, value) do
    assert %{kind: :choose_option, player_id: p, options: %{options: choices}} = s.pending_prompt
    assert p == s.active_player_id
    assert Enum.sort(choices) == Enum.sort(opts)
    assert {:error, _} = checked_action(s, p, {:respond, {:player, p}})
    answer(s, value)
  end

  defp decisions(s, options, picks) do
    Enum.reduce(picks, pass_round(s), fn pick, {pending, evs} ->
      refute Enum.any?(evs, &is_struct(&1, Events.CreateToken))
      assert pending.zones.battlefield == s.zones.battlefield
      choose(pending, options, pick)
    end)
  end

  defp warriors(out, events, expected) do
    assert is_nil(out.pending_prompt)
    assert out.zones.stack == []
    ids = for %Events.CreateToken{object_ids: created} <- events, id <- created, do: id
    assert length(ids) == length(expected)
    assert length(Enum.uniq(ids)) == length(ids)
    refute Enum.any?(events, &is_struct(&1, Events.DeclareAttackers))
    refute Enum.any?(events, &is_struct(&1, Events.TriggerQueued))

    assert [{controller, tracked}] =
             for(
               %Events.CreateDelayedTrigger{delayed_trigger: trigger} <- events,
               do: {trigger.controller_id, trigger.tracked_object_ids}
             )

    assert Enum.sort(ids) == Enum.sort(tracked)
    assert controller == out.active_player_id

    for id <- ids do
      assert %{kind: :token, owner_id: p, controller_id: p, tapped?: true, base: base} =
               out.objects[id]

      assert p == out.active_player_id
      assert base.name == "Warrior Token"
      assert {base.types, base.subtypes, base.colors} == {[:creature], ["Warrior"], [:red]}
      assert {base.power, base.toughness} == {1, 1}
      assert base.abilities == []
    end

    assert Enum.frequencies_by(ids, &out.combat.attackers[&1]) == Enum.frequencies(expected)

    assert Enum.frequencies_by(ids, &out.combat.attacker_defenders[&1]) ==
             Enum.frequencies_by(expected, fn
               {:player, p} -> p
               {:object, id} -> out.objects[id].controller_id
               nil -> nil
             end)

    ids
  end

  defp advance(s, step), do: advance(s, step, 32)
  defp advance(%{step: step} = s, step, _), do: s
  defp advance(_, step, 0), do: flunk("Did not reach #{step}")

  defp advance(s, step, n) do
    {out, _} =
      case s.pending_prompt do
        nil -> act(s, s.priority_player_id, :pass_priority)
        %{kind: :declare_blockers} -> answer(s, %{})
        prompt -> flunk("Unexpected #{prompt.kind}")
      end

    advance(out, step, n - 1)
  end

  defp delayed(out, ids) do
    between = advance(out, :end_of_combat)
    assert between.zones.stack == []
    assert Enum.all?(ids, &(&1 in between.zones.battlefield))
    ending = advance(between, :end_step)
    assert [_] = ending.zones.stack
    assert Enum.all?(ids, &(&1 in ending.zones.battlefield))
    ending
  end

  defp sacrifice(ending, ids) do
    {done, events} = pass_round(ending)
    assert done.zones.stack == []
    assert done.delayed_triggers == []

    moves =
      for %Events.MoveZone{
            object_id: id,
            from: :battlefield,
            to: {:graveyard, p},
            reason: :sacrifice
          } <- events,
          do: {id, p}

    assert Enum.sort(moves) == Enum.sort(Enum.map(ids, &{&1, ending.active_player_id}))
    assert done.zones.battlefield == ending.zones.battlefield -- ids
    done
  end

  defp routes(_, 0), do: [[]]

  defp routes(choices, n),
    do: for(head <- choices, tail <- routes(choices, n - 1), do: [head | tail])

  # CR 802.2. Every opponent is a defending player even if no creature
  # originally attacked that opponent. Enumerate every destination vector.
  for n <- [1, 2], mult <- [1, 2] do
    test "three seats, every allocation of Mobilize #{n} at #{mult} times production", c do
      n = unquote(n)
      mult = unquote(mult)
      {stack, _} = attack(c, n, seats: [:a, :b, :c], active: :b, defender: :c, double: mult == 2)
      choices = [{:player, :a}, {:player, :c}]

      for path <- routes(choices, n * mult) do
        {out, evs} = decisions(stack, choices, path)
        ids = warriors(out, evs, path)
        damage = advance(out, :combat_damage)
        assert damage.players.a.life == 20 - Enum.count(path, &(&1 == {:player, :a}))
        assert damage.players.c.life == 18 - Enum.count(path, &(&1 == {:player, :c}))
        assert damage.players.b.life == 20
        damage |> delayed(ids) |> sacrifice(ids)
      end
    end
  end

  test "Mobilize 3 takes the forced destination even after doubling", c do
    for mult <- [1, 2] do
      {stack, _} = attack(c, 3, double: mult == 2)
      {out, evs} = pass_round(stack)
      ids = warriors(out, evs, List.duplicate({:player, :b}, 3 * mult))
      damage = advance(out, :combat_damage)
      assert damage.players.b.life == 18 - 3 * mult
      damage |> delayed(ids) |> sacrifice(ids)
    end
  end

  test "every pair of attacks on two opponents and their planeswalkers", c do
    seats = [:a, :b, :c]
    {stack, _} = attack(c, 1, seats: seats, walkers: seats, walker: true, double: true)
    [a, b, d] = Enum.map(seats, &walker(stack, &1))
    choices = [{:player, :b}, {:player, :c}, {:object, b}, {:object, d}]
    {ask, _} = pass_round(stack)
    assert {:ok, restored} = GameState.from_binary(GameState.to_binary(ask))
    assert {:error, _} = checked_action(restored, :c, {:respond, {:player, :b}})
    cub = Enum.find(stack.zones.battlefield, &(stack.objects[&1].base.name == "Bear Cub"))

    for invalid <- [{:object, a}, {:object, cub}] do
      assert {:error, _} = checked_action(restored, :a, {:respond, invalid})
    end

    for [x, y] = path <- routes(choices, 2) do
      {second, evs} = choose(restored, choices, x)
      refute Enum.any?(evs, &is_struct(&1, Events.CreateToken))
      {out, evs} = choose(second, choices, y)
      ids = warriors(out, evs, path)
      damage = advance(out, :combat_damage)

      for {id, p, start} <- [{b, :b, 4}, {d, :c, 6}] do
        assert damage.players[p].life == 20 - Enum.count(path, &(&1 == {:player, p}))

        assert damage.objects[id].counters["loyalty"] ==
                 start - Enum.count(path, &(&1 == {:object, id}))
      end

      damage |> delayed(ids) |> sacrifice(ids)
    end
  end

  test "conceding before choosing forces every token onto the only remaining seat", c do
    {stack, _} = attack(c, 2, seats: [:a, :b, :c])
    {ask, _} = pass_round(stack)
    assert %{kind: :choose_option} = ask.pending_prompt
    {out, evs} = act(ask, :c, :concede)
    ids = warriors(out, evs, [{:player, :b}, {:player, :b}])
    damage = advance(out, :combat_damage)
    assert damage.players.b.life == 16
    damage |> delayed(ids) |> sacrifice(ids)
  end

  test "a departed destination is not reused but the committed Warrior is sacrificed", c do
    {stack, _} = attack(c, 2, seats: [:a, :b, :c, :d], walkers: [:c])
    {first, _} = pass_round(stack)
    remaining = [{:player, :b}, {:player, :d}]
    departing = [{:player, :c}, {:object, walker(stack, :c)}]

    for target <- departing do
      {second, _} = choose(first, remaining ++ departing, target)
      {fresh, _} = act(second, :c, :concede)
      {out, evs} = choose(fresh, remaining, {:player, :d})
      ids = warriors(out, evs, [nil, {:player, :d}])
      damage = advance(out, :combat_damage)
      assert damage.players.b.life == 18
      assert damage.players.d.life == 19
      damage |> delayed(ids) |> sacrifice(ids)
    end
  end

  defp interrupt(stack, oid) do
    {priority, _} = act(stack, :a, :pass_priority)
    [spell] = priority.zones[{:hand, :b}]
    {pick, _} = act(priority, :b, {:cast_spell, spell})
    assert %{kind: :choose_targets} = pick.pending_prompt
    {top, _} = answer(pick, [{:object, oid}])
    {out, _} = pass_round(top)
    out
  end

  for path <- [:bounce, :steal] do
    test "a #{path} response on the Scout leaves each trigger under its original controller", c do
      {stack, source} = attack(c, 1, spell: Map.fetch!(c, unquote(path)))
      changed = interrupt(stack, source)
      refute Map.has_key?(changed.combat.attackers, source)
      {out, evs} = pass_round(changed)
      ids = warriors(out, evs, [{:player, :b}])
      damage = advance(out, :combat_damage)
      assert damage.players.b.life == 19
      damage |> delayed(ids) |> sacrifice(ids)
    end
  end

  test "a departed Warrior does not cancel the remaining sacrifice", c do
    {stack, _} = attack(c, 2, spell: c.bounce)
    {out, evs} = pass_round(stack)
    [gone, other] = warriors(out, evs, [{:player, :b}, {:player, :b}])
    bounced = interrupt(out, gone)
    refute gone in bounced.zones.battlefield
    bounced |> delayed([other]) |> sacrifice([other])
  end

  test "control changed after delayed trigger stacks excludes only the stolen Warrior", c do
    {stack, _} = attack(c, 2, spell: c.steal)
    {out, evs} = pass_round(stack)
    [stolen, other] = ids = warriors(out, evs, [{:player, :b}, {:player, :b}])
    changed = out |> delayed(ids) |> interrupt(stolen)
    assert Characteristics.get!(changed, stolen).controller_id == :b
    done = sacrifice(changed, [other])
    assert stolen in done.zones.battlefield
  end

  test "countering the delayed ability saves all Warriors", c do
    {stack, _} = attack(c, 2, spell: c.counter)
    {out, evs} = pass_round(stack)
    ids = warriors(out, evs, [{:player, :b}, {:player, :b}])
    ending = delayed(out, ids)
    [trigger] = ending.zones.stack
    saved = interrupt(ending, trigger)
    assert saved.zones.stack == []
    assert saved.delayed_triggers == []
    assert saved.zones.battlefield == out.zones.battlefield
  end
end
