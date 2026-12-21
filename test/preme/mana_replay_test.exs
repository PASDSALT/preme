defmodule Preme.ManaReplayTest do
  use ExUnit.Case, async: true
  alias Preme.{Events, ManaPool}
  alias Preme.Stack.ManaReplay

  defp gain(color), do: %{player_id: :a, counts: %{color => 1}, units: []}

  defp spend(color),
    do: %Events.SpendMana{player_id: :a, allocation: %{color => 1}, spent_units: []}

  test "a tap and two resolution payments can each fund the next spend but never an earlier one" do
    entry = %{
      tap_mana_gains: [gain(:R)],
      mana_spend: spend(:R),
      resolution_payments: [{[gain(:U)], [spend(:U)]}, {[gain(:G)], [spend(:G)]}],
      effect_mana_gains: [gain(:R), gain(:U), gain(:G)]
    }

    pools = %{a: ManaPool.new(), b: ManaPool.from_map(%{R: 2, U: 2, G: 2})}
    kept = MapSet.new([0])
    assert {:ok, final} = ManaReplay.replay(pools, [entry], kept)
    assert final.b == pools.b
    assert ManaPool.non_zero_map(final.a) == %{R: 1, U: 1, G: 1}
    assert :error = ManaReplay.replay(pools, [%{entry | tap_mana_gains: []}], kept)
    late = [{[], [spend(:U)]}, {[gain(:U), gain(:G)], [spend(:G)]}]
    assert :error = ManaReplay.replay(pools, [%{entry | resolution_payments: late}], kept)
  end

  test "legacy payments retain the recorded tags and effects" do
    effect = %{kind: :haste, filter: nil}
    pool = ManaPool.add_on_spend_effect(ManaPool.new(), :R, effect, 1, tag: :first)

    legacy = %{
      player_id: :a,
      allocation: %{R: 1},
      prefer_tags: [:first],
      spend_context: nil,
      spent_tags: [:first],
      spent_effects: [effect]
    }

    assert {:ok, %{a: empty}} = ManaReplay.spend(%{a: pool}, [legacy])
    assert empty == ManaPool.new()
    assert :error = ManaReplay.spend(%{a: pool}, [%{legacy | spent_tags: [:other]}])
    assert :error = ManaReplay.spend(%{a: pool}, [%{legacy | spent_effects: []}])
  end
end
