defmodule Preme.VintageGraftTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, ManaPool, PaymentPlanner, Projection}
  alias Preme.Oracle.PlainDataCheck
  @plus "+1/+1"

  for {name, n} <- [
        {"Aquastrand Spider", 2},
        {"Cytospawn Shambler", 6},
        {"Helium Squirter", 3},
        {"Llanowar Reborn", 1},
        {"Plaxcaster Frogling", 3},
        {"Simic Basilisk", 3},
        {"Simic Initiate", 1},
        {"Sporeback Troll", 2},
        {"Vigean Graftmage", 2},
        {"Vigean Hydropon", 5}
      ] do
    test "#{name} enters with #{n} counters and offers exactly one to another creature" do
      name = unquote(name)
      n = unquote(n)
      s = game(%{hand: [entry(name), entry("Ornithopter")]}, %{})
      [card, flyer] = s.zones[{:hand, :a}]
      entered = play(s, card, name)
      assert [donor] = entered.zones.battlefield
      assert entered.zones.stack == []
      assert entered.objects[donor].counters == %{@plus => n}
      assert entered.objects[donor].tapped? == (name == "Llanowar Reborn")
      assert {:graft, n} in Characteristics.get!(entered, donor).keywords
      assert :ok == PlainDataCheck.check_projection(Projection.for_player(entered, :a), :a)
      assert {:ok, spell, _} = checked_action(entered, :a, {:cast_spell, flyer})
      {trigger, events} = resolve(spell)
      assert [recipient] = trigger.zones.battlefield -- [donor]

      assert %{source_object_id: ^donor, controller_id: :a} =
               single_event!(events, Events.TriggerStacked)

      assert length(trigger.zones.stack) == 1
      {choice, _} = resolve(trigger)
      assert %{kind: :confirm_may, id: prompt, player_id: :a} = choice.pending_prompt
      assert :ok == PlainDataCheck.check_projection(Projection.for_player(choice, :a), :a)
      assert {:error, _} = checked_action(choice, :b, {:respond, prompt, true})
      assert {:ok, declined, _} = checked_action(choice, :a, {:respond, prompt, false})
      assert declined.objects[donor].counters == %{@plus => n}
      assert declined.objects[recipient].counters == %{}
      assert {:ok, moved, events} = checked_action(choice, :a, {:respond, prompt, true})

      assert %{object_id: ^donor, kind: @plus, amount: 1} =
               single_event!(events, Events.RemoveCounter)

      assert %{object_id: ^recipient, kind: @plus, amount: 1, by_player_id: :a} =
               single_event!(events, Events.AddCounter)

      assert %{power: 1, toughness: 3} = Characteristics.get!(moved, recipient)
      assert moved.zones.stack == []
      check_donor(name, moved, donor, n)
    end
  end

  defp check_donor("Simic Initiate", s, id, 1) do
    refute id in s.zones.battlefield
    assert [dead] = s.zones[{:graveyard, :a}]
    assert s.objects[dead].base.name == "Simic Initiate"
  end

  defp check_donor("Llanowar Reborn", s, id, 1) do
    assert id in s.zones.battlefield
    assert s.objects[id].counters == %{}
  end

  defp check_donor(_, s, id, n) do
    assert id in s.zones.battlefield
    assert s.objects[id].counters == %{@plus => n - 1}
  end

  test "an opponent can donate to a creature with shroud and only placement doubles" do
    donor = Map.put(entry("Vigean Hydropon"), :counters, %{@plus => 5})

    s =
      game(%{hand: [entry("Blastoderm")], battlefield: [entry("Doubling Season")]}, %{
        battlefield: [donor]
      })

    [_, id] = s.zones.battlefield
    [card] = s.zones[{:hand, :a}]
    trigger = play(s, card, "Blastoderm")
    assert [beast] = trigger.zones.battlefield -- s.zones.battlefield
    {choice, _} = resolve(trigger)
    assert %{kind: :confirm_may, id: prompt, player_id: :b} = choice.pending_prompt
    assert {:ok, out, events} = checked_action(choice, :b, {:respond, prompt, true})
    assert out.objects[beast].counters == %{"fade" => 6, @plus => 2}
    assert out.objects[id].counters == %{@plus => 4}

    assert %{by_player_id: :b, object_id: ^beast, amount: 2} =
             single_event!(events, Events.AddCounter)
  end

  test "returning the recipient to hand before resolution leaves the counter on the land" do
    land = Map.put(entry("Llanowar Reborn"), :counters, %{@plus => 1})
    s = game(%{hand: [entry("Memnite"), entry("Unsummon")], battlefield: [land]}, %{})
    [id] = s.zones.battlefield
    [bot, bounce] = s.zones[{:hand, :a}]
    assert {:ok, spell, _} = checked_action(s, :a, {:cast_spell, bot})
    {trigger, _} = resolve(spell)
    assert [target] = trigger.zones.battlefield -- [id]

    assert {:awaiting_input, :a, %{kind: :choose_targets, id: prompt}, choose, _} =
             checked_action(trigger, :a, {:cast_spell, bounce})

    assert {:awaiting_input, :a, %{kind: :pay_mana}, pay, _} =
             checked_action(choose, :a, {:respond, prompt, [{:object, target}]})

    assert {:ok, stack, _} = PaymentPlanner.auto_pay(pay, :a, [])
    {returned, _} = resolve(stack)
    assert length(returned.zones.stack) == 1
    {out, events} = resolve(returned)
    assert is_nil(out.pending_prompt)
    assert out.zones.stack == []
    assert out.objects[id].counters == %{@plus => 1}
    refute Enum.any?(events, &is_struct(&1, Events.RemoveCounter))
  end

  defp game(a, b) do
    {:ok, s, _} =
      Engine.from_setup(%{step: :precombat_main, turn_order: [:a, :b], players: %{a: a, b: b}})

    pool = ManaPool.new() |> ManaPool.add(:G, 10) |> ManaPool.add(:U, 10)
    put_in(s.players.a.mana_pool, pool)
  end

  defp play(s, id, "Llanowar Reborn") do
    assert {:ok, out, _} = checked_action(s, :a, {:play_land, id})
    out
  end

  defp play(s, id, _) do
    assert {:awaiting_input, :a, %{kind: :pay_mana}, pay, _} =
             checked_action(s, :a, {:cast_spell, id})

    assert {:ok, stack, _} = PaymentPlanner.auto_pay(pay, :a, [])
    elem(resolve(stack), 0)
  end

  defp resolve(s) do
    assert {:ok, next, _} = checked_action(s, s.priority_player_id, :pass_priority)

    case checked_action(next, next.priority_player_id, :pass_priority) do
      {:ok, out, events} -> {out, events}
      {:awaiting_input, _, _, out, events} -> {out, events}
      result -> flunk(inspect(result, limit: 8))
    end
  end
end
