defmodule Preme.PaymentConstraintsTest do
  use ExUnit.Case, async: true

  alias Preme.{CardDefinition, CardStore, Layers, LKI, Prompt, SpecialActions, Stack}
  alias Preme.Oracle.Setup
  alias Preme.Prompt.PaymentSpec

  setup do
    card = %CardDefinition{
      oracle_id: "c",
      name: "Creature",
      layout: "normal",
      types: [:creature],
      power: 2,
      toughness: 2,
      abilities: [],
      supported?: true
    }

    alice = %{
      "filler" => 0,
      "battlefield" => List.duplicate("Creature", 3),
      "hand" => ["Creature"]
    }

    scenario = %{"setup" => %{"alice" => alice, "bob" => %{"filler" => 0}}}
    {:ok, state, _} = Setup.build(scenario, CardStore.new([card]))
    [source, other, tapped] = state.zones.battlefield
    state = put_in(state.objects[tapped].tapped?, true)

    %{
      state: state,
      source: source,
      other: other,
      tapped: tapped,
      snapshot: Layers.evaluate_snapshot(state)
    }
  end

  test "crew reserves power and taps while tapping alone only reserves taps", ctx do
    %{state: state, source: source, other: other} = ctx

    crew =
      Stack.non_mana_cost_conflict_oids(state, :alice, source, [{:tap_creatures_total_power, 1}])

    assert crew.tap_or_leave == MapSet.new([other])
    assert crew.counter_or_leave == crew.tap_or_leave
    assert crew.leave == MapSet.new()
    tap = Stack.non_mana_cost_conflict_oids(state, :alice, source, [{:tap_objects, :any, 1}])
    assert tap.tap_or_leave == MapSet.new([source, other])
    assert tap.counter_or_leave == MapSet.new()
  end

  test "only ability spending falls back to last-known information", ctx do
    %{state: state, source: id, snapshot: snap} = ctx
    lki = LKI.from_object(state.objects[id], snap.chars[id])
    gone = %{state | objects: Map.delete(state.objects, id), lki: %{id => lki}}
    assert Stack.ability_spend_context(gone, :alice, id, snap).chars == lki.characteristics
    fallback = %{kind: :spell, chars: nil, saved: true}
    assert Stack.spell_spend_context(gone, :alice, id, fallback, snap) == fallback
    assert Stack.spell_spend_context(gone, :alice, id) == %{kind: :spell, chars: nil}
  end

  test "ability payment reserves the grantor and source for different reasons", ctx do
    ability = %{cost: [{:tap_object, :grantor}, {:loyalty, -1}], from_object_id: ctx.other}

    for fun <- [:handle_activate_pay_mana, :handle_mana_ability_pay_mana] do
      spec = spec(ctx, {Stack, fun, %{source_oid: ctx.source, ability: ability}})
      assert spec.self_tap_excluded == MapSet.new([ctx.other])
      assert spec.self_leave_excluded == MapSet.new([ctx.source, ctx.other])
      assert spec.self_counter_reqs == %{ctx.source => true}
    end
  end

  test "spell and special action use the supplied snapshot for later costs", ctx do
    snap = %{ctx.snapshot | chars: Map.delete(ctx.snapshot.chars, ctx.other)}
    ctx = %{ctx | snapshot: snap}
    costs = %{non_mana_costs: [{:sacrifice, :any, 1}, {:discard_random, :any, 1}]}
    spell = spec(ctx, {Stack, :handle_pay_mana, %{spell_id: ctx.source, cast_ctx: costs}})

    special =
      spec(ctx, {SpecialActions, :handle_pay_mana, %{object_id: ctx.source, action_ctx: costs}})

    [hand] = ctx.state.zones[{:hand, :alice}]
    assert spell.post_conflicts.leave == MapSet.new([ctx.source, ctx.tapped, hand])
    assert special.post_conflicts == spell.post_conflicts
    assert special.self_leave_excluded == MapSet.new([ctx.source])
    assert spell.self_leave_excluded == MapSet.new()
  end

  defp spec(ctx, continuation) do
    prompt =
      struct(Prompt, player_id: :alice, kind: :pay_mana, options: %{}, continuation: continuation)

    {:ok, spec} =
      PaymentSpec.from_state(%{ctx.state | pending_prompt: prompt}, :alice,
        snapshot: ctx.snapshot
      )

    spec
  end
end
