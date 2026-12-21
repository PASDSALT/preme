defmodule Preme.Templates.CandidatesTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Preme.Candidates, as: TaskCLI
  alias Preme.Templates.Candidates

  setup_all do
    %{lib: Preme.Templates.load!()}
  end

  defp gap(id, lines, opts \\ []) do
    card = %{
      "record" => "card",
      "oracle_id" => id,
      "abilities_unmatched" => length(lines),
      "blockers" => Keyword.get(opts, :blockers, [])
    }

    abilities =
      for {text, n} <- Enum.with_index(lines, 1) do
        %{
          "record" => "ability",
          "oracle_id" => id,
          "matched" => false,
          "line" => n,
          "normalized" => text,
          "spell_card" => Keyword.get(opts, :spell, false)
        }
      end

    [card | abilities]
  end

  defp find(rows, kind, component) do
    Enum.find(rows, &(&1.kind == kind and &1.component == component))
  end

  test "one fragment must cover every unmatched line and count a card only once", %{lib: lib} do
    a = "When {SELF} sparkles, draw a card."
    b = "When {SELF} sparkles, you gain 3 life."

    records =
      gap("two", [a, b]) ++
        gap("one", [a]) ++
        gap("blocked", [a], blockers: ["layout"]) ++
        gap("different", [a, "Unknown"]) ++
        gap("bad", ["When {SELF} sparkles, do the impossible."])

    rows = Candidates.rank(records, lib)
    assert rows == Candidates.rank(Enum.reverse(records), lib)
    row = find(rows, :trigger, "When {SELF} sparkles")
    assert row.cards == ["one", "two"]
    assert row.affected == ["bad", "blocked", "different", "one", "two"]
    assert "draw_card_singular" in row.templates
    refute "trigger_self_enters" in row.templates
  end

  test "probe preserves intervening conditions, event references and trailing restrictions", %{
    lib: lib
  } do
    records =
      gap("if", ["When {SELF} enters, if the sky is green, draw a card."]) ++
        gap("both", ["When {SELF} sparkles, if the sky is green, draw a card."]) ++
        gap("object", [
          "Whenever a creature you control sparkles, that creature gets +1/+1 until end of turn."
        ]) ++
        gap("cost", ["Polish a gem: Draw a card."]) ++
        gap("time", ["{T}: Draw a card. Activate only on holidays."]) ++
        gap("two", ["Polish a gem: Draw a card. Activate only on holidays."])

    rows = Candidates.rank(records, lib)
    assert find(rows, :condition, "if the sky is green").cards == ["if"]
    assert find(rows, :trigger, "Whenever a creature you control sparkles").cards == ["object"]
    assert find(rows, :cost, "Polish a gem").cards == ["cost"]
    assert find(rows, :restriction, "Activate only on holidays.").cards == ["time"]
  end

  test "spell context, subjects, wording and full sentence sequences", %{lib: lib} do
    records =
      gap("spell", ["Sparkle. Draw a card."], spell: true) ++
        gap("bad", ["Sparkle. Unrecognized."], spell: true) ++
        gap("static", ["Sparkle."]) ++
        gap("other", ["{T}: Sparkle."]) ++
        gap("subject", ["Destroy target shiny creature."], spell: true) ++
        gap(
          "word",
          ["Search your library for a card, put that card into your hand, then shuffle."],
          spell: true
        )

    rows = Candidates.rank(records, lib)
    assert find(rows, :effect, "sparkle").cards == ["other", "spell"]
    assert find(rows, :subject, "target shiny creature").cards == ["subject"]

    assert Enum.any?(
             rows,
             &(&1.kind == :wording and &1.cards == ["word"] and
                 "search_library_any_card_to_hand" in &1.templates)
           )
  end

  test "predicate hints distinguish grammar contexts", %{lib: lib} do
    text = "{T}: Draw a card. Activate only if a creature died this turn."
    rows = Candidates.rank(gap("a", [text]), lib)
    row = find(rows, :restriction, "Activate only if a creature died this turn.")
    assert row.cards == ["a"]
    assert :if_condition in row.predicates
    refute :activation_condition in row.predicates
  end

  test "missing context or missing lines fail before counting", %{lib: lib} do
    [card, line] = gap("x", ["Sparkle."])

    assert_raise ArgumentError, ~r/spell_card/, fn ->
      Candidates.rank([card, Map.delete(line, "spell_card")], lib)
    end

    assert_raise ArgumentError, ~r/Incomplete/, fn -> Candidates.rank([card], lib) end
  end

  test "confirmed rows credit the complete set of proposed dependencies once" do
    result = %{
      ok?: true,
      proposed_ids: MapSet.new(["a", "b"]),
      newly_compiling: [%{oracle_id: "x"}, %{oracle_id: "y"}],
      newly_matched: [
        %{oracle_id: "x", template_ids: ["modal:a", "old"]},
        %{oracle_id: "x", nested_template_ids: ["b", "a"]},
        %{oracle_id: "y", subject_template_ids: ["a"]},
        %{oracle_id: "blocked", template_ids: ["a"]}
      ]
    }

    assert [
             %{component: "a", cards: ["y"], affected: ["blocked", "y"]},
             %{component: "a + b", cards: ["x"]}
           ] = Candidates.confirmed(result)
  end

  @tag :tmp_dir
  test "CLI preserves default TSV and emits structured JSON with top limit", %{tmp_dir: dir} do
    file = Path.join(dir, "report.jsonl")

    File.write!(
      file,
      Enum.map(gap("a", ["Polish a gem: Draw a card."]), &[JSON.encode!(&1), "\n"])
    )

    assert ExUnit.CaptureIO.capture_io(fn -> TaskCLI.run([file]) end) ==
             "potential_cards\taffected_cards\tunmatched_family\n1\t1\tPolish a gem: Draw a card.\n"

    output =
      ExUnit.CaptureIO.capture_io(fn ->
        TaskCLI.run([file, "--structural", "--json", "--top", "1"])
      end)

    assert %{"cards" => ["a"], "mode" => "estimated", "kind" => "cost"} = JSON.decode!(output)
    assert_raise Mix.Error, fn -> TaskCLI.run([file, "--proposed", "missing"]) end
  end
end
