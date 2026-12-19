defmodule Preme.VintageFogTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Engine, Events, PaymentPlanner}

  for {name, land, cost} <- [
        {"Fog", "Forest", 1},
        {"Darkness", "Swamp", 1},
        {"Holy Day", "Plains", 1},
        {"Pause for Reflection", "Forest", 3},
        {"Moment's Peace", "Forest", 2},
        {"Constant Mists", "Forest", 2},
        {"Root Snare", "Forest", 2},
        {"Lull", "Forest", 2},
        {"Haze of Pollen", "Forest", 2},
        {"Angelsong", "Plains", 2},
        {"Respite", "Forest", 2},
        {"Blessed Respite", "Forest", 2}
      ] do
    test "#{name} prevents both sides of a block and the other attacker's damage" do
      name = unquote(name)
      {s, ids} = board([entry(name)], List.duplicate(entry(unquote(land)), unquote(cost)))
      [spell] = s.zones[{:hand, :a}]
      assert {:cast_spell, spell, %{using: :normal}} in Engine.legal_actions(s, :a)
      choice = act(s, {:cast_spell, spell})
      pay = spell_payment(choice)
      assert %{kind: :pay_mana} = pay.pending_prompt
      assert {:ok, stack, _} = PaymentPlanner.auto_pay(pay, :a, sources: :auto)
      saved = prevent(stack, ids)
      assert saved.players.a.life == if(name == "Respite", do: 22, else: 20)
      assert [gone | _] = saved.zones[{:graveyard, :a}]
      assert saved.objects[gone].entity_id == s.objects[spell].entity_id
      if name == "Blessed Respite", do: assert(length(saved.zones[{:library, :a}]) == 1)
    end
  end

  for {name, line, cost} <- [
        {"Kami of False Hope", 1, :sacrifice},
        {"Spore Frog", 1, :sacrifice},
        {"Spore Flower", 2, :spores},
        {"Spike Weaver", 3, :plus},
        {"Dawnstrider", 1, :discard},
        {"Knight-Captain of Eos", 2, :soldier}
      ] do
    test "#{name} pays the printed cost and stops the entire combat" do
      cost = unquote(cost)
      source = entry(unquote(name))
      field = activation_field(source, cost)
      hand = activation_hand(cost)
      {s, ids} = board(hand, field)
      id = Enum.at(s.zones.battlefield, 2)
      action = {:activate_ability, id, {:line, unquote(line)}}
      stack = s |> act(action) |> pay_cost(id)
      assert [_] = stack.zones.stack
      check_cost(cost, s, stack, id)
      prevent(stack, ids)
    end
  end

  test "Leery Fogbeast must become blocked and then prevents even the unblocked attack" do
    {stack, ids} = board([], [], "Leery Fogbeast")
    [trigger] = stack.zones.stack
    assert stack.objects[trigger].stack_data.source_object_id == hd(ids)
    prevent(stack, ids)
  end

  defp spell_payment(%{pending_prompt: %{kind: :choose_buyback}} = s),
    do: act(s, {:respond, false})

  defp spell_payment(%{pending_prompt: %{kind: :choose_targets}} = s),
    do: act(s, {:respond, [{:player, :a}]})

  defp spell_payment(s), do: s

  defp activation_hand(:discard), do: [entry("Plains")]
  defp activation_hand(_), do: []

  defp activation_field(source, cost) do
    case cost do
      :spores -> [Map.put(source, :counters, %{"spore" => 3})]
      :plus -> [Map.put(source, :counters, %{"+1/+1" => 3}), entry("Forest")]
      :soldier -> [source, entry("Plains"), entry("Eager Cadet")]
      :discard -> [source, entry("Forest")]
      _ -> [source]
    end
  end

  defp board(hand, extra, attacker \\ "Hill Giant") do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :beginning_of_combat,
               players: %{
                 a: %{
                   hand: hand,
                   battlefield: [entry(attacker), entry("Bear Cub") | extra],
                   graveyard: [entry("Island")]
                 },
                 b: %{battlefield: [entry("Hill Giant")]}
               }
             })

    [first, second | _] = s.zones.battlefield
    guard = List.last(s.zones.battlefield)
    attack = s |> passes() |> act({:respond, %{first => {:player, :b}, second => {:player, :b}}})
    assert attack.zones.stack == []
    declared = attack |> passes() |> act({:respond, %{guard => first}})
    {declared, [first, second, guard]}
  end

  defp act(s, action) do
    pid = if s.pending_prompt, do: s.pending_prompt.player_id, else: s.priority_player_id

    case checked_action(s, pid, action) do
      {:ok, out, _} -> out
      {:awaiting_input, _, _, out, _} -> out
      other -> flunk(inspect({s.step, action, other}, limit: 8))
    end
  end

  defp passes(s), do: s |> act(:pass_priority) |> act(:pass_priority)
  defp pay_cost(%{pending_prompt: nil} = s, _), do: s

  defp pay_cost(%{pending_prompt: %{kind: :pay_mana}} = s, id) do
    case PaymentPlanner.auto_pay(s, :a, sources: :auto) do
      {:ok, out, _} -> out
      {:awaiting_input, _, _, out, _} -> pay_cost(out, id)
      other -> flunk(inspect(other, limit: 6))
    end
  end

  defp pay_cost(%{pending_prompt: %{kind: kind}} = s, id) do
    assert kind == :pay_cost_objects

    card =
      case s.pending_prompt.options.cost_kind do
        :sacrifice -> Enum.at(s.zones.battlefield, 4)
        :discard -> hd(s.zones[{:hand, :a}])
      end

    s |> act({:respond, [card]}) |> pay_cost(id)
  end

  defp check_cost(:soldier, before, s, id) do
    assert id in s.zones.battlefield
    check_cost(:sacrifice, before, s, Enum.at(before.zones.battlefield, 4))
  end

  defp check_cost(:sacrifice, before, s, id) do
    refute id in s.zones.battlefield

    assert Enum.any?(
             s.zones[{:graveyard, :a}],
             &(s.objects[&1].entity_id == before.objects[id].entity_id)
           )
  end

  defp check_cost(:discard, _, s, id) do
    assert s.objects[id].tapped?
    assert s.zones[{:hand, :a}] == []
    assert length(s.zones[{:graveyard, :a}]) == 2
  end

  defp check_cost(:spores, _, s, id), do: assert(Map.get(s.objects[id].counters, "spore", 0) == 0)
  defp check_cost(:plus, _, s, id), do: assert(s.objects[id].counters["+1/+1"] == 2)

  defp prevent(stack, ids) do
    ready = passes(stack)
    assert ready.zones.stack == []
    assert [%{kind: :prevention, duration: :until_end_of_turn}] = ready.replacement_effects
    mid = act(ready, :pass_priority)
    assert {:ok, done, events} = checked_action(mid, :b, :pass_priority)
    refute Enum.any?(events, &is_struct(&1, Events.DealDamage))
    assert done.step == :combat_damage
    assert done.players.b.life == 20
    for id <- ids, do: assert(%{zone: :battlefield, damage_marked: 0} = done.objects[id])
    done
  end
end
