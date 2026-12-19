defmodule Preme.VintageDrawTest do
  use ExUnit.Case, async: true

  alias Preme.{Engine, Events, ManaPool, PaymentPlanner, Projection, TestCardStore}
  alias Preme.Playtest.{Invariants, Policy.Heuristic}

  # Oracle expectations, independent of template IDs and compiled instructions.
  # Name, controller draws, controller life delta, opposing life delta.
  @draw_spells [
    {"Ambition's Cost", 3, -3, 0},
    {"Ancient Craving", 3, -3, 0},
    {"Succumb to Temptation", 2, -2, 0},
    {"Night's Whisper", 2, -2, 0},
    {"Crushing Disappointment", 2, -2, -2},
    {"Funeral Rites", 2, -2, 0}
  ]
  @cases @draw_spells ++
           [
             {"Abzan Charm", 2, -2, 0},
             {"Gruesome Realization", 2, -2, 0},
             {"Impossible Choice", 2, -2, -2},
             {"Test of Conviction", 2, 0, 0},
             {"Bad Deal", 2, -2, -2},
             {"Mindculling", 2, 0, 0},
             {"Circle of Power", 2, -2, 0},
             {"Visions of Villainy", 2, -2, 0},
             {"Voyage Home", 3, 3, 0},
             {"Bequeathal", 2, 0, 0},
             {"Phyrexian Gargantua", 2, -2, 0},
             {"Sphinx of Enlightenment", 3, 0, 0},
             {"Infernal Idol", 2, -2, 0},
             {"Moriok Replica", 2, -2, 0},
             {"Nicol Bolas, the Deceiver", 7, 0, -7}
           ]
  @activated %{"Infernal Idol" => 2, "Moriok Replica" => 1, "Nicol Bolas, the Deceiver" => 3}
  @modes %{
    "Abzan Charm" => 2,
    "Impossible Choice" => 2,
    "Test of Conviction" => 2,
    "Gruesome Realization" => 1
  }

  for {name, n, delta, other} <- @cases do
    test "#{name} resolves the printed draw through public actions" do
      name = unquote(name)
      {state, action} = board(name, [:a, :b], 9, opponent_hand_size: 3)
      {out, events} = play(state, action, name)
      assert out.players.a.life == 20 + unquote(delta)
      assert out.players.b.life == 20 + unquote(other)
      bonus = if name in ["Test of Conviction", "Sphinx of Enlightenment"], do: 1, else: 0
      assert_draws(state, out, events, :a, unquote(n))
      assert_draws(state, out, events, :b, bonus)

      assert for(%Events.DrawCard{player_id: pid} <- events, do: pid) ==
               List.duplicate(:b, bonus) ++ List.duplicate(:a, unquote(n))

      if name in ["Bad Deal", "Mindculling"] do
        assert [kept] = out.zones[{:hand, :b}]
        assert kept in state.zones[{:hand, :b}]
        assert length(out.zones[{:graveyard, :b}]) == 2
      end

      if name in ["Moriok Replica", "Infernal Idol"] do
        assert [id] = out.zones[{:graveyard, :a}]
        assert out.objects[id].base.name == name
      end

      if name == "Circle of Power",
        do: assert(Enum.any?(out.zones.battlefield, &(out.objects[&1].kind == :token)))
    end
  end

  test "draws, loss and mill preserve order and identities even with a short library" do
    for {name, n, delta, _} <- @draw_spells,
        players <- [[:a, :b], [:b, :c, :a]],
        depth <- [n, n + 1, 8] do
      [pid | others] = players
      {state, action} = board(name, players, depth)
      {out, events} = play(state, action, name)
      assert_draws(state, out, events, pid, n)
      assert out.players[pid].life == 20 + delta
      all = name == "Crushing Disappointment"

      for p <- others do
        assert out.players[p].life == if(all, do: 18, else: 20)
        assert_draws(state, out, events, p, 0)
      end

      mill = if name == "Funeral Rites", do: min(2, depth - n), else: 0
      ids = state.zones[{:library, pid}]
      expected = Enum.slice(ids, n, mill)
      assert out.zones[{:library, pid}] == Enum.drop(ids, n + mill)

      assert Enum.sort(for id <- out.zones[{:graveyard, pid}], do: out.objects[id].entity_id) ==
               Enum.sort(
                 for id <- state.zones[{:hand, pid}] ++ expected, do: state.objects[id].entity_id
               )

      order =
        Enum.flat_map(events, fn
          %Events.DrawCard{} ->
            [:draw]

          %Events.LifeChange{} ->
            [:life]

          %Events.MoveZone{object_id: id, to: {:graveyard, ^pid}} ->
            if id in ids, do: [:mill], else: []

          _ ->
            []
        end)

      draws = List.duplicate(:draw, n)

      assert order ==
               if(all,
                 do: List.duplicate(:life, length(players)) ++ draws,
                 else: draws ++ [:life] ++ List.duplicate(:mill, mill)
               )
    end
  end

  test "drawing past an empty library loses after the spell finishes" do
    for depth <- [0, 1] do
      {state, action} = board("Night's Whisper", [:a, :b], depth)
      {out, events} = play(state, action, "Night's Whisper")
      assert out.outcome == {:win, :b}
      assert out.players.a.life == 18

      assert for(%Events.DrawCard{failed?: failed} <- events, do: failed) ==
               List.duplicate(false, depth) ++ List.duplicate(true, 2 - depth)
    end
  end

  test "a life gain replacement on Voyage Home leaves all three draws intact" do
    {state, action} = board("Voyage Home", [:a, :b], 6, permanents: ["Angel of Vitality"])
    {out, events} = play(state, action, "Voyage Home")
    assert_draws(state, out, events, :a, 3)
    assert out.players.a.life == 24
    assert out.players.b.life == 20
  end

  test "an invalid modal choice cannot produce draws" do
    {state, action} = board("Gruesome Realization", [:a, :b], 6)
    {:awaiting_input, :a, %{kind: :choose_modes}, s, _} = Engine.handle_action(state, :a, action)
    assert {:error, :invalid_modes} = Engine.handle_action(s, :a, {:respond, [99]})
  end

  test "the three independent counts in the compound draw clause survive resolution" do
    {:ok, lib} = Preme.Templates.load(Preme.Templates.default_dir())
    info = %{name: "Probe", types: [:sorcery], supertypes: []}

    for {word, n} <- [{"two", 2}, {"three", 3}],
        loss <- [1, 4],
        {tail, m} <- [{"two", 2}, {"five", 5}] do
      text = "You draw #{word} cards, lose #{loss} life, then mill #{tail} cards."
      assert {:ok, abilities} = Preme.Templates.compile(text, info, lib)
      {s, action} = board("Funeral Rites", [:a, :b], 9, abilities: abilities)
      {out, events} = play(s, action, "Funeral Rites")
      assert_draws(s, out, events, :a, n)
      assert out.players.a.life == 20 - loss
      assert out.zones[{:library, :a}] == Enum.drop(s.zones[{:library, :a}], n + m)
      assert length(out.zones[{:graveyard, :a}]) == 1 + m
    end

    for bad <- [
          "They draw two cards.",
          "You draw one cards.",
          "You draw two cards, lose 1 life, then mill one cards."
        ] do
      assert {:unsupported, _} = Preme.Templates.compile(bad, info, lib)
    end
  end

  test "a plural pronoun refers to the targeted opponent" do
    {:ok, lib} = Preme.Templates.load(Preme.Templates.default_dir())
    info = %{name: "Probe", types: [:sorcery], supertypes: []}
    text = "Target opponent loses 1 life. They draw two cards."
    assert {:ok, abilities} = Preme.Templates.compile(text, info, lib)
    {s, action} = board("Night's Whisper", [:a, :b], 5, abilities: abilities)
    {out, events} = play(s, action, "Night's Whisper")
    assert out.players.b.life == 19
    assert_draws(s, out, events, :b, 2)
    assert_draws(s, out, events, :a, 0)
  end

  test "Bad Deal draws for the caster, makes both opponents discard and costs everyone life" do
    {s, action} = board("Bad Deal", [:b, :c, :a], 5)
    {out, events} = play(s, action, "Bad Deal")
    assert_draws(s, out, events, :b, 2)
    assert out.players.b.life == 18

    for pid <- [:a, :c] do
      assert out.players[pid].life == 18
      assert out.zones[{:hand, pid}] == []
      assert length(out.zones[{:graveyard, pid}]) == 2
      assert_draws(s, out, events, pid, 0)
    end
  end

  test "losing the only target cancels the whole draw spell or trigger" do
    for name <- ["Mindculling", "Test of Conviction", "Sphinx of Enlightenment"] do
      {s, action} = board(name, [:a, :b, :c], 6)

      assert {:awaiting_input, :a, %{kind: :choose_targets}, choosing, _} =
               reach_target_prompt(s, action, name)

      {:ok, stacked, _} =
        case(Engine.handle_action(choosing, :a, {:respond, [{:player, :b}]})) do
          {:awaiting_input, :a, %{kind: :pay_mana}, pay, _} ->
            PaymentPlanner.auto_pay(pay, :a, [])

          result ->
            result
        end

      [id] = stacked.zones.stack
      {out, events} = advance(stacked, Engine.handle_action(stacked, :b, :concede), name, [], 0)
      assert out.players.b.lost?
      assert out.zones.stack == []
      assert out.zones[{:library, :a}] == s.zones[{:library, :a}]
      refute Enum.any?(events, &is_struct(&1, Events.DrawCard))

      if name == "Sphinx of Enlightenment" do
        assert Enum.any?(
                 events,
                 &match?(%Events.ResolveAbility{object_id: ^id, fizzled?: true}, &1)
               )
      else
        assert Enum.any?(events, &match?(%Events.MoveZone{object_id: ^id, reason: :fizzled}, &1))
      end
    end
  end

  defp reach_target_prompt(s, action, name) do
    announcement = Engine.handle_action(s, :a, action)

    case name do
      "Test of Conviction" ->
        {:awaiting_input, :a, %{kind: :choose_modes}, mode, _} = announcement
        Engine.handle_action(mode, :a, {:respond, [2]})

      "Sphinx of Enlightenment" ->
        {:awaiting_input, :a, %{kind: :pay_mana}, pay, _} = announcement
        {:ok, cast, _} = PaymentPlanner.auto_pay(pay, :a, [])
        {:ok, cast, _} = Engine.handle_action(cast, :a, :pass_priority)
        {:ok, cast, _} = Engine.handle_action(cast, :b, :pass_priority)
        Engine.handle_action(cast, :c, :pass_priority)

      "Mindculling" ->
        announcement
    end
  end

  defp assert_draws(state, out, events, pid, n) do
    top = Enum.take(state.zones[{:library, pid}], n)
    draws = for %Events.DrawCard{player_id: ^pid} = e <- events, do: e
    assert Enum.map(draws, & &1.object_id) == top

    for e <- draws do
      refute e.failed?
      assert e.new_object_id in out.zones[{:hand, pid}]
      assert out.objects[e.new_object_id].entity_id == state.objects[e.object_id].entity_id
    end
  end

  defp board(name, [pid | _] = players, depth, opts \\ []) do
    cards = TestCardStore.default!().by_name
    entry = fn n -> %{card_def: Map.fetch!(cards, n)} end
    assert cards[name].supported?
    card = entry.(name)
    card = if opts[:abilities], do: put_in(card.card_def.abilities, opts[:abilities]), else: card

    {hand, bf} =
      cond do
        name == "Bequeathal" ->
          {[entry.("Murder")],
           [
             Map.put(card, :attached_to_label, "host")
           ]}

        Map.has_key?(@activated, name) ->
          counters = if name == "Nicol Bolas, the Deceiver", do: %{"loyalty" => 12}, else: %{}
          {[], [Map.put(card, :counters, counters)]}

        true ->
          {[card], Enum.map(Keyword.get(opts, :permanents, []), entry)}
      end

    lib = List.duplicate(entry.("Island"), depth)
    # The aura controller draws even when another player controlled the dead creature.
    hosts = if name == "Bequeathal", do: [Map.put(entry.("Bear Cub"), :label, "host")], else: []

    opponent = %{
      library: lib,
      hand: Enum.take(lib, Keyword.get(opts, :opponent_hand_size, 2)),
      battlefield: hosts
    }

    board =
      Map.new(players, &{&1, opponent})
      |> Map.put(pid, %{library: lib, hand: hand, battlefield: bf})

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: players,
        active_player_id: pid,
        step: :precombat_main,
        players: board
      })

    mana = Enum.reduce([:B, :U, :G, :W, :R], ManaPool.new(), &ManaPool.add(&2, &1, 8))

    action =
      case @activated[name] do
        nil -> {:cast_spell, hd(state.zones[{:hand, pid}])}
        line -> {:activate_ability, hd(state.zones.battlefield), {:line, line}}
      end

    {put_in(state.players[pid].mana_pool, mana), action}
  end

  defp play(state, action, name) do
    advance(state, Engine.handle_action(state, state.active_player_id, action), name, [], 0)
  end

  defp advance(before, result, name, history, i) do
    assert i < 30

    {state, events, prompt} =
      case result do
        {:ok, s, evs} -> {s, evs, nil}
        {:awaiting_input, pid, p, s, evs} -> {s, evs, {pid, p}}
        other -> flunk(inspect({name, other}, limit: 8))
      end

    assert [] == Invariants.check_transition(before, state, events, i)
    history = history ++ events

    case prompt do
      nil when state.zones.stack == [] or state.status == :finished ->
        {state, history}

      nil ->
        advance(
          state,
          Engine.handle_action(state, state.priority_player_id, :pass_priority),
          name,
          history,
          i + 1
        )

      {pid, %{kind: :pay_mana}} ->
        advance(state, PaymentPlanner.auto_pay(state, pid, []), name, history, i + 1)

      {pid, p} ->
        answer = prompt_answer(p.kind, state, pid, name)
        advance(state, Engine.handle_action(state, pid, {:respond, answer}), name, history, i + 1)
    end
  end

  defp prompt_answer(:choose_modes, _state, _pid, name), do: [Map.fetch!(@modes, name)]

  defp prompt_answer(_kind, state, pid, _name) do
    proj = Projection.for_player(state, pid)
    {answer, _} = Heuristic.default_prompt_answer(proj, proj.pending_prompt, %{})
    answer
  end
end
