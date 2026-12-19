defmodule Preme.VintageRiotReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Characteristics, Engine, Events, Projection, Templates}
  alias Preme.Oracle.PlainDataCheck

  @plus "+1/+1"

  setup_all do
    %{lib: Templates.load!()}
  end

  defp scout(c, text \\ "Riot") do
    raw = %{
      "name" => "Test Scout",
      "oracle_id" => "scout-" <> text,
      "type_line" => "Creature — Scout",
      "layout" => "normal",
      "mana_cost" => "{0}",
      "oracle_text" => text,
      "power" => "2",
      "toughness" => "3"
    }

    card = CardLoader.parse_card(raw, c.lib)
    assert card.supported?, inspect({text, card.unsupported_reason})
    %{card_def: card}
  end

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}
  defp counters(0), do: %{}
  defp counters(n), do: %{@plus => n}

  defp start(a, others \\ %{b: %{}}) do
    players = Map.put(others, :a, a)

    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: :precombat_main,
               players: players,
               turn_order: Enum.sort(Map.keys(players))
             })

    s
  end

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, out, events} -> {out, events}
      {:awaiting_input, _, _, out, events} -> {out, events}
      result -> flunk(inspect({s.step, pid, action, result}, limit: 12))
    end
  end

  defp answer(s, choice) do
    assert %{id: id, player_id: pid} = s.pending_prompt
    act(s, pid, {:respond, id, choice})
  end

  defp pass(s) do
    Enum.reduce(Enum.reject(s.turn_order, &s.players[&1].lost?), {s, []}, fn _, {cur, ev} ->
      assert is_nil(cur.pending_prompt)
      {next, more} = act(cur, cur.priority_player_id, :pass_priority)
      {next, ev ++ more}
    end)
  end

  defp cast(s, target \\ nil) do
    assert [spell | _] = s.zones[{:hand, :a}]
    {next, _} = act(s, :a, {:cast_spell, spell})

    if target do
      assert %{kind: :choose_targets} = next.pending_prompt
      {ready, _} = answer(next, [{:object, target}])
      pass(ready)
    else
      pass(next)
    end
  end

  defp view(s, pid) do
    projected = Projection.for_player(s, pid)
    assert :ok == PlainDataCheck.check_projection(projected, pid)
    projected
  end

  defp may(s) do
    assert %{kind: :confirm_may, player_id: :a} = s.pending_prompt
    assert is_nil(s.priority_player_id)

    assert %{kind: :confirm_may, options: %{description: desc} = opts} =
             view(s, :a).pending_prompt

    assert desc =~ "+1/+1"
    assert String.downcase(desc) =~ "haste"
    opts
  end

  defp expect(s, id, n, haste) do
    assert id in s.zones.battlefield
    assert s.objects[id].counters == counters(n)
    chars = Characteristics.get!(s, id)
    assert :haste in chars.keywords == haste
    assert chars.power == 2 + n

    for pid <- [:a, :b], not s.players[pid].lost? do
      assert %{keywords: kws} = Enum.find(view(s, pid).battlefield, &(&1.object_id == id))
      assert :riot in kws
      assert :haste in kws == haste
    end
  end

  defp only_new(before_s, s) do
    assert [id] = s.zones.battlefield -- before_s.zones.battlefield
    id
  end

  test "the displayed choice belongs to the entering spell and determines immediate attack and tap legality",
       c do
    s = start(%{hand: [scout(c, "Riot\n{T}: Add {G}.")], battlefield: [entry("Bear Cub")]})
    {pending, ev} = cast(s)
    assert pending.zones.battlefield == s.zones.battlefield
    refute Enum.any?(ev, &match?(%Events.MoveZone{to: :battlefield}, &1))
    assert [oid] = pending.zones.stack
    assert %{source_object_id: ^oid} = may(pending)
    assert %{waiting_for: :a, kind: :confirm_may} = view(pending, :b).pending_prompt
    prompt = pending.pending_prompt.id
    assert {:error, _} = checked_action(pending, :b, {:respond, prompt, false})
    assert {:error, _} = checked_action(pending, :a, {:respond, prompt + 1, false})

    for bad <- [nil, :haste, [true], 1] do
      assert {:error, _} = checked_action(pending, :a, {:respond, prompt, bad})
    end

    saved = pending |> :erlang.term_to_binary() |> :erlang.binary_to_term()

    for take <- [false, true] do
      {done, events} = answer(pending, take)
      assert answer(saved, take) == {done, events}
      n = if take, do: 1, else: 0
      id = only_new(s, done)

      assert %{object_id: ^oid, new_object_id: ^id, enters_with_counters: entered} =
               single_event!(events, Events.MoveZone)

      assert entered == counters(n)

      refute Enum.any?(
               events,
               &(is_struct(&1, Events.AddCounter) or is_struct(&1, Events.TriggerQueued))
             )

      assert done.zones.stack == []
      expect(done, id, n, not take)
      tap = checked_action(done, :a, {:activate_mana_ability, id, {:line, 2}})
      {combat, _} = pass(done)
      {ready, _} = pass(combat)

      assert %{kind: :declare_attackers, options: %{candidates: candidates}} =
               ready.pending_prompt

      attack = checked_action(ready, :a, {:respond, %{id => {:player, :b}}})

      if take do
        assert {:error, _} = tap
        assert {:error, _} = attack
        refute id in candidates
      else
        assert {:ok, tapped, _} = tap
        assert tapped.objects[id].tapped?
        assert {:ok, _, _} = attack
        assert id in candidates
      end
    end
  end

  test "a chosen counter can double or round to zero without changing a haste decision", c do
    for inherent <- [false, true], mode <- [:ordinary, :double, :half] do
      {ours, theirs, placed} =
        case mode do
          :ordinary -> {[], [], 1}
          :double -> {[entry("Doubling Season")], [], 2}
          :half -> {[], [entry("Vorinclex, Monstrous Raider")], 0}
        end

      text = if inherent, do: "Riot\nHaste", else: "Riot"
      s = start(%{hand: [scout(c, text)], battlefield: ours}, %{b: %{battlefield: theirs}})
      {choice, _} = cast(s)
      may(choice)

      for take <- [false, true] do
        {done, _} = answer(choice, take)
        expect(done, only_new(s, done), if(take, do: placed, else: 0), inherent or not take)
      end
    end
  end

  test "each Riot instance has a fresh decision and contributes independently", c do
    s = start(%{hand: [scout(c, "Riot\nRiot")]})
    {first, _} = cast(s)
    assert %{source_object_id: oid} = may(first)

    for x <- [true, false] do
      {second, events} = answer(first, x)
      assert %{source_object_id: ^oid} = may(second)
      assert second.zones.battlefield == []
      refute Enum.any?(events, &is_struct(&1, Events.MoveZone))
      assert {:error, _} = checked_action(second, :a, {:respond, first.pending_prompt.id, x})

      for y <- [true, false] do
        {done, _} = answer(second, y)
        n = Enum.count([x, y], & &1)
        expect(done, only_new(s, done), n, n < 2)
      end
    end
  end

  test "Unleash never grants haste and Riot never overwrites another entry counter", c do
    for text <- ["Unleash\nRiot", "Riot\nUnleash"] do
      s = start(%{hand: [scout(c, text)]})
      {first, _} = cast(s)
      assert %{kind: :confirm_may, options: %{description: desc}} = view(first, :a).pending_prompt
      riot_first = String.contains?(String.downcase(desc), "haste")

      for riot <- [true, false], unleash <- [true, false] do
        [x, y] = if riot_first, do: [riot, unleash], else: [unleash, riot]
        {second, _} = answer(first, x)

        assert %{kind: :confirm_may, options: %{description: other}} =
                 view(second, :a).pending_prompt

        assert String.contains?(String.downcase(other), "haste") != riot_first
        {done, _} = answer(second, y)
        id = only_new(s, done)
        n = Enum.count([x, y], & &1)
        expect(done, id, n, not riot)
        assert id in Characteristics.rule_effects(done).cant_block == n > 0
      end
    end
  end

  test "a single doubling can precede the Riot addition or follow it after Graft", c do
    s = start(%{hand: [scout(c, "Graft 1\nRiot")], battlefield: [entry("Doubling Season")]})
    {order, _} = cast(s)

    assert %{kind: :choose_replacement, options: %{candidates: [_, _] = candidates}} =
             order.pending_prompt

    assert %{id: graft} = Enum.find(candidates, &(&1.text == "Graft 1"))
    {next, _} = answer(order, graft)

    assert %{kind: :choose_replacement, options: %{candidates: [_, _] = remaining}} =
             next.pending_prompt

    for pick <- remaining do
      {choice, _} = answer(next, pick.id)
      may(choice)

      for take <- [true, false] do
        {done, _} = answer(choice, take)

        n =
          cond do
            not take -> 2
            pick.source_name == "Doubling Season" -> 3
            true -> 4
          end

        expect(done, only_new(s, done), n, not take)
      end
    end
  end

  test "returning to hand and recasting makes a new choice on a new object", c do
    s = start(%{hand: [scout(c), free("Unsummon")]})
    {choice, _} = cast(s)
    may(choice)

    for first <- [true, false] do
      {out, _} = answer(choice, first)
      id = only_new(s, out)
      {hand, _} = cast(out, id)
      assert hand.zones.battlefield == []
      {again, _} = cast(hand)
      assert %{source_object_id: new} = may(again)
      refute new == id

      for take <- [true, false] do
        {done, _} = answer(again, take)
        to = only_new(s, done)
        assert out.objects[id].entity_id == done.objects[to].entity_id
        refute to == id
        expect(done, to, if(take, do: 1, else: 0), not take)
      end
    end
  end

  test "a token copy has its own Riot choice and copies no earlier grant or counters", c do
    s = start(%{hand: [scout(c), free("Cackling Counterpart")]})
    {choice, _} = cast(s)
    may(choice)

    for first <- [true, false] do
      {out, _} = answer(choice, first)
      id = only_new(s, out)
      {copy, _} = cast(out, id)
      may(copy)
      assert copy.zones.battlefield == [id]

      for second <- [true, false] do
        {done, _} = answer(copy, second)
        token = only_new(out, done)
        assert done.objects[token].kind == :token
        expect(done, id, if(first, do: 1, else: 0), not first)
        expect(done, token, if(second, do: 1, else: 0), not second)
      end
    end
  end

  defp until_next_turn(s, n) do
    assert n > 0

    cond do
      s.active_player_id == :b ->
        s

      match?(%{kind: :declare_attackers}, s.pending_prompt) ->
        {next, _} = answer(s, %{})
        until_next_turn(next, n - 1)

      true ->
        {next, _} = pass(s)
        until_next_turn(next, n - 1)
    end
  end

  test "a temporary loss of abilities masks permanent haste only through cleanup", c do
    s = start(%{hand: [scout(c), free("Turn to Frog")]}, %{b: %{library: [entry("Island")]}})
    {choice, _} = cast(s)
    may(choice)
    {out, _} = answer(choice, false)
    id = only_new(s, out)
    expect(out, id, 0, true)
    {frog, _} = cast(out, id)
    refute :haste in Characteristics.get!(frog, id).keywords
    expect(until_next_turn(frog, 16), id, 0, true)
  end

  test "losing Riot before entry suppresses both choices", c do
    for name <- ["Dress Down", "Humility"] do
      s = start(%{hand: [scout(c)], battlefield: [entry(name)]})
      {out, _} = cast(s)
      assert is_nil(out.pending_prompt)
      id = only_new(s, out)
      assert out.objects[id].counters == %{}
      refute :haste in Characteristics.get!(out, id).keywords
      refute :riot in Characteristics.get!(out, id).keywords
    end
  end

  defp borrowed(c) do
    s =
      start(%{hand: [free("Rise of the Dark Realms")]}, %{
        b: %{graveyard: [scout(c)]},
        c: %{graveyard: [scout(c)]},
        d: %{}
      })

    {first, _} = cast(s)
    assert %{source_object_id: x} = may(first)
    assert x in (s.zones[{:graveyard, :b}] ++ s.zones[{:graveyard, :c}])
    {second, events} = answer(first, false)
    assert %{source_object_id: y} = may(second)
    assert y != x
    assert second.zones.battlefield == []
    refute Enum.any?(events, &match?(%Events.MoveZone{to: :battlefield}, &1))
    {first, second, x, y}
  end

  defp check_borrowed(s, events, expected) do
    assert is_nil(s.pending_prompt)
    assert s.zones.stack == []
    moves = for %Events.MoveZone{to: :battlefield} = move <- events, do: move
    assert Enum.sort(Enum.map(moves, & &1.object_id)) == Enum.sort(Map.keys(expected))
    assert Enum.sort(Enum.map(moves, & &1.new_object_id)) == Enum.sort(s.zones.battlefield)

    for move <- moves do
      id = move.new_object_id
      assert s.objects[id].controller_id == :a
      {owner, take} = Map.fetch!(expected, move.object_id)
      assert s.objects[id].owner_id == owner
      expect(s, id, if(take, do: 1, else: 0), not take)
    end
  end

  test "one controller assigns choices to two identical entrants owned by different players", c do
    {_, second, x, y} = borrowed(c)
    left = second.objects[x].owner_id
    right = second.objects[y].owner_id
    assert Enum.sort([left, right]) == [:b, :c]
    assert {:error, _} = checked_action(second, right, {:respond, true})
    {done, ev} = answer(second, true)
    check_borrowed(done, ev, %{x => {left, false}, y => {right, true}})
  end

  test "an owner leaving during either borrowed entry cancels only that entrant", c do
    {first, second, x, y} = borrowed(c)
    left = second.objects[x].owner_id
    right = second.objects[y].owner_id

    {next, _} = act(first, left, :concede)
    assert %{source_object_id: ^y} = may(next)
    assert {:error, _} = checked_action(next, :a, {:respond, first.pending_prompt.id, false})
    {done, ev} = answer(next, true)
    check_borrowed(done, ev, %{y => {right, true}})

    {done, ev} = act(second, right, :concede)
    check_borrowed(done, ev, %{x => {left, false}})

    {kept, _} = act(second, left, :concede)
    assert %{source_object_id: ^y} = may(kept)
    {done, ev} = answer(kept, true)
    check_borrowed(done, ev, %{y => {right, true}})
  end

  test "an unrelated player leaving preserves earlier choices and an active chooser leaving ends them",
       c do
    {first, second, x, y} = borrowed(c)
    left = second.objects[x].owner_id
    right = second.objects[y].owner_id
    {kept, _} = act(second, :d, :concede)
    assert %{source_object_id: ^y} = may(kept)
    {done, ev} = answer(kept, true)
    check_borrowed(done, ev, %{x => {left, false}, y => {right, true}})

    for s <- [first, second] do
      {out, _} = act(s, :a, :concede)
      assert out.players.a.lost?
      assert is_nil(out.pending_prompt)
      assert out.zones.battlefield == []
      assert out.zones.stack == []
    end
  end

  test "counter replacement ordering and departure never reopen the accepted Riot choice", c do
    s =
      start(%{hand: [scout(c)], battlefield: [entry("Doubling Season")]}, %{
        b: %{battlefield: [entry("Vorinclex, Monstrous Raider")]},
        c: %{},
        d: %{}
      })

    {choice, _} = cast(s)
    may(choice)
    {pending, events} = answer(choice, true)

    assert %{
             kind: :choose_replacement,
             player_id: :a,
             options: %{candidates: [_, _] = candidates}
           } = pending.pending_prompt

    assert pending.zones.battlefield == s.zones.battlefield
    refute Enum.any?(events, &is_struct(&1, Events.MoveZone))

    for candidate <- candidates do
      {done, _} = answer(pending, candidate.id)
      n = if candidate.source_name == "Doubling Season", do: 1, else: 0
      expect(done, only_new(s, done), n, false)
    end

    {done, _} = act(pending, :b, :concede)
    assert is_nil(done.pending_prompt)
    expect(done, only_new(s, done), 2, false)
  end

  @rhythm "Rhythm of the Wild"

  test "a nontoken creature with printed Riot receives an independent choice from Rhythm", c do
    for printed <- [true, false] do
      s =
        start(%{
          hand: [scout(c, if(printed, do: "Riot", else: ""))],
          battlefield: List.duplicate(entry(@rhythm), if(printed, do: 1, else: 2))
        })

      {first, _} = cast(s)
      assert %{source_object_id: oid} = may(first)

      for x <- [true, false] do
        {second, _} = answer(first, x)
        assert %{source_object_id: ^oid} = may(second)

        for y <- [true, false] do
          {out, _} = answer(second, y)
          n = Enum.count([x, y], & &1)
          expect(out, only_new(s, out), n, n < 2)
        end
      end
    end
  end

  test "Rhythm excludes tokens and cannot grant Riot to an opponent's entrant", c do
    s = start(%{hand: [scout(c, "")]}, %{b: %{battlefield: [entry(@rhythm)]}})
    {done, _} = cast(s)
    assert is_nil(done.pending_prompt)
    refute :riot in Characteristics.get!(done, only_new(s, done)).keywords

    s =
      start(%{hand: [scout(c, ""), free("Cackling Counterpart")], battlefield: [entry(@rhythm)]})

    {choice, _} = cast(s)
    may(choice)
    {done, _} = answer(choice, false)
    id = only_new(s, done)
    expect(done, id, 0, true)
    {copied, _} = cast(done, id)
    assert is_nil(copied.pending_prompt)
    to = only_new(done, copied)
    assert copied.objects[to].kind == :token
    refute :riot in Characteristics.get!(copied, to).keywords
    refute :haste in Characteristics.get!(copied, to).keywords
  end

  test "destroying the grantor removes Riot but leaves its chosen haste", c do
    s = start(%{hand: [scout(c, ""), free("Disenchant")], battlefield: [entry(@rhythm)]})
    [grantor] = s.zones.battlefield
    {choice, _} = cast(s)
    may(choice)
    {done, _} = answer(choice, false)
    id = only_new(s, done)
    expect(done, id, 0, true)
    {removed, _} = cast(done, grantor)
    assert removed.zones.battlefield == [id]
    refute :riot in Characteristics.get!(removed, id).keywords
    assert :haste in Characteristics.get!(removed, id).keywords
  end

  test "losing a borrowed grantor after commitment leaves the haste on the recipient", c do
    aura = Map.put(entry("Confiscate"), :attached_to_label, "grant")
    grantor = Map.put(entry(@rhythm), :label, "grant")

    s =
      start(%{hand: [scout(c, "")], battlefield: [aura]}, %{
        b: %{battlefield: [grantor]},
        c: %{},
        d: %{}
      })

    {choice, _} = cast(s)
    may(choice)
    {done, _} = answer(choice, false)
    id = only_new(s, done)
    expect(done, id, 0, true)
    {out, _} = act(done, :b, :concede)
    refute :riot in Characteristics.get!(out, id).keywords
    assert :haste in Characteristics.get!(out, id).keywords
  end
end
