defmodule Preme.VintageConvergeReviewTest do
  use ExUnit.Case, async: true

  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  alias Preme.{CardLoader, Characteristics, Engine, Events, GameState, ManaPool, Templates}

  @colors [:W, :U, :B, :R, :G]
  @types [:C | @colors]
  @all %{W: 1, U: 1, B: 1, R: 1, G: 1}

  setup_all do
    %{lib: Templates.load!()}
  end

  defp scout(c, text) do
    raw = %{
      "name" => "Mirror Scout",
      "oracle_id" => "converge-" <> text,
      "type_line" => "Creature — Scout",
      "layout" => "normal",
      "mana_cost" => "{G}",
      "colors" => ["G"],
      "power" => "1",
      "toughness" => "1",
      "oracle_text" =>
        text <>
          "\n#{Preme.TestText.line!(:converge_entry)}"
    }

    card = CardLoader.parse_card(raw, c.lib)
    assert card.supported?, inspect(card.unsupported_reason)
    %{card_def: card}
  end

  defp start(spell, opts \\ []) do
    players = %{
      a: %{
        hand: [spell | Keyword.get(opts, :also, [])],
        battlefield: Keyword.get(opts, :field, [])
      },
      b: %{battlefield: Keyword.get(opts, :against, [])}
    }

    assert {:ok, s, _} =
             Engine.from_setup(%{step: :precombat_main, turn_order: [:a, :b], players: players})

    pool = Enum.reduce(@types, ManaPool.new(), &ManaPool.add(&2, &1, 5))
    put_in(s.players.a.mana_pool, Keyword.get(opts, :pool, pool))
  end

  defp cast(s, mode \\ :normal) do
    assert [id | _] = s.zones[{:hand, :a}]
    action = {:cast_spell, id, %{using: mode}}
    assert action in Engine.legal_actions(s, :a)
    act(s, action)
  end

  defp pay(s, allocation) do
    assert %{kind: :pay_mana, player_id: :a, id: prompt} = s.pending_prompt
    assert {:ok, out, events} = checked_action(s, :a, {:respond, prompt, %{pay: allocation}})
    assert [spell] = out.zones.stack
    assert %{object_id: ^spell} = single_event!(events, Events.CastSpell)
    assert %{spent_on: ^spell} = single_event!(events, Events.SpendMana)

    assert ManaPool.total(s.players.a.mana_pool) - ManaPool.total(out.players.a.mana_pool) ==
             Enum.sum(Map.values(allocation))

    out
  end

  # CR 614.12. One entry already bearing the counters, before priority or triggers.
  defp enter(stack, n) do
    assert [spell | _] = stack.zones.stack
    mid = act(stack, :pass_priority)
    assert {:ok, s, events} = checked_action(mid, mid.priority_player_id, :pass_priority)
    assert [id] = s.zones.battlefield -- stack.zones.battlefield

    assert %{object_id: ^spell, new_object_id: ^id, enters_with_counters: placed} =
             single_event!(events, Events.MoveZone)

    counters = if n == 0, do: %{}, else: %{"+1/+1" => n}
    assert placed == counters
    assert s.objects[id].counters == counters
    refute Enum.any?(events, &is_struct(&1, Events.AddCounter))
    {s, id}
  end

  # Enumerate each multiset once. Every pool has surplus of every type.
  defp payments([], 0), do: [%{}]
  defp payments([], _), do: []

  defp payments([type | rest], n) do
    for i <- 0..n, sub <- payments(rest, n - i) do
      if i == 0, do: sub, else: Map.put(sub, type, i)
    end
  end

  for {name, size, total, legal} <- [
        {"Crystalline Crawler", 4, 126, 126},
        {"Tajuru Stalwart", 3, 56, 21}
      ] do
    test "all #{total} allocations for #{name} check legality and colors separately" do
      name = unquote(name)
      choices = payments(@types, unquote(size))
      assert length(Enum.uniq(choices)) == unquote(total)
      ready = entry(name) |> start() |> cast()
      assert %{kind: :pay_mana} = ready.pending_prompt

      {yes, no} =
        Enum.split_with(choices, &(name == "Crystalline Crawler" or Map.has_key?(&1, :G)))

      assert length(yes) == unquote(legal)

      for p <- no do
        assert {:error, _} = checked_action(ready, :a, {:respond, %{pay: p}})
      end

      for p <- yes do
        expected = Enum.count(@colors, &Map.has_key?(p, &1))
        {done, id} = ready |> pay(p) |> enter(expected)
        assert done.zones.stack == []
        assert Characteristics.get!(done, id).toughness == expected + 1
      end
    end
  end

  test "the fifth distinct color still counts when the printed spell is colorless" do
    entry("Rancorous Archaic") |> start() |> cast() |> pay(@all) |> enter(5)
  end

  test "snow and ordinary red are one color" do
    pool =
      ManaPool.new()
      |> ManaPool.add(:R, 1)
      |> ManaPool.add_special(:R, 1, snow_source?: true)
      |> ManaPool.add(:C, 2)

    entry("Crystalline Crawler") |> start(pool: pool) |> cast() |> pay(%{R: 2, C: 2}) |> enter(1)
  end

  test "only the output of a filter pays the spell, and cancel reverses the filter" do
    pool = ManaPool.new() |> ManaPool.add(:R, 1) |> ManaPool.add(:U, 3)
    s = start(entry("Crystalline Crawler"), field: [entry("Shimmering Grotto")], pool: pool)
    [filter] = s.zones.battlefield

    ready =
      s
      |> cast()
      |> act({:activate_mana_ability, filter, {:line, 2}})
      |> reply(%{pay: %{R: 1}})
      |> reply(:U)

    assert reply(ready, :cancel) == s
    assert {:error, _} = checked_action(ready, :b, {:respond, %{pay: %{U: 4}}})
    assert {:error, _} = checked_action(ready, :a, {:respond, %{pay: %{U: 3}}})
    stack = pay(ready, %{U: 4})
    assert {:ok, saved} = GameState.from_binary(GameState.to_binary(stack))
    {done, _} = enter(saved, 1)
    assert done.objects[filter].tapped?
  end

  test "Dash replaces green while Offspring adds red only when paid", c do
    s = start(scout(c, "Dash {W}{U}\nOffspring {R}"))
    offer = cast(s, :dash)
    assert %{kind: :choose_additional_cost} = offer.pending_prompt
    {base, id} = offer |> reply(:decline) |> pay(%{W: 1, U: 1}) |> enter(2)
    assert :haste in Characteristics.get!(base, id).keywords
    assert base.zones.stack == []

    {paid, parent} = offer |> reply(:offspring) |> pay(%{W: 1, U: 1, R: 1}) |> enter(3)
    assert [_] = paid.zones.stack
    done = passes(paid)
    assert [child] = done.zones.battlefield -- [parent]
    assert %{kind: :token, counters: counters} = done.objects[child]
    assert counters == %{}
    assert done.objects[parent].counters == %{"+1/+1" => 3}
  end

  test "the uncast Casualty copy resolves first with no mana spent", c do
    s = start(scout(c, "Casualty 1"), field: [entry("Bear Cub")])
    [bear] = s.zones.battlefield
    stack = s |> cast() |> reply(:casualty) |> reply(%{pay: %{G: 1}}) |> reply([bear]) |> passes()
    assert [copy, original] = stack.zones.stack
    assert stack.objects[copy].kind == :copy
    {first, token} = enter(stack, 0)
    assert first.zones.stack == [original]
    assert first.objects[token].kind == :token
    {done, _} = enter(first, 1)
    assert done.objects[token].counters == %{}
  end

  test "entry adjusts the whole counter batch once for the appropriate controller" do
    for {field, against, n} <- [
          {["Doubling Season"], [], 6},
          {[], ["Vorinclex, Monstrous Raider"], 1}
        ] do
      entry("Crystalline Crawler")
      |> start(field: Enum.map(field, &entry/1), against: Enum.map(against, &entry/1))
      |> cast()
      |> pay(%{B: 2, R: 1, W: 1})
      |> enter(n)
    end
  end

  test "recasting the same card after Unsummon sees only the new payment" do
    s = start(entry("Crystalline Crawler"), also: [entry("Unsummon")])
    {first, id} = s |> cast() |> pay(%{R: 1, W: 1, G: 1, B: 1}) |> enter(4)
    back = first |> cast() |> reply([{:object, id}]) |> pay(%{U: 1}) |> passes()
    assert back.zones.battlefield == []
    {_, next} = back |> cast() |> pay(%{C: 4}) |> enter(0)
    refute id == next
  end
end
