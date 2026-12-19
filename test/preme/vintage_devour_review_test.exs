defmodule Preme.VintageDevourReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, GameState, Projection}
  alias Preme.Oracle.PlainDataCheck

  @one "Gluttonous Slime"
  @two "Thorn-Thrash Viashino"
  @three "Thunder-Thrash Elder"
  @rise "Rise of the Dark Realms"

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  defp game(a, b \\ %{}, more \\ %{}) do
    players = Map.merge(%{a: a, b: b}, more)

    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: :precombat_main,
               turn_order: Enum.sort(Map.keys(players)),
               players: players
             })

    s
  end

  defp do_action(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, next, evs} -> {next, evs}
      {:awaiting_input, _, _, next, evs} -> {next, evs}
      other -> flunk(inspect({s.step, pid, action, other}, limit: 10))
    end
  end

  defp resolve(s) do
    for p <- s.turn_order, not s.players[p].lost?, reduce: s do
      cur ->
        assert is_nil(cur.pending_prompt)
        {next, _} = do_action(cur, cur.priority_player_id, :pass_priority)
        next
    end
  end

  defp cast(s) do
    [spell | _] = s.zones[{:hand, :a}]
    {stack, _} = do_action(s, :a, {:cast_spell, spell})
    resolve(stack)
  end

  defp offer(s, expected) do
    view = Projection.for_player(s, :a)
    assert :ok == PlainDataCheck.check_projection(view, :a)

    assert %{
             kind: :choose_objects,
             player_id: :a,
             id: id,
             options: %{min: 0, max: limit, candidates: ids}
           } = view.pending_prompt

    assert limit == length(expected)
    assert Enum.sort(Enum.map(ids, & &1.object_id)) == Enum.sort(expected)
    id
  end

  defp answer(s, ids) do
    assert %{id: id} = s.pending_prompt
    {out, events} = do_action(s, :a, {:respond, id, ids})

    case out.pending_prompt do
      %{kind: :order_graveyard_cards, options: %{cards: cards}} ->
        {ordered, more} = do_action(out, :a, {:respond, cards})
        {ordered, events ++ more}

      _ ->
        {out, events}
    end
  end

  defp counters(0), do: %{}
  defp counters(n), do: %{"+1/+1" => n}

  defp entered(s, before_ids, n) do
    assert [id] = s.zones.battlefield -- before_ids
    assert s.objects[id].counters == counters(n)
    assert s.objects[id].controller_id == :a
    id
  end

  defp subsets([]), do: [[]]

  defp subsets([id | rest]) do
    for others <- subsets(rest), chosen <- [[], [id]], do: chosen ++ others
  end

  # Generate every subset of five objects, three of them legal. No engine
  # predicate or prompt decides what is eligible in the reference model.
  test "CR 701.21 and 702.82 all subsets for every printed devour multiplier" do
    for {name, multiplier} <- [{@one, 1}, {@two, 2}, {@three, 3}] do
      own = [
        entry("Bear Cub"),
        Map.put(entry("Bear Cub"), :tapped?, true),
        entry("Darksteel Myr"),
        entry("Forest")
      ]

      s = game(%{hand: [free(name)], battlefield: own}, %{battlefield: [entry("Bear Cub")]})
      board = s.zones.battlefield
      [x, y, z, _, _] = board
      eligible = [x, y, z]
      ask = cast(s)
      prompt = offer(ask, eligible)
      assert ask.zones.battlefield == board
      assert {:error, _} = checked_action(ask, :b, {:respond, prompt, [x]})
      assert {:error, _} = checked_action(ask, :a, {:respond, prompt + 1, [x]})

      for invalid <- [[x, x], [y, y, z], [-1], :cancel] do
        assert {:error, _} = checked_action(ask, :a, {:respond, prompt, invalid})
      end

      for chosen <- subsets(board) do
        if chosen -- eligible == [] do
          {out, events} = answer(ask, chosen)
          check_batch(out, events, board, chosen, multiplier)
        else
          assert {:error, _} = checked_action(ask, :a, {:respond, prompt, chosen})
        end
      end
    end
  end

  defp check_batch(out, events, board, chosen, multiplier) do
    n = multiplier * length(chosen)
    assert out.zones.stack == []
    assert is_nil(out.pending_prompt)
    id = entered(out, board, n)
    assert Enum.sort(out.zones.battlefield -- [id]) == Enum.sort(board -- chosen)
    assert length(out.zones[{:graveyard, :a}]) == length(chosen)
    moves = Enum.filter(events, &is_struct(&1, Events.MoveZone))

    sacrifices =
      for %Events.MoveZone{
            object_id: x,
            reason: :sacrifice,
            from: :battlefield,
            to: {:graveyard, :a}
          } <- moves,
          do: x

    assert Enum.sort(sacrifices) == Enum.sort(chosen)

    assert %{new_object_id: ^id, to: :battlefield, enters_with_counters: initial} =
             List.last(moves)

    assert (initial || %{}) == counters(n)
    assert Characteristics.get!(out, id).power == out.objects[id].base.power + n
    refute Enum.any?(events, &is_struct(&1, Events.AddCounter))
  end

  test "no sacrifice question when only lands or opponents' creatures exist" do
    s =
      game(%{hand: [free(@three)], battlefield: [entry("Forest")]}, %{
        battlefield: [entry("Memnite")]
      })

    out = cast(s)
    assert is_nil(out.pending_prompt)
    entered(out, s.zones.battlefield, 0)
  end

  test "a single counter batch is doubled or rounded down after multiplying by three" do
    for {ours, theirs, n} <- [
          {[entry("Doubling Season")], [], 18},
          {[], [entry("Vorinclex, Monstrous Raider")], 4}
        ] do
      board = List.duplicate(entry("Memnite"), 3) ++ ours
      s = game(%{hand: [free(@three)], battlefield: board}, %{battlefield: theirs})
      ids = Enum.take(s.zones.battlefield, 3)
      ask = cast(s)
      offer(ask, ids)
      {out, _} = answer(ask, Enum.reverse(ids))
      entered(out, s.zones.battlefield, n)
    end
  end

  test "Rest in Peace redirects the sacrifice, suppressing dies but preserving Devour" do
    s =
      game(%{hand: [free(@two)], battlefield: [entry("Doomed Traveler")]}, %{
        battlefield: [entry("Rest in Peace")]
      })

    [traveler, _] = s.zones.battlefield
    {out, events} = s |> cast() |> answer([traveler])
    assert Enum.any?(events, &match?(%Events.MoveZone{object_id: ^traveler, to: :exile}, &1))
    assert out.zones[{:graveyard, :a}] == []
    assert out.zones.stack == []
    entered(out, s.zones.battlefield, 2)
  end

  test "a devoured Cutthroat sees itself and its companion die together" do
    s = game(%{hand: [free(@one)], battlefield: [entry("Zulaport Cutthroat"), entry("Bear Cub")]})
    {ordered, _} = s |> cast() |> answer(s.zones.battlefield)
    entered(ordered, s.zones.battlefield, 2)
    assert %{kind: :order_triggers, options: %{triggers: ts}} = ordered.pending_prompt
    assert length(ts) == 2
    {stack, _} = answer(ordered, Enum.map(ts, & &1.id))
    assert length(stack.zones.stack) == 2
    done = stack |> resolve() |> resolve()
    assert {done.players.a.life, done.players.b.life} == {22, 18}
  end

  test "token creatures can be sacrificed even though they cease to exist" do
    first = game(%{hand: [free("Dragon Fodder"), free(@three)]}) |> cast()
    ids = first.zones.battlefield
    assert length(ids) == 2
    assert Enum.all?(ids, &(first.objects[&1].kind == :token))
    ask = cast(first)
    offer(ask, ids)
    {done, _} = answer(ask, ids)
    entered(done, ids, 6)
    assert length(done.zones.battlefield) == 1
    assert length(done.zones[{:graveyard, :a}]) == 1
  end

  test "the owner gets a borrowed sacrifice, the controller gets its counters" do
    first = game(%{hand: [free(@rise), free(@two)]}, %{graveyard: [entry("Bear Cub")]}) |> cast()
    [id] = first.zones.battlefield
    assert first.objects[id].owner_id == :b
    ask = cast(first)
    offer(ask, [id])
    {out, events} = answer(ask, [id])

    assert Enum.any?(
             events,
             &match?(
               %Events.MoveZone{object_id: ^id, to: {:graveyard, :b}, reason: :sacrifice},
               &1
             )
           )

    entered(out, [id], 2)
  end

  test "CR 614.12b and 614.13a simultaneous entrants cannot eat each other or share a meal" do
    board = [entry("Memnite"), entry("Bear Cub")]

    s =
      game(%{hand: [free(@rise)], battlefield: board}, %{
        graveyard: [entry(@one), entry(@three), entry("Darksteel Myr")]
      })

    [x, y] = s.zones.battlefield
    first = cast(s)
    p = offer(first, [x, y])
    assert %{source_object_id: one} = first.pending_prompt.options
    {second, _} = answer(first, [x])
    q = offer(second, [y])
    assert q != p
    assert {:error, _} = checked_action(second, :a, {:respond, p, [y]})
    assert {:error, _} = checked_action(second, :a, {:respond, q, [x]})
    assert {:ok, saved} = GameState.from_binary(GameState.to_binary(second))
    {out, _} = answer(saved, [y])
    assert length(out.zones[{:graveyard, :a}]) == 3
    assert length(out.zones.battlefield) == 3
    assert first.objects[one].base.name in [@one, @three]

    for id <- out.zones.battlefield do
      obj = out.objects[id]
      assert obj.controller_id == :a
      assert obj.owner_id == :b
      n = Map.fetch!(%{@one => 1, @three => 3, "Darksteel Myr" => 0}, obj.base.name)
      assert obj.counters == counters(n)
    end
  end

  test "the owner's concession cancels the borrowed entrant, leaving a live sibling choice" do
    s =
      game(
        %{hand: [free(@rise)], battlefield: [entry("Bear Cub")]},
        %{graveyard: [entry(@one)]},
        %{c: %{graveyard: [entry(@three)]}}
      )

    [id] = s.zones.battlefield
    first = cast(s)
    p = offer(first, [id])
    assert %{source_object_id: source} = first.pending_prompt.options
    owner = first.objects[source].owner_id
    {next, _} = do_action(first, owner, :concede)
    assert offer(next, [id]) != p
    assert {:error, _} = checked_action(next, :a, {:respond, p, [id]})
    {out, _} = answer(next, [id])
    entrant = entered(out, [id], if(owner == :b, do: 3, else: 1))
    assert out.objects[entrant].owner_id != owner
  end

  test "CR 614.13a Jund example permits zero, three or five counters from one Bear" do
    card =
      Preme.CardLoader.parse_card(
        %{
          "name" => "Feeding Probe",
          "oracle_id" => "jund-devour-example",
          "layout" => "normal",
          "mana_cost" => "{0}",
          "type_line" => "Creature — Beast",
          "power" => "1",
          "toughness" => "1",
          "oracle_text" => "Devour 3\nDevour 5"
        },
        Preme.Templates.load!()
      )

    assert card.supported?
    s = game(%{hand: [%{card_def: card}], battlefield: [entry("Bear Cub")]})
    [bear] = s.zones.battlefield
    order = cast(s)

    assert %{kind: :choose_replacement, options: %{candidates: [_, _] = choices}} =
             order.pending_prompt

    assert Enum.sort(Enum.map(choices, & &1.text)) == ["Devour 3", "Devour 5"]

    for choice <- choices do
      n = if choice.text == "Devour 3", do: 3, else: 5
      {ask, _} = answer(order, choice.id)
      offer(ask, [bear])
      {one, _} = answer(ask, [bear])
      assert is_nil(one.pending_prompt)
      entered(one, [bear], n)
      {other, _} = answer(ask, [])
      offer(other, [bear])
      {two, _} = answer(other, [bear])
      entered(two, [bear], 8 - n)
      {declined, _} = answer(other, [])
      entered(declined, [bear], 0)
      assert bear in declined.zones.battlefield
    end
  end
end
