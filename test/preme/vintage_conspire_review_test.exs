defmodule Preme.VintageConspireReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage

  alias Preme.{
    CardLoader,
    Characteristics,
    Engine,
    Events,
    GameState,
    ManaPool,
    Projection,
    Templates
  }

  alias Preme.Oracle.PlainDataCheck

  @colors [[], ~w(U), ~w(R), ~w(G), ~w(R G), ~w(U B)]
  @spells [[], ~w(U), ~w(R G)]

  setup_all do
    lib = Templates.load!()
    spell = fn text -> fixture(lib, "Instant", text, ~w(R)) end

    {:ok,
     allies: Map.new([~w(W) | @colors], &{&1, fixture(lib, "Creature — Scout", "", &1)}),
     guards: Map.new(@spells, &{&1, fixture(lib, "Instant", "You gain 1 life.\nConspire", &1)}),
     twice: spell.("You gain 1 life.\nConspire\nConspire"),
     target: spell.("#{Preme.TestText.line!(:boost_two)}\nConspire"),
     variable:
       fixture(lib, "Instant", "Flare deals X damage to any target.\nConspire", ~w(R), "{X}"),
     artifact: fixture(lib, "Artifact", "", ~w(R)),
     shroud: fixture(lib, "Creature — Scout", "Shroud", ~w(G)),
     counter: spell.("Counter target spell."),
     stifle: spell.("Counter target triggered ability."),
     bounce: spell.(Preme.TestText.line!(:bounce_creature)),
     steal: spell.(Preme.TestText.line!(:steal_untap))}
  end

  defp fixture(lib, type, text, colors, cost \\ "{0}") do
    raw = %{
      "name" => "Flare",
      "type_line" => type,
      "mana_cost" => cost,
      "colors" => colors,
      "layout" => "normal",
      "oracle_id" => inspect({type, text, colors}),
      "oracle_text" => text
    }

    raw =
      if String.starts_with?(type, "Creature"),
        do: Map.merge(raw, %{"power" => "2", "toughness" => "4"}),
        else: raw

    card = CardLoader.parse_card(raw, lib)
    assert card.supported?, inspect({text, card.unsupported_reason})
    %{card_def: card}
  end

  defp game(hand, allies, foes \\ []) do
    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b, :c],
        step: :precombat_main,
        players: %{
          a: %{hand: hand, battlefield: allies},
          b: %{battlefield: foes},
          c: %{}
        }
      })

    {s, s.zones.battlefield}
  end

  defp act(s, p, action) do
    case checked_action(s, p, action) do
      {:ok, next, evs} -> {next, evs}
      {:awaiting_input, _, _, next, evs} -> {next, evs}
      other -> flunk(inspect({s.step, p, action, other}, limit: 10))
    end
  end

  defp pass(s) do
    Enum.reduce(Enum.reject(s.turn_order, &s.players[&1].lost?), {s, []}, fn _, {ready, evs} ->
      assert is_nil(ready.pending_prompt)
      {next, more} = act(ready, ready.priority_player_id, :pass_priority)
      {next, evs ++ more}
    end)
  end

  defp resolve(s), do: elem(pass(s), 0)
  defp reply(s, value), do: elem(act(s, :a, {:respond, value}), 0)

  defp begin_cast(s) do
    [id | _] = s.zones[{:hand, :a}]
    elem(act(s, :a, {:cast_spell, id}), 0)
  end

  defp offer(s) do
    assert %{kind: :choose_additional_cost, player_id: :a, options: %{choices: options}} =
             s.pending_prompt

    assert Enum.map(options, &{&1.index, &1.id}) == [{0, :conspire}, {1, :decline}]
    s
  end

  defp payment(s, ids) do
    assert %{
             kind: :pay_cost_objects,
             player_id: :a,
             options: %{min: 2, max: 2, cost_kind: :tap, candidates: candidates}
           } = s.pending_prompt

    assert Enum.sort(candidates) == Enum.sort(ids)
    s
  end

  defp commit(s, pair) do
    {top, events} = act(s, :a, {:respond, pair})
    assert is_nil(top.pending_prompt)
    assert [trigger, spell] = top.zones.stack
    assert %{player_id: :a, object_id: ^spell} = single_event!(events, Events.CastSpell)

    assert %{source_object_id: ^spell, controller_id: :a, stack_object_id: ^trigger} =
             single_event!(events, Events.TriggerStacked)

    before = Enum.take_while(events, &(not is_struct(&1, Events.CastSpell)))
    tapped = for %Events.TapPermanent{object_id: id, changed?: true} <- before, do: id
    assert Enum.sort(tapped) == Enum.sort(pair)
    for id <- pair, do: assert(top.objects[id].tapped?)
    top
  end

  defp copied(s) do
    [_, origin] = s.zones.stack
    {out, evs} = pass(s)
    assert [copy, ^origin] = out.zones.stack

    assert %{object: %{object_id: ^copy, controller_id: :a}} =
             single_event!(evs, Events.CreateSpellCopy)

    refute Enum.any?(evs, &is_struct(&1, Events.CastSpell))
    refute Enum.any?(evs, &is_struct(&1, Events.TriggerQueued))
    out
  end

  defp gain(s, amount) do
    out = resolve(s)
    assert out.players.a.life == 20 + amount
    assert out.zones.stack == []
    assert length(out.zones[{:graveyard, :a}]) == 1 + length(s.zones[{:graveyard, :a}])
  end

  # CR 702.78a. Independently intersect each helper with the spell, including
  # colorless objects and two helpers contributing different colors.
  for colors <- @spells do
    test "all 21 unordered pairs with repetition for #{inspect(colors)}", c do
      colors = unquote(colors)

      for {x, i} <- Enum.with_index(@colors), y <- Enum.drop(@colors, i) do
        eligible = Enum.all?([x, y], fn candidate -> Enum.any?(candidate, &(&1 in colors)) end)
        {s, [a, b]} = game([c.guards[colors]], [c.allies[x], c.allies[y]])
        [spell] = s.zones[{:hand, :a}]
        assert {:cast_spell, spell, %{using: :normal}} in Engine.legal_actions(s, :a)
        choice = begin_cast(s)

        if eligible do
          cost = choice |> offer() |> reply(:conspire) |> payment([a, b])
          top = commit(cost, [a, b])
          copied = resolve(copied(top))
          assert copied.players.a.life == 21
          assert copied.zones[{:graveyard, :a}] == []
          gain(copied, 2)
          plain = reply(choice, :decline)
          refute plain.objects[a].tapped? or plain.objects[b].tapped?
          gain(plain, 1)
        else
          assert is_nil(choice.pending_prompt), inspect({colors, x, y})
          assert [_] = choice.zones.stack
          gain(choice, 1)
        end
      end
    end
  end

  test "every legal pair is available in both orders and only paid helpers tap", c do
    red = c.allies[~w(R)]

    field = [
      red,
      Map.put(red, :sick?, true),
      c.shroud,
      Map.put(red, :tapped?, true),
      c.artifact,
      c.allies[~w(U)],
      c.allies[[]]
    ]

    {s, [x, y, z, tapped, artifact, blue, blank, foe]} = game([c.guards[~w(R G)]], field, [red])
    pick = s |> begin_cast() |> offer()
    projected = Projection.for_player(pick, :a)
    assert :ok == PlainDataCheck.check_projection(projected, :a)
    assert Enum.all?(projected.pending_prompt.options.choices, &(not Map.has_key?(&1, :cost)))
    assert {:error, _} = checked_action(pick, :b, {:respond, 0})
    assert {:error, _} = checked_action(pick, :a, {:respond, 2})
    cost = pick |> reply(0) |> payment([x, y, z])
    assert :ok == PlainDataCheck.check_projection(Projection.for_player(cost, :a), :a)
    assert {:ok, saved} = GameState.from_binary(GameState.to_binary(cost))

    for invalid <- [
          [],
          [x],
          [x, x],
          [x, y, z],
          [x, tapped],
          [artifact, y],
          [blue, z],
          [blank, x],
          [foe, y]
        ] do
      assert {:error, _} = checked_action(saved, :a, {:respond, invalid})
    end

    for a <- [x, y, z], b <- [x, y, z], a != b do
      top = commit(saved, [a, b])
      [unused] = [x, y, z] -- [a, b]
      refute top.objects[unused].tapped?
      assert top.objects[tapped].tapped?
      top |> copied() |> resolve() |> gain(2)
    end

    pick |> reply(1) |> gain(1)
  end

  test "cancelling the announcement, targets or cost restores the original cast", c do
    {s, [x, y]} = game([c.target], List.duplicate(c.allies[~w(R)], 2))
    pick = s |> begin_cast() |> offer()
    choose = reply(pick, :conspire)
    assert %{kind: :choose_targets} = choose.pending_prompt
    cost = choose |> reply([{:object, x}]) |> payment([x, y])

    for pending <- [pick, choose, cost] do
      assert reply(pending, :cancel) == s
      assert begin_cast(s) == pick
    end

    plain = pick |> reply(:decline) |> reply([{:object, x}])
    assert [_] = plain.zones.stack
    assert Characteristics.get!(resolve(plain), x).power == 4
  end

  test "each instance is announced separately and only its own payment triggers", c do
    {s, [a, b, x, y] = ids} = game([c.twice], List.duplicate(c.allies[~w(R)], 4))

    for first <- [:decline, :conspire], second <- [:decline, :conspire] do
      start = s |> begin_cast() |> offer() |> reply(first) |> offer() |> reply(second)
      lines = for {answer, n} <- [{first, 2}, {second, 3}], answer == :conspire, do: n

      ordered =
        case lines do
          [] ->
            start

          [line] ->
            {stack, evs} = act(payment(start, ids), :a, {:respond, [a, b]})
            assert %{line: ^line} = single_event!(evs, Events.TriggerStacked)
            stack

          [_, _] ->
            start |> payment(ids) |> reply([a, b]) |> payment([x, y]) |> reply([x, y])
        end

      top =
        if length(lines) == 2 do
          assert %{kind: :order_triggers, options: %{triggers: triggers}} = ordered.pending_prompt
          assert Enum.sort(Enum.map(triggers, & &1.line)) == lines
          reply(ordered, Enum.map(triggers, & &1.id))
        else
          ordered
        end

      assert length(top.zones.stack) == 1 + length(lines)
      assert Enum.count(ids, &top.objects[&1].tapped?) == 2 * length(lines)

      done =
        Enum.reduce(List.duplicate(nil, 1 + 2 * length(lines)), top, fn _, state ->
          resolve(state)
        end)

      assert done.players.a.life == 21 + length(lines)
      assert done.zones.stack == []
      assert [_] = done.zones[{:graveyard, :a}]
    end
  end

  test "one payment exhausts a pair and decline preserves it for another instance", c do
    {s, ids} = game([c.twice], List.duplicate(c.allies[~w(R)], 2))
    choice = s |> begin_cast() |> offer()

    for paid <- [reply(choice, 0), choice |> reply(1) |> offer() |> reply(0)] do
      paid |> payment(ids) |> commit(ids) |> copied() |> resolve() |> gain(2)
    end
  end

  defp targeted(c, extra) do
    {s, [a, b, target, other]} =
      game(
        [c.target | extra],
        List.duplicate(c.allies[~w(R)], 2),
        List.duplicate(c.allies[[]], 2)
      )

    top =
      s
      |> begin_cast()
      |> offer()
      |> reply(0)
      |> reply([{:object, target}])
      |> payment([a, b])
      |> commit([a, b])

    {top, target, other}
  end

  defp interrupt(top, id) do
    top |> begin_cast() |> reply([{:object, id}]) |> resolve()
  end

  test "a fresh target for the copy does not change the original and keeping doubles the bonus",
       c do
    {top, target, other} = targeted(c, [])
    ask = resolve(top)
    assert %{kind: :choose_new_targets, player_id: :a} = ask.pending_prompt
    assert {:ok, saved} = GameState.from_binary(GameState.to_binary(ask))
    assert {:error, _} = checked_action(saved, :a, {:respond, [{:player, :b}]})

    for answer <- [:keep, [{:object, other}]] do
      copies = reply(saved, answer)
      assert [_, _] = copies.zones.stack
      mid = resolve(copies)
      assert Characteristics.get!(mid, target).power == if(answer == :keep, do: 4, else: 2)
      done = resolve(mid)
      assert Characteristics.get!(done, target).power == if(answer == :keep, do: 6, else: 4)
      assert Characteristics.get!(done, other).power == if(answer == :keep, do: 2, else: 4)
    end
  end

  test "a departed original target can be kept or replaced with a legal target", c do
    {top, target, other} = targeted(c, [c.bounce])
    ask = top |> interrupt(target) |> resolve()
    assert %{kind: :choose_new_targets} = ask.pending_prompt

    for answer <- [:keep, [{:object, other}]] do
      out = ask |> reply(answer) |> resolve() |> resolve()
      assert out.zones.stack == []
      assert Characteristics.get!(out, other).power == if(answer == :keep, do: 2, else: 4)
    end
  end

  test "countering the trigger leaves the original and no refund", c do
    {top, target, _} = targeted(c, [c.stifle])
    [trigger, spell] = top.zones.stack
    saved = interrupt(top, trigger)
    assert [^spell] = saved.zones.stack
    assert Enum.count(saved.zones.battlefield, &saved.objects[&1].tapped?) == 2
    assert Characteristics.get!(resolve(saved), target).power == 4
  end

  test "the copy trigger can still resolve after the original is countered", c do
    {top, target, other} = targeted(c, [c.counter])
    [trigger, spell] = top.zones.stack
    saved = interrupt(top, spell)
    assert [^trigger] = saved.zones.stack
    ask = resolve(saved)
    assert %{kind: :choose_new_targets} = ask.pending_prompt
    done = ask |> reply([{:object, other}]) |> resolve()
    assert done.zones.stack == []
    assert Characteristics.get!(done, target).power == 2
    assert Characteristics.get!(done, other).power == 4
  end

  test "copied X is locked in despite changing the target", c do
    {s, ids} = game([c.variable], List.duplicate(c.allies[~w(R)], 2))
    s = put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), :C, 3))
    x = s |> begin_cast() |> offer() |> reply(0)
    assert %{kind: :choose_x} = x.pending_prompt
    pay = x |> reply(3) |> reply([{:player, :b}])
    assert %{kind: :pay_mana} = pay.pending_prompt
    cost = pay |> reply(%{pay: %{C: 3}}) |> payment(ids)
    assert reply(cost, :cancel) == s
    copies = cost |> commit(ids) |> resolve() |> reply([{:player, :c}])
    mid = resolve(copies)
    assert {mid.players.b.life, mid.players.c.life} == {20, 17}
    done = resolve(mid)
    assert {done.players.b.life, done.players.c.life} == {17, 17}
  end

  test "Barkshell Blessing takes green and white helpers under either payment", c do
    {s, [g, w]} = game([entry("Barkshell Blessing")], [c.allies[~w(G)], c.allies[~w(W)]])

    for color <- [:G, :W] do
      s = put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), color, 1))
      hybrid = s |> begin_cast() |> offer() |> reply(:conspire)
      assert %{kind: :choose_hybrid} = hybrid.pending_prompt
      mana = %{color => 1}
      pay = hybrid |> reply(mana) |> reply([{:object, g}])
      assert %{kind: :pay_mana} = pay.pending_prompt
      cost = pay |> reply(%{pay: mana}) |> payment([g, w])

      done =
        cost |> commit([w, g]) |> resolve() |> reply([{:object, w}]) |> resolve() |> resolve()

      for id <- [g, w], do: assert(Characteristics.get!(done, id).power == 4)
    end
  end

  test "the caster can tap a newly stolen eligible helper", c do
    red = c.allies[~w(R)]
    {s, [mine, other]} = game([c.steal, c.guards[~w(R G)]], [red], [red])
    changed = interrupt(s, other)
    assert Characteristics.get!(changed, other).controller_id == :a

    top =
      changed
      |> begin_cast()
      |> offer()
      |> reply(0)
      |> payment([mine, other])
      |> commit([mine, other])

    {left, _} = act(top, :b, :concede)
    refute other in left.zones.battlefield
    left |> copied() |> resolve() |> gain(2)
  end

  test "the same creature may tap for Conspire before being sacrificed for Casualty", c do
    lib = Templates.load!()

    for text <- ["Casualty 1\nConspire", "Conspire\nCasualty 1"] do
      card = fixture(lib, "Instant", "You gain 1 life.\n" <> text, ~w(R))
      {s, [x, y]} = game([card], List.duplicate(c.allies[~w(R)], 2))
      pick = begin_cast(s)

      assert %{kind: :choose_additional_cost, options: %{choices: [%{id: first} | _]}} =
               pick.pending_prompt

      pick = reply(pick, first)

      assert %{kind: :choose_additional_cost, options: %{choices: [%{id: second} | _]}} =
               pick.pending_prompt

      assert Enum.sort([first, second]) == [:casualty, :conspire]
      pay = reply(pick, second)
      assert %{kind: :pay_cost_objects} = pay.pending_prompt
      next = reply(pay, if(pay.pending_prompt.options.cost_kind == :tap, do: [x, y], else: [x]))
      assert %{kind: :pay_cost_objects} = next.pending_prompt

      {ordered, evs} =
        act(
          next,
          :a,
          {:respond, if(next.pending_prompt.options.cost_kind == :tap, do: [x, y], else: [x])}
        )

      assert %{kind: :order_triggers} = ordered.pending_prompt
      previous = Enum.take_while(evs, &(not match?(%Events.MoveZone{reason: :sacrifice}, &1)))

      assert Enum.sort(
               for %Events.TapPermanent{object_id: id, changed?: true} <- previous, do: id
             ) == [x, y]

      assert %{object_id: ^x, reason: :sacrifice} = single_event!(evs, Events.MoveZone)
      assert length(ordered.pending_prompt.options.triggers) == 2
    end
  end

  test "mana payment taps a helper and the final two objects must still be untapped", c do
    lib = Templates.load!()
    elf = fixture(lib, "Creature — Scout", "{T}: Add {G}.", ~w(G))
    spell = fixture(lib, "Instant", "You gain 1 life.\nConspire", ~w(G), "{G}")
    {s, [x, a, b]} = game([spell], [elf, c.allies[~w(G)], c.allies[~w(G)]])
    pay = s |> begin_cast() |> offer() |> reply(:conspire)
    assert %{kind: :pay_mana} = pay.pending_prompt
    [ab] = elf.card_def.abilities
    {pay, _} = act(pay, :a, {:activate_mana_ability, x, ab.id})
    cost = pay |> reply(%{pay: %{G: 1}}) |> payment([a, b])
    assert {:error, _} = checked_action(cost, :a, {:respond, [x, b]})
    assert reply(cost, :cancel) == s
    cost |> commit([a, b]) |> copied() |> resolve() |> gain(2)
  end

  test "a departing helper owner cancels an unfinished cast without consuming a helper", c do
    red = c.allies[~w(R)]
    {s, [mine, other]} = game([c.steal, c.guards[~w(R G)]], [red], [red])
    changed = interrupt(s, other)
    pick = changed |> begin_cast() |> offer()
    cost = pick |> reply(0) |> payment([mine, other])

    for pending <- [pick, cost] do
      {left, events} = act(pending, :b, :concede)
      single_event!(events, Events.ActionCancelled)
      assert left.zones[{:hand, :a}] == changed.zones[{:hand, :a}]
      assert left.zones.stack == []
      assert left.priority_player_id == :a
      assert left.players.b.lost?
      refute other in left.zones.battlefield
      refute left.objects[mine].tapped?
      assert is_nil(left.pending_prompt)
    end
  end
end
