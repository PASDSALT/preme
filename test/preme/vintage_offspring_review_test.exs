defmodule Preme.VintageOffspringReviewTest do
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

  @both %{G: 1, R: 1}
  @base %{G: 1}
  @all %{G: 1, R: 1, U: 1}

  setup_all do
    lib = Templates.load!()

    {:ok,
     single: fixture(lib, "Offspring {R}"),
     twice: fixture(lib, "Offspring {R}\nOffspring {U}"),
     identical: fixture(lib, "Offspring {R}\nOffspring {R}")}
  end

  defp fixture(lib, abilities, power \\ "3", toughness \\ "5") do
    raw = %{
      "name" => "Scout",
      "oracle_id" => "review-" <> abilities,
      "layout" => "normal",
      "type_line" => "Creature — Bird",
      "mana_cost" => "{G}",
      "colors" => ["G"],
      "power" => power,
      "toughness" => toughness,
      "oracle_text" => "Flying\n" <> abilities
    }

    card = CardLoader.parse_card(raw, lib)
    assert card.supported?, inspect(card.unsupported_reason)
    %{card_def: card}
  end

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  defp start(spell, opts \\ []) do
    players = %{
      a: %{
        hand: [spell | Keyword.get(opts, :others, [])],
        battlefield: Keyword.get(opts, :field, [])
      },
      b: %{hand: Keyword.get(opts, :responses, [])}
    }

    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: :precombat_main,
               players: players,
               turn_order: [:a, :b]
             })

    pool =
      Enum.reduce(Keyword.get(opts, :mana, @both), ManaPool.new(), fn {c, n}, p ->
        ManaPool.add(p, c, n)
      end)

    put_in(s.players.a.mana_pool, pool)
  end

  defp act(s, p, action) do
    case checked_action(s, p, action) do
      {:ok, out, evs} -> {out, evs}
      {:awaiting_input, _, _, out, evs} -> {out, evs}
      err -> flunk(inspect({action, err}, limit: 10))
    end
  end

  defp respond(s, value) do
    assert %{id: id, player_id: pid} = s.pending_prompt
    act(s, pid, {:respond, id, value})
  end

  defp answer(s, value), do: elem(respond(s, value), 0)
  defp pass(s), do: act(s, s.priority_player_id, :pass_priority)

  defp round_trip(s) do
    assert is_nil(s.pending_prompt)
    {mid, evs} = pass(s)
    {out, rest} = pass(mid)
    {out, evs ++ rest}
  end

  defp cast(s) do
    [id | _] = s.zones[{:hand, :a}]
    assert {:cast_spell, id, %{using: :normal}} in Engine.legal_actions(s, :a)
    elem(act(s, :a, {:cast_spell, id}), 0)
  end

  defp choose(s, choice) do
    assert %{kind: :choose_additional_cost, player_id: :a, options: %{choices: opts}} =
             s.pending_prompt

    assert Enum.sort(Enum.map(opts, & &1.id)) == [:decline, :offspring]
    answer(s, choice)
  end

  defp paid(s, cost) do
    assert %{kind: :pay_mana} = s.pending_prompt
    {stack, events} = respond(s, %{pay: cost})
    assert [spell] = stack.zones.stack
    assert %{object_id: ^spell} = single_event!(events, Events.CastSpell)
    refute Enum.any?(events, &is_struct(&1, Events.TriggerStacked))
    refute Enum.any?(events, &is_struct(&1, Events.CreateToken))
    stack
  end

  defp enter(s) do
    {entered, events} = round_trip(s)
    assert [trigger] = entered.zones.stack
    assert [src] = entered.zones.battlefield

    assert %{source_object_id: ^src, stack_object_id: ^trigger, line: 2, controller_id: :a} =
             single_event!(events, Events.TriggerStacked)

    refute Enum.any?(events, &is_struct(&1, Events.CreateToken))
    {entered, src, trigger}
  end

  defp child(s) do
    {out, evs} = round_trip(s)

    assert %{object_ids: [id], controller_id: :a, amount: 1} =
             single_event!(evs, Events.CreateToken)

    refute Enum.any?(evs, &is_struct(&1, Events.TriggerStacked))
    refute Enum.any?(evs, &is_struct(&1, Events.CastSpell))
    assert id in out.zones.battlefield

    assert %{owner_id: :a, controller_id: :a, kind: :token, counters: counters, tapped?: false} =
             out.objects[id]

    assert counters == %{}

    assert %{name: "Scout", power: 1, toughness: 1, subtypes: types, keywords: keywords} =
             Characteristics.get!(out, id)

    assert "Bird" in types
    assert :flying in keywords
    {out, id}
  end

  defp main(s), do: s |> cast() |> choose(:offspring) |> paid(@both)

  test "can cancel, save and retry without losing mana or leaving a paid flag", c do
    start = start(c.single)
    offer = cast(start)
    view = Projection.for_player(offer, :a)
    assert :ok = PlainDataCheck.check_projection(view, :a)
    assert %{kind: :choose_additional_cost} = view.pending_prompt
    assert {:error, _} = checked_action(offer, :b, {:respond, :offspring})
    assert {:error, _} = checked_action(offer, :a, {:respond, :squad})
    pay = choose(offer, :offspring)
    assert {:ok, saved} = GameState.from_binary(GameState.to_binary(pay))
    assert {:error, _} = checked_action(saved, :a, {:respond, %{pay: @base}})

    for stage <- [offer, saved] do
      {rolled, evs} = respond(stage, :cancel)
      assert rolled == start
      single_event!(evs, Events.ActionCancelled)
      {declined, _} = rolled |> cast() |> choose(:decline) |> paid(@base) |> round_trip()
      assert declined.zones.stack == []
      assert [_] = declined.zones.battlefield
      assert declined.players.a.mana_pool == ManaPool.add(ManaPool.new(), :R, 1)
    end

    {entered, src, _} = saved |> paid(@both) |> enter()
    {out, token} = child(entered)
    assert token != src
    assert out.zones.stack == []
    assert %{power: 3, toughness: 5} = Characteristics.get!(out, src)
  end

  test "Offspring charges the additional color and preserves the base mana requirement", c do
    s = start(c.single, mana: @all) |> cast() |> choose(:offspring)
    assert %{kind: :pay_mana} = s.pending_prompt

    for cost <- [%{R: 1}, @base, %{G: 1, U: 1}, %{R: 1, U: 1}] do
      assert {:error, _} = checked_action(s, :a, {:respond, %{pay: cost}})
    end

    assert paid(s, @both).players.a.mana_pool == ManaPool.add(ManaPool.new(), :U, 1)
  end

  test "two separate or matching costs support all four choices and both trigger orders", c do
    for {fixture, color} <- [{c.twice, :U}, {c.identical, :R}],
        first <- [:decline, :offspring],
        second <- [:decline, :offspring] do
      picks = [{2, first, :R}, {3, second, color}]
      lines = for {line, :offspring, _} <- picks, do: line
      pool = Map.update(@both, color, 1, &(&1 + 1))

      cost =
        for {_, :offspring, k} <- picks, reduce: @base do
          acc -> Map.update(acc, k, 1, &(&1 + 1))
        end

      spell =
        start(fixture, mana: pool) |> cast() |> choose(first) |> choose(second) |> paid(cost)

      {entered, evs} = round_trip(spell)
      assert [_] = entered.zones.battlefield
      check_lines(entered, evs, lines)
    end
  end

  defp check_lines(entered, evs, []) do
    refute Enum.any?(evs, &is_struct(&1, Events.TriggerStacked))
    assert entered.zones.stack == []
    assert is_nil(entered.pending_prompt)
  end

  defp check_lines(entered, evs, [line]) do
    assert %{line: ^line} = single_event!(evs, Events.TriggerStacked)
    {done, _} = child(entered)
    assert done.zones.stack == []
  end

  defp check_lines(entered, _, [2, 3]) do
    assert %{kind: :order_triggers, options: %{triggers: ts}} = entered.pending_prompt
    assert Enum.sort(Enum.map(ts, & &1.line)) == [2, 3]

    for order <- [ts, Enum.reverse(ts)] do
      both = answer(entered, Enum.map(order, & &1.id))
      assert [_, _] = both.zones.stack
      {mid, one} = child(both)
      assert [_] = mid.zones.stack
      {done, two} = child(mid)
      assert done.zones.stack == []
      assert one != two
      assert length(done.zones.battlefield) == 3
    end
  end

  defp react(s, id) do
    {ready, _} = pass(s)
    [answer] = ready.zones[{:hand, :b}]
    {targets, _} = act(ready, :b, {:cast_spell, answer})
    assert %{kind: :choose_targets} = targets.pending_prompt
    targets |> answer([{:object, id}]) |> round_trip() |> elem(0)
  end

  test "countering the permanent spell prevents both entry and trigger", c do
    top = start(c.single, responses: [free("Counterspell")]) |> main()
    assert [spell] = top.zones.stack
    done = react(top, spell)
    assert done.zones.stack == []
    assert done.zones.battlefield == []
    assert done.players.a.mana_pool == ManaPool.new()
  end

  test "countering the trigger leaves only the parent, with no refund", c do
    {top, src, tr} = start(c.single, responses: [free("Stifle")]) |> main() |> enter()
    done = react(top, tr)
    assert done.zones.stack == []
    assert done.zones.battlefield == [src]
    assert done.players.a.mana_pool == ManaPool.new()
  end

  test "the trigger copies last known values after bounce and a fresh cast can decline", c do
    pool = %{G: 2, R: 2}

    {top, src, _} =
      start(c.single, responses: [free("Unsummon")], mana: pool) |> main() |> enter()

    bounced = react(top, src)
    assert bounced.zones.battlefield == []
    {left, id} = child(bounced)
    assert left.zones.battlefield == [id]
    {out, _} = left |> cast() |> choose(:decline) |> paid(@base) |> round_trip()
    assert out.zones.stack == []
    assert [other] = out.zones.battlefield -- [id]
    assert other != src
    assert %{power: 3, toughness: 5} = Characteristics.get!(out, other)
  end

  test "temporary ability loss on the parent does not erase the triggered copy or copied flying",
       c do
    {top, src, _} = start(c.single, responses: [free("Turn to Frog")]) |> main() |> enter()
    frog = react(top, src)
    refute :flying in Characteristics.get!(frog, src).keywords
    {done, _} = child(frog)
    assert done.zones.stack == []
  end

  test "the one-one exception is copiable and the extra copy does not inherit payment", c do
    {top, _, _} = start(c.single, others: [free("Quasiduplicate")]) |> main() |> enter()
    {first, id} = child(top)
    copy = first |> cast() |> answer([{:object, id}])
    {done, other} = child(copy)
    assert id != other
    assert done.zones.stack == []
  end

  test "the 1/1 exception omits a copied ability defining power and toughness" do
    cda =
      "Offspring {R}\nScout's power and toughness are each equal to the number of lands you control."

    spell = fixture(Templates.load!(), cda, "*", "*")

    {entered, _} =
      start(spell, field: List.duplicate(entry("Forest"), 3)) |> main() |> round_trip()

    assert [_] = entered.zones.stack
    [src] = Enum.filter(entered.zones.battlefield, &(entered.objects[&1].base.name == "Scout"))
    assert %{power: 3, toughness: 3} = Characteristics.get!(entered, src)
    {done, _} = child(entered)
    assert done.zones.stack == []
  end
end
