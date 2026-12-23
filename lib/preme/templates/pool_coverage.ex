defmodule Preme.Templates.PoolCoverage do
  @moduledoc """
  Parallel, deterministic, non-short-circuiting coverage and blocker analysis
  over any `%Preme.CardPool{}` (`:foundations`, `:vintage`, etc.).

  For every card in the pool, checks layout support, multi-face layout rules,
  per-face type lines, mana costs, creature/planeswalker/battle stats,
  ability-by-ability template matching, and post-match face finalization via
  `Preme.CardLoader.finalize_face/2`, computing deterministic IR fingerprints
  for cards that compile without blockers or unmatched abilities.

  Outputs include an in-memory `report()`, machine-readable JSONL records (one
  per card, one per ability), directory exports (`cards.jsonl`,
  `abilities.jsonl`, `summary.json`), and a human-readable stdout summary.
  """

  alias Preme.CardLoader
  alias Preme.CardPool
  alias Preme.ManaCost
  alias Preme.Templates.CreatureTypes
  alias Preme.Templates.Fingerprint
  alias Preme.Templates.Loader.Library
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer

  @chunk_size 250

  @typedoc """
  Structured non-ability compilation blocker map (string-keyed for direct JSON
  serialization), tagged by `"kind"` (`"layout"`, `"type_line"`,
  `"mana_symbol"`, `"stat"`, or a post-match `CardLoader.finalize_face/2`
  issue).
  """
  @type blocker :: map()

  @typedoc """
  Per-ability matching result emitted for every normalized ability line on a
  card face.

  `:compiled` and `:subject_breakdowns` are populated only when
  `keep_compiled?: true` is passed to `analyze/3` or `analyze_card/4`.
  """
  @type ability_result :: %{
          oracle_id: String.t(),
          card_name: String.t(),
          layout: String.t(),
          face_index: non_neg_integer(),
          face_name: String.t(),
          line: pos_integer(),
          raw: String.t(),
          normalized: String.t(),
          spell_card?: boolean(),
          matched?: boolean(),
          stage: atom() | nil,
          template_ids: [String.t()],
          subject_template_ids: [String.t()],
          nested_template_ids: [String.t()],
          subject_breakdowns: [map()],
          line_template_ids: %{optional(pos_integer()) => [String.t()]},
          ir_fingerprint: String.t() | nil,
          compiled: map() | nil
        }

  @typedoc """
  Non-short-circuiting compilation and ability-matching analysis for a single
  card. `compiles?` is `true` only when both `blockers` and
  `abilities_unmatched` are zero.
  """
  @type card_result :: %{
          oracle_id: String.t(),
          name: String.t(),
          layout: String.t(),
          foundations?: boolean(),
          compiles?: boolean(),
          ir_fingerprint: String.t() | nil,
          face_count: pos_integer(),
          abilities_total: non_neg_integer(),
          abilities_matched: non_neg_integer(),
          abilities_unmatched: non_neg_integer(),
          blockers: [blocker()],
          abilities: [ability_result()]
        }

  @typedoc "Full pool-analysis report returned by `analyze/3`."
  @type report :: %{
          pool: atom(),
          pool_stats: CardPool.stats(),
          library_version: String.t(),
          library_digest: String.t(),
          elapsed_ms: non_neg_integer(),
          cards: [card_result()],
          summary: map()
        }

  @doc """
  Analyzes every card, face, and normalized ability in `pool` against `library`
  in deterministic chunked parallel workers. Never stops at the first unmatched
  ability or blocker.

  Options:
    * `:foundations_ids` — `MapSet.t(String.t())` of Foundations `oracle_id`s (default empty)
    * `:top` — number of top unmatched abilities to include in summary (default `20`)
    * `:concurrency` — worker count (default `System.schedulers_online()`)
    * `:keep_compiled?` — retain compiled IR maps on ability results (default `false` to save memory)
  """
  @spec analyze(CardPool.t(), Library.t(), keyword()) :: report()
  def analyze(%CardPool{} = pool, %Library{} = library, opts \\ []) do
    t0 = System.monotonic_time(:millisecond)
    fdn_ids = Keyword.get(opts, :foundations_ids, MapSet.new())
    top_n = Keyword.get(opts, :top, 20)
    concurrency = Keyword.get(opts, :concurrency, System.schedulers_online())
    keep_compiled? = Keyword.get(opts, :keep_compiled?, false)

    card_results =
      pool.cards
      |> Enum.chunk_every(@chunk_size)
      |> Task.async_stream(
        fn chunk ->
          Enum.map(chunk, &analyze_card(&1, library, fdn_ids, keep_compiled?))
        end,
        max_concurrency: concurrency,
        ordered: true,
        timeout: :infinity
      )
      |> Enum.flat_map(fn {:ok, chunk_res} -> chunk_res end)

    elapsed_ms = System.monotonic_time(:millisecond) - t0
    summary = build_summary(pool, library, card_results, elapsed_ms, top_n)

    %{
      pool: pool.name,
      pool_stats: pool.stats,
      library_version: library.library_version,
      library_digest: library.digest,
      elapsed_ms: elapsed_ms,
      cards: card_results,
      summary: summary
    }
  end

  @doc """
  Analyzes a single raw Scryfall card map against `library` without
  short-circuiting on blockers or unmatched abilities.

  Pass `keep_compiled?: true` to retain compiled IR maps and subject-grammar
  breakdowns on each returned `ability_result()`.
  """
  @spec analyze_card(map(), Library.t(), MapSet.t(String.t()), boolean()) :: card_result()
  def analyze_card(raw, %Library{} = library, fdn_ids \\ MapSet.new(), keep_compiled? \\ false)
      when is_map(raw) do
    oracle_id = Map.get(raw, "oracle_id") || ""
    name = Map.get(raw, "name") || ""
    layout = Map.get(raw, "layout") || ""
    faces = extract_faces(raw)

    layout_blockers =
      if CardLoader.supported_layout?(layout),
        do: [],
        else: [%{"kind" => "layout", "layout" => layout}]

    {face_analyses, _final_offset} =
      faces
      |> Enum.with_index()
      |> Enum.map_reduce(0, fn {face, idx}, line_offset ->
        res =
          analyze_face(face, idx, line_offset, oracle_id, name, layout, library, keep_compiled?)

        {res, line_offset + res.raw_line_count}
      end)

    multiface_guard_blockers = check_multiface_layout_blockers(layout, face_analyses)
    abilities = Enum.flat_map(face_analyses, & &1.abilities)
    face_blockers = Enum.flat_map(face_analyses, & &1.blockers)
    blockers = layout_blockers ++ multiface_guard_blockers ++ face_blockers

    matched_count = Enum.count(abilities, & &1.matched?)
    total_count = length(abilities)
    unmatched_count = total_count - matched_count
    compiles? = blockers == [] and unmatched_count == 0

    ir_fingerprint =
      if compiles? do
        face_compiled_lists = Enum.map(face_analyses, & &1.compiled_abilities)
        Fingerprint.ir_hash(face_compiled_lists)
      else
        nil
      end

    %{
      oracle_id: oracle_id,
      name: name,
      layout: layout,
      foundations?: MapSet.member?(fdn_ids, oracle_id),
      compiles?: compiles?,
      ir_fingerprint: ir_fingerprint,
      face_count: length(faces),
      abilities_total: total_count,
      abilities_matched: matched_count,
      abilities_unmatched: unmatched_count,
      blockers: blockers,
      abilities: abilities
    }
  end

  @doc """
  Extracts normalized face maps from a single-faced or multi-faced Scryfall
  card record, falling back to diagnostic face extraction for unsupported
  layouts so ability text can still be analyzed.
  """
  @spec extract_faces(map()) :: [map()]
  def extract_faces(raw) when is_map(raw) do
    case CardLoader.face_input(raw) do
      {:multi, faces} -> Enum.map(faces, &face_fields/1)
      :single -> [face_fields(raw)]
      :invalid -> [face_fields(raw)]
      :unsupported -> diagnostic_faces(raw)
    end
  end

  # Unsupported layouts can still provide useful text for template analysis.
  defp diagnostic_faces(%{"card_faces" => [_ | _] = faces} = raw) do
    faces
    |> Enum.with_index()
    |> Enum.map(fn {face, idx} ->
      face = if is_map(face), do: face, else: %{}

      face
      |> Map.put("name", face["name"] || raw["name"])
      |> Map.put("type_line", face["type_line"] || raw["type_line"])
      |> Map.put("mana_cost", face["mana_cost"] || if(idx == 0, do: raw["mana_cost"]))
      |> face_fields()
    end)
  end

  defp diagnostic_faces(raw), do: [face_fields(raw)]

  defp face_fields(raw) do
    %{
      "name" => raw["name"] || "",
      "type_line" => raw["type_line"] || "",
      "mana_cost" => raw["mana_cost"] || "",
      "power" => raw["power"],
      "toughness" => raw["toughness"],
      "loyalty" => raw["loyalty"],
      "defense" => raw["defense"],
      "oracle_text" => raw["oracle_text"] || ""
    }
  end

  @doc "Encodes a single card result as a JSONL object map."
  @spec card_to_json_map(card_result()) :: map()
  def card_to_json_map(card) do
    %{
      "record" => "card",
      "oracle_id" => card.oracle_id,
      "name" => card.name,
      "layout" => card.layout,
      "foundations" => card.foundations?,
      "compiles" => card.compiles?,
      "ir_fingerprint" => card.ir_fingerprint,
      "face_count" => card.face_count,
      "abilities_total" => card.abilities_total,
      "abilities_matched" => card.abilities_matched,
      "abilities_unmatched" => card.abilities_unmatched,
      "blockers" => card.blockers
    }
  end

  @doc """
  Encodes a single `ability_result()` as a string-keyed JSONL object map
  (omitting compiled IR maps and subject breakdowns to keep JSONL output
  compact).
  """
  @spec ability_to_json_map(ability_result()) :: map()
  def ability_to_json_map(ab) do
    %{
      "record" => "ability",
      "oracle_id" => ab.oracle_id,
      "card_name" => ab.card_name,
      "layout" => ab.layout,
      "face_index" => ab.face_index,
      "face_name" => ab.face_name,
      "line" => ab.line,
      "raw" => ab.raw,
      "normalized" => ab.normalized,
      "spell_card" => ab.spell_card?,
      "matched" => ab.matched?,
      "validation_error" => Map.get(ab, :validation_error),
      "stage" => if(ab.stage, do: Atom.to_string(ab.stage), else: nil),
      "template_ids" => ab.template_ids,
      "subject_template_ids" => Map.get(ab, :subject_template_ids, []),
      "nested_template_ids" => Map.get(ab, :nested_template_ids, []),
      "ir_fingerprint" => ab.ir_fingerprint
    }
  end

  @doc """
  Writes `cards.jsonl`, `abilities.jsonl`, and `summary.json` into `out_dir`.
  """
  @spec write_out_dir(report(), Path.t()) :: :ok
  def write_out_dir(report, out_dir) when is_binary(out_dir) do
    File.mkdir_p!(out_dir)

    cards_lines =
      Enum.map(report.cards, fn card ->
        JSON.encode!(card_to_json_map(card)) <> "\n"
      end)

    abilities_lines =
      for card <- report.cards, ab <- card.abilities do
        JSON.encode!(ability_to_json_map(ab)) <> "\n"
      end

    File.write!(Path.join(out_dir, "cards.jsonl"), cards_lines)
    File.write!(Path.join(out_dir, "abilities.jsonl"), abilities_lines)
    File.write!(Path.join(out_dir, "summary.json"), JSON.encode!(report.summary) <> "\n")
    :ok
  end

  @doc """
  Writes combined JSONL lines (card records followed by ability records) to `path`
  (or prints to stdout when `path == "-"`).
  """
  @spec write_combined_jsonl(report(), Path.t()) :: :ok
  def write_combined_jsonl(report, "-") do
    Enum.each(report.cards, fn card ->
      IO.puts(JSON.encode!(card_to_json_map(card)))

      Enum.each(card.abilities, fn ab ->
        IO.puts(JSON.encode!(ability_to_json_map(ab)))
      end)
    end)

    :ok
  end

  def write_combined_jsonl(report, path) when is_binary(path) do
    File.mkdir_p!(Path.dirname(path))

    lines =
      Enum.flat_map(report.cards, fn card ->
        card_line = JSON.encode!(card_to_json_map(card)) <> "\n"

        ab_lines =
          Enum.map(card.abilities, fn ab ->
            JSON.encode!(ability_to_json_map(ab)) <> "\n"
          end)

        [card_line | ab_lines]
      end)

    File.write!(path, lines)
    :ok
  end

  @doc "Formats the short human-readable summary for stdout."
  @spec format_summary(report()) :: String.t()
  def format_summary(%{summary: s}) do
    pct =
      if s["cards_total"] > 0,
        do: Float.round(s["cards_compiling"] * 100.0 / s["cards_total"], 1),
        else: 0.0

    elapsed_s = Float.round(s["elapsed_ms"] / 1000.0, 2)

    missing = Map.get(s, "missing_from_default_cards", 0)

    missing_warning =
      if missing > 0 do
        ["WARNING: #{missing} card(s) from oracle-cards were missing from default-cards"]
      else
        []
      end

    header =
      [
        "Pool: #{s["pool"]} (#{s["cards_total"]} cards, #{s["excluded_un_cards"]} Un-cards excluded, #{s["vintage_legal_or_restricted"]} Vintage legal/restricted)",
        "Template library: v#{s["library_version"]} (#{String.slice(s["library_digest"], 0, 19)}...)",
        "Elapsed: #{elapsed_s}s",
        "Cards compiling: #{s["cards_compiling"]}/#{s["cards_total"]} (#{pct}%)",
        "Cards with 0 unmatched abilities: #{s["cards_all_abilities_matched"]}/#{s["cards_total"]} (#{s["cards_with_unmatched_abilities"]} cards with unmatched abilities)",
        "Abilities: #{s["abilities_matched"]} matched, #{s["abilities_unmatched"]} unmatched (#{s["abilities_total"]} total)"
      ] ++ missing_warning

    blocker_lines = format_blocker_lines(s["blockers"])
    unmatched_lines = format_top_unmatched_lines(s["top_unmatched"])

    Enum.join(header ++ blocker_lines ++ unmatched_lines, "\n")
  end

  # --- Face & Blocker Analysis ---

  defp check_multiface_layout_blockers(layout, faces) do
    case CardLoader.check_faces(layout, faces) do
      :ok -> []
      {:unsupported, {_, reason}} -> [%{"kind" => "layout", "layout" => to_string(reason)}]
    end
  end

  defp analyze_face(face, idx, line_offset, oracle_id, card_name, layout, library, keep_compiled?) do
    face_name = Map.get(face, "name") || ""
    type_line = Map.get(face, "type_line") || ""
    mana_cost = Map.get(face, "mana_cost") || ""
    oracle_text = Map.get(face, "oracle_text") || ""
    raw_line_count = oracle_text |> String.split(~r/\r?\n/, trim: true) |> length()

    {supertypes, types, subtypes, type_blockers} = parse_face_types(type_line, layout, idx)
    spell_card? = :instant in types or :sorcery in types

    mana_blockers = check_face_mana_cost(mana_cost, idx)

    stats = %{
      power: CardLoader.parse_stat(face["power"]),
      toughness: CardLoader.parse_stat(face["toughness"]),
      loyalty: CardLoader.parse_stat(face["loyalty"]),
      defense: CardLoader.parse_stat(face["defense"]),
      station_pt: nil
    }

    stat_blockers =
      for {field, _, text} <- CardLoader.stat_issues(stats),
          do: %{
            "kind" => "stat",
            "face_index" => idx,
            "stat" => Atom.to_string(field),
            "value" => text
          }

    norm_abilities =
      Normalizer.normalize(oracle_text, %{
        name: face_name,
        supertypes: supertypes,
        types: types,
        subtypes: subtypes,
        type_line: type_line
      })

    {ab_results, compiled_list, all_matched?} =
      match_face_abilities(
        norm_abilities,
        library,
        spell_card?,
        %{
          oracle_id: oracle_id,
          card_name: card_name,
          layout: layout,
          face_index: idx,
          face_name: face_name
        },
        keep_compiled?
      )

    {folded_compiled, post_match_blockers} =
      if all_matched? do
        {_, folded, issues} = CardLoader.finalize_face(stats, compiled_list)

        blockers =
          for issue <- issues do
            kind = if is_tuple(issue), do: elem(issue, 0), else: issue
            %{"kind" => Atom.to_string(kind), "face_index" => idx}
          end

        {CardLoader.offset_ability_lines(folded, line_offset), blockers}
      else
        {compiled_list, []}
      end

    %{
      abilities: ab_results,
      compiled_abilities: folded_compiled,
      subtypes: subtypes,
      raw_line_count: raw_line_count,
      blockers: type_blockers ++ mana_blockers ++ stat_blockers ++ post_match_blockers
    }
  end

  defp parse_face_types(type_line, layout, face_idx) do
    case CardLoader.parse_type_line(type_line, layout) do
      {:ok, supertypes, types, subtypes} ->
        {supertypes, types, subtypes, []}

      {:unsupported, reason} ->
        # Extract minimal fallback metadata so normalization and ability matching
        # can still run on cards with unsupported type lines.
        {left, right} = CardLoader.split_type_line(type_line)
        words = String.split(left, ~r/\s+/, trim: true)
        supertypes = if "Legendary" in words, do: [:legendary], else: []

        subtypes =
          right
          |> String.split(~r/\s+/, trim: true)
          |> CreatureTypes.merge_multiword_tokens()

        types =
          []
          |> maybe_prepend(:instant, "Instant" in words)
          |> maybe_prepend(:sorcery, "Sorcery" in words)

        blocker = %{
          "kind" => "type_line",
          "face_index" => face_idx,
          "type_line" => type_line,
          "reason" => inspect(reason)
        }

        {supertypes, types, subtypes, [blocker]}
    end
  end

  defp maybe_prepend(list, item, true), do: [item | list]
  defp maybe_prepend(list, _item, false), do: list

  defp check_face_mana_cost("", _face_idx), do: []

  defp check_face_mana_cost(raw_cost, face_idx) when is_binary(raw_cost) do
    case ManaCost.parse(raw_cost) do
      {:ok, _cost} ->
        []

      {:error, {:invalid_mana_cost_string, _}} ->
        [
          %{
            "kind" => "mana_symbol",
            "face_index" => face_idx,
            "mana_cost" => raw_cost,
            "symbols" => [raw_cost],
            "reason" => "invalid_mana_cost_string"
          }
        ]

      {:error, _reason} ->
        bad_symbols =
          Regex.scan(~r/\{([^}]+)\}/, raw_cost)
          |> Enum.map(fn [full, sym] -> {full, sym} end)
          |> Enum.reject(fn {full, _sym} -> match?({:ok, _}, ManaCost.parse(full)) end)
          |> Enum.map(&elem(&1, 1))
          |> Enum.uniq()

        symbols = if bad_symbols == [], do: [raw_cost], else: bad_symbols

        [
          %{
            "kind" => "mana_symbol",
            "face_index" => face_idx,
            "mana_cost" => raw_cost,
            "symbols" => symbols
          }
        ]
    end
  end

  defp check_face_mana_cost(raw_cost, face_idx) do
    [
      %{
        "kind" => "mana_symbol",
        "face_index" => face_idx,
        "mana_cost" => inspect(raw_cost),
        "symbols" => [inspect(raw_cost)],
        "reason" => "non_binary_mana_cost"
      }
    ]
  end

  defp match_face_abilities(norm_abilities, library, spell_card?, meta_ctx, keep_compiled?) do
    options = Matcher.card_options(norm_abilities, spell_card?)

    {rev_results, rev_compiled, all_ok?} =
      Enum.reduce(norm_abilities, {[], [], true}, fn ab, {res_acc, comp_acc, ok?} ->
        case Matcher.match_with_reason(library, ab, options) do
          {:ok, compiled, meta} ->
            item = %{
              oracle_id: meta_ctx.oracle_id,
              card_name: meta_ctx.card_name,
              layout: meta_ctx.layout,
              face_index: meta_ctx.face_index,
              face_name: meta_ctx.face_name,
              line: ab.line,
              raw: ab.raw,
              normalized: ab.text,
              spell_card?: spell_card?,
              matched?: true,
              stage: meta.stage,
              template_ids: meta.template_ids,
              subject_template_ids: Map.get(meta, :subject_template_ids, []),
              nested_template_ids: Map.get(meta, :nested_template_ids, []),
              subject_breakdowns:
                if(keep_compiled?, do: Map.get(meta, :subject_breakdowns, []), else: []),
              line_template_ids: Map.get(meta, :line_template_ids, %{}),
              ir_fingerprint: Fingerprint.ir_hash(compiled),
              compiled: if(keep_compiled?, do: compiled, else: nil)
            }

            {[item | res_acc], [compiled | comp_acc], ok?}

          failure ->
            item = %{
              validation_error:
                case failure do
                  {:invalid_ability, reason} -> inspect(reason)
                  :nomatch -> nil
                end,
              oracle_id: meta_ctx.oracle_id,
              card_name: meta_ctx.card_name,
              layout: meta_ctx.layout,
              face_index: meta_ctx.face_index,
              face_name: meta_ctx.face_name,
              line: ab.line,
              raw: ab.raw,
              normalized: ab.text,
              spell_card?: spell_card?,
              matched?: false,
              stage: nil,
              template_ids: [],
              subject_template_ids: [],
              nested_template_ids: [],
              subject_breakdowns: [],
              line_template_ids: %{},
              ir_fingerprint: nil,
              compiled: nil
            }

            {[item | res_acc], comp_acc, false}
        end
      end)

    {Enum.reverse(rev_results), Enum.reverse(rev_compiled), all_ok?}
  end

  # --- Summary Aggregation ---

  defp build_summary(pool, library, card_results, elapsed_ms, top_n) do
    init = %{
      compiling: 0,
      all_ab_matched: 0,
      with_unmatched: 0,
      ab_total: 0,
      ab_matched: 0,
      ab_unmatched: 0,
      blocker_kinds: %{},
      layouts: %{},
      mana_symbols: %{},
      unmatched_by_text: %{}
    }

    acc = Enum.reduce(card_results, init, &accumulate_card_stats/2)

    top_unmatched =
      acc.unmatched_by_text
      |> Enum.map(fn {text, card_set} -> %{"text" => text, "cards" => MapSet.size(card_set)} end)
      |> Enum.sort_by(fn %{"text" => t, "cards" => c} -> {-c, t} end)
      |> Enum.take(top_n)

    %{
      "pool" => Atom.to_string(pool.name),
      "cards_total" => length(card_results),
      "vintage_legal_or_restricted" => pool.stats.vintage_legal_or_restricted,
      "excluded_un_cards" => pool.stats.excluded_un_cards,
      "missing_from_default_cards" => Map.get(pool.stats, :missing_from_default_cards, 0),
      "library_version" => library.library_version,
      "library_digest" => library.digest,
      "elapsed_ms" => elapsed_ms,
      "cards_compiling" => acc.compiling,
      "cards_all_abilities_matched" => acc.all_ab_matched,
      "cards_with_unmatched_abilities" => acc.with_unmatched,
      "abilities_total" => acc.ab_total,
      "abilities_matched" => acc.ab_matched,
      "abilities_unmatched" => acc.ab_unmatched,
      "blockers" => %{
        "by_kind" => acc.blocker_kinds,
        "layouts" => rank_counts(acc.layouts, 15),
        "mana_symbols" => rank_counts(acc.mana_symbols, 15)
      },
      "top_unmatched" => top_unmatched
    }
  end

  defp accumulate_card_stats(card, acc) do
    {bk, lays, syms} =
      Enum.reduce(
        card.blockers,
        {acc.blocker_kinds, acc.layouts, acc.mana_symbols},
        &accumulate_blocker/2
      )

    unmatched_map =
      Enum.reduce(card.abilities, acc.unmatched_by_text, fn ab, u_map ->
        accumulate_unmatched_ability(ab, card.oracle_id, u_map)
      end)

    %{
      compiling: acc.compiling + if(card.compiles?, do: 1, else: 0),
      all_ab_matched: acc.all_ab_matched + if(card.abilities_unmatched == 0, do: 1, else: 0),
      with_unmatched: acc.with_unmatched + if(card.abilities_unmatched > 0, do: 1, else: 0),
      ab_total: acc.ab_total + card.abilities_total,
      ab_matched: acc.ab_matched + card.abilities_matched,
      ab_unmatched: acc.ab_unmatched + card.abilities_unmatched,
      blocker_kinds: bk,
      layouts: lays,
      mana_symbols: syms,
      unmatched_by_text: unmatched_map
    }
  end

  defp accumulate_blocker(b, {bk_m, l_m, s_m}) do
    kind = Map.fetch!(b, "kind")
    next_bk = Map.update(bk_m, kind, 1, &(&1 + 1))

    next_l =
      if kind == "layout",
        do: Map.update(l_m, Map.fetch!(b, "layout"), 1, &(&1 + 1)),
        else: l_m

    next_s = accumulate_mana_symbol_blocker(kind, b, s_m)
    {next_bk, next_l, next_s}
  end

  defp accumulate_mana_symbol_blocker("mana_symbol", b, s_m) do
    Enum.reduce(Map.get(b, "symbols", []), s_m, fn sym, sm ->
      Map.update(sm, sym, 1, &(&1 + 1))
    end)
  end

  defp accumulate_mana_symbol_blocker(_kind, _b, s_m), do: s_m

  defp accumulate_unmatched_ability(%{matched?: true}, _oid, u_map), do: u_map

  defp accumulate_unmatched_ability(ab, oid, u_map) do
    Map.update(u_map, ab.normalized, MapSet.new([oid]), &MapSet.put(&1, oid))
  end

  defp rank_counts(map, limit) do
    map
    |> Enum.sort_by(fn {k, v} -> {-v, k} end)
    |> Enum.take(limit)
    |> Enum.map(fn {k, v} -> %{"key" => k, "count" => v} end)
  end

  defp format_blocker_lines(blockers) do
    by_kind = Map.get(blockers, "by_kind", %{})

    if map_size(by_kind) == 0 do
      ["Blockers: none"]
    else
      kind_str =
        by_kind
        |> Enum.sort_by(fn {k, v} -> {-v, k} end)
        |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{v}" end)

      lay_str =
        blockers
        |> Map.get("layouts", [])
        |> Enum.take(8)
        |> Enum.map_join(", ", fn %{"key" => k, "count" => v} -> "#{k}=#{v}" end)

      sym_str =
        blockers
        |> Map.get("mana_symbols", [])
        |> Enum.take(8)
        |> Enum.map_join(", ", fn %{"key" => k, "count" => v} -> "{#{k}}=#{v}" end)

      lines = ["Blockers: #{kind_str}"]
      lines = if lay_str != "", do: lines ++ ["  Top layout blockers: #{lay_str}"], else: lines
      if sym_str != "", do: lines ++ ["  Top mana-symbol blockers: #{sym_str}"], else: lines
    end
  end

  defp format_top_unmatched_lines([]), do: []

  defp format_top_unmatched_lines(items) do
    ["", "Top unmatched normalized abilities (by distinct cards):"] ++
      Enum.map(items, fn %{"text" => text, "cards" => count} ->
        "  #{String.pad_leading(Integer.to_string(count), 4)} cards  #{text}"
      end)
  end
end
