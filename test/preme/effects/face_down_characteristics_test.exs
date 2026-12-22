defmodule Preme.Effects.FaceDownCharacteristicsTest do
  use ExUnit.Case, async: true
  alias Preme.FaceDown

  test "ward {2} applies to disguise on stack and battlefield and cloak on battlefield only" do
    kinds = [:morph, :megamorph, :disguise, :manifest, :cloak, :foretold, :exile, nil]

    for kind <- kinds, stage <- [:cast, :permanent] do
      expected_ward? =
        (kind == :disguise and stage == :cast) or
          (kind in [:disguise, :cloak] and stage == :permanent)

      assert FaceDown.ward?(kind, stage) == expected_ward?
      fields = FaceDown.base_fields(kind, stage)
      assert fields.name == ""
      assert fields.mana_cost == nil
      assert fields.mana_value == 0
      assert fields.types == [:creature]
      assert fields.colors == []
      assert fields.power == 2
      assert fields.toughness == 2

      if expected_ward? do
        assert FaceDown.oracle_id(kind, stage) == "face_down:disguise"

        assert [%{id: :disguise_ward, keywords: [{:ward, [{:mana, %{generic: 2}}]}]}] =
                 fields.abilities

        assert MapSet.member?(FaceDown.keywords(kind, stage), {:ward, [{:mana, %{generic: 2}}]})
      else
        assert FaceDown.oracle_id(kind, stage) == "face_down:morph"
        assert fields.abilities == []
        assert MapSet.size(FaceDown.keywords(kind, stage)) == 0
      end
    end
  end

  test "cast characteristics include empty names and matching keyword set" do
    disguise = FaceDown.cast_characteristics(:disguise)
    assert disguise.names == []
    assert MapSet.member?(disguise.keywords, {:ward, [{:mana, %{generic: 2}}]})

    cloak_cast = FaceDown.cast_characteristics(:cloak)
    assert cloak_cast.abilities == []
    assert MapSet.size(cloak_cast.keywords) == 0
  end
end
