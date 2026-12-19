defmodule Preme.VintageDredgeReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Engine, Events, Templates, TurnHistory}

  @sources [
    "Shenanigans",
    "Dakmor Salvage",
    "Greater Mossdog",
    "Golgari Thug",
    "Stinkweed Imp",
    "Golgari Grave-Troll"
  ]

  setup_all do
    lib = Templates.load!()

    {:ok,
     pair: fixture(lib, "Sorcery", "Draw two cards. You gain 1 life."),
     table: fixture(lib, "Sorcery", "Each player draws two cards."),
     watch: fixture(lib, "Enchantment", Preme.TestText.line!(:draw_life))}
  end

  defp fixture(lib, type, text) do
    card =
      CardLoader.parse_card(
        %{
          "layout" => "normal",
          "type_line" => type,
          "name" => type,
          "oracle_id" => text,
          "oracle_text" => text,
          "mana_cost" => "{0}"
        },
        lib
      )

    assert card.supported?, inspect({text, card.unsupported_reason})
    %{card_def: card}
  end

  defp islands(n), do: List.duplicate(entry("Island"), n)
  defp source(n), do: entry(Enum.at(@sources, n - 1))

  defp start(a, others \\ %{b: %{}}) do
    step = if Map.has_key?(a, :hand), do: :precombat_main, else: :upkeep
    players = Map.put(others, :a, a)

    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: step,
               turn_order: Enum.sort(Map.keys(players)),
               players: players
             })

    s
  end

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, next, events} ->
        {next, events}

      {:awaiting_input, _, prompt, next, events} ->
        assert prompt == next.pending_prompt
        {next, events}

      other ->
        flunk(inspect({s.step, pid, action, other}, limit: 10))
    end
  end

  defp pass(s) do
    Enum.reduce(s.turn_order, {s, []}, fn _, {cur, events} ->
      assert is_nil(cur.pending_prompt)
      {next, more} = act(cur, cur.priority_player_id, :pass_priority)
      {next, events ++ more}
    end)
  end

  defp cast(s) do
    {stacked, _} = act(s, :a, {:cast_spell, hd(s.zones[{:hand, :a}])})
    pass(stacked)
  end

  defp answer(s, choice) do
    assert %{player_id: pid, id: id} = s.pending_prompt
    act(s, pid, {:respond, id, choice})
  end

  defp choices(s, pid, eligible) do
    assert %{kind: :choose_option, player_id: ^pid, options: %{reason: :dredge, options: opts}} =
             s.pending_prompt

    assert Enum.sort(opts) == Enum.sort([:draw | eligible])
    assert is_nil(s.priority_player_id)
  end

  defp entities(s, ids), do: Enum.map(ids, &s.objects[&1].entity_id)
  defp zone(s, zone, pid \\ :a), do: entities(s, s.zones[{zone, pid}])
  defp drawn(s, pid \\ :a), do: TurnHistory.cards_drawn(s.turn_history, pid)

  # CR 402.3. Check chronology via events and exact hand contents separately.
  defp hand(s, expected, pid \\ :a) do
    assert Enum.sort(zone(s, :hand, pid)) == Enum.sort(expected)
  end

  defp draws(events),
    do:
      for(
        %Events.DrawCard{} = d <- events,
        do: {d.player_id, d.entity_id, d.draw_number, d.failed?}
      )

  defp ordered(s, pid, milled) do
    assert %{kind: :order_graveyard_cards, player_id: ^pid, options: %{cards: ids}} =
             s.pending_prompt

    assert Enum.sort(entities(s, ids)) == Enum.sort(milled)
    assert {:error, _} = checked_action(s, pid, {:respond, tl(ids)})
    order = Enum.sort_by(ids, &s.objects[&1].entity_id, :desc)
    {next, events} = answer(s, order)
    assert Enum.take(zone(next, :graveyard, pid), length(order)) == Enum.sort(milled, :desc)
    {next, events}
  end

  defp ready(s) do
    assert s.status == :in_progress
    assert s.priority_player_id == :a
    assert is_nil(s.pending_prompt)
    assert s.zones.stack == []
    assert s.suspended_prompts == []
  end

  test "CR 702.52a-b each printed number at N-1, N and N+1, taking both legal branches" do
    for n <- 1..6, size <- (n - 1)..(n + 1) do
      s = start(%{library: islands(size), graveyard: [source(n)]})
      [oid] = s.zones[{:graveyard, :a}]
      [src] = zone(s, :graveyard)
      library = zone(s, :library)
      {ask, before} = pass(s)
      assert ask.step == :draw
      take = {:dredge, oid, n}

      if size >= n do
        choices(ask, :a, [take])
        assert ask.zones == s.zones
        assert draws(before) == []
        assert drawn(ask) == 0
        {mill, events} = answer(ask, take)
        {top, rest} = Enum.split(library, n)
        {out, more} = if n == 1, do: {mill, []}, else: ordered(mill, :a, top)
        ready(out)
        assert out.step == :draw
        assert zone(out, :library) == rest
        assert zone(out, :graveyard) == Enum.sort(top, :desc)
        assert zone(out, :hand) == [src]
        refute Map.has_key?(out.objects, oid)
        assert drawn(out) == 0
        assert draws(events ++ more) == []

        moves =
          for %Events.MoveZone{} = m <- events ++ more, do: {m.reason, m.entity_id, m.from, m.to}

        assert moves ==
                 Enum.map(top, &{:mill, &1, {:library, :a}, {:graveyard, :a}}) ++
                   [{:dredge, src, {:graveyard, :a}, {:hand, :a}}]
      end

      {out, events} = if size >= n, do: answer(ask, :draw), else: {ask, before}
      assert is_nil(out.pending_prompt)

      if size == 0 do
        assert out.outcome == {:win, :b}
        assert draws(events) == [{:a, nil, nil, true}]
        assert drawn(out) == 0
      else
        ready(out)
        assert zone(out, :graveyard) == [src]
        assert zone(out, :library) == tl(library)
        assert zone(out, :hand) == [hd(library)]
        assert drawn(out) == 1
        assert draws(events) == [{:a, hd(library), 1, false}]
      end
    end
  end

  test "multiple sources, same-named copies and an ineligible card are distinguished by ID" do
    s =
      start(%{library: islands(2), graveyard: [source(1), source(2), source(1), source(3)]}, %{
        b: %{graveyard: [source(1)]}
      })

    {ask, _} = pass(s)

    [one, other] =
      Enum.filter(s.zones[{:graveyard, :a}], &(s.objects[&1].base.name == "Shenanigans"))

    two = Enum.find(s.zones[{:graveyard, :a}], &(s.objects[&1].base.name == "Dakmor Salvage"))
    [foreign] = s.zones[{:graveyard, :b}]
    take = {:dredge, other, 1}
    choices(ask, :a, [{:dredge, one, 1}, {:dredge, two, 2}, take])
    assert {:error, :wrong_prompt_player} = checked_action(ask, :b, {:respond, take})

    for forged <- [{:dredge, other, 2}, {:dredge, foreign, 1}, {:dredge, nil, 0}, :skip] do
      assert {:error, _} = checked_action(ask, :a, {:respond, forged})
    end

    restored = :erlang.binary_to_term(:erlang.term_to_binary(ask), [:safe])
    {out, _} = answer(restored, take)
    ready(out)
    assert zone(out, :hand) == entities(s, [other])
    assert tl(out.zones[{:graveyard, :a}]) == List.delete(s.zones[{:graveyard, :a}], other)
    assert out.zones[{:graveyard, :b}] == [foreign]
  end

  test "a source on the battlefield, in the library or in another graveyard cannot replace this draw" do
    s =
      start(%{battlefield: [source(3)], library: [source(1) | islands(3)]}, %{
        b: %{graveyard: [source(1)]}
      })

    {out, events} = pass(s)
    ready(out)
    assert draws(events) == [{:a, hd(zone(s, :library)), 1, false}]
  end

  test "CR 121.6b return, re-evaluate a newly milled source and finish the spell exactly once",
       c do
    s =
      start(%{
        hand: [c.pair],
        library: [source(1) | islands(2)],
        graveyard: [source(2)],
        battlefield: [c.watch]
      })

    [first] = s.zones[{:graveyard, :a}]
    [src] = zone(s, :graveyard)
    [spell] = zone(s, :hand)
    [new, filler, last] = zone(s, :library)
    {ask, ev1} = cast(s)
    choices(ask, :a, [{:dredge, first, 2}])
    {order, ev2} = answer(ask, {:dredge, first, 2})
    {second, ev3} = ordered(order, :a, [new, filler])
    next = Enum.find(second.zones[{:graveyard, :a}], &(second.objects[&1].entity_id == new))
    choices(second, :a, [{:dredge, next, 1}])

    assert {:error, :prompt_id_mismatch} =
             checked_action(second, :a, {:respond, ask.pending_prompt.id, :draw})

    assert zone(second, :hand) == [src]
    assert zone(second, :library) == [last]
    assert second.players.a.life == 20
    assert length(second.zones.stack) == 1
    assert draws(ev1 ++ ev2 ++ ev3) == []

    for choice <- [:draw, {:dredge, next, 1}] do
      {out, events} = answer(second, choice)
      assert is_nil(out.pending_prompt)
      assert out.players.a.life == 21
      assert zone(out, :library) == []

      if choice == :draw do
        assert drawn(out) == 1
        assert draws(events) == [{:a, last, 1, false}]
        hand(out, [src, last])
        assert zone(out, :graveyard) == [spell, filler, new]
        assert %{source_object_id: id} = single_event!(events, Events.TriggerStacked)
        assert [id] == s.zones.battlefield
        {done, _} = pass(out)
        ready(done)
        assert done.players.a.life == 22
      else
        ready(out)
        assert drawn(out) == 0
        assert draws(events) == []
        hand(out, [src, new])

        returns =
          for %Events.MoveZone{reason: :dredge, entity_id: id} <- ev2 ++ ev3 ++ events, do: id

        assert returns == [src, new]
        assert zone(out, :graveyard) == [spell, last, filler]
      end
    end
  end

  test "declining applies to just this draw and a shorter library removes the larger choice", c do
    s = start(%{hand: [c.pair], library: islands(2), graveyard: [source(1), source(2)]})
    [top, last] = zone(s, :library)
    {ask, _} = cast(s)
    {again, first} = answer(ask, :draw)
    assert draws(first) == [{:a, top, 1, false}]
    one = Enum.find(s.zones[{:graveyard, :a}], &(s.objects[&1].base.name == "Shenanigans"))
    choices(again, :a, [{:dredge, one, 1}])
    {out, second} = answer(again, :draw)
    ready(out)
    assert draws(second) == [{:a, last, 2, false}]
    assert drawn(out) == 2
    hand(out, [top, last])
  end

  test "graveyard replacements exile the mill, never the returned source" do
    for replacement <- ["Rest in Peace", "Leyline of the Void"] do
      s =
        start(%{library: islands(3), graveyard: [source(2)]}, %{
          b: %{battlefield: [entry(replacement)]}
        })

      [oid] = s.zones[{:graveyard, :a}]
      [x, y, z] = zone(s, :library)
      {ask, _} = pass(s)
      {out, events} = answer(ask, {:dredge, oid, 2})
      ready(out)
      assert zone(out, :hand) == zone(s, :graveyard)
      assert zone(out, :graveyard) == []
      assert zone(out, :library) == [z]
      assert Enum.sort(entities(out, out.zones.exile)) == Enum.sort([x, y])
      assert drawn(out) == 0
      assert draws(events) == []
    end
  end

  test "CR 121.2c interrupted each-player draws continue in turn order, without replaying earlier seats",
       c do
    a = %{hand: [c.table], library: islands(2)}
    b = %{library: islands(3), graveyard: [source(2)]}
    s = start(a, %{b: b, c: %{library: islands(2)}, d: %{library: islands(2)}})
    [oid] = s.zones[{:graveyard, :b}]
    [x, y, z] = zone(s, :library, :b)
    {ask, events} = cast(s)
    choices(ask, :b, [{:dredge, oid, 2}])
    assert Enum.map(draws(events), &elem(&1, 0)) == [:a, :a]
    {order, _} = answer(ask, {:dredge, oid, 2})
    assert %{kind: :order_graveyard_cards, player_id: :b} = order.pending_prompt

    for interrupted <- [ask, order] do
      {out, rest} = act(interrupted, :b, :concede)
      ready(out)
      assert out.players.b.lost?
      assert Enum.map(draws(rest), &elem(&1, 0)) == [:c, :c, :d, :d]
      for pid <- [:a, :c, :d], do: hand(out, zone(s, :library, pid), pid)
    end

    {kept, _} = act(ask, :c, :concede)
    choices(kept, :b, [{:dredge, oid, 2}])
    {order, _} = answer(kept, {:dredge, oid, 2})
    {out, rest} = ordered(order, :b, [x, y])
    ready(out)
    assert Enum.map(draws(rest), &elem(&1, 0)) == [:b, :d, :d]
    hand(out, zone(s, :graveyard, :b) ++ [z], :b)
    assert drawn(out, :b) == 1
  end
end
