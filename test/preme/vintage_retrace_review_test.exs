defmodule Preme.VintageRetraceReviewTest do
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

  @jab "Flame Jab"
  @grace "Oona's Grace"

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

  defp pay_to_discard(s, target, mana) do
    assert %{kind: :choose_targets} = s.pending_prompt
    {pay, _} = reply(s, [target])
    assert %{kind: :pay_mana} = pay.pending_prompt
    {pick, _} = reply(pay, %{pay: mana})

    assert %{kind: :pay_cost_objects, options: %{cost_kind: :discard, min: 1, max: 1}} =
             pick.pending_prompt

    {pay, pick}
  end

  defp discard(pick, land) do
    pid = pick.pending_prompt.player_id
    entity = pick.objects[land].entity_id
    {out, events} = reply(pick, [land])
    assert is_nil(out.pending_prompt)
    assert [spell | _] = out.zones.stack

    assert %Events.DiscardCard{
             player_id: ^pid,
             object_id: ^land,
             entity_id: ^entity,
             reason: :cost,
             filtered_cost?: true,
             new_object_id: moved
           } = single_event!(events, Events.DiscardCard)

    assert %Events.CastSpell{player_id: ^pid, object_id: ^spell} =
             single_event!(events, Events.CastSpell)

    assert Enum.find_index(events, &is_struct(&1, Events.DiscardCard)) <
             Enum.find_index(events, &is_struct(&1, Events.CastSpell))

    assert TurnHistory.cards_discarded(out.turn_history, pid) ==
             TurnHistory.cards_discarded(pick.turn_history, pid) + 1

    assert out.objects[moved].entity_id == entity
    refute Map.has_key?(out.objects, land)
    {out, moved}
  end

  # 2 spell types x 2 steps x 5 zones x 4 hands x 2 pools = 160 positions.
  test "CR 702.81a legal routes preserve ownership, timing, mana and hand requirements" do
    for {name, exact} <- [{@jab, %{R: 1}}, {@grace, %{U: 1, C: 2}}],
        step <- [:upkeep, :precombat_main],
        origin <- [{:hand, :a}, {:graveyard, :a}, {:graveyard, :b}, :exile, {:library, :a}],
        {hand, land?} <- [
          {[], false},
          {["Bear Cub"], false},
          {["Mountain"], true},
          {["Dryad Arbor"], true}
        ],
        funds <- [exact, %{G: 3}] do
      {zone, pid} = if origin == :exile, do: {:exile, :a}, else: origin
      players = %{a: %{hand: Enum.map(hand, &entry/1)}, b: %{hand: [entry("Forest")]}}
      players = update_in(players[pid][zone], &[entry(name) | &1 || []])
      s = start(players.a, %{b: players.b}, step) |> fund(funds)
      oid = Enum.find(s.zones[origin], &(s.objects[&1].base.name == name))
      timely = step == :precombat_main or name == @grace

      expected =
        cond do
          not timely or funds != exact -> []
          origin == {:hand, :a} -> [:normal]
          origin == {:graveyard, :a} and land? -> [:retrace]
          true -> []
        end

      actual = methods(s, oid)
      assert actual == expected, inspect({name, origin, step, hand, funds, actual, expected})

      if funds == exact and land? do
        result = checked_action(s, :a, {:cast_spell, oid, %{using: :retrace}})

        if expected == [:retrace] do
          assert {:awaiting_input, :a, %{kind: :choose_targets}, _, _} = result
        else
          assert {:error, _} = result
        end
      end
    end
  end

  test "hand cast pays no land, then the same card can retrace twice with fresh IDs" do
    s = start(%{hand: Enum.map([@jab, "Wasteland", "Mountain"], &entry/1)}) |> fund(%{R: 4})
    [jab, x, y] = s.zones[{:hand, :a}]
    entity = s.objects[jab].entity_id
    {choose, _} = act(s, :a, {:cast_spell, jab})
    {pay, _} = reply(choose, [{:player, :b}])
    {stacked, events} = reply(pay, %{pay: %{R: 1}})
    refute Enum.any?(events, &is_struct(&1, Events.DiscardCard))
    assert stacked.zones[{:hand, :a}] == [x, y]
    {ready, _} = resolve(stacked)
    assert ready.players.b.life == 19

    {done, ids} =
      Enum.reduce([{x, 18}, {y, 17}], {ready, [jab]}, fn {land, hp}, {cur, ids} ->
        [id | _] = cur.zones[{:graveyard, :a}]
        refute id in ids
        assert cur.objects[id].entity_id == entity
        assert methods(cur, id) == [:retrace]
        assert {:error, _} = checked_action(cur, :a, {:cast_spell, hd(ids)})
        {choose, _} = act(cur, :a, {:cast_spell, id})
        {_, pick} = pay_to_discard(choose, {:player, :b}, %{R: 1})
        {stacked, moved} = discard(pick, land)
        assert [spell] = stacked.zones.stack
        assert stacked.objects[spell].entity_id == entity
        assert stacked.objects[spell].stack_data.cast_from_zone == :graveyard

        assert [%{stack_info: %{cast_method: :retrace}}] =
                 Projection.for_player(stacked, :b).stack

        {out, _} = resolve(stacked)
        assert [new, ^moved | _] = out.zones[{:graveyard, :a}]
        assert new not in [spell, id]
        assert out.players.b.life == hp
        {out, [id | ids]}
      end)

    [last | _] = done.zones[{:graveyard, :a}]
    refute last in ids
    assert done.objects[last].entity_id == entity
    assert methods(done, last) == []
    assert done.players.a.mana_pool.mana[:R] == 1
    assert TurnHistory.cards_discarded(done.turn_history, :a) == 2
  end

  test "only land cards in the caster's hand can pay, and every uncommitted prompt cancels" do
    s =
      start(
        %{
          hand: Enum.map(["Dryad Arbor", "Seat of the Synod", "Bear Cub"], &entry/1),
          battlefield: [entry("Mountain")],
          graveyard: [entry(@jab)]
        },
        %{b: %{hand: [entry("Forest")]}}
      )
      |> fund(%{R: 1})

    [id] = s.zones[{:graveyard, :a}]
    [x, y, bear] = s.zones[{:hand, :a}]
    [foreign] = s.zones[{:hand, :b}]
    [field] = s.zones.battlefield

    for using <- [:normal, :flashback, :without_paying] do
      assert {:error, _} = checked_action(s, :a, {:cast_spell, id, %{using: using}})
    end

    {choose, _} = act(s, :a, {:cast_spell, id, %{using: :retrace}})
    {pay, pick} = pay_to_discard(choose, {:player, :b}, %{R: 1})
    assert Enum.sort(pick.pending_prompt.options.candidates) == Enum.sort([x, y])
    assert {:error, :wrong_prompt_player} = checked_action(pick, :b, {:respond, [x]})

    assert {:error, :prompt_id_mismatch} =
             checked_action(pick, :a, {:respond, pay.pending_prompt.id, [x]})

    for invalid <- [[], [x, y], [x, x], [bear], [field], [foreign], [id]] do
      assert {:error, _} = checked_action(pick, :a, {:respond, invalid})
    end

    for step <- [choose, pay, pick] do
      {rolled, events} = reply(step, :cancel)
      assert rolled == s
      single_event!(events, Events.ActionCancelled)
    end

    for land <- [x, y] do
      {out, moved} = discard(pick, land)
      assert out.zones[{:graveyard, :a}] == [moved]
      assert out.zones[{:hand, :a}] == List.delete([x, y, bear], land)
      assert out.players.a.mana_pool == ManaPool.new()
    end
  end

  test "printed mana and a spell tax remain due, and the land cannot pay both costs" do
    s =
      start(%{hand: [entry("Mountain")], graveyard: [entry(@jab)]}, %{
        b: %{battlefield: [entry("Thalia, Guardian of Thraben")]}
      })

    [id] = s.zones[{:graveyard, :a}]

    for mana <- [%{R: 1}, %{C: 2}] do
      assert methods(fund(s, mana), id) == []
    end

    funded = fund(s, %{R: 1, C: 1})
    assert methods(funded, id) == [:retrace]
    {choose, _} = act(funded, :a, {:cast_spell, id})
    {pay, pick} = pay_to_discard(choose, {:player, :b}, %{R: 1, C: 1})
    assert {:error, _} = checked_action(pay, :a, {:respond, %{pay: %{R: 1}}})
    {out, _} = discard(pick, hd(s.zones[{:hand, :a}]))
    assert out.players.a.mana_pool == ManaPool.new()
  end

  test "countering or removing the last legal target keeps the payment and returns the spell" do
    for {response, mana} <- [{"Counterspell", %{U: 2}}, {"Unsummon", %{U: 1}}] do
      s =
        start(%{hand: [entry("Island")], graveyard: [entry(@jab)]}, %{
          b: %{hand: [entry(response)], battlefield: [entry("Bear Cub")]}
        })
        |> fund(%{R: 2})
        |> fund(mana, :b)

      [id] = s.zones[{:graveyard, :a}]
      [land] = s.zones[{:hand, :a}]
      [bear] = s.zones.battlefield
      {choose, _} = act(s, :a, {:cast_spell, id})
      {_, pick} = pay_to_discard(choose, {:object, bear}, %{R: 1})
      {stacked, moved} = discard(pick, land)
      [spell] = stacked.zones.stack
      {waiting, _} = act(stacked, :a, :pass_priority)
      [answer] = waiting.zones[{:hand, :b}]
      {target, _} = act(waiting, :b, {:cast_spell, answer})
      target_id = if response == "Counterspell", do: spell, else: bear
      {pay, _} = reply(target, [{:object, target_id}])
      {both, _} = reply(pay, %{pay: mana})
      {out, _} = resolve(both)
      {done, _} = if response == "Counterspell", do: {out, []}, else: resolve(out)
      assert done.zones.stack == []
      assert [new, ^moved] = done.zones[{:graveyard, :a}]
      assert done.objects[new].entity_id == s.objects[id].entity_id
      assert done.zones.exile == []
      assert TurnHistory.cards_discarded(done.turn_history, :a) == 1
    end
  end

  test "CR 701.9c hidden redirection rolls the cast back, public exile pays the filtered discard" do
    for hidden <- [true, false] do
      redirect = if hidden, do: "Bear Cub", else: "Leyline of the Void"

      s =
        start(%{hand: [entry("Island")], graveyard: [entry(@jab)]}, %{
          b: %{battlefield: [entry(redirect)]}
        })
        |> fund(%{R: 1})

      s =
        if hidden do
          effect = %ReplacementEffect{
            id: 50,
            controller_id: :b,
            source_object_id: hd(s.zones.battlefield),
            text: "Put cards on bottom without revealing",
            timestamp: 5,
            kind: :replacement,
            duration: :permanent,
            pattern: {:zone_move, %{object: :any, from: :any, to: :graveyard}},
            modification: {:redirect, :owner_library, %{position: :bottom, reveal?: false}}
          }

          %{s | replacement_effects: [effect]}
        else
          s
        end

      [id] = s.zones[{:graveyard, :a}]
      [land] = s.zones[{:hand, :a}]
      {choose, _} = act(s, :a, {:cast_spell, id})
      {_, pick} = pay_to_discard(choose, {:player, :b}, %{R: 1})

      if hidden do
        {rolled, events} = reply(pick, [land])
        single_event!(events, Events.ActionCancelled)
        assert rolled == s
      else
        {paid, moved} = discard(pick, land)
        assert paid.zones.exile == [moved]
        {done, _} = resolve(paid)
        assert done.players.b.life == 19

        assert Enum.sort(Enum.map(done.zones.exile, &done.objects[&1].entity_id)) ==
                 Enum.sort([s.objects[id].entity_id, s.objects[land].entity_id])
      end
    end
  end

  test "a separate graveyard permission can cast normally without the Retrace payment" do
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
        start(%{hand: hand, graveyard: [entry(@jab)], battlefield: [%{card_def: grant}]})
        |> fund(%{R: 1})

      [id] = s.zones[{:graveyard, :a}]
      [source] = s.zones.battlefield
      assert Enum.sort(methods(s, id)) == if(hand == [], do: [:normal], else: [:normal, :retrace])
      {choose, _} = act(s, :a, {:cast_spell, id, %{using: :normal, with: source}})
      {pay, _} = reply(choose, [{:player, :b}])
      {stacked, events} = reply(pay, %{pay: %{R: 1}})
      assert is_nil(stacked.pending_prompt)
      assert stacked.zones[{:hand, :a}] == s.zones[{:hand, :a}]
      refute Enum.any?(events, &is_struct(&1, Events.DiscardCard))
      {out, _} = resolve(stacked)
      assert out.players.b.life == 19
    end
  end

  test "a second mandatory discard and Retrace need two distinct cards" do
    spell = card(@jab)

    cost = %{
      id: {:line, 3},
      line: 3,
      kind: :additional_cost,
      cost: [{:discard, {:type, :creature}, 1}]
    }

    priced = %{card_def: %{spell | abilities: spell.abilities ++ [cost]}}

    for {hand, expected} <- [{["Dryad Arbor"], []}, {["Bear Cub", "Island"], [:retrace]}] do
      s = start(%{hand: Enum.map(hand, &entry/1), graveyard: [priced]}) |> fund(%{R: 1})
      [id] = s.zones[{:graveyard, :a}]
      assert methods(s, id) == expected
    end
  end

  test "nonactive retracer at upkeep, interrupted at targeting or discard by each seat" do
    s =
      start(
        %{library: [entry("Mountain")]},
        %{b: %{hand: [entry("Island")], graveyard: [entry(@grace)]}, c: %{}, d: %{}},
        :upkeep
      )
      |> fund(%{U: 1, C: 2}, :b)

    [id] = s.zones[{:graveyard, :b}]
    [land] = s.zones[{:hand, :b}]
    {turn, _} = act(s, :a, :pass_priority)
    assert methods(turn, id, :b) == [:retrace]
    {choose, _} = act(turn, :b, {:cast_spell, id, %{using: :retrace}})
    {fresh, _} = act(choose, :c, :concede)
    refute {:player, :c} in fresh.pending_prompt.options.legal_targets
    assert {:error, _} = checked_action(fresh, :b, {:respond, [{:player, :c}]})
    {pay, pick} = pay_to_discard(choose, {:player, :a}, %{U: 1, C: 2})

    for pending <- [choose, pay, pick] do
      {out, _} = act(pending, :b, :concede)
      assert out.players.b.lost?
      assert is_nil(out.pending_prompt)
      assert out.zones.stack == []
    end

    {kept, _} = act(pick, :d, :concede)
    assert kept.pending_prompt.id == pick.pending_prompt.id
    {stacked, moved} = discard(kept, land)
    {done, events} = resolve(stacked)

    assert [%Events.DrawCard{player_id: :a}] =
             Enum.filter(events, &is_struct(&1, Events.DrawCard))

    assert [new, ^moved] = done.zones[{:graveyard, :b}]
    assert done.objects[new].entity_id == s.objects[id].entity_id
  end
end
