defmodule Preme.Templates.WordFilterTest do
  use ExUnit.Case, async: true

  alias Preme.Templates
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Slots
  alias Preme.Templates.WordFilter

  defp compile!(pattern, anchor_end?, opts \\ []) do
    {:ok, compiled} = Slots.compile_pattern(pattern, %{}, anchor_end?, opts)
    compiled
  end

  test "words are lower-case runs of letters, split at everything else" do
    assert WordFilter.words("Creatures you don't control — {T}, {SELF} gets +1/+1.") ==
             MapSet.new(~w(creatures you don t control self gets))

    assert WordFilter.words("") == MapSet.new()
  end

  test "a word that touches a slot is not required: the slot's text could extend it" do
    parts = [{:literal, "Draw the "}, :slot, {:literal, "th card of foo"}, :slot]
    assert WordFilter.required_words(parts, true) == ~w(draw card the of)
  end

  test "the last word is required only when the pattern ends the text" do
    assert "creature" in compile!("Destroy target creature", true).required_words
    refute "creature" in compile!("Destroy target creature", false).required_words

    # "creatures" holds "creature", so a pattern that matches only the start must stay.
    prefix = %{compiled: compile!("Destroy all creature", false)}
    assert Regex.match?(prefix.compiled.regex, "Destroy all creatures.")
    assert WordFilter.candidates([prefix], "Destroy all creatures.") == [prefix]
  end

  test "a pattern whose first letter matches either case stays for both" do
    entry = %{compiled: compile!("Draw a card.", false, case_insensitive_initial?: true)}
    assert WordFilter.candidates([entry], "Draw a card.") == [entry]
    assert WordFilter.candidates([entry], "draw a card.") == [entry]
    assert WordFilter.candidates([entry], "Discard a card.") == []
  end

  test "an entry stays if any of its patterns may match, and the order is kept" do
    no = %{id: 1, compiled: compile!("Scry one now.", false)}
    alt = %{id: 2, compiled: no.compiled, compiled_alts: [compile!("Draw a card.", false)]}
    no_dot = %{id: 3, compiled: no.compiled, compiled_no_dot: compile!("Draw a card", false)}
    bare = %{id: 4, compiled: %{regex: ~r/\A\z/, slots: []}}

    kept = WordFilter.candidates([no_dot, no, bare, alt], "Draw a card.")
    assert Enum.map(kept, & &1.id) == [3, 4, 2]
  end

  test "no template whose regex matches a Foundations line is ruled out" do
    library = Templates.load!()
    entries = library.clauses ++ library.abilities ++ library.prefixes

    lines =
      Path.join([File.cwd!(), "data", "derived", "fdn.json"])
      |> File.read!()
      |> JSON.decode!()
      |> Map.fetch!("cards")
      |> Enum.take_every(5)
      |> Enum.flat_map(fn card ->
        ctx = %{name: card["name"], supertypes: [], type_line: card["type_line"]}
        Enum.map(Normalizer.normalize(Enum.join(card["lines"], "\n"), ctx), & &1.text)
      end)
      |> Enum.uniq()

    matches =
      for line <- lines, entry <- entries, regex_matches?(entry, line), do: {line, entry.id}

    kept = for line <- lines, entry <- WordFilter.candidates(entries, line), do: {line, entry.id}

    assert length(matches) > 100
    assert matches -- kept == []
    # The filter is there to skip work: it leaves a small part of the library to try.
    assert length(kept) * 10 < length(lines) * length(entries)
  end

  defp regex_matches?(entry, line) do
    [entry.compiled, Map.get(entry, :compiled_no_dot) | Map.get(entry, :compiled_alts, [])]
    |> Enum.any?(&(&1 != nil and Regex.match?(&1.regex, line)))
  end
end
