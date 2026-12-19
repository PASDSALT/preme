defmodule Preme.VintageRetraceTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, ManaPool, PaymentPlanner, Projection}
  alias Preme.Oracle.PlainDataCheck

  # Printed cost, target and outcome, independent of the compiler.
  for {name, mana, target, effect} <- [
        {"Call the Skybreaker", 7, nil, {:token, "Elemental Token", 1, 5}},
        {"Cenn's Enlistment", 4, nil, {:token, "Kithkin Soldier Token", 2, 1}},
        {"Flame Jab", 1, :player, :damage},
        {"Monstrify", 4, :creature, :pump},
        {"Oona's Grace", 3, :player, :draw},
        {"Raven's Crime", 1, :player, :discard},
        {"Savage Conception", 5, nil, {:token, "Beast Token", 1, 3}},
        {"Spitting Image", 6, :creature, {:token, "Bear Cub", 1, 2}},
        {"Syphon Life", 3, :player, :drain},
        {"Throes of Chaos", 4, nil, :cascade}
      ] do
    test "#{name} requires a land in addition to #{mana} mana and returns to the graveyard" do
      name = unquote(name)
      effect = unquote(Macro.escape(effect))
      s = game(name)
      [source] = s.zones[{:graveyard, :a}]
      [first, land, creature] = s.zones[{:hand, :a}]
      action = {:cast_spell, source, %{using: :retrace}}
      assert action in Engine.legal_actions(s, :a)
      assert {:error, _} = checked_action(s, :a, {:cast_spell, source, %{using: :normal}})
      pay = s |> act(action) |> hybrid() |> target(unquote(target))
      assert %{kind: :pay_mana} = pay.pending_prompt
      assert reply(pay, :cancel) == s
      choose = pay_mana(pay)

      assert %{
               kind: :pay_cost_objects,
               options: %{cost_kind: :discard, count: 1, candidates: [^first, ^land]}
             } = choose.pending_prompt

      assert reply(choose, :cancel) == s

      for bad <- [[], [creature], [first, land], [source]] do
        assert {:error, _} = checked_action(choose, :a, {:respond, choose.pending_prompt.id, bad})
      end

      assert :ok == PlainDataCheck.check_projection(Projection.for_player(choose, :a), :a)

      assert {:ok, stack, events} =
               checked_action(choose, :a, {:respond, choose.pending_prompt.id, [land]})

      assert is_nil(stack.pending_prompt)
      assert stack.zones[{:hand, :a}] == [first, creature]

      assert ManaPool.total(s.players.a.mana_pool) - ManaPool.total(stack.players.a.mana_pool) ==
               unquote(mana)

      discard = single_event!(events, Events.DiscardCard)
      assert discard.object_id == land
      assert discard.reason == :cost
      assert discard.filtered_cost?
      assert stack.zones[{:graveyard, :a}] == [discard.new_object_id]
      cast = single_event!(events, Events.CastSpell)
      assert cast.entity_id == s.objects[source].entity_id

      assert %{cast_method: :retrace, cast_from_zone: :graveyard, leave_stack_replacement: nil} =
               stack.objects[cast.object_id].stack_data

      out = resolve_effect(stack, effect)
      assert out.zones.stack == []
      assert [returned, discarded] = out.zones[{:graveyard, :a}]
      assert discarded == discard.new_object_id
      assert returned not in [source, cast.object_id]
      assert out.objects[returned].entity_id == cast.entity_id
      assert {:cast_spell, returned, %{using: :retrace}} in Engine.legal_actions(out, :a)
      assert {:error, _} = checked_action(out, :a, action)
    end
  end

  test "a hand cast needs no land and an empty hand cannot pay for the next cast" do
    s = game("Flame Jab", %{hand: [entry("Flame Jab")], graveyard: []})
    [spell] = s.zones[{:hand, :a}]
    assert {:error, _} = checked_action(s, :a, {:cast_spell, spell, %{using: :retrace}})
    out = s |> act({:cast_spell, spell}) |> target(:player) |> pay_mana() |> resolve()
    [jab] = out.zones[{:graveyard, :a}]
    assert out.players.b.life == 19
    refute {:cast_spell, jab, %{using: :retrace}} in Engine.legal_actions(out, :a)
  end

  test "discarding Dakmor Salvage pays for Oona's Grace before that draw can dredge it back" do
    s = game("Oona's Grace", %{hand: [entry("Dakmor Salvage")]})
    [land] = s.zones[{:hand, :a}]
    [spell] = s.zones[{:graveyard, :a}]
    choose = s |> act({:cast_spell, spell}) |> reply([{:player, :a}]) |> pay_mana()
    stack = reply(choose, [land])
    assert [source] = stack.zones[{:graveyard, :a}]
    draw = resolve(stack)
    assert %{options: %{options: [{:dredge, ^source, 2}, :draw]}} = draw.pending_prompt
    order = reply(draw, {:dredge, source, 2})
    assert %{kind: :order_graveyard_cards, options: %{cards: cards}} = order.pending_prompt
    out = reply(order, Enum.reverse(cards))
    assert out.zones[{:library, :a}] == []
    assert [recovered] = out.zones[{:hand, :a}]
    assert out.objects[recovered].entity_id == s.objects[land].entity_id
    assert [again | _] = out.zones[{:graveyard, :a}]
    assert out.objects[again].entity_id == s.objects[spell].entity_id
    assert {:cast_spell, again, %{using: :retrace}} in Engine.legal_actions(out, :a)
  end

  defp resolve_effect(stack, :cascade) do
    assert [_, spell] = stack.zones.stack
    ask = resolve(stack)
    assert %{kind: :choose_cast_from_exile, options: %{cards: [hit]}} = ask.pending_prompt
    assert ask.objects[hit].base.name == "Memnite"
    nested = reply(ask, {:cast, hit})
    assert [free, ^spell] = nested.zones.stack
    assert nested.objects[free].stack_data.cast_method == :without_paying
    assert nested.players.a.mana_pool == stack.players.a.mana_pool
    assert nested.zones[{:hand, :a}] == stack.zones[{:hand, :a}]
    mid = resolve(nested)
    assert mid.zones.stack == [spell]
    assert [%{name: "Memnite"}] = ours(mid)
    resolve(mid)
  end

  defp resolve_effect(stack, :discard) do
    ask = resolve(stack)
    assert %{kind: :discard, player_id: :b} = ask.pending_prompt
    out = reply(ask, ask.zones[{:hand, :b}])
    assert out.zones[{:hand, :b}] == []
    assert [card] = out.zones[{:graveyard, :b}]
    assert out.objects[card].base.name == "Swamp"
    out
  end

  defp resolve_effect(stack, effect) do
    out = resolve(stack)
    check_effect(effect, out)
    out
  end

  defp check_effect({:token, name, n, size}, s) do
    created = ours(s)
    assert length(created) == n

    for c <- created do
      assert {c.name, c.power, c.toughness} == {name, size, size}
      if name == "Elemental Token", do: assert(:flying in c.keywords)
    end
  end

  defp check_effect(:drain, s), do: assert({s.players.a.life, s.players.b.life} == {22, 18})
  defp check_effect(:damage, s), do: assert(s.players.b.life == 19)

  defp check_effect(:pump, s) do
    assert %{power: 6, toughness: 6} = Characteristics.get!(s, hd(s.zones.battlefield))
  end

  defp check_effect(:draw, s) do
    assert length(s.zones[{:hand, :b}]) == 2
    assert s.zones[{:library, :b}] == []
  end

  defp ours(s),
    do:
      for(
        id <- s.zones.battlefield,
        s.objects[id].controller_id == :a,
        do: Characteristics.get!(s, id)
      )

  defp game(name, changes \\ %{}) do
    a = %{
      graveyard: [entry(name)],
      hand: [entry("Forest"), entry("Island"), entry("Bear Cub")],
      library: [entry("Mountain"), entry("Memnite")]
    }

    b = %{battlefield: [entry("Bear Cub")], hand: [entry("Swamp")], library: [entry("Plains")]}

    {:ok, s, _} =
      Engine.from_setup(%{
        step: :precombat_main,
        turn_order: [:a, :b],
        players: %{a: Map.merge(a, changes), b: b}
      })

    pool = Enum.reduce([:W, :U, :R, :G, :B, :C], ManaPool.new(), &ManaPool.add(&2, &1, 10))
    put_in(s.players.a.mana_pool, pool)
  end

  defp target(s, nil), do: s
  defp target(s, :player), do: reply(s, [{:player, :b}])
  defp target(s, :creature), do: reply(s, [{:object, hd(s.zones.battlefield)}])

  defp hybrid(
         %{pending_prompt: %{kind: :choose_hybrid, options: %{alternatives: [first | _]}}} = s
       ),
       do: reply(s, first)

  defp hybrid(s), do: s
  defp pay_mana(s), do: unpack(PaymentPlanner.auto_pay(s, :a, []))
  defp resolve(s), do: s |> act(:pass_priority) |> act(:pass_priority)

  defp reply(s, answer) do
    assert %{id: id} = s.pending_prompt
    act(s, {:respond, id, answer})
  end

  defp act(s, a) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id
    unpack(checked_action(s, pid, a))
  end

  defp unpack({:ok, s, _}), do: s
  defp unpack({:awaiting_input, _, _, s, _}), do: s
  defp unpack(other), do: flunk(inspect(other, limit: 8))
end
