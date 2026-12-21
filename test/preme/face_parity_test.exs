defmodule Preme.FaceParityTest do
  use ExUnit.Case
  alias Preme.{CardLoader, Templates}
  alias Preme.Templates.{PoolCoverage, Fingerprint}

  setup_all do
    %{library: Templates.load!()}
  end

  test "loader and coverage agree on multiface subtypes and compiled lines", %{library: lib} do
    for {layout, front, back, reason} <- [
          {"adventure", "Creature — Cat", "Instant — Adventure", nil},
          {"adventure", "Creature — Cat", "Instant", :non_adventure_second_face},
          {"adventure", "Creature — Cat", "Instant — Omen", :omen},
          {"split", "Instant", "Sorcery", nil},
          {"split", "Enchantment — Room", "Enchantment", :room},
          {"split", "Enchantment", "Enchantment — Room", :room}
        ] do
      face = fn name, type, text ->
        %{"name" => name, "type_line" => type, "oracle_text" => text, "mana_cost" => "{1}"}
      end

      raw = %{
        "layout" => layout,
        "oracle_id" => "synthetic",
        "name" => "Day // Night",
        "card_faces" => [
          face.("Day", front, if(front == "Instant", do: "Draw a card.", else: "Flying")),
          face.(
            "Night",
            back,
            if(String.starts_with?(back, "Enchantment"), do: "Flying", else: "Draw a card.")
          )
        ]
      }

      card = CardLoader.parse_card(raw, lib)
      report = PoolCoverage.analyze_card(raw, lib)
      assert card.supported? == is_nil(reason), inspect({layout, back, card.unsupported_reason})
      assert report.compiles? == card.supported?

      if reason do
        assert card.unsupported_reason == {:unsupported_layout, reason}
        assert %{"kind" => "layout", "layout" => to_string(reason)} in report.blockers
      else
        assert report.ir_fingerprint == Fingerprint.ir_hash(Enum.map(card.faces, & &1.abilities))
      end
    end
  end

  test "loader keeps the first stat error while coverage reports each invalid stat", %{
    library: lib
  } do
    raw = %{
      "name" => "Example",
      "layout" => "normal",
      "type_line" => "Creature",
      "power" => "2+*",
      "loyalty" => "*",
      "defense" => "*"
    }

    assert CardLoader.parse_card(raw, lib).unsupported_reason == {:dynamic_power, "2+*"}
    report = PoolCoverage.analyze_card(raw, lib)

    assert for(%{"kind" => "stat", "stat" => key} <- report.blockers, do: key) == [
             "power",
             "loyalty",
             "defense"
           ]
  end

  test "a missing or malformed second face cannot inherit the parent Adventure subtype", %{
    library: lib
  } do
    for back <- [nil, %{}, 1, "bad"] do
      raw = %{
        "layout" => "adventure",
        "type_line" => "Instant — Adventure",
        "card_faces" => [%{"type_line" => "Creature"}, back]
      }

      refute CardLoader.parse_card(raw, lib).supported?
      report = PoolCoverage.analyze_card(raw, lib)
      refute report.compiles?
      assert Enum.any?(report.blockers, &(&1["kind"] == "layout"))
    end
  end
end
