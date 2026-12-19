defmodule Preme.TVBlueTest do
  use ExUnit.Case, async: true

  import Preme.Test.Vintage
  alias Preme.{Engine, Events, GameState, ManaPool}

  defp game(step, a, b) do
    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: step,
        players: %{a: a, b: b}
      })

    state
  end

  defp mana(state, pid, color, amount) do
    update_in(state.players[pid].mana_pool, &ManaPool.add(&1, color, amount))
  end

  defp prompt(state, pid, action, kind) do
    assert {:awaiting_input, ^pid, %{kind: ^kind}, next, _} = checked_action(state, pid, action)
    next
  end

  defp act(state, pid, action) do
    assert {:ok, next, _} = checked_action(state, pid, action)
    next
  end

  defp pass(state), do: act(state, state.priority_player_id, :pass_priority)

  defp resolve(state) do
    next = pass(state)
    assert {:ok, out, events} = checked_action(next, next.priority_player_id, :pass_priority)
    {out, events}
  end

  test "Eternal Dragon can return only from its owner's graveyard during that player's upkeep" do
    cards = %{graveyard: [entry("Eternal Dragon")]}
    state = game(:upkeep, cards, cards) |> mana(:a, :W, 5) |> mana(:b, :W, 5)
    [dragon] = state.zones[{:graveyard, :a}]
    [other] = state.zones[{:graveyard, :b}]
    action = {:activate_ability, dragon, {:line, 2}}
    other_action = {:activate_ability, other, {:line, 2}}

    assert action in Engine.legal_actions(state, :a)
    opponent = pass(state)
    refute other_action in Engine.legal_actions(opponent, :b)
    assert {:error, :activation_condition_not_met} = checked_action(opponent, :b, other_action)

    main = game(:precombat_main, cards, cards) |> mana(:a, :W, 5)
    refute action in Engine.legal_actions(main, :a)
    assert {:error, :activation_condition_not_met} = checked_action(main, :a, action)

    paying = prompt(state, :a, action, :pay_mana)
    stacked = act(paying, :a, {:respond, %{pay: %{W: 5}}})
    assert stacked.zones[{:graveyard, :a}] == [dragon]
    {out, events} = resolve(stacked)
    [returned] = out.zones[{:hand, :a}]
    assert out.objects[returned].entity_id == state.objects[dragon].entity_id
    assert out.zones[{:graveyard, :a}] == []
    assert out.zones[{:graveyard, :b}] == [other]
    assert Enum.any?(events, &match?(%Events.MoveZone{object_id: ^dragon}, &1))
    refute {:activate_ability, returned, {:line, 2}} in Engine.legal_actions(out, :a)
  end

  test "Rainbow Efreet phases out with an opposing Aura, dodges removal, then phases in before untapping" do
    host =
      Map.merge(entry("Rainbow Efreet"), %{
        label: "host",
        tapped?: true,
        sick?: true,
        counters: %{"+1/+1" => 1}
      })

    aura = Map.put(entry("Pacifism"), :attached_to_label, "host")

    state =
      game(
        :end_step,
        %{hand: [entry("Lightning Bolt")], battlefield: [aura, entry("Soul Warden")]},
        %{battlefield: [host]}
      )
      |> mana(:a, :R, 1)
      |> mana(:b, :U, 2)

    [aura_id, warden, id] = state.zones.battlefield
    [bolt] = state.zones[{:hand, :a}]
    target = prompt(state, :a, {:cast_spell, bolt}, :choose_targets)
    pay = prompt(target, :a, {:respond, [{:object, id}]}, :pay_mana)
    response = act(pay, :a, {:respond, %{pay: %{R: 1}}}) |> pass()
    pay = prompt(response, :b, {:activate_ability, id, {:line, 2}}, :pay_mana)
    stacked = act(pay, :b, {:respond, %{pay: %{U: 2}}})
    {out, events} = resolve(stacked)

    assert out.zones.battlefield == [warden]
    assert Enum.count(events, &is_struct(&1, Events.PhaseOut)) == 2

    refute Enum.any?(
             events,
             &match?(%Events.MoveZone{object_id: oid} when oid in [id, aura_id], &1)
           )

    assert {:ok, ^out} = GameState.from_binary(GameState.to_binary(out))
    {fizzled, events} = resolve(out)
    refute Enum.any?(events, &is_struct(&1, Events.DealDamage))
    assert fizzled.zones.stack == []
    {restored, events} = resolve(fizzled)
    assert restored.step == :upkeep and restored.active_player_id == :b
    assert restored.zones.stack == []
    refute Enum.any?(events, &is_struct(&1, Events.TriggerStacked))
    refute Enum.any?(events, &is_struct(&1, Events.MoveZone))
    assert restored.objects[aura_id].attached_to == id
    assert restored.objects[id].timestamp == state.objects[id].timestamp
    assert restored.objects[id].counters == %{"+1/+1" => 1}
    assert restored.objects[id].controlled_since_turn_start == :b
    refute restored.objects[id].tapped?

    assert Enum.find_index(events, &match?(%Events.PhaseIn{object_id: ^id}, &1)) <
             Enum.find_index(events, &match?(%Events.UntapPermanent{object_id: ^id}, &1))
  end

  test "Teferi's Honor Guard keeps its counters but loses marked damage during phased-out cleanup" do
    guard = Map.put(entry("Teferi's Honor Guard"), :counters, %{"+1/+1" => 2})

    state =
      game(:end_step, %{hand: [entry("Lightning Bolt")]}, %{battlefield: [guard]})
      |> mana(:a, :R, 1)
      |> mana(:b, :U, 2)

    [id] = state.zones.battlefield
    [bolt] = state.zones[{:hand, :a}]
    targeting = prompt(state, :a, {:cast_spell, bolt}, :choose_targets)
    pay = prompt(targeting, :a, {:respond, [{:object, id}]}, :pay_mana)
    {damaged, _} = pay |> act(:a, {:respond, %{pay: %{R: 1}}}) |> resolve()
    assert damaged.objects[id].damage_marked == 3

    pay = prompt(pass(damaged), :b, {:activate_ability, id, {:line, 2}}, :pay_mana)
    {out, events} = pay |> act(:b, {:respond, %{pay: %{U: 2}}}) |> resolve()
    assert single_event!(events, Events.PhaseOut).object_id == id
    refute id in out.zones.battlefield

    assert {:ok, saved} = GameState.from_binary(GameState.to_binary(out))
    {restored, events} = resolve(saved)
    assert single_event!(events, Events.PhaseIn).object_id == id
    assert restored.objects[id].damage_marked == 0
    assert restored.objects[id].counters == %{"+1/+1" => 2}
  end

  test "a phased-out card owned by a survivor is exiled when its default controller concedes" do
    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b, :c],
        active_player_id: :a,
        step: :precombat_main,
        players: %{a: %{battlefield: [entry("Rainbow Efreet")]}, b: %{}, c: %{}}
      })

    [id] = state.zones.battlefield
    # The setup DSL assigns ownership to the controller. Model a card that
    # entered under another player's control without a control-changing effect.
    state = put_in(state.objects[id].owner_id, :b) |> mana(:a, :U, 2)
    pay = prompt(state, :a, {:activate_ability, id, {:line, 2}}, :pay_mana)
    out = pay |> act(:a, {:respond, %{pay: %{U: 2}}}) |> pass() |> pass() |> pass()
    assert out.zones.battlefield == []
    assert out.zones.exile == []

    assert {:ok, remaining, events} = checked_action(out, :a, :concede)
    assert remaining.status == :in_progress
    assert [exiled] = remaining.zones.exile
    assert remaining.objects[exiled].entity_id == state.objects[id].entity_id
    assert remaining.objects[exiled].owner_id == :b
    assert exiled != id
    refute Map.has_key?(remaining.phased_out, id)
    refute Enum.any?(events, &is_struct(&1, Events.PhaseIn))
    assert single_event!(events, Events.MoveZone).to == :exile
  end

  test "an attacking Efreet phases out of combat, stays out through the opponent's untap and deals no damage" do
    {blockers, [id], []} = combat([entry("Rainbow Efreet")], [])
    open = act(blockers, :b, {:respond, %{}}) |> mana(:a, :U, 2)
    assert Preme.CombatState.attacking?(open.combat, id)
    pay = prompt(open, :a, {:activate_ability, id, {:line, 2}}, :pay_mana)
    {out, _} = pay |> act(:a, {:respond, %{pay: %{U: 2}}}) |> resolve()
    refute Preme.CombatState.attacking?(out.combat, id)

    next =
      Enum.reduce_while(1..20, out, fn _, s ->
        if s.step == :upkeep, do: {:halt, s}, else: {:cont, pass(s)}
      end)

    assert next.step == :upkeep and next.active_player_id == :b
    refute id in next.zones.battlefield
    assert next.players.b.life == 20
  end

  defp counter_prompt(x, spell \\ "Raging Goblin", red \\ 1) do
    lands = Enum.map(["Mountain", "Darksteel Citadel", "Evolving Wilds", "Sol Ring"], &entry/1)

    state =
      game(:precombat_main, %{hand: [entry(spell)], battlefield: lands}, %{
        hand: [entry("Power Sink")],
        battlefield: [entry("Island")]
      })
      |> mana(:a, :R, red)
      |> mana(:a, :G, 3)
      |> mana(:b, :U, x + 2)

    [first] = state.zones[{:hand, :a}]
    [counter] = state.zones[{:hand, :b}]
    paying = prompt(state, :a, {:cast_spell, first}, :pay_mana)
    response = act(paying, :a, {:respond, %{pay: %{R: red}}}) |> pass()
    [target] = response.zones.stack
    choosing = prompt(response, :b, {:cast_spell, counter}, :choose_x)
    targeting = prompt(choosing, :b, {:respond, x}, :choose_targets)
    paying = prompt(targeting, :b, {:respond, [{:object, target}]}, :pay_mana)
    passed = act(paying, :b, {:respond, %{pay: %{U: x + 1}}}) |> pass()

    assert {:awaiting_input, :a, %{kind: :pay_optional_cost} = p, waiting, _} =
             checked_action(passed, :a, :pass_priority)

    assert p.options.mana_cost == if(x > 0, do: %{generic: x}, else: %{})
    refute p.options.has_x?
    {waiting, target}
  end

  test "Power Sink displays the variable mana cost" do
    assert Preme.RulesText.format_cost_element({:mana, :chosen_x}) == {:ok, "{X}"}
  end

  test "Power Sink's unpaid branch taps only the spell controller's mana lands and empties their pool" do
    {waiting, target} = counter_prompt(2)
    waiting = update_in(waiting.players.a.mana_pool, &ManaPool.add_persistent(&1, :U))
    {:ok, out, events} = checked_action(waiting, :a, {:respond, :decline})
    assert single_event!(events, Events.EmptyManaPool).removed == %{G: 3, U: 1}
    assert out.zones.stack == []
    assert Enum.any?(events, &match?(%Events.CounterStackObject{object_id: ^target}, &1))

    assert Enum.map(out.zones.battlefield, &out.objects[&1].tapped?) == [
             true,
             true,
             false,
             false,
             false
           ]

    assert ManaPool.empty?(out.players.a.mana_pool)
    assert ManaPool.total(out.players.b.mana_pool) == 1
  end

  test "paying Power Sink's announced X, including zero, keeps the spell, lands and excess mana" do
    for x <- [0, 2] do
      {waiting, target} = counter_prompt(x)
      out = act(waiting, :a, {:respond, :auto_pay})
      assert out.zones.stack == [target]
      refute Enum.any?(out.zones.battlefield, &out.objects[&1].tapped?)
      assert ManaPool.total(out.players.a.mana_pool) == 3 - x
    end
  end

  test "Power Sink's unpaid consequences still apply to an uncounterable spell" do
    {waiting, target} = counter_prompt(1, "Obliterate", 8)
    out = act(waiting, :a, {:respond, :decline})
    assert out.zones.stack == [target]
    assert out.objects[hd(out.zones.battlefield)].tapped?
    assert ManaPool.empty?(out.players.a.mana_pool)
  end
end
