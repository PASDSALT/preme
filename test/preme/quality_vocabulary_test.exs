defmodule Preme.QualityVocabularyTest do
  use ExUnit.Case, async: true
  alias Preme.Layers.Base
  alias Preme.Templates.{Matcher, Slots}

  test "printed keywords, counters and protection keep their own vocabularies" do
    printed = Matcher.manifest_tables().hexproof_from_qualities
    protection = Slots.manifest_tables().protection_quality
    assert map_size(printed) == 15

    extra = %{
      "lands" => {:type, :land},
      "battles" => {:type, :battle},
      "kindred" => {:type, :kindred}
    }

    assert Map.take(printed, Map.keys(extra)) == %{}

    for {name, pred} <- Map.merge(printed, extra) do
      assert Base.parse_keyword_counter("hexproof from " <> name) == {:ok, {:hexproof_from, pred}}
      assert protection[name] == [pred]
    end

    for name <- ~w(white blue black red green colored colorless monocolored multicolored) do
      assert Preme.RulesText.describe_hexproof_quality(printed[name]) == name
      assert protection[name <> " spells"] == [{:and, [:spell, printed[name]]}]
    end

    assert protection["each color"] ==
             Enum.map(~w(white blue black red green), &Map.fetch!(printed, &1))

    assert protection["each color"] == protection["all colors"]
  end
end
