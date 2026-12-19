defmodule Preme.VintageTokenKeywordsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, ManaPool, PaymentPlanner, Templates}

  @afterlife [
    {"Imperious Oligarch", 1},
    {"Knight of Sorrows", 1},
    {"Orzhov Enforcer", 1},
    {"Syndicate Messenger", 1},
    {"Debtors' Transport", 2},
    {"Ministrant of Obligation", 2},
    {"Orzhov Racketeers", 2},
    {"Seraph of the Scales", 2},
    {"Knight of the Last Breath", 3}
  ]
  @fabricate [
    {"Accomplished Automaton", 1},
    {"Ambitious Aetherborn", 1},
    {"Glint-Sleeve Artisan", 1},
    {"Highspire Artisan", 1},
    {"Iron League Steed", 1},
    {"Maulfist Squad", 1},
    {"Peema Outrider", 1},
    {"Propeller Pioneer", 1},
    {"Angel of Invention", 2},
    {"Elegant Edgecrafters", 2},
    {"Visionary Augmenter", 2},
    {"Weaponcraft Enthusiast", 2}
  ]

  for {name, n} <- @afterlife do
    test "#{name} produces exactly #{n} flying Spirits for the other player" do
      s = game(["Murder"], [], [unquote(name)])
      [id] = s.zones.battlefield
      {stacked, _} = cast(s, id)
      assert stacked.zones.battlefield == []
      assert [_] = stacked.zones[{:graveyard, :b}]
      assert [_] = stacked.zones.stack
      {out, events} = resolve(stacked)
      assert_tokens(out, events, :b, "Spirit", unquote(n))
      assert out.zones.stack == []
    end
  end

  for {name, n} <- @fabricate do
    test "#{name} chooses #{n} counters or #{n} Servos only at resolution" do
      n = unquote(n)
      {stacked, _} = game([unquote(name)], [], []) |> cast()
      assert [id] = stacked.zones.battlefield
      assert stacked.objects[id].counters == %{}
      assert [_] = stacked.zones.stack
      {ready, _} = resolve(stacked)

      assert %{
               kind: :pay_optional_cost,
               player_id: :a,
               allow_mana_abilities?: false,
               options: %{cost: [{:add_counters, :self, "+1/+1", ^n}], non_mana_payable?: true}
             } = ready.pending_prompt

      assert {:error, _} = checked_action(ready, :b, {:respond, true})
      {paid, events} = act(ready, {:respond, true})
      assert paid.zones.battlefield == [id]
      assert paid.objects[id].counters == %{"+1/+1" => n}
      assert %{object_id: ^id, amount: ^n} = single_event!(events, Events.AddCounter)
      {declined, events} = act(ready, {:respond, false})
      assert declined.objects[id].counters == %{}
      assert_tokens(declined, events, :a, "Servo", n)

      for token <- declined.zones.battlefield -- [id] do
        size = if unquote(name) == "Angel of Invention", do: 2, else: 1
        c = Characteristics.get!(declined, token)
        assert {c.power, c.toughness} == {size, size}
      end
    end
  end

  test "the counter branch is unavailable when the original creature leaves" do
    {stacked, _} = game(["Visionary Augmenter", "Unsummon"], ["Bear Cub"], []) |> cast()
    [_, id] = stacked.zones.battlefield
    {returned, _} = cast(stacked, id)
    {ready, _} = resolve(returned)
    assert %{options: %{non_mana_payable?: false}} = ready.pending_prompt
    assert {:error, _} = checked_action(ready, :a, {:respond, true})
    {out, events} = act(ready, {:respond, false})
    assert_tokens(out, events, :a, "Servo", 2)
    assert [new] = out.zones[{:hand, :a}]
    assert new != id and out.objects[new].counters == %{}
  end

  property "the last controller receives Spirits only for actual deaths" do
    check all(
            {name, n} <- member_of(@afterlife),
            stolen <- boolean(),
            spell <- member_of(["Murder", "Unsummon", "Final Reward"]),
            rest <- boolean(),
            max_runs: 36
          ) do
      hand = if stolen, do: ["Act of Treason", spell], else: [spell]
      s = game(hand, if(rest, do: ["Rest in Peace"], else: []), [name])
      id = List.last(s.zones.battlefield)
      {s, _} = if stolen, do: cast(s, id), else: {s, []}
      {out, _} = cast(s, id)

      if spell == "Murder" and not rest do
        assert [_] = out.zones.stack
        {done, events} = resolve(out)
        assert_tokens(done, events, if(stolen, do: :a, else: :b), "Spirit", n)
      else
        assert out.zones.stack == []
        refute Enum.any?(out.objects, fn {_, o} -> o.kind == :token end)
      end
    end
  end

  test "accept only complete keywords with positive printed numbers" do
    lib = Templates.load!()
    info = %{name: "Test", types: [:creature]}

    for {name, kw} <- [{"Fabricate", :fabricate}, {"Afterlife", :afterlife}] do
      assert {:ok, [%{kind: :keyword, keywords: [{^kw, 3}]}]} =
               Templates.compile(name <> " 3", info, lib)

      for text <- [
            name <> " 0",
            name <> " X",
            name <> " 2 extra",
            "Creatures you control have " <> name <> " 1."
          ] do
        assert {:unsupported, _} = Templates.compile(text, info, lib)
      end
    end
  end

  defp assert_tokens(s, events, pid, subtype, n) do
    tokens = for {_, o} <- s.objects, o.kind == :token, do: o
    assert length(tokens) == n
    assert Enum.count(events, &is_struct(&1, Events.CreateToken)) == n

    for o <- tokens do
      assert {o.owner_id, o.controller_id, o.zone, o.tapped?} == {pid, pid, :battlefield, false}
      assert o.base.name == subtype <> " Token"
      assert o.base.subtypes == [subtype]
      assert {o.base.power, o.base.toughness} == {1, 1}
      c = Characteristics.get!(s, o.object_id)

      if subtype == "Spirit" do
        assert Enum.sort(o.base.colors) == [:black, :white]
        assert o.base.types == [:creature]
        assert :flying in c.keywords
      else
        assert o.base.colors == []
        assert Enum.sort(o.base.types) == [:artifact, :creature]
        refute :flying in c.keywords
      end
    end
  end

  defp game(hand, own, opposing) do
    assert {:ok, state, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               active_player_id: :a,
               step: :precombat_main,
               players: %{
                 a: %{hand: Enum.map(hand, &entry/1), battlefield: Enum.map(own, &entry/1)},
                 b: %{battlefield: Enum.map(opposing, &entry/1)}
               }
             })

    pool = Enum.reduce([:W, :U, :B, :R, :G, :C], ManaPool.new(), &ManaPool.add(&2, &1, 8))
    put_in(state.players.a.mana_pool, pool)
  end

  defp cast(s, id \\ nil) do
    {select, _} = act(s, {:cast_spell, hd(s.zones[{:hand, :a}])})
    {pay, _} = if id, do: act(select, {:respond, [{:object, id}]}), else: {select, []}
    assert %{kind: :pay_mana} = pay.pending_prompt
    {stacked, _} = unpack(PaymentPlanner.auto_pay(pay, :a, []))
    resolve(stacked)
  end

  defp resolve(s) do
    {passed, _} = act(s, :pass_priority)
    act(passed, :pass_priority)
  end

  defp act(s, action) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id
    unpack(checked_action(s, pid, action))
  end

  defp unpack({:ok, s, events}), do: {s, events}
  defp unpack({:awaiting_input, _, _, s, events}), do: {s, events}
  defp unpack(other), do: flunk(inspect(other, limit: 6))
end
