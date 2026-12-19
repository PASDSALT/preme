defmodule Preme.VintageMyriadTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, ManaPool, PaymentPlanner, Projection}

  @printed [
    "Banshee of the Dread Choir",
    "Broodbirth Viper",
    "Caller of the Pack",
    "Conclave Evangelist",
    "Dalek Squadron",
    "Goldlust Triad",
    "Herald of the Host",
    "Polygoyf",
    "Scion of Calamity",
    "Sumala Rumblers",
    "Tabaxi Toucaneers",
    "Tiamat's Fanatics",
    "Warchief Giant",
    "Wyrm's Crossing Patrol"
  ]

  for name <- @printed do
    test "#{name} attacks one opponent and offers a copy against the other" do
      name = unquote(name)
      game = start([entry(name), entry(name)])
      [id, other] = game.zones.battlefield
      {prompt, _} = begin_attack(game, id)

      assert %{kind: :confirm_may, player_id: :a, options: %{opponent_id: :c}} =
               prompt.pending_prompt

      assert Projection.for_player(prompt, :a).pending_prompt.options.opponent_id == :c
      assert {:error, _} = checked_action(prompt, :b, {:respond, true})
      assert {:error, _} = checked_action(prompt, :a, {:respond, :yes})
      {skip, events} = answer(prompt, false)
      assert skip.zones.battlefield == [id, other]
      assert skip.delayed_triggers == []
      refute Enum.any?(events, &is_struct(&1, Events.CreateToken))
      {out, copy} = accept(prompt, id, name)
      assert out.combat.attackers == %{id => {:player, :b}, copy => {:player, :c}}
      assert out.objects[copy].base.mana_cost == out.objects[id].base.mana_cost
      assert :myriad in Characteristics.get!(out, copy).keywords
      refute out.objects[other].tapped?
      assert out.objects[id].tapped? == (name != "Herald of the Host")

      assert [%{tracked_object_ids: [^copy], event: {:step_begins, :end_of_combat}}] =
               out.delayed_triggers
    end
  end

  for {source, host} <- [
        {"Legion Loyalty", "Bear Cub"},
        {"Blade of Selves", "Bear Cub"},
        {"Cybermen Squadron", "Darksteel Myr"}
      ] do
    test "#{source} grants the attacker Myriad" do
      giver = unquote(source)
      host = unquote(host)

      artifact =
        if giver == "Blade of Selves",
          do: Map.put(entry(giver), :attached_to_label, "host"),
          else: entry(giver)

      s = start([Map.put(entry(host), :label, "host"), artifact, entry("Bear Cub")])
      [id, _, neighbor] = s.zones.battlefield
      assert :myriad in Characteristics.get!(s, neighbor).keywords == (giver == "Legion Loyalty")
      {prompt, _} = begin_attack(s, id)
      {done, copy} = accept(prompt, id, host)
      assert :myriad in Characteristics.get!(done, copy).keywords == (giver != "Blade of Selves")
    end
  end

  for name <- ["Duke Ulder Ravengard", "Mass of Mysteries"] do
    test "#{name} grants Myriad until end of turn without changing copiable values" do
      s =
        start([entry("Fire Elemental"), entry(unquote(name)), entry("Bear Cub")], :precombat_main)

      [id, _, _] = s.zones.battlefield
      {target, _} = passes(s)
      assert %{kind: :choose_targets, options: %{legal_targets: legal}} = target.pending_prompt
      assert {:object, id} in legal
      {stack, _} = answer(target, [{:object, id}])
      {ready, _} = passes(stack)
      assert :myriad in Characteristics.get!(ready, id).keywords
      {prompt, _} = begin_attack(ready, id)
      {done, copy} = accept(prompt, id, "Fire Elemental")
      refute :myriad in Characteristics.get!(done, copy).keywords
    end
  end

  test "Firbolg Flutist borrows a creature and grants Myriad and haste only to the original" do
    s = start([], :precombat_main, [entry("Bear Cub")], [entry("Firbolg Flutist")])
    [id] = s.zones.battlefield
    s = put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), :R, 6))
    {pay, _} = act(s, {:cast_spell, hd(s.zones[{:hand, :a}])})
    assert {:ok, cast, _} = PaymentPlanner.auto_pay(pay, :a, [])
    {choose, _} = passes(cast)
    {stack, _} = answer(choose, [{:object, id}])
    {changed, _} = passes(stack)
    assert Characteristics.get!(changed, id).controller_id == :a
    {combat, _} = passes(changed)
    {prompt, _} = begin_attack(combat, id)
    {out, copy} = accept(prompt, id, "Bear Cub")
    assert out.objects[id].owner_id == :b
    assert out.objects[copy].owner_id == :a
    assert Characteristics.get!(out, copy).keywords == MapSet.new()
  end

  test "Scurry of Squirrels has two printed instances with separate batches and cleanup" do
    s = start([entry("Scurry of Squirrels")])
    [id] = s.zones.battlefield
    {ready, _} = passes(s)
    {order, _} = answer(ready, %{id => {:player, :b}})
    assert %{kind: :order_triggers, options: %{triggers: [one, two]}} = order.pending_prompt

    for ids <- [[one.id, two.id], [two.id, one.id]] do
      {stack, _} = answer(order, ids)
      {first, _} = passes(stack)
      {remaining, _} = answer(first, true)
      {second, _} = passes(remaining)
      {out, _} = answer(second, true)
      [_squirrel, x, y] = out.zones.battlefield
      assert Enum.sort(Enum.map(out.delayed_triggers, & &1.tracked_object_ids)) == [[x], [y]]
      assert out.combat.attackers[x] == {:player, :c}
      assert out.combat.attackers[y] == {:player, :c}
      assert out.zones.stack == []
    end
  end

  test "four players see the batch only after the final choice, then both copies deal damage and leave together" do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b, :c, :d],
               step: :beginning_of_combat,
               players: %{
                 a: %{battlefield: [entry("Herald of the Host")]},
                 b: %{},
                 c: %{},
                 d: %{}
               }
             })

    [id] = s.zones.battlefield
    {first, _} = begin_attack(s, id)
    assert %{kind: :confirm_may, options: %{opponent_id: :c}} = first.pending_prompt
    {second, events} = answer(first, true)
    assert %{kind: :confirm_may, options: %{opponent_id: :d}} = second.pending_prompt
    assert second.zones.battlefield == [id]
    refute Enum.any?(events, &is_struct(&1, Events.CreateToken))
    {combat, events} = answer(second, true)
    assert [x, y] = for(%Events.CreateToken{object_ids: [token]} <- events, do: token)

    assert combat.combat.attackers == %{
             id => {:player, :b},
             x => {:player, :c},
             y => {:player, :d}
           }

    assert combat.objects[x].meta.move_batch_id == combat.objects[y].meta.move_batch_id
    assert combat.objects[x].tapped? and combat.objects[y].tapped?
    assert [%{tracked_object_ids: [^x, ^y]}] = combat.delayed_triggers
    cleanup = until_cleanup(combat, 30)
    assert Enum.map([:b, :c, :d], &cleanup.players[&1].life) == [16, 16, 16]
    assert [_] = cleanup.zones.stack
    assert [id, x, y] == cleanup.zones.battlefield
    {done, exits} = passes(cleanup)
    assert [id] == done.zones.battlefield
    assert done.delayed_triggers == []
    assert Enum.sort(for %Events.MoveZone{object_id: oid, to: :exile} <- exits, do: oid) == [x, y]
  end

  defp until_cleanup(%{step: :end_of_combat} = s, _), do: s

  defp until_cleanup(s, n) when n > 0 do
    action = if s.pending_prompt, do: {:respond, %{}}, else: :pass_priority
    {next, _} = act(s, action)
    until_cleanup(next, n - 1)
  end

  defp start(own, step \\ :beginning_of_combat, opposing \\ [], hand \\ []) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b, :c],
               step: step,
               players: %{a: %{battlefield: own, hand: hand}, b: %{battlefield: opposing}, c: %{}}
             })

    s
  end

  defp begin_attack(s, id) do
    {ready, _} = passes(s)
    assert %{kind: :declare_attackers} = ready.pending_prompt
    {stack, events} = answer(ready, %{id => {:player, :b}})

    assert %{source_object_id: ^id, controller_id: :a} =
             single_event!(events, Events.TriggerStacked)

    assert [_] = stack.zones.stack
    passes(stack)
  end

  defp accept(prompt, id, name) do
    {out, events} = answer(prompt, true)

    assert %{object_ids: [copy], controller_id: :a, enters_tapped?: true} =
             single_event!(events, Events.CreateToken)

    assert %{delayed_trigger: %{source_object_id: ^id, tracked_object_ids: [^copy]}} =
             single_event!(events, Events.CreateDelayedTrigger)

    refute Enum.any?(events, &is_struct(&1, Events.DeclareAttackers))
    assert %{kind: :token, tapped?: true, base: %{name: ^name}} = out.objects[copy]
    assert out.combat.attacker_defenders[copy] == :c
    assert out.zones.stack == []
    {out, copy}
  end

  defp passes(s),
    do: Enum.reduce(s.turn_order, {s, []}, fn _, {st, _} -> act(st, :pass_priority) end)

  defp answer(s, value), do: act(s, {:respond, value})

  defp act(s, action) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id

    case checked_action(s, pid, action) do
      {:ok, out, events} -> {out, events}
      {:awaiting_input, _, _, out, events} -> {out, events}
      other -> flunk(inspect({action, other}, limit: 8))
    end
  end
end
