defmodule Preme.VintageSquadReviewTest do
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

  setup_all do
    lib = Templates.load!()

    {:ok,
     one: scout(lib, "Squad {2}"),
     both: scout(lib, "Squad {2}\nSquad {1}{G}"),
     same: scout(lib, "Squad {2}\nSquad {2}")}
  end

  defp scout(lib, text) do
    raw = %{
      "name" => "Relay Scout",
      "type_line" => "Creature — Scout",
      "oracle_id" => text,
      "power" => "2",
      "toughness" => "4",
      "layout" => "normal",
      "mana_cost" => "{1}",
      "oracle_text" => text
    }

    card = CardLoader.parse_card(raw, lib)
    assert card.supported?, inspect({text, card.unsupported_reason})
    %{card_def: card}
  end

  defp start(spell, interaction \\ nil) do
    hand =
      if interaction,
        do: [%{card_def: %{card(interaction) | mana_cost: %{}, mana_value: 0}}],
        else: []

    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :precombat_main,
               players: %{a: %{hand: [spell]}, b: %{hand: hand}}
             })

    pool = ManaPool.new() |> ManaPool.add(:C, 20) |> ManaPool.add(:G, 4)
    put_in(s.players.a.mana_pool, pool)
  end

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, out, events} -> {out, events}
      {:awaiting_input, _, _, out, events} -> {out, events}
      other -> flunk(inspect({pid, action, other}, limit: 12))
    end
  end

  defp reply(s, value) do
    assert %{id: id, player_id: pid} = s.pending_prompt
    act(s, pid, {:respond, id, value})
  end

  defp next(s, value), do: elem(reply(s, value), 0)

  defp pass(s) do
    Enum.reduce(1..2, {s, []}, fn _, {cur, events} ->
      assert is_nil(cur.pending_prompt)
      {out, more} = act(cur, cur.priority_player_id, :pass_priority)
      {out, events ++ more}
    end)
  end

  defp cast(s) do
    assert [spell] = s.zones[{:hand, :a}]
    assert {:cast_spell, spell, %{using: :normal}} in Engine.legal_actions(s, :a)
    {pick, _} = act(s, :a, {:cast_spell, spell})
    pick
  end

  defp count(s, n) do
    assert %{kind: :choose_squad, player_id: :a} = s.pending_prompt
    next(s, n)
  end

  defp pay(s, generic, green \\ 0) do
    assert %{kind: :pay_mana, options: %{cost: cost}} = s.pending_prompt
    assert Map.get(cost, :generic, 0) == generic
    assert Map.get(cost, :G, 0) == green
    allocation = if green == 0, do: %{C: generic}, else: %{C: generic, G: green}
    {stack, events} = reply(s, %{pay: allocation})
    assert [spell] = stack.zones.stack
    assert %{object_id: ^spell} = single_event!(events, Events.CastSpell)
    single_event!(events, Events.SpendMana)
    refute Enum.any?(events, &is_struct(&1, Events.TriggerQueued))

    assert ManaPool.total(stack.players.a.mana_pool) ==
             ManaPool.total(s.players.a.mana_pool) - generic - green

    stack
  end

  defp enter(stack, lines) do
    assert [spell] = stack.zones.stack
    {out, events} = pass(stack)

    assert %{object_id: ^spell, new_object_id: source} =
             single_event!(events, Events.ResolveSpell)

    assert source != spell
    assert out.zones.battlefield == [source]
    fired = for %Events.TriggerQueued{source_object_id: id, line: n} <- events, do: {id, n}
    assert Enum.sort(fired) == Enum.map(lines, &{source, &1})
    refute Enum.any?(events, &is_struct(&1, Events.CreateToken))
    if lines == [], do: assert(out.zones.stack == [])
    out
  end

  defp copies(s, n, name \\ "Relay Scout", pt \\ {2, 4}) do
    assert [ability | rest] = s.zones.stack
    {out, events} = pass(s)
    assert %{object_id: ^ability, fizzled?: false} = single_event!(events, Events.ResolveAbility)
    refute Enum.any?(events, &is_struct(&1, Events.CastSpell))
    refute Enum.any?(events, &is_struct(&1, Events.TriggerQueued))
    assert out.zones.stack == rest
    new = out.zones.battlefield -- s.zones.battlefield
    assert length(new) == n
    assert n == Enum.sum(for %Events.CreateToken{controller_id: :a, amount: k} <- events, do: k)

    for id <- new do
      assert %{kind: :token, owner_id: :a, controller_id: :a, tapped?: false} = out.objects[id]
      chars = Characteristics.get!(out, id)
      assert chars.name == name
      assert {chars.power, chars.toughness} == pt
    end

    out
  end

  test "wrong seat, malformed counts and cancellation of saved announcements leave payment untouched",
       c do
    s = start(c.both)
    ask = cast(s)
    view = Projection.for_player(ask, :a)
    assert :ok == PlainDataCheck.check_projection(view, :a)
    assert %{kind: :choose_squad} = view.pending_prompt
    assert {:error, _} = checked_action(ask, :b, {:respond, 1})

    for answer <- [-1, 0.5, true, nil, "2", %{}, [2]] do
      assert {:error, _} = checked_action(ask, :a, {:respond, answer})
    end

    second = count(ask, 2)
    payment = count(second, 2)

    for stage <- [ask, second, payment] do
      assert {:ok, saved} = GameState.from_binary(GameState.to_binary(stage))
      {rolled, evs} = reply(saved, :cancel)
      assert rolled == s
      single_event!(evs, Events.ActionCancelled)
    end

    assert {:error, _} = checked_action(payment, :a, {:respond, %{pay: %{C: 8, G: 1}}})
    assert {:error, _} = checked_action(payment, :a, {:respond, %{pay: %{C: 6, G: 2}}})
    pay(payment, 7, 2)
  end

  test "zero, one and multiple payments scale the printed three-mana cost and create the exact number" do
    s = start(entry("Roadkill Rodney"))

    for n <- [0, 1, 2, 5] do
      done = s |> cast() |> count(n) |> pay(2 + 3 * n) |> enter(if(n > 0, do: [1], else: []))
      if n > 0, do: copies(done, n, "Roadkill Rodney", {2, 1})
    end
  end

  test "two independently priced instances preserve counts in either resolution order", c do
    for first <- 0..2, second <- 0..2 do
      costs = %{1 => first, 2 => second}
      lines = for n <- [1, 2], costs[n] > 0, do: n

      entered =
        start(c.both)
        |> cast()
        |> count(first)
        |> count(second)
        |> pay(1 + 2 * first + second, second)
        |> enter(lines)

      check_orders(entered, lines, costs)
    end
  end

  defp check_orders(_, [], _), do: :ok
  defp check_orders(s, [line], costs), do: copies(s, costs[line])

  defp check_orders(s, [1, 2], costs) do
    assert %{kind: :order_triggers, options: %{triggers: triggers}} = s.pending_prompt
    ids = Map.new(triggers, &{&1.line, &1.id})
    assert Enum.sort(Map.keys(ids)) == [1, 2]

    for [first, last] <- [[1, 2], [2, 1]] do
      s |> next([ids[last], ids[first]]) |> copies(costs[first]) |> copies(costs[last])
    end
  end

  test "even identical costs have distinct triggers", c do
    s = start(c.same) |> cast() |> count(2) |> count(1) |> pay(7) |> enter([1, 2])
    check_orders(s, [1, 2], %{1 => 2, 2 => 1})
  end

  test "both players can tell which identical Squad trigger would make more copies", c do
    for {first, last} <- [{2, 1}, {1, 2}] do
      stack = start(c.same) |> cast() |> count(first) |> count(last) |> pay(7)
      entered = enter(stack, [1, 2])
      view = Projection.for_player(entered, :a)
      assert %{kind: :order_triggers, options: %{triggers: triggers}} = view.pending_prompt
      counts = %{1 => first, 2 => last}
      payments = Map.new(triggers, &{&1.ability_id, counts[&1.line]})
      assert map_size(payments) == 2
      ids = Enum.map(triggers, & &1.id)
      ordered = next(entered, ids)

      expected = for {id, n} <- Enum.sort(payments), do: %{ability_id: id, count: n}

      for pid <- [:a, :b] do
        spell = Projection.for_player(stack, pid)
        assert :ok == PlainDataCheck.check_projection(spell, pid)
        assert [%{stack_info: %{entry_copy_payments: ^expected}}] = spell.stack

        projected = Projection.for_player(ordered, pid)
        assert :ok == PlainDataCheck.check_projection(projected, pid)
        assert [_, _] = projected.stack

        for %{stack_info: info} <- projected.stack do
          assert %{ability_id: id, squad_count: n} = info
          assert payments[id] == n
        end
      end

      for choice <- triggers do
        assert %{line: line, squad_count: n} = choice
        assert counts[line] == n
      end
    end
  end

  defp respond_to(s, id) do
    {priority, _} = act(s, :a, :pass_priority)
    assert [answer] = s.zones[{:hand, :b}]
    {choose, _} = act(priority, :b, {:cast_spell, answer})
    assert %{kind: :choose_targets} = choose.pending_prompt
    {out, _} = choose |> next([{:object, id}]) |> pass()
    out
  end

  defp twice(c, response), do: start(c.one, response) |> cast() |> count(2) |> pay(5)

  test "countering the spell or the entry trigger never refunds Squad", c do
    cast = twice(c, "Counterspell")
    assert [spell] = cast.zones.stack
    countered = respond_to(cast, spell)
    assert countered.zones.battlefield == []
    assert countered.zones.stack == []
    assert ManaPool.total(countered.players.a.mana_pool) == 19

    entered = twice(c, "Stifle") |> enter([1])
    assert [trigger] = entered.zones.stack
    stopped = respond_to(entered, trigger)
    assert stopped.zones.battlefield == entered.zones.battlefield
    assert stopped.zones.stack == []
    assert ManaPool.total(stopped.players.a.mana_pool) == 19
  end

  test "last known information supplies the departed source, and its next cast inherits no payments",
       c do
    entered = twice(c, "Unsummon") |> enter([1])
    [source] = entered.zones.battlefield
    bounced = respond_to(entered, source)
    assert bounced.zones.battlefield == []
    done = copies(bounced, 2)
    recast = done |> cast() |> count(0) |> pay(1)
    {out, evs} = pass(recast)
    refute Enum.any?(evs, &is_struct(&1, Events.TriggerQueued))
    assert out.zones.stack == []
    assert length(out.zones.battlefield) == 3
  end

  test "a temporary pump in response is not copiable", c do
    entered = twice(c, "Giant Growth") |> enter([1])
    [source] = entered.zones.battlefield
    pumped = respond_to(entered, source)
    assert %{power: 5, toughness: 7} = Characteristics.get!(pumped, source)
    copies(pumped, 2)
  end
end
