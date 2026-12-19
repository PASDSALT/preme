defmodule Preme.VintageRiotTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, ManaPool, PaymentPlanner, Projection}
  alias Preme.Oracle.PlainDataCheck
  @plus "+1/+1"

  for {name, power, toughness, other_counters} <- [
        {"Arcbound Slasher", 0, 0, 4},
        {"Burning-Tree Vandal", 2, 1, 0},
        {"Clamor Shaman", 1, 1, 0},
        {"Frenzied Arynx", 3, 3, 0},
        {"Ghor-Clan Wrecker", 2, 2, 0},
        {"Gruul Beastmaster", 2, 2, 0},
        {"Rampaging Rendhorn", 4, 4, 0},
        {"Wrecking Beast", 6, 6, 0},
        {"Zhur-Taa Goblin", 2, 2, 0}
      ] do
    test "#{name} can enter larger or attack immediately" do
      s = game([unquote(name)])
      {choice, _} = s |> cast() |> resolve()
      assert %{kind: :confirm_may, player_id: :a, id: prompt} = choice.pending_prompt
      assert :ok == PlainDataCheck.check_projection(Projection.for_player(choice, :a), :a)

      for take <- [true, false] do
        assert {:ok, out, events} = checked_action(choice, :a, {:respond, prompt, take})
        assert [id] = out.zones.battlefield
        assert out.zones.stack == []
        n = unquote(other_counters) + if(take, do: 1, else: 0)
        counters = if n == 0, do: %{}, else: %{@plus => n}
        assert out.objects[id].counters == counters

        assert %{new_object_id: ^id, enters_with_counters: ^counters} =
                 single_event!(events, Events.MoveZone)

        chars = Characteristics.get!(out, id)
        assert chars.power == unquote(power) + n
        assert chars.toughness == unquote(toughness) + n
        assert :riot in chars.keywords
        assert :haste in chars.keywords == not take
        assert :ok == PlainDataCheck.check_projection(Projection.for_player(out, :b), :b)
        {combat, _} = resolve(out)
        {ready, _} = resolve(combat)

        assert %{kind: :declare_attackers, options: %{candidates: candidates}} =
                 ready.pending_prompt

        assert id in candidates == not take
      end
    end
  end

  test "casting Rhythm of the Wild gives a creature with Riot two independent choices" do
    {s, _} = game(["Rhythm of the Wild", "Zhur-Taa Goblin"]) |> cast() |> resolve()
    assert [rhythm] = s.zones.battlefield
    {choice, _} = s |> cast() |> resolve()

    for first <- [true, false], second <- [true, false] do
      assert {:awaiting_input, :a, %{kind: :confirm_may}, next, _} =
               checked_action(choice, :a, {:respond, first})

      assert {:ok, out, _} = checked_action(next, :a, {:respond, second})
      assert [goblin] = out.zones.battlefield -- [rhythm]
      chars = Characteristics.get!(out, goblin)
      assert chars.power == 2 + Enum.count([first, second], & &1)
      assert :haste in chars.keywords == not (first and second)
    end
  end

  defp game(names) do
    {:ok, s, _} =
      Engine.from_setup(%{
        step: :precombat_main,
        turn_order: [:a, :b],
        players: %{a: %{hand: Enum.map(names, &entry/1)}, b: %{}}
      })

    pool = ManaPool.new() |> ManaPool.add(:G, 10) |> ManaPool.add(:R, 10)
    put_in(s.players.a.mana_pool, pool)
  end

  defp cast(s) do
    [card | _] = s.zones[{:hand, :a}]

    assert {:awaiting_input, :a, %{kind: :pay_mana}, pay, _} =
             checked_action(s, :a, {:cast_spell, card})

    assert {:ok, stack, _} = PaymentPlanner.auto_pay(pay, :a, [])
    stack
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
