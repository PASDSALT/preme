defmodule Preme.TemplateRecordTest do
  use ExUnit.Case, async: true
  alias Preme.Templates.{Normalizer, Matcher}

  test "missing and null fields have the same defaults" do
    for rec <- [%{}, %{"name" => nil, "type_line" => nil, "lines" => nil}] do
      assert Normalizer.record(rec) == %{name: "", spell_card?: false, abilities: []}
    end
  end

  test "line numbers and legendary short names survive report normalization" do
    rec = %{
      "name" => "Nora, Test Pilot",
      "type_line" => "Legendary Creature — Human",
      "lines" => ["Flying", "Whenever Nora attacks, draw a card."]
    }

    assert %{
             name: "Nora, Test Pilot",
             spell_card?: false,
             abilities: [
               %{line: 1, text: "Flying"},
               %{line: 2, text: "Whenever {SELF} attacks, draw a card."}
             ]
           } = Normalizer.record(rec)
  end

  test "spell type and whole-card Station gate vary independently" do
    for {type, spell} <- [{"Kindred Instant", true}, {"Sorcery", true}, {"Artifact", false}],
        {lines, station} <- [{["Flying", "Station"], true}, {["Flying"], false}] do
      rec = Normalizer.record(%{"type_line" => type, "lines" => lines, "name" => "Example"})

      assert Matcher.card_options(rec.abilities, rec.spell_card?) == [
               spell_card?: spell,
               station_card?: station
             ]
    end
  end
end
