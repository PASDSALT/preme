defmodule Preme.VintageAttackedReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{CardLoader, Engine, Events, GameState, PaymentPlanner, Templates}

  @rule Preme.TestText.line!(:attacked_restriction)
  @life "You gain 1 life."

  setup_all do
    lib = Templates.load!()
    spell = fn text -> fixture(lib, "Instant", text) end

    scout = fn text ->
      fixture(lib, "Creature — Scout", text, %{"power" => "2", "toughness" => "2"})
    end

    walker = fixture(lib, "Planeswalker", "", %{"loyalty" => "6"})

    {:ok,
     guard: spell.(@rule <> "\n" <> @life),
     normal: spell.(@life),
     free: spell.("You may cast a spell from your hand without paying its mana cost."),
     raid:
       spell.(
         String.capitalize(Preme.TestText.line!(:cast_exiled_cards) |> String.slice(24, 139))
       ),
     slow: fixture(lib, "Sorcery", @rule <> "\n" <> @life),
     flashback: spell.(@rule <> "\n" <> @life <> "\nFlashback {U}"),
     returner: spell.(@rule <> "\n#{Preme.TestText.line!(:bounce_attacker)}"),
     bounce: spell.(Preme.TestText.line!(:bounce_creature)),
     steal: spell.(Preme.TestText.line!(:steal_untap)),
     extra: spell.("After this phase, there is an additional combat phase."),
     scout: scout.("Vigilance"),
     myriad: scout.("Myriad"),
     walker: Map.put(walker, :counters, %{"loyalty" => 6})}
  end

  defp fixture(lib, type, text, more \\ %{}) do
    raw = %{
      "name" => "Watch",
      "type_line" => type,
      "mana_cost" => "{0}",
      "layout" => "normal",
      "oracle_id" => type <> text,
      "oracle_text" => text
    }

    card = CardLoader.parse_card(Map.merge(raw, more), lib)
    assert card.supported?, inspect({text, card.unsupported_reason})
    %{card_def: card}
  end

  defp game(c, opts) do
    seats = Keyword.get(opts, :seats, [:a, :b, :c])
    active = Keyword.get(opts, :active, :a)
    field = Keyword.get(opts, :field, [c.scout, c.scout])

    players =
      Map.new(seats, fn p ->
        board = if p == active, do: field, else: Keyword.get(opts, :defenders, [])
        hand = [c.guard, c.normal] ++ Keyword.get(opts, :extra, [])
        grave = Keyword.get(opts, :grave, [])
        library = Map.get(Keyword.get(opts, :top, %{}), p, [])
        {p, %{battlefield: board, hand: hand, graveyard: grave, library: library}}
      end)

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: seats,
        active_player_id: active,
        step: :beginning_of_combat,
        players: players
      })

    s
  end

  defp act(s, p, action) do
    case checked_action(s, p, action) do
      {:ok, out, evs} -> {out, evs}
      {:awaiting_input, _, _, out, evs} -> {out, evs}
      other -> flunk(inspect({s.step, p, action, other}, limit: 12))
    end
  end

  defp respond(s, value), do: elem(act(s, s.pending_prompt.player_id, {:respond, value}), 0)
  defp pass(s), do: elem(act(s, s.priority_player_id, :pass_priority), 0)

  defp round_of_priority(s) do
    live = Enum.reject(s.turn_order, &s.players[&1].lost?)
    Enum.reduce(live, s, fn _, state -> pass(state) end)
  end

  defp declare(s, declarations) do
    choice = round_of_priority(s)
    assert %{kind: :declare_attackers} = choice.pending_prompt
    after_attack = respond(choice, declarations)
    assert after_attack.step == :declare_attackers
    assert is_nil(after_attack.pending_prompt)
    after_attack
  end

  defp cast(s, p, id) do
    assert {:ok, top, evs} = checked_action(s, p, {:cast_spell, id})
    assert [spell | rest] = top.zones.stack
    assert rest == s.zones.stack
    assert %{player_id: ^p, object_id: ^spell} = single_event!(evs, Events.CastSpell)
    assert top.objects[spell].entity_id == s.objects[id].entity_id
    top
  end

  defp check(s, expected) do
    p = s.priority_player_id
    [restricted, normal | _] = s.zones[{:hand, p}]
    {actions, stats} = Engine.legal_actions_with_stats(s, p)
    assert stats.unsure_actions == []
    assert {:cast_spell, normal, %{using: :normal}} in actions
    advertised = {:cast_spell, restricted, %{using: :normal}} in actions
    assert advertised == expected, inspect({p, s.step, expected, actions})

    if expected do
      top = cast(s, p, restricted)
      out = round_of_priority(top)
      assert out.players[p].life == s.players[p].life + 1
      assert out.zones.stack == s.zones.stack
      [gone | _] = out.zones[{:graveyard, p}]
      assert out.objects[gone].entity_id == s.objects[restricted].entity_id
    else
      assert {:error, _} = checked_action(s, p, {:cast_spell, restricted})
      assert {:error, _} = checked_action(s, p, {:cast_spell, restricted, %{using: :normal}})
      cast(s, p, normal)
    end

    s
  end

  # CR 508.6. Project only player targets from the original declaration.
  # Omitted attackers and attacks on a planeswalker never contribute a player.
  test "all 25 declarations for two attackers distinguish the three priority holders", c do
    s = game(c, defenders: [c.walker])
    [x, y, b, c_id] = s.zones.battlefield
    options = [nil, {:player, :b}, {:player, :c}, {:object, b}, {:object, c_id}]

    for first <- options, second <- options do
      declarations =
        for {id, target} <- [{x, first}, {y, second}], target != nil, into: %{}, do: {id, target}

      attacked = for {:player, p} <- [first, second], into: MapSet.new(), do: p
      top = declare(s, declarations)
      assert top.priority_player_id == :a
      check(top, false)
      top |> pass() |> check(:b in attacked) |> pass() |> check(:c in attacked)
    end
  end

  test "the window opens after declaration and closes before blockers get priority", c do
    s = game(c, seats: [:a, :b])
    [x, _] = s.zones.battlefield
    s |> pass() |> check(false)
    pending = round_of_priority(s)
    [id, _] = s.zones[{:hand, :b}]
    assert {:error, _} = checked_action(pending, :b, {:cast_spell, id})
    assert {:error, _} = checked_action(pending, :a, {:respond, %{x => {:player, :a}}})
    ready = respond(pending, %{x => {:player, :b}})
    assert {:error, _} = checked_action(ready, :b, {:cast_spell, id})
    ready |> pass() |> check(true)
    blockers = ready |> round_of_priority() |> respond(%{})
    assert blockers.step == :declare_blockers
    blockers |> pass() |> check(false)
    damage = round_of_priority(blockers)
    assert damage.step == :combat_damage
    damage |> pass() |> check(false)
    ending = round_of_priority(damage)
    assert ending.step == :end_of_combat
    ending |> pass() |> check(false)
    main = round_of_priority(ending)
    assert main.phase == :postcombat_main
    main |> pass() |> check(false)
  end

  test "the last attacker bouncing or changing sides cannot erase attack history", c do
    for spell <- [c.bounce, c.steal] do
      s = game(c, extra: [spell])
      [x, _] = s.zones.battlefield
      ready = s |> declare(%{x => {:player, :b}}) |> pass()
      id = List.last(ready.zones[{:hand, :b}])
      {choice, _} = act(ready, :b, {:cast_spell, id})
      done = choice |> respond([{:object, x}]) |> round_of_priority()
      assert done.combat.attackers == %{}
      assert {:ok, restored} = GameState.from_binary(GameState.to_binary(done))
      restored |> pass() |> check(true) |> pass() |> check(false)
    end
  end

  test "a Myriad token attacks without declaring an attack on the other player", c do
    s = game(c, field: [c.myriad])
    [x] = s.zones.battlefield
    stack = declare(s, %{x => {:player, :b}})
    assert [_] = stack.zones.stack
    stack |> pass() |> check(true) |> pass() |> check(false)
    choice = round_of_priority(stack)
    assert %{kind: :confirm_may, options: %{opponent_id: :c}} = choice.pending_prompt
    out = respond(choice, true)
    assert map_size(out.combat.attackers) == 2
    assert {:player, :c} in Map.values(out.combat.attackers)
    out |> pass() |> check(true) |> pass() |> check(false)
  end

  test "an extra combat in the same turn gets a new set of attacked players", c do
    s = game(c, extra: [c.extra])
    [x, _] = s.zones.battlefield
    first = declare(s, %{x => {:player, :b}})
    first |> pass() |> check(true) |> pass() |> check(false)
    extra = List.last(first.zones[{:hand, :a}])

    blockers =
      first |> cast(:a, extra) |> round_of_priority() |> round_of_priority() |> respond(%{})

    second = blockers |> round_of_priority() |> round_of_priority() |> round_of_priority()
    assert second.step == :beginning_of_combat
    assert second.turn_number == s.turn_number
    second |> declare(%{x => {:player, :c}}) |> pass() |> check(false) |> pass() |> check(true)
  end

  test "the same player can cast twice in response and another defender can respond too", c do
    s = game(c, extra: [c.guard])
    [x, y] = s.zones.battlefield
    ready = s |> declare(%{x => {:player, :b}, y => {:player, :c}}) |> pass()
    [one, _, two] = ready.zones[{:hand, :b}]
    stacked = ready |> cast(:b, one) |> cast(:b, two)
    assert length(stacked.zones.stack) == 2
    stacked |> pass() |> check(true)
    done = stacked |> round_of_priority() |> round_of_priority()
    assert done.players.b.life == 22
    assert done.zones.stack == []
  end

  test "a defender can return an attacker declared against a different player", c do
    s = game(c, extra: [c.returner])
    [x, y] = s.zones.battlefield
    ready = s |> declare(%{x => {:player, :b}, y => {:player, :c}}) |> pass()
    id = List.last(ready.zones[{:hand, :b}])
    {choice, _} = act(ready, :b, {:cast_spell, id})
    assert %{kind: :choose_targets, options: %{legal_targets: targets}} = choice.pending_prompt
    assert Enum.sort(targets) == Enum.sort([{:object, x}, {:object, y}])
    assert respond(choice, :cancel) == ready
    out = choice |> respond([{:object, y}]) |> round_of_priority()
    assert out.combat.attackers == %{x => {:player, :b}}
    out |> pass() |> check(true) |> pass() |> check(true)
  end

  test "allowing the instant neither grants sorcery timing nor access to another hand", c do
    s = game(c, extra: [c.slow])
    [x, _] = s.zones.battlefield
    ready = s |> declare(%{x => {:player, :b}}) |> pass() |> check(true)
    slow = List.last(ready.zones[{:hand, :b}])
    [foreign, _ | _] = ready.zones[{:hand, :c}]

    for id <- [slow, foreign] do
      refute {:cast_spell, id, %{using: :normal}} in Engine.legal_actions(ready, :b)
      assert {:error, _} = checked_action(ready, :b, {:cast_spell, id})
    end
  end

  test "flashback changes the casting zone but keeps the restriction", c do
    s = game(c, defenders: [entry("Island")], grave: [c.flashback])
    [x | _] = s.zones.battlefield

    for p <- [:b, :c] do
      ready = s |> declare(%{x => {:player, p}}) |> pass()
      [spell] = ready.zones[{:graveyard, :b}]
      action = {:cast_spell, spell, %{using: :flashback}}
      assert action in Engine.legal_actions(ready, :b) == (p == :b)

      if p == :b do
        assert {:awaiting_input, :b, %{kind: :pay_mana}, pay, _} =
                 checked_action(ready, :b, action)

        assert {:ok, stack, _} = PaymentPlanner.auto_pay(pay, :b, [])
        out = round_of_priority(stack)
        assert out.players.b.life == 21
        assert [exiled] = out.zones.exile
        assert out.objects[exiled].entity_id == ready.objects[spell].entity_id
      else
        assert {:error, _} = checked_action(ready, :b, action)
        assert {:error, _} = checked_action(ready, :b, {:cast_spell, spell})
      end
    end
  end

  test "another defender leaving cannot shift eligibility to a surviving bystander", c do
    s = game(c, seats: [:a, :b, :c, :d], active: :c)
    [x, y] = s.zones.battlefield
    ready = declare(s, %{x => {:player, :d}, y => {:player, :b}})
    {left, _} = act(ready, :b, :concede)
    assert left.players.b.lost?
    left |> pass() |> check(true) |> pass() |> check(false)
  end

  test "free casting during resolution still filters the restricted card in hand", c do
    s = game(c, extra: [c.free])
    [x, _] = s.zones.battlefield

    for defender <- [:b, :c] do
      ready = s |> declare(%{x => {:player, defender}}) |> pass()
      [restricted, normal, free] = ready.zones[{:hand, :b}]
      pick = ready |> cast(:b, free) |> round_of_priority()

      assert %{kind: :choose_cast_from_exile, options: %{cards: cards, from_zone: :hand}} =
               pick.pending_prompt

      assert normal in cards
      assert restricted in cards == (defender == :b)

      if defender == :c do
        assert {:error, _} = checked_action(pick, :b, {:respond, {:cast, restricted}})
      end

      chosen = if defender == :b, do: restricted, else: normal
      out = pick |> respond({:cast, chosen}) |> round_of_priority()
      assert out.players.b.life == 21
      assert out.zones.stack == []
    end
  end

  test "a free spell from an opponent's library checks the caster's eligibility", c do
    s = game(c, extra: [c.raid], top: %{a: [c.guard], b: [c.normal], c: [c.guard]})
    [x, _] = s.zones.battlefield

    for defender <- [:b, :c] do
      ready = s |> declare(%{x => {:player, defender}}) |> pass()
      raid = List.last(ready.zones[{:hand, :b}])
      pick = ready |> cast(:b, raid) |> round_of_priority()

      assert %{kind: :choose_cast_from_exile, options: %{cards: cards, from_zone: :exile}} =
               pick.pending_prompt

      owners = Map.new(pick.zones.exile, &{pick.objects[&1].owner_id, &1})

      if defender == :b do
        assert Enum.sort(cards) == Enum.sort(Map.values(owners))
        cast_other = respond(pick, {:cast, owners.c})
        out = cast_other |> respond(:done) |> round_of_priority()
        assert out.players.b.life == 21
        assert out.players.c.life == 20
        assert [_] = out.zones[{:graveyard, :c}]
      else
        assert cards == [owners.b]
        assert {:error, _} = checked_action(pick, :b, {:respond, {:cast, owners.c}})
      end
    end
  end

  test "the active player leaving combat does not erase declarations for surviving players", c do
    s = game(c, seats: [:a, :b, :c])
    [x, y] = s.zones.battlefield
    ready = declare(s, %{x => {:player, :b}, y => {:player, :c}})
    {left, _} = act(ready, :a, :concede)
    assert left.players.a.lost?
    assert left.priority_player_id == :b
    left |> check(true) |> pass() |> check(true)
  end
end
