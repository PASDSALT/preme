defmodule Preme.VintageEnlistReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Characteristics, Engine, Events, GameState, Projection, Templates}
  alias Preme.Oracle.PlainDataCheck

  setup_all do
    lib = Templates.load!()
    scout = fn text -> creature(lib, text, 2, 4) end

    {:ok,
     enlist: scout.("Enlist"),
     fighter: scout.("Enlist\nWhenever Sample Scout attacks, it gets +1/+1 until end of turn."),
     twice: scout.("Enlist\nEnlist"),
     vigilant: scout.("Enlist\nVigilance"),
     ally: scout.("Vigilance"),
     fast: scout.("Vigilance\nHaste"),
     idle: scout.("Defender\nShroud"),
     small: creature(lib, "", 1, 4),
     large: creature(lib, "", 5, 4),
     zero: creature(lib, "", 0, 4),
     tapped: scout.("Whenever Sample Scout becomes tapped, you gain 1 life."),
     artifact: fixture(lib, "Artifact", "", %{}),
     boost: stat_test_spell(3),
     shrink: stat_test_spell(-2),
     untap: instant(lib, "Untap target creature."),
     bounce: creature_test_spell({:move_zone, {:slot, :t1}, :hand, %{}}),
     steal: instant(lib, "Gain control of target creature. Untap it."),
     counter: instant(lib, "Counter target triggered ability."),
     transform:
       instant(
         lib,
         "Until end of turn, target creature loses all abilities and becomes a green Scout with base power and toughness 1/1."
       )}
  end

  defp creature(lib, text, p, t) do
    fixture(lib, "Creature — Scout", text, %{"power" => to_string(p), "toughness" => to_string(t)})
  end

  defp instant(lib, text), do: fixture(lib, "Instant", text, %{})

  defp fixture(lib, type, text, other) do
    raw = %{
      "name" => if(type == "Creature — Scout", do: "Sample Scout", else: type),
      "layout" => "normal",
      "type_line" => type,
      "mana_cost" => "{0}",
      "oracle_id" => type <> text <> inspect(other),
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

  defp start(field, opts \\ []) do
    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: Keyword.get(opts, :seats, [:a, :b]),
        step: :beginning_of_combat,
        players: %{
          a: %{battlefield: field, hand: Keyword.get(opts, :hand, [])},
          b: %{
            battlefield: Keyword.get(opts, :opposing, []),
            hand: Keyword.get(opts, :response, [])
          },
          c: %{}
        }
      })

    {ready, _} = pass(s)
    assert %{kind: :declare_attackers} = ready.pending_prompt
    {ready, ready.zones.battlefield}
  end

  defp attack(ready, ids), do: act(ready, :a, {:respond, Map.new(ids, &{&1, {:player, :b}})})
  defp answer(pick, ids), do: elem(act(pick, :a, {:respond, ids}), 0)

  defp prompt(s, id, helpers) do
    assert %{
             kind: :choose_objects,
             player_id: :a,
             options: %{min: 0, max: 1, source_object_id: ^id, candidates: candidates}
           } = s.pending_prompt

    assert Enum.sort(candidates) == Enum.sort(helpers)
    assert is_nil(s.priority_player_id)
    assert s.zones.stack == []
    assert {:ok, restored} = GameState.from_binary(GameState.to_binary(s))
    assert restored.pending_prompt == s.pending_prompt
    restored
  end

  defp paid(c, hand, opts \\ []) do
    {ready, [id, helper]} = start([c.enlist, Keyword.get(opts, :helper, c.large)], hand: hand)
    {pick, _} = attack(ready, [id])
    {top, events} = act(prompt(pick, id, [helper]), :a, {:respond, [helper]})

    assert %{source_object_id: ^id, controller_id: :a, stack_object_id: oid} =
             single_event!(events, Events.TriggerStacked)

    assert top.zones.stack == [oid]
    assert top.objects[helper].tapped?
    stats(top, id, 2, 4)
    {top, id, helper}
  end

  test "helper eligibility crosses every tapped, sick and haste combination and legal attack status",
       c do
    for tapped <- [false, true],
        sick <- [false, true],
        haste <- [false, true],
        attacking <- [false, true] do
      eligible = not tapped and (not sick or haste)
      ally = Map.merge(if(haste, do: c.fast, else: c.ally), %{tapped?: tapped, sick?: sick})

      {ready, [id, h, wall, rock, foe]} =
        start([c.vigilant, ally, c.idle, c.artifact], opposing: [c.large])

      if attacking and not eligible do
        assert {:error, _} =
                 checked_action(ready, :a, {:respond, %{id => {:player, :b}, h => {:player, :b}}})
      else
        declared = if attacking, do: [id, h], else: [id]
        {pick, _} = attack(ready, declared)
        helpers = if eligible and not attacking, do: [h, wall], else: [wall]
        saved = prompt(pick, id, helpers)
        view = Projection.for_player(saved, :a)
        assert :ok == PlainDataCheck.check_projection(view, :a)

        assert Enum.sort(Enum.map(view.pending_prompt.options.candidates, & &1.object_id)) ==
                 Enum.sort(helpers)

        for bad <- [[id], [rock], [foe], [wall, wall], [h, wall], wall] do
          assert {:error, _} = checked_action(saved, :a, {:respond, bad})
        end

        if h not in helpers, do: assert({:error, _} = checked_action(saved, :a, {:respond, [h]}))
        assert {:error, _} = checked_action(saved, :b, {:respond, [wall]})
        assert {:error, _} = checked_action(saved, :a, :pass_priority)
        {top, evs} = act(saved, :a, {:respond, [wall]})
        assert %{object_id: ^wall, changed?: true} = single_event!(evs, Events.TapPermanent)
        refute top.objects[id].tapped?
        assert top.objects[h].tapped? == tapped
        stats(resolve(top), id, 4, 4)
      end
    end
  end

  test "without attackers or available helpers there is no cost or trigger", c do
    {ready, [id, other]} = start([c.vigilant, c.ally])

    for ids <- [[], [other], [id, other]] do
      {out, evs} = attack(ready, ids)
      assert is_nil(out.pending_prompt)
      assert out.priority_player_id == :a
      assert out.zones.stack == []
      refute Enum.any?(evs, &is_struct(&1, Events.TriggerQueued))
    end
  end

  # Independent assignment model. Each source/line pays at most once, a helper
  # is spent only by a payment, and any two trigger orders are legal.
  for {layout, cards, second_line} <- [
        {:two_attackers, [:enlist, :enlist], 1},
        {:two_instances, [:twice], 2}
      ] do
    test "#{layout} covers all seven legal assignments and both trigger orders", c do
      attackers = Enum.map(unquote(cards), &Map.fetch!(c, &1))
      {ready, ids} = start(attackers ++ [c.small, c.large])
      {sources, [x, y]} = Enum.split(ids, -2)
      [id | _] = sources
      second = List.last(sources)
      line = unquote(second_line)
      powers = %{x => 1, y => 5}

      for first <- [nil, x, y], last <- [nil, x, y], is_nil(first) or first != last do
        {pick, early} = attack(ready, sources)
        saved = prompt(pick, id, [x, y])
        {next, mid} = act(saved, :a, {:respond, List.wrap(first)})
        saved = prompt(next, second, [x, y] -- List.wrap(first))
        if first, do: assert({:error, _} = checked_action(saved, :a, {:respond, [first]}))
        {done, late} = act(saved, :a, {:respond, List.wrap(last)})

        links =
          for {key, helper} <- [{{id, 1}, first}, {{second, line}, last}],
              helper != nil,
              into: %{},
              do: {key, powers[helper]}

        events = early ++ mid ++ late
        assert %{attackers: declared} = single_event!(events, Events.DeclareAttackers)
        assert declared == Map.new(sources, &{&1, {:player, :b}})
        taps = for %Events.TapPermanent{object_id: oid, changed?: true} <- events, do: oid
        assert Enum.sort(taps) == Enum.sort(sources ++ List.wrap(first) ++ List.wrap(last))

        queued =
          for %Events.TriggerQueued{source_object_id: owner, line: n} <- events, do: {owner, n}

        assert Enum.sort(queued) == Enum.sort(Map.keys(links))
        for h <- [x, y], do: assert(done.objects[h].tapped? == h in [first, last])
        for source <- sources, do: stats(done, source, 2, 4)

        if map_size(links) == 2 do
          view = Projection.for_player(done, :a)
          assert :ok == PlainDataCheck.check_projection(view, :a)
          projected = view.pending_prompt.options.triggers

          assert Map.new(projected, &{{&1.source_object_id, &1.line}, &1[:enlisted_object_id]}) ==
                   %{{id, 1} => first, {second, line} => last}
        end

        check_orders(done, sources, links)
      end
    end
  end

  defp check_orders(done, sources, links) do
    keys = Map.keys(links)

    for sequence <- Enum.uniq([keys, Enum.reverse(keys)]) do
      top =
        if length(keys) == 2 do
          assert %{kind: :order_triggers, options: %{triggers: triggers}} = done.pending_prompt
          ids = Map.new(triggers, &{{&1.source_object_id, &1.line}, &1.id})
          answer(done, Enum.map(Enum.reverse(sequence), &Map.fetch!(ids, &1)))
        else
          done
        end

      assert is_nil(top.pending_prompt)
      assert length(top.zones.stack) == map_size(links)

      check_resolutions(top, sequence, sources, links)
    end
  end

  defp check_resolutions(top, sequence, sources, links) do
    Enum.reduce(sequence, {top, %{}}, fn {id, _} = key, {s, bonus} ->
      out = resolve(s)
      next = Map.update(bonus, id, links[key], &(&1 + links[key]))
      for source <- sources, do: stats(out, source, 2 + Map.get(next, source, 0), 4)
      {out, next}
    end)
  end

  test "spending the only helper does not ask a second time", c do
    {ready, [x, y, h]} = start([c.enlist, c.enlist, c.small])
    {pick, _} = attack(ready, [y, x])
    done = pick |> prompt(x, [h]) |> answer([h])
    assert is_nil(done.pending_prompt)
    assert [_] = done.zones.stack
    out = resolve(done)
    stats(out, x, 3, 4)
    stats(out, y, 2, 4)
  end

  test "helper power is read once at resolution with changed last known information", c do
    for leave <- [false, true] do
      {stack, id, h} = paid(c, [c.boost, c.bounce])
      bigger = cast(stack, h)
      stats(bigger, h, 8, 7)
      ready = if leave, do: cast(bigger, h), else: bigger
      out = resolve(ready)
      stats(out, id, 10, 4)
      final = if leave, do: out, else: cast(out, h)
      stats(final, id, 10, 4)
      refute h in final.zones.battlefield
    end
  end

  test "untapping a helper and changing its power after resolution cannot change the bonus", c do
    {top, id, h} = paid(c, [c.untap, c.boost])
    untapped = cast(top, h)
    refute untapped.objects[h].tapped?
    done = untapped |> resolve() |> cast(h)
    stats(done, h, 8, 7)
    stats(done, id, 7, 4)
  end

  test "negative and zero power both trigger and grant zero power", c do
    {top, id, h} = paid(c, [c.shrink], helper: c.small)
    negative = cast(top, h)
    stats(negative, h, -1, 2)
    stats(resolve(negative), id, 2, 4)
    {top, id, _} = paid(c, [], helper: c.zero)
    stats(resolve(top), id, 2, 4)
  end

  test "losing the keyword before resolution leaves the independent trigger intact", c do
    {top, id, _} = paid(c, [c.transform])
    changed = cast(top, id)
    stats(changed, id, 1, 1)
    stats(resolve(changed), id, 6, 1)
  end

  test "a countered trigger never refunds its cost", c do
    {top, id, h} = paid(c, [c.counter])
    [trigger] = top.zones.stack
    done = cast(top, trigger)
    assert done.zones.stack == []
    assert done.objects[h].tapped?
    stats(done, id, 2, 4)
  end

  test "the source leaving cannot boost an identical neighbor", c do
    {ready, [id, twin, h]} = start([c.enlist, c.enlist, c.large], hand: [c.bounce])
    {pick, _} = attack(ready, [id])
    done = pick |> answer([h]) |> cast(id) |> resolve()
    refute id in done.zones.battlefield
    stats(done, twin, 2, 4)
  end

  test "the payment itself produces ordinary tap triggers in either resolution order", c do
    {ready, [id, h]} = start([c.enlist, c.tapped])
    {pick, _} = attack(ready, [id])
    ordered = answer(pick, [h])
    assert %{kind: :order_triggers, options: %{triggers: triggers}} = ordered.pending_prompt
    ids = Map.new(triggers, &{&1.source_object_id, &1.id})

    for [first, last] <- [[id, h], [h, id]] do
      mid = ordered |> answer([ids[last], ids[first]]) |> resolve()
      stats(mid, id, if(first == id, do: 4, else: 2), 4)
      assert mid.players.a.life == if(first == id, do: 20, else: 21)
      done = resolve(mid)
      stats(done, id, 4, 4)
      assert done.players.a.life == 21
    end
  end

  test "a defender leaving during costs restarts the whole declaration without spending a helper",
       c do
    {ready, [x, y, h, k]} = start([c.enlist, c.enlist, c.small, c.large], seats: [:a, :b, :c])
    {first, _} = attack(ready, [x, y])
    second = answer(first, [h])

    for pending <- [first, second] do
      {restart, evs} = act(pending, :b, :concede)
      assert %{kind: :declare_attackers, player_id: :a} = restart.pending_prompt
      assert restart.zones.stack == []
      refute Enum.any?(evs, &is_struct(&1, Events.DeclareAttackers))
      for oid <- [x, y, h, k], do: refute(restart.objects[oid].tapped?)
      assert {:error, _} = checked_action(restart, :a, {:respond, %{x => {:player, :b}}})
      retry = answer(restart, %{y => {:player, :c}})
      top = retry |> prompt(y, [x, h, k]) |> answer([h])
      stats(resolve(top), y, 3, 4)
    end
  end

  test "a helper changing controllers after payment still counts", c do
    {ready, [id, h]} = start([c.enlist, c.large], response: [c.steal])
    {pick, _} = attack(ready, [id])
    {priority, _} = act(answer(pick, [h]), :a, :pass_priority)
    [spell] = priority.zones[{:hand, :b}]
    {choose, _} = act(priority, :b, {:cast_spell, spell})
    {stack, _} = act(choose, :b, {:respond, [{:object, h}]})
    {changed, _} = pass(stack)
    assert Characteristics.get!(changed, h).controller_id == :b
    stats(resolve(changed), id, 7, 4)
  end

  test "the bonus determines damage and expires after postcombat main", c do
    {top, id, _} = paid(c, [])
    {declare, _} = pass(resolve(top))
    {blocked, _} = act(declare, :b, {:respond, %{}})
    {damage, _} = pass(blocked)
    assert damage.players.b.life == 13
    {ending, _} = pass(damage)
    {main, _} = pass(ending)
    assert main.phase == :postcombat_main
    stats(main, id, 7, 4)
    {ending, _} = pass(main)
    {next, _} = pass(ending)
    stats(next, id, 2, 4)
  end

  test "a stolen helper's owner leaves after payment", c do
    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b, :c],
        step: :beginning_of_combat,
        players: %{
          a: %{battlefield: [c.enlist], hand: [c.steal, c.boost]},
          b: %{battlefield: [c.fast]},
          c: %{}
        }
      })

    [id, h] = s.zones.battlefield
    changed = s |> cast(h) |> cast(h)
    assert Characteristics.get!(changed, h).controller_id == :a
    {ready, _} = pass(changed)
    top = ready |> answer(%{id => {:player, :c}}) |> prompt(id, [h]) |> answer([h])
    {left, _} = act(top, :b, :concede)
    refute h in left.zones.battlefield
    stats(resolve(left), id, 7, 4)
  end

  test "active player leaves during uncommitted costs", c do
    {ready, [x, y, h, _]} = start([c.enlist, c.enlist, c.small, c.large], seats: [:a, :b, :c])
    {first, _} = attack(ready, [x, y])
    second = answer(first, [h])

    for pending <- [first, second] do
      {out, evs} = act(pending, :a, :concede)
      assert is_nil(out.pending_prompt)
      assert out.zones.stack == []
      assert out.priority_player_id == :b
      refute Enum.any?(evs, &is_struct(&1, Events.DeclareAttackers))
    end
  end

  test "an ordinary attack trigger can resolve before or after the linked trigger", c do
    {ready, [id, h]} = start([c.fighter, c.large])
    {pick, _} = attack(ready, [id])
    ordered = answer(pick, [h])
    assert %{kind: :order_triggers, options: %{triggers: triggers}} = ordered.pending_prompt
    ids = Map.new(triggers, &{&1.line, &1.id})

    for {sequence, p, t} <- [{[ids[1], ids[2]], 3, 5}, {[ids[2], ids[1]], 7, 4}] do
      mid = ordered |> answer(sequence) |> resolve()
      stats(mid, id, p, t)
      stats(resolve(mid), id, 8, 5)
    end
  end

  test "a Myriad copy enters attacking without paying or triggering Enlist", c do
    leader = creature(Templates.load!(), "Enlist\nMyriad", 2, 4)
    {ready, [id, helper, spare] = ids} = start([leader, c.small, c.large], seats: [:a, :b, :c])
    {pick, _} = attack(ready, [id])
    order = answer(pick, [helper])
    assert %{kind: :order_triggers, options: %{trigger_ids: [x, y]}} = order.pending_prompt

    for sequence <- [[x, y], [y, x]] do
      {first, _} = order |> answer(sequence) |> pass()
      choice = if first.pending_prompt, do: first, else: elem(pass(first), 0)
      assert %{kind: :confirm_may, options: %{reason: :myriad}} = choice.pending_prompt
      {made, events} = act(choice, :a, {:respond, true})
      refute Enum.any?(events, &is_struct(&1, Events.TriggerQueued))
      assert is_nil(made.pending_prompt)
      assert [copy] = made.zones.battlefield -- ids
      assert made.combat.attackers[copy] == {:player, :c}
      assert :enlist in Characteristics.get!(made, copy).keywords
      done = if made.zones.stack == [], do: made, else: resolve(made)
      assert done.zones.stack == []
      refute done.objects[spare].tapped?
      stats(done, id, 3, 4)
      stats(done, copy, 2, 4)
    end
  end
end
