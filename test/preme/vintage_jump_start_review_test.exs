defmodule Preme.VintageJumpStartReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage

  alias Preme.{
    CardDefinition,
    Engine,
    Events,
    ManaPool,
    Projection,
    ReplacementEffect,
    TurnHistory
  }

  alias Preme.Oracle.PlainDataCheck

  @direct "Direct Current"
  @idea "Radical Idea"

  defp start(a, others \\ %{b: %{}}, step \\ :precombat_main) do
    players = Map.put(others, :a, a)

    assert {:ok, s, _} =
             Engine.from_setup(%{
               players: players,
               turn_order: Enum.sort(Map.keys(players)),
               step: step
             })

    s
  end

  defp fund(s, mana, pid \\ :a) do
    pool =
      Enum.reduce(mana, ManaPool.new(), fn {type, n}, pool -> ManaPool.add(pool, type, n) end)

    put_in(s.players[pid].mana_pool, pool)
  end

  defp methods(s, id, pid \\ :a) do
    {actions, stats} = Engine.legal_actions_with_stats(s, pid)
    assert stats.unsure_actions == []
    for {:cast_spell, ^id, opts} <- actions, do: Map.get(opts, :using, :normal)
  end

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, next, events} -> {next, events}
      {:awaiting_input, ^pid, _, next, events} -> {next, events}
      {:awaiting_input, _, _, next, events} -> {next, events}
      other -> flunk(inspect({pid, action, other}, limit: 12))
    end
  end

  defp reply(s, choice) do
    assert %{player_id: pid, id: id} = s.pending_prompt
    act(s, pid, {:respond, id, choice})
  end

  defp resolve(s) do
    live = Enum.reject(s.turn_order, &s.players[&1].lost?)

    Enum.reduce(live, {s, []}, fn _, {cur, events} ->
      assert is_nil(cur.pending_prompt)
      {out, more} = act(cur, cur.priority_player_id, :pass_priority)
      {out, events ++ more}
    end)
  end

  @blue %{U: 1, C: 1}
  @red %{R: 2, C: 1}

  defp pay(s, mana) do
    assert %{kind: :pay_mana} = s.pending_prompt
    elem(reply(s, %{pay: mana}), 0)
  end

  defp choose(s, oid) do
    {next, _} = act(s, s.priority_player_id, {:cast_spell, oid, %{using: :jump_start}})
    next
  end

  defp pick(s, mana) do
    out = pay(s, mana)

    assert %{kind: :pay_cost_objects, options: %{cost_kind: :discard, min: 1, max: 1}} =
             out.pending_prompt

    out
  end

  defp paid(s, card) do
    assert %{player_id: pid} = s.pending_prompt
    {out, ev} = reply(s, [card])
    assert is_nil(out.pending_prompt)
    assert [oid | _] = out.zones.stack

    assert %{
             object_id: ^card,
             player_id: ^pid,
             reason: :cost,
             filtered_cost?: false,
             new_object_id: moved
           } = single_event!(ev, Events.DiscardCard)

    assert %{object_id: ^oid, player_id: ^pid} = single_event!(ev, Events.CastSpell)

    assert Enum.find_index(ev, &is_struct(&1, Events.DiscardCard)) <
             Enum.find_index(ev, &is_struct(&1, Events.CastSpell))

    assert TurnHistory.cards_discarded(out.turn_history, pid) ==
             TurnHistory.cards_discarded(s.turn_history, pid) + 1

    assert out.objects[moved].entity_id == s.objects[card].entity_id
    assert out.objects[oid].stack_data.cast_from_zone == :graveyard

    for viewer <- [:a, :b] do
      view = Projection.for_player(out, viewer)
      assert :ok == PlainDataCheck.check_projection(view, viewer)
      assert [%{stack_info: %{cast_method: :jump_start}} | _] = view.stack
    end

    {out, moved}
  end

  defp exiled(before_s, id, done) do
    assert done.zones.stack == []
    entity = before_s.objects[id].entity_id
    assert [to] = Enum.filter(done.zones.exile, &(done.objects[&1].entity_id == entity))
    refute to == id
    refute Map.has_key?(done.objects, id)
    assert methods(done, to) == []
    assert {:error, _} = checked_action(done, :a, {:cast_spell, to, %{using: :jump_start}})
  end

  test "CR 702.133a ownership, timing, mana, origin and discard eligibility in 160 positions" do
    for {name, exact} <- [{@direct, @red}, {@idea, @blue}],
        step <- [:upkeep, :precombat_main],
        zone <- [{:hand, :a}, {:graveyard, :a}, {:graveyard, :b}, :exile, {:library, :a}],
        hand <- [[], ["Bear Cub"], ["Mountain"], ["Dryad Arbor"]],
        mana <- [exact, %{G: 3}] do
      {loc, owner} = if zone == :exile, do: {:exile, :a}, else: zone
      ps = %{a: %{hand: Enum.map(hand, &entry/1)}, b: %{hand: [entry("Island")]}}
      ps = update_in(ps[owner][loc], &[entry(name) | &1 || []])
      s = start(ps.a, %{b: ps.b}, step) |> fund(mana)
      [id | _] = s.zones[zone]

      expected =
        cond do
          mana != exact or (name == @direct and step == :upkeep) -> []
          zone == {:hand, :a} -> [:normal]
          zone == {:graveyard, :a} and hand != [] -> [:jump_start]
          true -> []
        end

      actual = methods(s, id)
      assert actual == expected, inspect({name, step, zone, hand, mana, actual, expected})

      if mana == exact and hand != [] do
        result = checked_action(s, :a, {:cast_spell, id, %{using: :jump_start}})

        if expected == [:jump_start],
          do: assert({:awaiting_input, :a, _, _, _} = result),
          else: assert({:error, _} = result)
      end
    end
  end

  test "hand cast then Jump-start of the same entity, with one discard and two independent draws" do
    s =
      start(%{
        hand: [entry(@idea), entry("Bear Cub")],
        library: [entry("Mountain"), entry("Island")]
      })
      |> fund(%{U: 2, C: 2})

    [spell, bear] = s.zones[{:hand, :a}]
    {pay, _} = act(s, :a, {:cast_spell, spell})
    stack = pay(pay, @blue)
    assert [%{stack_info: %{cast_method: :normal}}] = Projection.for_player(stack, :b).stack
    assert stack.zones[{:hand, :a}] == [bear]
    {ready, ev} = resolve(stack)
    single_event!(ev, Events.DrawCard)
    assert [id] = ready.zones[{:graveyard, :a}]
    assert ready.objects[id].entity_id == s.objects[spell].entity_id
    assert methods(ready, id) == [:jump_start]
    {next, _} = act(ready, :a, {:cast_spell, id})
    {stack, moved} = next |> pick(@blue) |> paid(bear)
    {done, ev} = resolve(stack)
    single_event!(ev, Events.DrawCard)
    assert done.zones[{:graveyard, :a}] == [moved]
    assert length(done.zones[{:hand, :a}]) == 2
    assert done.players.a.mana_pool == ManaPool.new()
    exiled(ready, id, done)
  end

  test "a saved discard prompt distinguishes all cards, validates replies and cancels atomically" do
    s =
      start(
        %{
          hand: Enum.map(["Dryad Arbor", "Forest", "Bear Cub", @idea], &entry/1),
          graveyard: [entry(@direct)],
          battlefield: [entry("Mountain")]
        },
        %{b: %{hand: [entry("Island")]}}
      )
      |> fund(@red)

    [id] = s.zones[{:graveyard, :a}]
    hand = s.zones[{:hand, :a}]
    [x, y | _] = hand
    [foreign] = s.zones[{:hand, :b}]
    [field] = s.zones.battlefield

    for using <- [:normal, :flashback, :retrace, :without_paying] do
      assert {:error, _} = checked_action(s, :a, {:cast_spell, id, %{using: using}})
    end

    target = choose(s, id)
    assert %{kind: :choose_targets} = target.pending_prompt
    {mana, _} = reply(target, [{:player, :b}])
    choice = pick(mana, @red)
    assert Enum.sort(choice.pending_prompt.options.candidates) == Enum.sort(hand)
    assert %{waiting_for: :a} = Projection.for_player(choice, :b).pending_prompt
    assert {:error, _} = checked_action(choice, :b, {:respond, [x]})
    assert {:error, _} = checked_action(choice, :a, {:respond, mana.pending_prompt.id, [x]})

    for bad <- [[], [field], [foreign], [id], [x, x], [x, y]] do
      assert {:error, _} = checked_action(choice, :a, {:respond, bad})
    end

    for stage <- [target, mana, choice] do
      {rolled, ev} = reply(stage, :cancel)
      assert rolled == s
      single_event!(ev, Events.ActionCancelled)
    end

    for cost <- hand do
      {stack, moved} = paid(choice, cost)
      assert stack.zones[{:hand, :a}] == List.delete(hand, cost)
      {done, _} = resolve(stack)
      assert done.players.b.life == 18
      assert done.zones[{:graveyard, :a}] == [moved]
      exiled(s, id, done)
    end
  end

  test "an unfiltered discard can legally be redirected to a hidden destination" do
    s =
      start(%{hand: [entry("Island")], graveyard: [entry(@direct)]}, %{
        b: %{battlefield: [entry("Bear Cub")]},
        c: %{battlefield: [entry("Leyline of the Void")]},
        d: %{}
      })
      |> fund(@red)

    effect = %ReplacementEffect{
      id: 50,
      controller_id: :b,
      source_object_id: hd(s.zones.battlefield),
      text: "Put on bottom without revealing",
      timestamp: 5,
      kind: :replacement,
      duration: :permanent,
      pattern: {:zone_move, %{object: :any, from: :any, to: :graveyard}},
      modification: {:redirect, :owner_library, %{position: :bottom, reveal?: false}}
    }

    s = %{s | replacement_effects: [effect]}
    [id] = s.zones[{:graveyard, :a}]
    [cost] = s.zones[{:hand, :a}]
    {mana, _} = s |> choose(id) |> reply([{:player, :b}])
    {ask, _} = mana |> pick(@red) |> reply([cost])
    assert %{kind: :choose_replacement, options: %{candidates: [_, _]}} = ask.pending_prompt

    for {pid, to} <- [{:d, :exile}, {:c, {:library, :a}}] do
      {next, before} = act(ask, pid, :concede)

      {stack, ev} =
        if pid == :d do
          assert %{kind: :choose_replacement, options: %{candidates: candidates}} =
                   next.pending_prompt

          assert %{id: replacement} =
                   Enum.find(candidates, &(&1.source_name == "Leyline of the Void"))

          {out, more} = reply(next, replacement)
          {out, before ++ more}
        else
          {next, before}
        end

      assert is_nil(stack.pending_prompt)
      assert %{player_id: ^pid} = single_event!(ev, Events.PlayerConceded)

      assert %{new_object_id: moved, filtered_cost?: false} =
               single_event!(ev, Events.DiscardCard)

      assert moved in stack.zones[to]
      single_event!(ev, Events.CastSpell)
      assert stack.players.a.mana_pool == ManaPool.new()
      assert stack.zones[{:hand, :a}] == []

      if pid == :c do
        {order, _} = resolve(stack)

        assert %{kind: :choose_replacement, options: %{candidates: [_, _] = exits}} =
                 order.pending_prompt

        assert Enum.any?(exits, &(&1.id == {:rule, :jump_start}))

        for replacement <- exits do
          {done, _} = reply(order, replacement.id)
          exiled(s, id, done)
        end
      end
    end
  end

  test "counter, bounce the spell, or remove the last target before resolution" do
    for route <- [:counter, :bounce, :fizzle] do
      effect = Enum.find_value(card("Unsummon").abilities, &Map.get(&1, :effect))
      counter = card("Counterspell")

      bounce = %{
        counter
        | abilities:
            Enum.map(counter.abilities, fn ab ->
              if Map.has_key?(ab, :effect), do: Map.put(ab, :effect, effect), else: ab
            end)
      }

      response = Map.fetch!(%{counter: counter, bounce: bounce, fizzle: card("Unsummon")}, route)
      instant = %{card_def: %{response | mana_cost: %{}, mana_value: 0}}

      s =
        start(%{hand: [entry("Bear Cub")], graveyard: [entry(@direct)]}, %{
          b: %{battlefield: [entry("Hill Giant")], hand: [instant]}
        })
        |> fund(@red)

      [id] = s.zones[{:graveyard, :a}]
      [cost] = s.zones[{:hand, :a}]
      [bear] = s.zones.battlefield
      {mana, _} = s |> choose(id) |> reply([{:object, bear}])
      {stack, moved} = mana |> pick(@red) |> paid(cost)
      [spell] = stack.zones.stack
      {prio, _} = act(stack, :a, :pass_priority)
      [answer] = prio.zones[{:hand, :b}]
      {ask, _} = act(prio, :b, {:cast_spell, answer})
      target = if route == :fizzle, do: bear, else: spell
      {both, _} = reply(ask, [{:object, target}])
      {result, _} = resolve(both)
      {done, _} = if route == :fizzle, do: resolve(result), else: {result, []}
      assert done.zones[{:graveyard, :a}] == [moved]
      assert done.zones[{:hand, :a}] == []
      exiled(s, id, done)
    end
  end

  test "Snapcaster provides two plans with distinct projected costs and a common exit" do
    s =
      start(%{
        hand: [entry("Snapcaster Mage"), entry("Bear Cub")],
        graveyard: [entry(@idea)],
        library: [entry("Mountain")]
      })
      |> fund(%{U: 2, C: 2})

    [id] = s.zones[{:graveyard, :a}]
    [snap, cost] = s.zones[{:hand, :a}]
    {ask, _} = act(s, :a, {:cast_spell, snap})
    {trigger, _} = ask |> pay(@blue) |> resolve()
    {stack, _} = reply(trigger, [{:object, id}])
    {ready, _} = resolve(stack)
    assert Enum.sort(methods(ready, id)) == [:flashback, :jump_start]
    {choice, _} = act(ready, :a, {:cast_spell, id})

    assert %{kind: :choose_cast_plan, options: %{plans: plans}} =
             Projection.for_player(choice, :a).pending_prompt

    assert %{flashback: [], jump_start: [text]} = Map.new(plans, &{&1.using, &1.non_mana_costs})
    assert text =~ ~r/discard a card/i
    assert {^ready, _} = reply(choice, :cancel)

    for via <- [:jump_start, :flashback] do
      {pay, _} = reply(choice, via)
      next = pay(pay, @blue)
      stack = if via == :jump_start, do: elem(paid(next, cost), 0), else: next
      assert cost in stack.zones[{:hand, :a}] == (via == :flashback)
      {done, _} = resolve(stack)
      exiled(s, id, done)
    end
  end

  test "a discarded card can immediately supply Dredge for the spell drawing it back" do
    s =
      start(%{
        hand: [entry("Dakmor Salvage")],
        graveyard: [entry(@idea)],
        library: [entry("Forest"), entry("Island")]
      })
      |> fund(@blue)

    [id] = s.zones[{:graveyard, :a}]
    [card] = s.zones[{:hand, :a}]
    {stack, source} = s |> choose(id) |> pick(@blue) |> paid(card)
    {ask, _} = resolve(stack)
    assert %{options: %{options: [{:dredge, ^source, 2}, :draw]}} = ask.pending_prompt
    {order, _} = reply(ask, {:dredge, source, 2})
    assert %{kind: :order_graveyard_cards, options: %{cards: cards}} = order.pending_prompt
    {done, _} = reply(order, Enum.reverse(cards))
    assert [returned] = done.zones[{:hand, :a}]
    assert done.objects[returned].entity_id == s.objects[card].entity_id
    exiled(s, id, done)
  end

  test "taxes and another mandatory discard each require their own available resource" do
    s =
      start(%{hand: [entry("Forest")], graveyard: [entry(@idea)]}, %{
        b: %{battlefield: [entry("Thalia, Guardian of Thraben")]}
      })

    [id] = s.zones[{:graveyard, :a}]
    assert methods(fund(s, @blue), id) == []
    assert methods(fund(s, %{U: 1, C: 2}), id) == [:jump_start]
    spell = card(@idea)

    cost = %{
      id: {:line, 3},
      line: 3,
      kind: :additional_cost,
      cost: [{:discard, {:type, :creature}, 1}]
    }

    priced = %{card_def: %{spell | abilities: spell.abilities ++ [cost]}}

    for {hand, expected} <- [
          {["Dryad Arbor"], []},
          {["Island", "Forest"], []},
          {["Bear Cub", "Island"], [:jump_start]}
        ] do
      probe = start(%{hand: Enum.map(hand, &entry/1), graveyard: [priced]}) |> fund(@blue)
      [oid] = probe.zones[{:graveyard, :a}]
      assert methods(probe, oid) == expected
    end
  end

  test "a nonactive caster can pay after a bystander concedes, or leave during either prompt" do
    s =
      start(
        %{},
        %{
          b: %{hand: [entry("Bear Cub")], graveyard: [entry(@idea)], library: [entry("Island")]},
          c: %{},
          d: %{}
        },
        :upkeep
      )
      |> fund(@blue, :b)

    [id] = s.zones[{:graveyard, :b}]
    [cost] = s.zones[{:hand, :b}]
    {turn, _} = act(s, :a, :pass_priority)
    assert methods(turn, id, :b) == [:jump_start]
    pay = choose(turn, id)
    pick = pick(pay, @blue)

    for stage <- [pay, pick] do
      {out, ev} = act(stage, :b, :concede)
      single_event!(ev, Events.PlayerConceded)
      assert out.players.b.lost?
      assert is_nil(out.pending_prompt)
      assert out.zones.stack == []
    end

    {kept, _} = act(pick, :d, :concede)
    assert %{player_id: :b, id: prompt} = kept.pending_prompt
    assert prompt == pick.pending_prompt.id
    {stack, _} = paid(kept, cost)
    {done, ev} = resolve(stack)
    assert %{player_id: :b} = single_event!(ev, Events.DrawCard)
    exiled(s, id, done)
  end

  test "a separate graveyard permission can cast normally without the Jump-start payment" do
    permission = %{from: :graveyard, filter: :card, allow_lands?: false}

    ability = %{
      id: {:line, 1},
      line: 1,
      kind: :static,
      filter: {:player, :you},
      modifications: [{:rule, {:play_permission, permission}}],
      source_zones: [:battlefield]
    }

    grant = %CardDefinition{
      oracle_id: "grant",
      name: "Grant",
      layout: "normal",
      types: [:artifact],
      abilities: [ability],
      supported?: true
    }

    for hand <- [[], [entry("Forest")]] do
      s =
        start(%{hand: hand, graveyard: [entry(@direct)], battlefield: [%{card_def: grant}]})
        |> fund(@red)

      [id] = s.zones[{:graveyard, :a}]
      [source] = s.zones.battlefield

      assert Enum.sort(methods(s, id)) ==
               if(hand == [], do: [:normal], else: [:jump_start, :normal])

      {choose, _} = act(s, :a, {:cast_spell, id, %{using: :normal, with: source}})
      {pay, _} = reply(choose, [{:player, :b}])
      {stacked, events} = reply(pay, %{pay: @red})
      assert is_nil(stacked.pending_prompt)
      assert stacked.zones[{:hand, :a}] == s.zones[{:hand, :a}]
      refute Enum.any?(events, &is_struct(&1, Events.DiscardCard))
      {out, _} = resolve(stacked)
      assert out.players.b.life == 18
      assert out.zones.exile == []
      assert [returned] = out.zones[{:graveyard, :a}]
      assert out.objects[returned].entity_id == s.objects[id].entity_id
    end
  end
end
