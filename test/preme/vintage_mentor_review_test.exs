defmodule Preme.VintageMentorReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Characteristics, Engine, Events, Templates}

  setup_all do
    lib = Templates.load!()

    soldier = fn text, power ->
      fixture(lib, "Creature — Soldier", text, %{"power" => power, "toughness" => "5"})
    end

    {:ok,
     mentor: soldier.("Mentor", "1"),
     twice: soldier.("Mentor\nMentor", "3"),
     scout: soldier.("Vigilance", "0"),
     hidden: soldier.("Shroud", "0"),
     walker: fixture(lib, "Planeswalker", "", %{"loyalty" => "5"}),
     grow: fixture(lib, "Instant", Preme.TestText.line!(:boost_one)),
     shrink: fixture(lib, "Instant", Preme.TestText.line!(:shrink_one)),
     bounce: fixture(lib, "Instant", Preme.TestText.line!(:bounce_creature)),
     steal: fixture(lib, "Instant", Preme.TestText.line!(:steal_untap))}
  end

  defp fixture(lib, type, text, fields \\ %{}) do
    raw = %{
      "layout" => "normal",
      "type_line" => type,
      "name" => type,
      "oracle_id" => type <> text,
      "oracle_text" => text,
      "mana_cost" => "{0}"
    }

    card = CardLoader.parse_card(Map.merge(raw, fields), lib)
    assert card.supported?, inspect({text, card.unsupported_reason})
    %{card_def: card}
  end

  defp boost(card, 0), do: card
  defp boost(card, n), do: Map.put(card, :counters, %{"+1/+1" => n})

  defp start(field, opts \\ []) do
    players = %{
      a: %{battlefield: field},
      b: %{hand: Keyword.get(opts, :hand, []), battlefield: Keyword.get(opts, :defense, [])}
    }

    players = if opts[:third], do: Map.put(players, :c, %{}), else: players

    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: Enum.sort(Map.keys(players)),
               players: players,
               step: :beginning_of_combat
             })

    {ready, _} = pass(s)
    assert %{kind: :declare_attackers} = ready.pending_prompt
    {ready, ready.zones.battlefield}
  end

  defp act(s, player, action) do
    case checked_action(s, player, action) do
      {:ok, next, events} -> {next, events}
      {:awaiting_input, _, _, next, events} -> {next, events}
      other -> flunk(inspect({s.step, action, other}, limit: 10))
    end
  end

  defp pass(s) do
    Enum.reduce(s.turn_order, {s, []}, fn _, {current, events} ->
      assert is_nil(current.pending_prompt)
      {next, emitted} = act(current, current.priority_player_id, :pass_priority)
      {next, events ++ emitted}
    end)
  end

  defp answer(s, choice), do: act(s, :a, {:respond, choice})

  defp attack(s, attackers) do
    answer(s, Map.new(attackers, &{&1, {:player, :b}}))
  end

  defp options(s, source, ids) do
    assert %{
             kind: :choose_targets,
             player_id: :a,
             options: %{
               legal_targets: legal,
               min_targets: 1,
               max_targets: 1,
               source_object_id: ^source
             }
           } = s.pending_prompt

    assert Enum.sort(legal) == Enum.sort(Enum.map(ids, &{:object, &1}))
  end

  defp choose(s, source, target) do
    {next, events} = answer(s, [{:object, target}])

    assert %{source_object_id: ^source, controller_id: :a, stack_object_id: id} =
             single_event!(events, Events.TriggerStacked)

    assert [^id | _] = next.zones.stack
    refute Enum.any?(events, &is_struct(&1, Events.AddCounter))
    next
  end

  defp resolve(s, target, amount) do
    assert [id | rest] = s.zones.stack
    {out, events} = pass(s)
    assert out.zones.stack == rest

    assert %Events.ResolveAbility{object_id: ^id, fizzled?: fizzled} =
             single_event!(events, Events.ResolveAbility)

    assert fizzled == (amount == 0)

    if fizzled do
      refute Enum.any?(events, &is_struct(&1, Events.AddCounter))
      assert out.objects[target] == s.objects[target]
    else
      assert %{object_id: ^target, kind: "+1/+1", by_player_id: :a, amount: ^amount} =
               single_event!(events, Events.AddCounter)

      initial = Map.get(s.objects[target].counters, "+1/+1", 0)
      assert out.objects[target].counters == %{"+1/+1" => initial + amount}
    end

    out
  end

  test "all 24 pairs of source power, neighbor power and attack membership", c do
    for power <- 1..3, other <- 0..3, attacking <- [true, false] do
      field = [
        boost(c.mentor, power - 1),
        boost(c.scout, other),
        Map.put(c.scout, :tapped?, true)
      ]

      {s, [source, target, idle]} = start(field)
      attackers = if attacking, do: [source, target], else: [source]
      {pending, events} = attack(s, attackers)
      assert pending.zones.stack == []
      refute pending.objects[target].tapped?
      assert pending.objects[idle].tapped?

      if attacking and other < power do
        options(pending, source, [target])
        done = pending |> choose(source, target) |> resolve(target, 1)
        assert Characteristics.get!(done, target).power == other + 1
        assert done.objects[source].counters == s.objects[source].counters
        assert done.objects[idle].counters == %{}
      else
        assert is_nil(pending.pending_prompt)

        assert %{source_object_id: ^source, reason: :no_legal_targets} =
                 single_event!(events, Events.TriggerRemoved)
      end
    end
  end

  test "staying home while a smaller creature attacks gives no trigger", c do
    {s, [_, other]} = start([c.mentor, c.scout])
    {out, events} = attack(s, [other])
    assert is_nil(out.pending_prompt)
    assert out.zones.stack == []
    refute Enum.any?(events, &is_struct(&1, Events.TriggerQueued))
  end

  test "a mentor attacking a planeswalker can choose another defender's attacker", c do
    field = [c.mentor, c.scout, c.scout, c.hidden]
    walker = Map.put(c.walker, :counters, %{"loyalty" => 5})
    {s, [source, x, y, hidden, pw]} = start(field, defense: [walker], third: true)

    {pending, _} =
      answer(s, %{
        source => {:object, pw},
        x => {:player, :b},
        y => {:player, :c},
        hidden => {:player, :b}
      })

    options(pending, source, [x, y])

    for illegal <- [[], [{:object, hidden}], [{:object, source}], [{:object, x}, {:object, y}]] do
      assert {:error, _} = checked_action(pending, :a, {:respond, illegal})
    end

    assert {:error, _} = checked_action(pending, :b, {:respond, [{:object, x}]})

    for {chosen, untouched} <- [{x, y}, {y, x}] do
      done = pending |> choose(source, chosen) |> resolve(chosen, 1)
      assert done.objects[untouched].counters == %{}
    end
  end

  defp interrupt(stack, target) do
    {priority, _} = act(stack, :a, :pass_priority)
    [spell | _] = priority.zones[{:hand, :b}]
    {pick, _} = act(priority, :b, {:cast_spell, spell})
    assert %{kind: :choose_targets} = pick.pending_prompt
    {top, _} = act(pick, :b, {:respond, [{:object, target}]})
    {out, _} = pass(top)
    out
  end

  for {spells, recipient, expected} <- [
        {[:grow], :target, 0},
        {[:shrink], :source, 0},
        {[:steal], :target, 0},
        {[:steal], :source, 1},
        {[:bounce], :target, 0},
        {[:bounce], :source, 1},
        {[:shrink, :bounce], :source, 0},
        {[:grow, :bounce], :source, 1}
      ] do
    test "recheck after #{inspect(spells)} on the #{recipient}", c do
      spells = unquote(spells)
      hand = Enum.map(spells, &Map.fetch!(c, &1))
      {s, [source, target]} = start([boost(c.mentor, 2), boost(c.scout, 2)], hand: hand)
      {pending, _} = attack(s, [source, target])
      options(pending, source, [target])
      stack = choose(pending, source, target)
      id = Map.fetch!(%{source: source, target: target}, unquote(recipient))
      changed = Enum.reduce(spells, stack, fn _, state -> interrupt(state, id) end)
      resolve(changed, target, unquote(expected))
    end
  end

  test "counter replacements apply at resolution", c do
    season = entry("Doubling Season")

    for {mine, theirs, amount} <- [{[season], [], 2}, {[], [season], 1}] do
      {s, [source, target, _]} = start([c.mentor, c.scout | mine], defense: theirs)
      {pending, _} = attack(s, [source, target])
      options(pending, source, [target])
      pending |> choose(source, target) |> resolve(target, amount)
    end
  end

  test "two instances on one source can choose independently", c do
    {s, [source, x, y]} = start([c.twice, c.scout, c.scout])
    {order, _} = attack(s, [source, x, y])
    assert %{kind: :order_triggers, options: %{trigger_ids: [u, v]}} = order.pending_prompt

    for ids <- [[u, v], [v, u]], second <- [x, y] do
      {first, _} = answer(order, ids)
      options(first, source, [x, y])
      pending = choose(first, source, x)
      options(pending, source, [x, y])
      done = pending |> choose(source, second) |> resolve(second, 1) |> resolve(x, 1)
      assert done.zones.stack == []
    end
  end

  test "power 3 and 4 mentors targeting the same 2 in either order", c do
    {s, [a, b, target]} = start([boost(c.mentor, 2), boost(c.mentor, 3), boost(c.scout, 2)])
    {order, _} = attack(s, [a, b, target])

    assert %{kind: :order_triggers, options: %{triggers: [_, _] = triggers}} =
             order.pending_prompt

    ids = Map.new(triggers, &{&1.source_object_id, &1.id})

    for {bottom, top, last} <- [{a, b, 0}, {b, a, 1}] do
      {pending, _} = answer(order, [ids[bottom], ids[top]])

      stack =
        Enum.reduce([bottom, top], pending, fn source, prompt ->
          options(prompt, source, if(source == a, do: [target], else: [a, target]))
          choose(prompt, source, target)
        end)

      done = stack |> resolve(target, 1) |> resolve(target, last)
      assert done.zones.stack == []
    end
  end
end
