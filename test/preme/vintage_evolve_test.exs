defmodule Preme.VintageEvolveTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, ManaPool, PaymentPlanner}

  @sources [
    "Adaptive Snapjaw",
    "Battering Krasis",
    "Clinging Anemones",
    "Cloudfin Raptor",
    "Crocanura",
    "Darwin, Adaptive Mutant",
    "Elusive Krasis",
    "Experiment One",
    "Gluttonous Slug",
    "Scurry Oak",
    "Shambleshark"
  ]

  for name <- @sources do
    test "#{name} gets one counter after a 6/6 enters and its Evolve trigger resolves" do
      s = game([unquote(name)], ["Colossal Dreadmaw"])
      [id] = s.zones.battlefield
      before = Characteristics.get!(s, id)
      {stacked, entry_events} = cast(s)
      assert [trigger] = stacked.zones.stack
      assert stacked.objects[trigger].stack_data.source_object_id == id
      assert stacked.objects[id].counters == %{}
      assert %{source_object_id: ^id} = single_event!(entry_events, Events.TriggerStacked)
      [entrant] = stacked.zones.battlefield -- [id]
      {out, events} = resolve(stacked)

      assert %{amount: 1, object_id: ^id, kind: "+1/+1", by_player_id: :a} =
               single_event!(events, Events.AddCounter)

      assert out.objects[id].counters == %{"+1/+1" => 1}
      assert out.objects[entrant].counters == %{}
      after_growth = Characteristics.get!(out, id)

      assert {after_growth.power, after_growth.toughness} ==
               {before.power + 1, before.toughness + 1}

      if unquote(name) == "Scurry Oak" do
        assert [_] = out.zones.stack
        {optional, _} = resolve(out)
        assert %{kind: :confirm_may} = optional.pending_prompt
        {yes, _} = act(optional, {:respond, true})
        {no, _} = act(optional, {:respond, false})
        assert [token] = yes.zones.battlefield -- no.zones.battlefield
        assert yes.objects[token].base.name == "Squirrel Token"
        assert yes.zones.stack == []
      else
        assert out.zones.stack == []
      end
    end
  end

  test "Tyranid Prime grants another instance to a Raptor, without granting itself a second instance" do
    s = game(["Tyranid Prime", "Cloudfin Raptor"], ["Topan Freeblade"])
    [prime, bird] = s.zones.battlefield
    {order, _} = cast(s)
    assert %{kind: :order_triggers, options: %{triggers: triggers}} = order.pending_prompt
    assert length(triggers) == 3

    for sequence <- [triggers, Enum.reverse(triggers)] do
      {stack, _} = act(order, {:respond, Enum.map(sequence, & &1.id)})
      assert length(stack.zones.stack) == 3
      out = resolve_all(stack, 3)
      assert out.objects[prime].counters == %{"+1/+1" => 1}
      assert out.objects[bird].counters == %{"+1/+1" => 2}
      [freeblade] = out.zones.battlefield -- [prime, bird]
      refute out.objects[freeblade].meta.renowned?
      assert out.objects[freeblade].counters == %{}
    end
  end

  test "Propagator Drone grants only to our tokens and counters do not confer renown" do
    s =
      game(["Propagator Drone", "Topan Freeblade"], ["Raise the Alarm", "Hill Giant"], [
        "Bear Cub"
      ])

    [drone, knight, bear] = s.zones.battlefield
    {tokens, _} = cast(s)
    assert tokens.zones.stack == []
    assert [a, b] = tokens.zones.battlefield -- [drone, knight, bear]
    {order, _} = cast(tokens)
    assert %{kind: :order_triggers, options: %{triggers: triggers}} = order.pending_prompt
    assert length(triggers) == 2
    {stack, _} = act(order, {:respond, Enum.map(triggers, & &1.id)})
    out = resolve_all(stack, 2)
    for id <- [a, b], do: assert(out.objects[id].counters == %{"+1/+1" => 1})
    for id <- [drone, knight, bear], do: assert(out.objects[id].counters == %{})
    refute out.objects[knight].meta.renowned?
  end

  test "a granted Evolve counter and Renown stack on the same attacker" do
    s = game(["Tyranid Prime", "Topan Freeblade"], ["Hill Giant"])
    [prime, knight] = s.zones.battlefield
    {order, _} = cast(s)
    assert %{kind: :order_triggers, options: %{triggers: triggers}} = order.pending_prompt
    {stack, _} = act(order, {:respond, Enum.map(triggers, & &1.id)})
    grown = resolve_all(stack, 2)
    assert grown.objects[knight].counters == %{"+1/+1" => 1}
    refute grown.objects[knight].meta.renowned?
    {combat, _} = resolve(grown)
    {attack, _} = resolve(combat)
    assert %{kind: :declare_attackers} = attack.pending_prompt
    {attacking, _} = act(attack, {:respond, %{knight => {:player, :b}}})
    {blocks, _} = resolve(attacking)
    assert %{kind: :declare_blockers} = blocks.pending_prompt
    {open, _} = act(blocks, {:respond, %{}})
    {hit, _} = resolve(open)
    assert hit.players.b.life == 17
    assert [_] = hit.zones.stack
    {renowned, _} = resolve(hit)
    assert renowned.objects[knight].meta.renowned?
    assert renowned.objects[knight].counters == %{"+1/+1" => 2}
    refute renowned.objects[prime].meta.renowned?
  end

  defp game(own, hand, opposing \\ []) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :precombat_main,
               players: %{
                 a: %{battlefield: Enum.map(own, &entry/1), hand: Enum.map(hand, &entry/1)},
                 b: %{battlefield: Enum.map(opposing, &entry/1)}
               }
             })

    pool = Enum.reduce([:W, :G, :R], ManaPool.new(), &ManaPool.add(&2, &1, 8))
    put_in(s.players.a.mana_pool, pool)
  end

  defp cast(s) do
    [id | _] = s.zones[{:hand, :a}]
    {pay, _} = act(s, {:cast_spell, id})
    assert %{kind: :pay_mana} = pay.pending_prompt
    assert {:ok, stack, _} = PaymentPlanner.auto_pay(pay, :a, [])
    resolve(stack)
  end

  defp resolve_all(s, n) do
    out = Enum.reduce(1..n, s, fn _, s -> elem(resolve(s), 0) end)
    assert out.zones.stack == []
    out
  end

  defp resolve(s) do
    {passed, _} = act(s, :pass_priority)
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
