defmodule Preme.Replacements.PlanTest do
  use ExUnit.Case, async: true

  alias Preme.Events
  alias Preme.Replacements.Plan

  test "departures spend shields but leave life and return reservations unchanged" do
    plan = Plan.new(%{}, [%{idx: 0, subs: []}], [0])

    item = %{
      done: [
        struct(Events.RegeneratePermanent, shield_effect_id: 7),
        struct(Events.UpdatePreventionShield, effect_id: 8, remaining: 1)
      ],
      side_done: [
        struct(Events.LifeChange, player_id: :alice, delta: -2),
        struct(Events.MoveZone, object_id: 4, to: :exile)
      ]
    }

    departure = Plan.complete(plan, 0, item, :departure)
    normal = Plan.complete(plan, 0, item, :normal)

    for result <- [departure, normal] do
      assert result.items[0] == item
      assert result.consumed_shields == MapSet.new([{:floating, 7}])
      assert result.shield_remaining == %{8 => 1}
    end

    assert departure.reserved_life_paid == %{}
    assert departure.reserved_return_oids == MapSet.new()
    assert normal.reserved_life_paid == %{alice: 2}
    assert normal.reserved_return_oids == MapSet.new([4])
  end

  test "resuming a partial plan replaces stale context without dropping other entries" do
    plan = Plan.pause(%{items: %{2 => :before}}, 2, :after)
    assert plan.items[plan.pending] == :after

    ctx =
      Plan.item_context(
        %{keep: 1, reserved_life_paid: %{alice: 4}, shield_remaining: %{8 => 2}},
        plan,
        2
      )

    assert ctx.keep == 1
    assert ctx.shield_remaining == %{}
    assert ctx.reserved_life_paid == %{}
    assert ctx.consumed_shields == MapSet.new()
  end
end
