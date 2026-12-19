defmodule Preme.SpellEntryTest do
  use ExUnit.Case, async: true

  alias Preme.ContinuousEffect

  @effect %ContinuousEffect{
    id: 1,
    timestamp: 2,
    controller_id: :alice,
    affected_object_ids: MapSet.new([7, 12]),
    source_object_id: 7,
    source_entity_id: 71,
    modifications: [{:layer6, {:grant_keyword, :haste}}]
  }

  test "both paths retarget locked objects and self-grants while retaining external sources" do
    foreign = %{@effect | id: 2, source_object_id: 42}
    untouched = %{@effect | id: 3, affected_object_ids: MapSet.new([12])}
    unlocked = %{@effect | id: 4, affected_object_ids: nil}
    moved = MapSet.new([8, 12])

    for mode <- [:prospective, :committed] do
      assert ContinuousEffect.on_spell_entry(
               [untouched, @effect, foreign, unlocked],
               7,
               8,
               :bob,
               mode
             ) ==
               [
                 untouched,
                 %{@effect | source_object_id: 8, affected_object_ids: moved},
                 %{foreign | affected_object_ids: moved},
                 unlocked
               ]
    end
  end

  test "control changes remove the spell from a preview but expire the committed effect" do
    for others <- [[], [12]] do
      effect = %{
        @effect
        | duration: {:until_control_changes, :alice},
          affected_object_ids: MapSet.new([7 | others])
      }

      assert ContinuousEffect.on_spell_entry([effect], 7, 8, :bob, :prospective) ==
               [%{effect | affected_object_ids: MapSet.new(others)}]

      assert ContinuousEffect.on_spell_entry([effect], 7, 8, :bob, :committed) == []

      for mode <- [:prospective, :committed] do
        assert ContinuousEffect.on_spell_entry([effect], 7, 8, :alice, mode) ==
                 [%{effect | source_object_id: 8, affected_object_ids: MapSet.new([8 | others])}]
      end
    end
  end
end
