defmodule Preme.VintageMyriadReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Characteristics, Engine, Events, GameState, Templates}

  setup_all do
    lib = Templates.load!()
    walker = fixture(lib, "Planeswalker", "", %{"loyalty" => "6"})

    {:ok,
     scout: scout(lib, "Vigilance\nMyriad"),
     twice: scout(lib, "Vigilance\nMyriad\nMyriad"),
     walker: Map.put(walker, :counters, %{"loyalty" => 6}),
     bounce: fixture(lib, "Instant", Preme.TestText.line!(:bounce_creature)),
     steal: fixture(lib, "Instant", Preme.TestText.line!(:steal_untap)),
     counter: fixture(lib, "Instant", "Counter target triggered ability.")}
  end

  defp scout(lib, text) do
    fixture(lib, "Creature — Scout", text, %{"power" => "2", "toughness" => "2"})
  end

  defp fixture(lib, type, text, more \\ %{}) do
    raw = %{
      "name" => type,
      "layout" => "normal",
      "oracle_id" => type <> text,
      "mana_cost" => "{0}",
      "type_line" => type,
      "oracle_text" => text
    }

    card = CardLoader.parse_card(Map.merge(raw, more), lib)
    assert card.supported?, inspect({type, text, card.unsupported_reason})
    %{card_def: card}
  end

  defp start(c, seats, active, opts) do
    scout = if opts[:twice], do: c.twice, else: c.scout
    boosted = Map.put(scout, :counters, %{"+1/+1" => 1})
    enchantment = if opts[:double], do: [entry("Doubling Season")], else: []
    hand = if opts[:spell], do: [opts[:spell]], else: []
    field = if opts[:walkers], do: [c.walker, entry("Bear Cub")], else: []

    players =
      Map.new(seats, fn p ->
        if p == active,
          do: {p, %{battlefield: [boosted, scout | enchantment]}},
          else: {p, %{battlefield: field, hand: hand}}
      end)

    assert {:ok, state, _} =
             Engine.from_setup(%{
               turn_order: seats,
               active_player_id: active,
               step: :beginning_of_combat,
               players: players
             })

    [source, twin | _] =
      Enum.filter(state.zones.battlefield, &(state.objects[&1].controller_id == active))

    assert state.objects[source].counters == %{"+1/+1" => 1}
    {attack, _} = pass_round(state)
    assert %{kind: :declare_attackers, player_id: ^active} = attack.pending_prompt
    {attack, source, twin}
  end

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, out, evs} -> {out, evs}
      {:awaiting_input, _, _, out, evs} -> {out, evs}
      other -> flunk(inspect({s.step, pid, action, other}, limit: 10))
    end
  end

  defp pass_round(s) do
    Enum.reduce(s.turn_order, {s, []}, fn _, {state, evs} ->
      assert is_nil(state.pending_prompt)
      {out, next} = act(state, state.priority_player_id, :pass_priority)
      {out, evs ++ next}
    end)
  end

  defp respond(s, answer), do: act(s, s.pending_prompt.player_id, {:respond, answer})

  defp attack(start, source, defender) do
    {out, events} = respond(start, %{source => defender})
    assert is_nil(out.pending_prompt)
    assert [id] = out.zones.stack

    assert %{source_object_id: ^source, stack_object_id: ^id} =
             single_event!(events, Events.TriggerStacked)

    refute Enum.any?(events, &is_struct(&1, Events.CreateToken))
    refute out.objects[source].tapped?
    out
  end

  test "myriad skips a lost current or queued opponent on refresh", c do
    {start, source, _} = start(c, [:a, :b, :c, :d], :a, [])
    {pending, _} = start |> attack(source, {:player, :b}) |> pass_round()
    assert pending.pending_prompt.options.opponent_id == :c
    {next, _} = act(pending, :c, :concede)
    assert next.pending_prompt.options.opponent_id == :d
    {other, _} = act(pending, :d, :concede)
    {_, :handle_myriad, meta} = other.pending_prompt.continuation
    assert meta.remaining == []
  end

  defp decisions(s, accepted, opponents) do
    Enum.reduce(opponents, pass_round(s), fn p, {pending, events} ->
      assert %{
               kind: :confirm_may,
               player_id: active,
               options: %{reason: :myriad, opponent_id: ^p}
             } =
               pending.pending_prompt

      assert active == s.active_player_id
      assert {:error, _} = checked_action(pending, p, {:respond, true})
      refute Enum.any?(events, &is_struct(&1, Events.CreateToken))
      {next, new} = respond(pending, p in accepted)
      {next, events ++ new}
    end)
  end

  defp copies(out, events, n) do
    assert is_nil(out.pending_prompt)
    ids = for %Events.CreateToken{object_ids: created} <- events, id <- created, do: id
    assert length(ids) == n
    assert length(Enum.uniq(ids)) == n
    refute Enum.any?(events, &is_struct(&1, Events.DeclareAttackers))
    refute Enum.any?(events, &is_struct(&1, Events.TriggerQueued))

    for id <- ids do
      assert %{kind: :token, owner_id: p, controller_id: p, tapped?: true, counters: counters} =
               out.objects[id]

      assert p == out.active_player_id
      assert counters == %{}
      chars = Characteristics.get!(out, id)
      assert {chars.power, chars.toughness} == {2, 2}
      assert :vigilance in chars.keywords
      assert :myriad in chars.keywords
      assert Map.has_key?(out.combat.attackers, id)
    end

    ids
  end

  defp blockers(s) do
    assert s.zones.stack == []
    {pending, _} = pass_round(s)
    assert %{kind: :declare_blockers} = pending.pending_prompt
    pass_blocks(pending)
  end

  defp pass_blocks(%{pending_prompt: %{kind: :declare_blockers}} = pending) do
    {next, _} = respond(pending, %{})
    pass_blocks(next)
  end

  defp pass_blocks(s) do
    assert is_nil(s.pending_prompt)
    {damage, _} = pass_round(s)
    assert damage.step == :combat_damage
    damage
  end

  defp end_combat(damage, ids) do
    {ending, events} = pass_round(damage)
    assert ending.step == :end_of_combat
    assert Enum.all?(ids, &(&1 in ending.zones.battlefield))

    if ids == [] do
      assert ending.zones.stack == []
      refute Enum.any?(events, &is_struct(&1, Events.TriggerQueued))
    else
      assert [_] = ending.zones.stack
      assert single_event!(events, Events.TriggerStacked).controller_id == ending.active_player_id
    end

    ending
  end

  defp cleanup(ending, []), do: ending

  defp cleanup(ending, ids) do
    {out, events} = pass_round(ending)
    moved = for %Events.MoveZone{object_id: id, from: :battlefield, to: :exile} <- events, do: id
    assert Enum.sort(moved) == Enum.sort(ids)
    refute Enum.any?(ids, &Map.has_key?(out.objects, &1))
    out
  end

  defp subsets([]), do: [[]]

  defp subsets([p | rest]) do
    for xs <- subsets(rest), result <- [xs, [p | xs]], do: result
  end

  # 2 × (1 + 2 × 2 + 3 × 4) = 34 outcomes. Start from a different
  # active seat at each table size so turn order has to wrap.
  for {seats, [active | opponents]} <- [
        {[:a, :b], [:a, :b]},
        {[:a, :b, :c], [:b, :c, :a]},
        {[:a, :b, :c, :d], [:c, :d, :a, :b]}
      ],
      mult <- [1, 2] do
    test "every opponent subset at #{length(seats)} seats with #{mult} copy per yes", c do
      active = unquote(active)
      opponents = unquote(opponents)
      mult = unquote(mult)
      {start, source, twin} = start(c, unquote(seats), active, double: mult == 2)

      for defender <- opponents do
        eligible = opponents -- [defender]
        stacked = attack(start, source, {:player, defender})

        for accepted <- subsets(eligible) do
          {out, events} = decisions(stacked, accepted, eligible)
          ids = copies(out, events, mult * length(accepted))

          assert Enum.frequencies_by(ids, &out.combat.attacker_defenders[&1]) ==
                   Map.new(accepted, &{&1, mult})

          for id <- ids do
            assert out.combat.attackers[id] == {:player, out.combat.attacker_defenders[id]}
          end

          assert out.objects[source].counters == %{"+1/+1" => 1}
          damage = blockers(out)
          assert damage.players[active].life == 20

          for p <- opponents do
            loss =
              cond do
                p == defender -> 3
                p in accepted -> 2 * mult
                true -> 0
              end

            assert damage.players[p].life == 20 - loss
          end

          done = damage |> end_combat(ids) |> cleanup(ids)
          assert done.zones.stack == []
          assert done.objects[source].zone == :battlefield
          assert done.objects[twin].zone == :battlefield
        end
      end
    end
  end

  test "each doubled attacker can attack its own opponent's walker or that player", c do
    {s, id, _} = start(c, [:a, :b, :c], :a, walkers: true, double: true)
    [b, _, c_id, cub] = Enum.reject(s.zones.battlefield, &(s.objects[&1].controller_id == :a))
    stack = attack(s, id, {:object, b})
    {ask, _} = decisions(stack, [:c], [:c])
    opts = [{:player, :c}, {:object, c_id}]

    for first <- opts, second <- opts do
      {next, _} = destination(ask, opts, first, b, cub)
      {out, evs} = destination(next, opts, second, b, cub)
      ids = copies(out, evs, 2)

      assert Enum.frequencies_by(ids, &out.combat.attackers[&1]) ==
               Enum.frequencies([first, second])

      assert Enum.all?(ids, &(out.combat.attacker_defenders[&1] == :c))
      damage = blockers(out)
      hits = Enum.count([first, second], &(&1 == {:object, c_id}))
      assert damage.players.b.life == 20
      assert damage.objects[b].counters["loyalty"] == 3
      assert damage.players.c.life == 20 - 2 * (2 - hits)
      assert damage.objects[c_id].counters["loyalty"] == 6 - 2 * hits
      damage |> end_combat(ids) |> cleanup(ids)
    end
  end

  defp destination(ask, opts, pick, b, cub) do
    assert %{
             kind: :choose_option,
             player_id: :a,
             options: %{reason: :myriad_attack, opponent_id: :c, options: choices}
           } =
             ask.pending_prompt

    assert Enum.sort(choices) == Enum.sort(opts)
    assert {:ok, restored} = GameState.from_binary(GameState.to_binary(ask))
    assert {:error, _} = checked_action(restored, :c, {:respond, pick})

    for bad <- [{:player, :b}, {:object, b}, {:object, cub}] do
      assert {:error, _} = checked_action(restored, :a, {:respond, bad})
    end

    respond(restored, pick)
  end

  defp interrupt(stack, oid) do
    {priority, _} = act(stack, :a, :pass_priority)
    [spell] = priority.zones[{:hand, :b}]
    {pick, _} = act(priority, :b, {:cast_spell, spell})
    assert %{kind: :choose_targets} = pick.pending_prompt
    {top, _} = respond(pick, [{:object, oid}])
    {out, _} = pass_round(top)
    out
  end

  for path <- [:bounce, :steal] do
    test "a #{path} response preserves defender and trigger controller", c do
      {s, id, _} = start(c, [:a, :b, :c], :a, spell: Map.fetch!(c, unquote(path)))
      changed = s |> attack(id, {:player, :b}) |> interrupt(id)
      refute Map.has_key?(changed.combat.attackers, id)
      {out, evs} = decisions(changed, [:c], [:c])
      [token] = copies(out, evs, 1)
      assert out.combat.attackers == %{token => {:player, :c}}
      damage = blockers(out)
      assert damage.players.b.life == 20
      assert damage.players.c.life == 18
      damage |> end_combat([token]) |> cleanup([token])
    end
  end

  test "countering a delayed trigger leaves the copy in play", c do
    {s, id, _} = start(c, [:a, :b, :c], :a, spell: c.counter)
    {out, evs} = s |> attack(id, {:player, :b}) |> decisions([:c], [:c])
    [token] = copies(out, evs, 1)
    ending = out |> blockers() |> end_combat([token])
    [trigger] = ending.zones.stack
    saved = interrupt(ending, trigger)
    assert saved.zones.stack == []
    {next, _} = pass_round(saved)
    assert next.phase != :combat
    assert next.objects[token].zone == :battlefield
  end

  test "separate Myriad instances create separate cleanup triggers", c do
    {s, id, _} = start(c, [:a, :b, :c], :a, twice: true)
    {pending, _} = respond(s, %{id => {:player, :b}})
    assert %{kind: :order_triggers, options: %{trigger_ids: [one, two]}} = pending.pending_prompt
    {stacked, _} = respond(pending, [one, two])
    assert length(stacked.zones.stack) == 2
    {first, evs} = decisions(stacked, [:c], [:c])
    [x] = copies(first, evs, 1)
    {second, evs} = decisions(first, [:c], [:c])
    [y] = copies(second, evs, 1)
    assert x != y
    damage = blockers(second)
    assert damage.players.c.life == 16
    {ending, _} = pass_round(damage)
    assert %{kind: :order_triggers, options: %{trigger_ids: [a, b]}} = ending.pending_prompt

    for order <- [[a, b], [b, a]] do
      {stack, _} = respond(ending, order)
      assert length(stack.zones.stack) == 2
      {half, evs} = pass_round(stack)

      assert [exiled] =
               for(
                 %Events.MoveZone{object_id: oid, from: :battlefield, to: :exile} <- evs,
                 do: oid
               )

      assert exiled in [x, y]
      [other] = [x, y] -- [exiled]
      assert other in half.zones.battlefield
      done = cleanup(half, [other])
      assert done.zones.stack == []
    end
  end
end
