defmodule Preme.VintageCasualtyReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Engine, Events, GameState, ManaPool, Projection, Templates}
  alias Preme.Oracle.PlainDataCheck

  @red %{R: 2}
  @one %{C: 1}

  setup_all do
    lib = Templates.load!()
    spells = Map.new(1..3, fn n -> {n, spell(lib, "Casualty #{n}")} end)

    bodies =
      Map.new(0..4, fn p ->
        raw = %{"power" => to_string(p), "toughness" => "6"}
        {p, fixture(lib, "Creature — Scout", "", raw)}
      end)

    {:ok, spells: spells, bodies: bodies, twice: spell(lib, "Casualty 1\nCasualty 3")}
  end

  defp spell(lib, keyword), do: fixture(lib, "Sorcery", keyword <> "\nYou gain 3 life.", %{})

  defp fixture(lib, type, text, fields) do
    raw = %{
      "name" => type,
      "oracle_id" => type <> text <> inspect(fields),
      "type_line" => type,
      "layout" => "normal",
      "mana_cost" => "{1}",
      "oracle_text" => text
    }

    card = CardLoader.parse_card(Map.merge(raw, fields), lib)
    assert card.supported?, inspect({text, card.unsupported_reason})
    %{card_def: card}
  end

  defp start(spell, mana, field, b, others \\ %{}) do
    players = Map.merge(others, %{a: %{hand: [spell], battlefield: field}, b: b})

    assert {:ok, s, _} =
             Engine.from_setup(%{
               players: players,
               turn_order: Enum.sort(Map.keys(players)),
               step: :precombat_main
             })

    pool = Enum.reduce(mana, ManaPool.new(), fn {color, n}, p -> ManaPool.add(p, color, n) end)
    {put_in(s.players.a.mana_pool, pool), s.zones.battlefield}
  end

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, out, evs} -> {out, evs}
      {:awaiting_input, _, _, out, evs} -> {out, evs}
      other -> flunk(inspect({pid, action, other}, limit: 10))
    end
  end

  defp answer(s, value) do
    assert %{id: id, player_id: pid} = s.pending_prompt
    act(s, pid, {:respond, id, value})
  end

  defp next(s, value), do: elem(answer(s, value), 0)

  defp pass(s) do
    for pid <- s.turn_order, not s.players[pid].lost?, reduce: {s, []} do
      {cur, evs} ->
        assert is_nil(cur.pending_prompt)
        {out, more} = act(cur, cur.priority_player_id, :pass_priority)
        {out, evs ++ more}
    end
  end

  defp cast(s) do
    [id] = s.zones[{:hand, :a}]
    assert {:cast_spell, id, %{using: :normal}} in Engine.legal_actions(s, :a)
    elem(act(s, :a, {:cast_spell, id}), 0)
  end

  defp choice(s) do
    view = Projection.for_player(s, :a)
    assert :ok == PlainDataCheck.check_projection(view, :a)

    assert %{kind: :choose_additional_cost, player_id: :a, options: %{choices: choices}} =
             view.pending_prompt

    assert Enum.map(choices, &{&1.id, &1.index}) == [casualty: 0, decline: 1]
    assert {:error, _} = checked_action(s, :a, {:respond, :unknown})
    s
  end

  defp mana(s, amount) do
    assert %{kind: :pay_mana} = s.pending_prompt
    next(s, %{pay: amount})
  end

  defp cost(s, expected) do
    assert %{
             kind: :pay_cost_objects,
             player_id: :a,
             options: %{cost_kind: :sacrifice, min: 1, max: 1, candidates: ids}
           } = s.pending_prompt

    assert Enum.sort(ids) == Enum.sort(expected)
    s
  end

  defp paid(s, id) do
    {stack, evs} = answer(s, [id])
    assert is_nil(stack.pending_prompt)
    assert [trigger, spell] = stack.zones.stack

    assert %{source_object_id: ^spell, controller_id: :a, stack_object_id: ^trigger} =
             single_event!(evs, Events.TriggerStacked)

    assert %{object_id: ^spell, player_id: :a} = single_event!(evs, Events.CastSpell)

    assert [%Events.MoveZone{object_id: ^id, from: :battlefield}] =
             for(%Events.MoveZone{reason: :sacrifice} = e <- evs, do: e)

    assert Enum.find_index(evs, &match?(%Events.MoveZone{reason: :sacrifice}, &1)) <
             Enum.find_index(evs, &is_struct(&1, Events.CastSpell))

    refute id in stack.zones.battlefield
    refute Enum.any?(evs, &is_struct(&1, Events.CreateSpellCopy))
    stack
  end

  defp copied(s, evs, original) do
    assert [copy | _] = s.zones.stack

    assert %{
             kind: :copy,
             controller_id: :a,
             owner_id: :a,
             stack_data: %{copy?: true, copied_from_object_id: ^original}
           } = s.objects[copy]

    single_event!(evs, Events.CreateSpellCopy)
    refute Enum.any?(evs, &is_struct(&1, Events.CastSpell))
    refute Enum.any?(evs, &is_struct(&1, Events.TriggerStacked))
    s
  end

  defp resolve(s), do: elem(pass(s), 0)

  test "all three thresholds against current power, counters and tapping in sixty boards", c do
    for n <- 1..3, p <- 0..4, counter <- [0, 1], tapped <- [false, true] do
      own =
        Map.merge(c.bodies[p], %{
          tapped?: tapped,
          counters: if(counter == 1, do: %{"+1/+1" => 1}, else: %{})
        })

      {s, [id, _]} = start(c.spells[n], @one, [own], %{battlefield: [c.bodies[4]]})
      offered = cast(s)

      normal =
        if p + counter >= n do
          pick = offered |> choice() |> next(0) |> mana(@one) |> cost([id])
          stack = paid(pick, id)
          [_, spell] = stack.zones.stack
          {cloned, events} = pass(stack)
          assert [_, ^spell] = cloned.zones.stack
          first = cloned |> copied(events, spell) |> resolve()
          assert first.players.a.life == 23
          assert first.zones.stack == [spell]
          done = resolve(first)
          assert done.players.a.life == 26
          assert done.zones.stack == []
          assert length(done.zones[{:graveyard, :a}]) == 2
          next(offered, 1)
        else
          offered
        end

      plain = mana(normal, @one)
      assert [_] = plain.zones.stack
      assert id in plain.zones.battlefield
      done = resolve(plain)
      assert done.players.a.life == 23
      assert done.zones.stack == []
    end
  end

  defp light(c, spells \\ []) do
    start(
      entry("Light 'Em Up"),
      @red,
      [c.bodies[1], c.bodies[2], c.bodies[4]],
      %{hand: spells, battlefield: [c.bodies[3]]},
      %{c: %{battlefield: [c.bodies[4]]}}
    )
  end

  defp target(s, to) do
    assert %{kind: :choose_targets, player_id: :a} = s.pending_prompt
    next(s, [{:object, to}])
  end

  defp announce(s, to), do: s |> cast() |> choice() |> next(:casualty) |> target(to) |> mana(@red)

  test "targets precede sacrifice, invalid objects are rejected and cancellation restores the hand",
       c do
    {s, [small, x, y, enemy, third]} = light(c)
    offer = s |> cast() |> choice()
    targets = next(offer, :casualty)
    pay = target(targets, x)
    pick = pay |> mana(@red) |> cost([x, y])
    assert {:ok, saved} = GameState.from_binary(GameState.to_binary(pick))

    for answer <- [[], [small], [enemy], [third], [x, y], [x, x]] do
      assert {:error, _} = checked_action(saved, :a, {:respond, answer})
    end

    for stage <- [offer, targets, pay, saved] do
      {rolled, evs} = answer(stage, :cancel)
      assert rolled == s
      single_event!(evs, Events.ActionCancelled)
    end

    for id <- [x, y], do: paid(saved, id)
    plain = offer |> next(:decline) |> target(enemy) |> mana(@red)
    assert [_] = plain.zones.stack
    assert resolve(plain).objects[enemy].damage_marked == 2
  end

  defp retarget(stack) do
    {pending, _} = pass(stack)
    assert %{kind: :choose_new_targets, player_id: :a} = pending.pending_prompt

    assert %{waiting_for: :a, kind: :choose_new_targets} =
             Projection.for_player(pending, :b).pending_prompt

    assert {:error, _} = checked_action(pending, :a, {:respond, [{:player, :c}]})
    pending
  end

  test "copy keeps or changes the spell target independently, including after its target was paid",
       c do
    {s, [_, x, _, enemy, third]} = light(c)

    for aim <- [x, enemy], pick <- [:keep, [{:object, third}]] do
      stack = s |> announce(aim) |> paid(x)
      assert [_, original] = stack.zones.stack
      {out, evs} = stack |> retarget() |> answer(pick)
      assert [_, ^original] = out.zones.stack
      first = out |> copied(evs, original) |> resolve()
      assert first.zones.stack == [original]

      assert first.objects[enemy].damage_marked ==
               if(aim == enemy and pick == :keep, do: 2, else: 0)

      assert first.objects[third].damage_marked == if(pick == :keep, do: 0, else: 2)
      done = resolve(first)
      assert done.zones.stack == []

      assert done.objects[enemy].damage_marked ==
               first.objects[enemy].damage_marked + if(aim == enemy, do: 2, else: 0)

      assert done.objects[third].damage_marked == first.objects[third].damage_marked
    end
  end

  for {name, what} <- [{"Stifle", :trigger}, {"Counterspell", :original}] do
    test "#{name} counters the #{what} while the sacrifice stays paid", c do
      answer_spell = %{card_def: %{card(unquote(name)) | mana_value: 0, mana_cost: %{}}}
      {s, [_, x, _, enemy, third]} = light(c, [answer_spell])
      stack = s |> announce(enemy) |> paid(x)
      assert [trigger, original] = stack.zones.stack
      which = Map.fetch!(%{trigger: trigger, original: original}, unquote(what))
      {priority, _} = act(stack, :a, :pass_priority)
      [spell] = priority.zones[{:hand, :b}]
      {pick, _} = act(priority, :b, {:cast_spell, spell})
      top = next(pick, [{:object, which}])
      remaining = resolve(top)
      refute x in remaining.zones.battlefield
      survived(remaining, unquote(what), original, enemy, third)
    end
  end

  defp survived(s, :trigger, original, enemy, third) do
    assert [^original] = s.zones.stack
    done = resolve(s)
    assert done.objects[enemy].damage_marked == 2
    assert done.objects[third].damage_marked == 0
  end

  defp survived(s, :original, original, enemy, third) do
    assert [_] = s.zones.stack
    {out, evs} = s |> retarget() |> answer([{:object, third}])
    done = out |> copied(evs, original) |> resolve()
    assert done.zones.stack == []
    assert done.objects[enemy].damage_marked == 0
    assert done.objects[third].damage_marked == 2
  end

  test "reserve the only three-power creature for the second Casualty cost", c do
    {s, [weak, strong]} = start(c.twice, @one, [c.bodies[1], c.bodies[3]], %{})
    first = s |> cast() |> next(:casualty) |> next(:casualty) |> mana(@one)
    assert {:error, :invalid_cost_objects} = checked_action(first, :a, {:respond, [strong]})
    first |> cost([weak]) |> next([weak]) |> cost([strong])
  end

  test "two instances require distinct sacrifices and count only the paid triggers", c do
    {s, [weak, strong]} = start(c.twice, @one, [c.bodies[1], c.bodies[3]], %{})
    offer = s |> cast() |> choice()

    for first <- [:casualty, :decline], second <- [:casualty, :decline] do
      payment = offer |> next(first) |> choice() |> next(second) |> mana(@one)
      stage = if first == :casualty, do: next(payment, [weak]), else: payment
      stack = if second == :casualty, do: stage |> cost([strong]) |> next([strong]), else: stage
      count = Enum.count([first, second], &(&1 == :casualty))
      assert length(stack.zones.battlefield) == 2 - count
      finish_instances(stack, count)
    end
  end

  defp finish_instances(graveyard, 2) do
    assert %{kind: :order_graveyard_cards, options: %{cards: [_, _] = cards}} =
             graveyard.pending_prompt

    order = next(graveyard, cards)
    assert %{kind: :order_triggers, options: %{trigger_ids: [x, y]}} = order.pending_prompt

    for ids <- [[x, y], [y, x]] do
      stack = next(order, ids)
      assert length(stack.zones.stack) == 3
      out = Enum.reduce(1..5, stack, fn _, cur -> resolve(cur) end)
      assert out.zones.stack == []
      assert out.players.a.life == 29
    end
  end

  defp finish_instances(stack, n) do
    assert length(stack.zones.stack) == 1 + n
    done = Enum.reduce(1..(1 + 2 * n), stack, fn _, cur -> resolve(cur) end)
    assert done.zones.stack == []
    assert done.players.a.life == 23 + 3 * n
  end
end
