defmodule Preme.Templates.Coverage do
  @moduledoc """
  Measures template library matching coverage across the Foundations baseline
  dataset (`data/derived/fdn.json`).

  Classifies the Foundations dataset's 517 cards, 30 tokens, 2 emblems, and 1
  copy placeholder via `Preme.Templates.Checker.classify_fdn_tokens/1`, matches
  every normalized ability against a `%Preme.Templates.Loader.Library{}`, and
  ranks the top matched and unmatched normalized abilities by distinct card
  count.

  This module measures ability-level template matching only. For full card
  compilation analysis including layout, type-line, mana-cost, and stat
  blockers across arbitrary card pools, use `Preme.Templates.PoolCoverage`.
  """

  alias Preme.Templates.Checker
  alias Preme.Templates.Loader.Library
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer

  @doc """
  Computes a structured coverage report map for `library` against the decoded
  Foundations dataset `fdn`.

  Options:
    * `:top` — maximum entries to include in `:top_matched` and `:top_unmatched`
      (default `20`)

  The returned map contains `:version`, `:library_counts`, `:cards`, `:tokens`,
  `:emblems`, `:placeholders`, `:top_matched`, and `:top_unmatched`.
  """
  @spec report(Library.t(), map(), keyword()) :: map()
  def report(%Library{} = library, fdn, opts \\ []) when is_map(fdn) do
    top_n = Keyword.get(opts, :top, 20)
    cards = Map.get(fdn, "cards", [])
    {tokens, emblems, placeholders} = Checker.classify_fdn_tokens(Map.get(fdn, "tokens", []))

    card_stats = analyze_group(library, cards)
    token_stats = analyze_group(library, tokens)
    emblem_stats = analyze_group(library, emblems)

    %{
      version: %{
        schema_version: library.schema_version,
        library_version: library.library_version,
        digest: library.digest
      },
      library_counts: %{
        keywords: length(library.keyword_list),
        subjects: length(library.subjects),
        prefixes: length(library.prefixes),
        clauses: length(library.clauses),
        abilities: length(library.abilities)
      },
      cards: %{
        total: length(cards),
        fully_matched: card_stats.fully_matched,
        abilities_matched: card_stats.abilities_matched,
        abilities_unmatched: card_stats.abilities_unmatched,
        matched_names: card_stats.matched_names
      },
      tokens: %{
        total: length(tokens),
        fully_matched: token_stats.fully_matched
      },
      emblems: %{
        total: length(emblems),
        fully_matched: emblem_stats.fully_matched
      },
      placeholders: length(placeholders),
      top_matched: rank_by_card_count(card_stats.matched_by_text, top_n),
      top_unmatched: rank_by_card_count(card_stats.unmatched_by_text, top_n)
    }
  end

  @doc """
  Formats a coverage report map produced by `report/3` as a human-readable
  multi-line summary string.
  """
  @spec format(map()) :: String.t()
  def format(rep) when is_map(rep) do
    pct =
      if rep.cards.total > 0,
        do: Float.round(rep.cards.fully_matched * 100.0 / rep.cards.total, 1),
        else: 0.0

    lc = rep.library_counts

    header = [
      "Template library: v#{rep.version.library_version} (schema #{rep.version.schema_version}, #{String.slice(rep.version.digest, 0, 19)}...)",
      "Libraries: keywords=#{lc.keywords}, subjects=#{lc.subjects}, prefixes=#{lc.prefixes}, clauses=#{lc.clauses}, abilities=#{lc.abilities}",
      "Foundations cards fully matched: #{rep.cards.fully_matched}/#{rep.cards.total} (#{pct}%)",
      "Foundations tokens fully matched: #{rep.tokens.fully_matched}/#{rep.tokens.total} (emblems: #{rep.emblems.fully_matched}/#{rep.emblems.total}, placeholders: #{rep.placeholders})",
      "Card abilities: #{rep.cards.abilities_matched} matched, #{rep.cards.abilities_unmatched} unmatched"
    ]

    matched_lines =
      ["", "Top matched abilities (by Foundations cards):"] ++
        Enum.map(rep.top_matched, fn {text, count, tids} ->
          "  #{String.pad_leading(Integer.to_string(count), 3)} cards  #{text}  [#{Enum.join(tids, " + ")}]"
        end)

    unmatched_lines =
      ["", "Top unmatched abilities (by Foundations cards):"] ++
        Enum.map(rep.top_unmatched, fn {text, count, _} ->
          "  #{String.pad_leading(Integer.to_string(count), 3)} cards  #{text}"
        end)

    Enum.join(header ++ matched_lines ++ unmatched_lines, "\n")
  end

  # --- Helpers ---

  defp analyze_group(library, records) do
    init = %{
      fully_matched: 0,
      abilities_matched: 0,
      abilities_unmatched: 0,
      matched_names: [],
      matched_by_text: %{},
      unmatched_by_text: %{}
    }

    Enum.reduce(records, init, &analyze_record(&1, &2, library))
  end

  defp analyze_record(rec, acc, library) do
    %{name: name, abilities: norm_abilities, spell_card?: spell_card?} = Normalizer.record(rec)

    init_ab = {
      true,
      acc.abilities_matched,
      acc.abilities_unmatched,
      acc.matched_by_text,
      acc.unmatched_by_text
    }

    options = Matcher.card_options(norm_abilities, spell_card?)

    {all_ok?, matched_c, unmatched_c, m_map, u_map} =
      Enum.reduce(
        norm_abilities,
        init_ab,
        &record_ability_match(&1, &2, library, name, options)
      )

    %{
      fully_matched: acc.fully_matched + if(all_ok?, do: 1, else: 0),
      abilities_matched: matched_c,
      abilities_unmatched: unmatched_c,
      matched_names: if(all_ok?, do: [name | acc.matched_names], else: acc.matched_names),
      matched_by_text: m_map,
      unmatched_by_text: u_map
    }
  end

  defp record_ability_match(ab, {ok?, mc, uc, mm, um}, library, name, options) do
    case Matcher.match(library, ab, options) do
      {:ok, _compiled, meta} ->
        {ok?, mc + 1, uc, record_text_hit(mm, ab.text, name, meta.template_ids), um}

      :nomatch ->
        {false, mc, uc + 1, mm, record_text_hit(um, ab.text, name, [])}
    end
  end

  defp record_text_hit(map, text, name, tids) do
    Map.update(map, text, {MapSet.new([name]), tids}, fn {set, existing_tids} ->
      {MapSet.put(set, name), existing_tids}
    end)
  end

  defp rank_by_card_count(by_text, limit) do
    by_text
    |> Enum.map(fn {text, {card_set, tids}} -> {text, MapSet.size(card_set), tids} end)
    |> Enum.sort_by(fn {text, count, _tids} -> {-count, text} end)
    |> Enum.take(limit)
  end
end
