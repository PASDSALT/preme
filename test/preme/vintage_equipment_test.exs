defmodule Preme.VintageEquipmentTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, ManaPool, PaymentPlanner, RulesText}

  # Expected stats after attachment on an otherwise empty battlefield.
  @germs [
    {"Skinwing", 2, 2, [:flying]},
    {"Colossal Dreadmask", 6, 6, [:trample]},
    {"Batterbone", 1, 1, [:vigilance, :lifelink]},
    {"Strandwalker", 2, 4, [:reach]},
    {"Bitterthorn, Nissa's Animus", 1, 1, []},
    {"Flayer Husk", 1, 1, []},
    {"Mortarpod", 0, 1, []},
    {"Sickleslicer", 2, 2, []},
    {"Necropouncer", 3, 1, [:haste]},
    {"Mandibular Kite", 1, 1, [:flying]},
    {"Drossclaw", 1, 1, []},
    {"Batterskull", 4, 4, [:vigilance, :lifelink]}
  ]
  @rebels [
    {"Mirran Bardiche", 4, 3, [:vigilance]},
    {"Sylvok Battle-Chair", 6, 6, [:trample]},
    {"Goldwarden's Helm", 2, 3, []},
    {"Dragonwing Glider", 4, 4, [:flying, :haste]},
    {"Vulshok Splitter", 4, 2, []},
    {"Barbed Batterfist", 3, 1, []},
    {"Kemba's Banner", 3, 3, []},
    {"Hexgold Halberd", 2, 2, [:first_strike, :trample]}
  ]

  for {cards, kw, text, types, color, size} <- [
        {@germs, :living_weapon, "Living weapon", ["Phyrexian", "Germ"], :black, 0},
        {@rebels, :for_mirrodin, "For Mirrodin!", ["Rebel"], :red, 2}
      ],
      {name, power, toughness, grants} <- cards do
    test "#{name} creates its own token before attachment" do
      {stack, gear} = enter(game([unquote(name)]))
      assert [gear] == stack.zones.battlefield
      assert is_nil(stack.objects[gear].attached_to)
      assert unquote(kw) in Characteristics.get!(stack, gear).keywords
      assert RulesText.format_keywords([unquote(kw)]) == unquote(text)
      {done, events} = resolve(stack)

      assert %Events.CreateToken{
               amount: 1,
               object_ids: [host],
               controller_id: :a,
               attached_to: nil
             } = single_event!(events, Events.CreateToken)

      assert %{object_id: ^gear, target_id: ^host} = single_event!(events, Events.AttachPermanent)

      assert Enum.filter(
               Enum.map(events, & &1.__struct__),
               &(&1 in [Events.AttachPermanent, Events.CreateToken])
             ) ==
               [Events.CreateToken, Events.AttachPermanent]

      assert done.objects[gear].attached_to == host

      assert %{kind: :token, controller_id: :a, owner_id: :a, zone: :battlefield, base: base} =
               done.objects[host]

      assert base.types == [:creature]
      assert base.subtypes == unquote(types)
      assert base.colors == [unquote(color)]
      assert {base.power, base.toughness} == {unquote(size), unquote(size)}
      chars = Characteristics.get!(done, host)
      assert {chars.power, chars.toughness} == {unquote(power), unquote(toughness)}
      assert Enum.sort(chars.keywords) == Enum.sort(unquote(grants))
      assert done.zones.stack == []
    end
  end

  for {name, survives} <- [{"Flayer Husk", false}, {"Barbed Batterfist", true}] do
    test "Shatter in response to #{name} still creates the token" do
      {stack, gear} = enter(game([unquote(name), "Shatter"]))
      {gone, _} = cast(stack, gear)
      refute Map.has_key?(gone.objects, gear)
      {done, events} = resolve(gone)
      assert %{object_ids: [id]} = single_event!(events, Events.CreateToken)
      assert %{fizzled?: false} = single_event!(events, Events.ResolveAbility)
      refute Enum.any?(events, &is_struct(&1, Events.AttachPermanent))
      assert id in done.zones.battlefield == unquote(survives)

      assert Enum.any?(
               events,
               &match?(%Events.MoveZone{object_id: ^id, to: {:graveyard, :a}}, &1)
             ) == not unquote(survives)
    end

    test "two copies of #{name} attach to distinct tokens" do
      {s, first} = enter(game([unquote(name), unquote(name)]))
      {one, _} = resolve(s)
      original = one.objects[first].attached_to
      {stack, second} = enter(one)
      {done, events} = resolve(stack)
      assert %{object_ids: [new]} = single_event!(events, Events.CreateToken)
      assert original != new
      assert done.objects[first].attached_to == original
      assert done.objects[second].attached_to == new
    end

    test "Doubling Season gives both choices to the controller of #{name}" do
      {s, gear} = enter(game([unquote(name)], ["Doubling Season", "Bear Cub"]))
      {prompt, events} = resolve(s)
      assert [a, b] = for(%Events.CreateToken{object_ids: [id], amount: 1} <- events, do: id)

      assert %{kind: :choose_objects, player_id: :a, options: %{candidates: ids, min: 1, max: 1}} =
               prompt.pending_prompt

      assert Enum.sort(ids) == Enum.sort([a, b])
      assert is_nil(prompt.objects[gear].attached_to)

      for bad <- [[], [a, b], [hd(s.zones.battlefield)]] do
        assert {:error, _} = checked_action(prompt, :a, {:respond, bad})
      end

      for {selected, other} <- [{a, b}, {b, a}] do
        {out, evs} = act(prompt, {:respond, [selected]})
        assert out.objects[gear].attached_to == selected
        assert %{target_id: ^selected} = single_event!(evs, Events.AttachPermanent)
        assert selected in out.zones.battlefield
        assert other in out.zones.battlefield == unquote(survives)
        assert out.zones.stack == []
      end
    end
  end

  test "Evolve checks the base body at entry before attachment modifies it" do
    {pending, _} = enter(game(["Batterskull", "Barbed Batterfist"], ["Cloudfin Raptor"]))
    [bird | _] = pending.zones.battlefield
    {germ, _} = resolve(pending)
    assert germ.zones.stack == []
    {next, _} = enter(germ)
    {rebel, _} = resolve(next)
    assert [trigger] = rebel.zones.stack
    assert rebel.objects[trigger].stack_data.source_object_id == bird
    {done, _} = resolve(rebel)
    assert done.objects[bird].counters == %{"+1/+1" => 1}
  end

  defp game(hand, field \\ []) do
    assert {:ok, state, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :precombat_main,
               players: %{
                 a: %{battlefield: Enum.map(field, &entry/1), hand: Enum.map(hand, &entry/1)},
                 b: %{}
               }
             })

    pool = Enum.reduce([:W, :R, :G, :B], ManaPool.new(), &ManaPool.add(&2, &1, 10))
    put_in(state.players.a.mana_pool, pool)
  end

  defp enter(state) do
    {stack, events} = cast(state)

    assert %{source_object_id: gear, controller_id: :a} =
             single_event!(events, Events.TriggerStacked)

    assert [id] = stack.zones.stack
    assert stack.objects[id].stack_data.source_object_id == gear
    refute Enum.any?(events, &is_struct(&1, Events.CreateToken))
    {stack, gear}
  end

  defp cast(state, target \\ nil) do
    {pick, _} = act(state, {:cast_spell, hd(state.zones[{:hand, :a}])})
    pay = if target, do: elem(act(pick, {:respond, [{:object, target}]}), 0), else: pick
    assert {:ok, stack, _} = PaymentPlanner.auto_pay(pay, :a, [])
    resolve(stack)
  end

  defp resolve(state) do
    {passed, _} = act(state, :pass_priority)
    act(passed, :pass_priority)
  end

  defp act(s, a) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id

    case checked_action(s, pid, a) do
      {:ok, out, events} -> {out, events}
      {:awaiting_input, _, _, out, events} -> {out, events}
      other -> flunk(inspect(other, limit: 6))
    end
  end
end
