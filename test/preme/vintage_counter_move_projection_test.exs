defmodule Preme.VintageCounterMoveProjectionTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Engine, Projection}
  alias Preme.Oracle.PlainDataCheck

  @plus "+1/+1"

  defp act(s, pid, action) do
    case checked_action(s, pid, action) do
      {:ok, out, _} -> out
      {:awaiting_input, _, _, out, _} -> out
      result -> flunk(inspect(result, limit: 10))
    end
  end

  defp answer(s, choice) do
    assert %{id: id, player_id: :a} = s.pending_prompt
    act(s, :a, {:respond, id, choice})
  end

  defp resolve(s) do
    s |> act(:a, :pass_priority) |> act(:b, :pass_priority)
  end

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  defp view(s, pid) do
    v = Projection.for_player(s, pid)
    assert :ok == PlainDataCheck.check_projection(v, pid)
    v
  end

  setup do
    source = Map.put(entry("Simic Initiate"), :counters, %{@plus => 1})

    a = %{
      hand: [free("Rise of the Dark Realms"), free("Unsummon")],
      battlefield: [source],
      graveyard: [entry("Memnite"), entry("Ornithopter")]
    }

    assert {:ok, s, _} =
             Engine.from_setup(%{
               step: :precombat_main,
               turn_order: [:a, :b],
               players: %{a: a, b: %{}}
             })

    [from] = s.zones.battlefield
    [spell, bounce] = s.zones[{:hand, :a}]
    order = s |> act(:a, {:cast_spell, spell}) |> resolve()
    assert %{kind: :order_triggers, options: %{triggers: [x, y]}} = order.pending_prompt

    assert Enum.sort([x.triggering_object_id, y.triggering_object_id]) ==
             Enum.sort(order.zones.battlefield -- [from])

    %{order: order, from: from, bounce: bounce, orders: [[x, y], [y, x]]}
  end

  defp move(c, trigger), do: %{from: c.from, to: trigger.triggering_object_id, kind: @plus}

  test "the player ordering two Graft triggers can identify the two recipients", c do
    assert %{kind: :order_triggers, options: %{triggers: [x, y]}} =
             view(c.order, :a).pending_prompt

    for trigger <- [x, y] do
      raw = Enum.find(hd(c.orders), &(&1.id == trigger.id))
      assert trigger[:counter_move] == move(c, raw)
      refute Map.has_key?(trigger, :triggering_object_entity_id)
    end
  end

  test "both players see the correct source and recipient for each stack object in either order",
       c do
    for [lower, upper] <- c.orders do
      stacked = answer(c.order, [lower.id, upper.id])
      assert [top, bottom] = stacked.zones.stack

      for pid <- [:a, :b] do
        assert [_, _] = stack = view(stacked, pid).stack
        moves = Map.new(stack, &{&1.object_id, &1.stack_info[:counter_move]})
        assert moves == %{top => move(c, upper), bottom => move(c, lower)}
      end
    end
  end

  test "the optional move names exactly the recipient that accepting will credit", c do
    for [lower, upper] <- c.orders do
      choice = c.order |> answer([lower.id, upper.id]) |> resolve()
      assert %{kind: :confirm_may, options: opts} = view(choice, :a).pending_prompt
      assert opts[:counter_move] == move(c, upper)
      out = answer(choice, true)
      assert out.objects[upper.triggering_object_id].counters == %{@plus => 1}
      assert out.objects[lower.triggering_object_id].counters == %{}
    end
  end

  test "an endpoint returned to hand no longer appears in projected moves", c do
    [lower, upper] = hd(c.orders)
    stacked = answer(c.order, [lower.id, upper.id])
    assert [top, bottom] = stacked.zones.stack

    for id <- [c.from, upper.triggering_object_id] do
      bounced =
        stacked |> act(:a, {:cast_spell, c.bounce}) |> answer([{:object, id}]) |> resolve()

      refute id in bounced.zones.battlefield

      for pid <- [:a, :b] do
        moves = Map.new(view(bounced, pid).stack, &{&1.object_id, &1.stack_info[:counter_move]})
        assert is_nil(Map.fetch!(moves, top))
        expected = if id == c.from, do: nil, else: move(c, lower)
        assert Map.fetch!(moves, bottom) == expected
      end
    end
  end
end
