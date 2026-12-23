defmodule Preme.Templates.WaveOrder do
  @moduledoc """
  Greedy wave-order planner for staged template additions kept in a YAML file
  outside `templates/` (such as `data/pass/wave-proposed.yaml`).

  Given a proposed additions file and a `%Preme.CardPool{}`, compares base vs.
  merged compilation across the pool and computes:
    * `order` — every staged entry (prefixes, clauses, abilities, flat subjects,
      subject parts, combinators, and keywords) ordered greedily by how many
      additional pool cards compile immediately when that entry is added after
      prior entries (breaking ties by cards reduced from two remaining
      dependencies to one, total remaining dependent cards, pool-wide matched
      ability count, and ID). Co-required bridge entries appear as needed to
      unlock multi-entry cards; entries that complete no card at any step are
      placed last ordered by matched pool ability count.
    * `cards` — every pool card that the staged set makes compile, with the rank
      at which it completes and the staged entries it requires.

  For each completing step, picks a canonical pool card to cite in a template
  scenario: a card that compiles in full with the entries up to that step, uses
  the entry on a normalized ability line shared by the most pool cards, and
  prefers cards with no card-specific ruling (`cards_sharing < 3`).
  """

  alias Preme.CardPool
  alias Preme.Templates
  alias Preme.Templates.DryRun
  alias Preme.Templates.Loader
  alias Preme.Templates.Loader.Library
  alias Preme.Templates.Matcher
  alias Preme.Templates.MeaningDump
  alias Preme.Templates.PoolCoverage

  @chunk_size 250

  @order_header [
    "rank",
    "id",
    "kind",
    "cards_completed",
    "cumulative_cards",
    "pool_abilities",
    "cite_card",
    "cite_oracle_id",
    "cite_line_cards",
    "cite_own_rulings"
  ]

  @cards_header [
    "rank",
    "name",
    "oracle_id",
    "own_rulings",
    "needed_entries"
  ]

  @typedoc """
  One ranked staged template entry in `result.order`, including immediate and
  cumulative completed-card counts plus the selected citation card (if any).
  """
  @type entry_row :: %{
          rank: pos_integer(),
          id: String.t(),
          kind: String.t(),
          cards_completed: non_neg_integer(),
          cumulative_cards: non_neg_integer(),
          pool_abilities: non_neg_integer(),
          cite_card: String.t() | nil,
          cite_oracle_id: String.t() | nil,
          cite_line_cards: non_neg_integer() | nil,
          cite_own_rulings: boolean() | nil
        }

  @typedoc "A newly compiling card row in `result.cards` with its completion rank and needed staged entries."
  @type card_row :: %{
          rank: pos_integer(),
          name: String.t(),
          oracle_id: String.t(),
          own_rulings?: boolean(),
          needed_entries: [String.t()]
        }

  @typedoc "Complete greedy wave-order plan returned by `build/3` and `compute/6`."
  @type result :: %{
          proposed_path: Path.t() | nil,
          pool: atom(),
          total_entries: non_neg_integer(),
          completing_entries: non_neg_integer(),
          bridge_entries: non_neg_integer(),
          non_completing_entries: non_neg_integer(),
          last_completing_rank: non_neg_integer(),
          newly_compiling_count: non_neg_integer(),
          cumulative_at_last_completing: non_neg_integer(),
          order: [entry_row()],
          cards: [card_row()]
        }

  @doc """
  Loads the base library and staged additions from `proposed_path`, analyzes `pool`,
  and computes the greedy wave order and per-card completion table.

  Options:
    * `:templates_dir` — base templates directory (default `Templates.default_dir()`)
    * `:root` — repo root for loading `data/derived/pool.json` (default `File.cwd!/0`)
    * `:pool_meta` — pre-loaded `%{oracle_id => %{rulings: [...]}}` map (optional)
    * `:concurrency` — parallel worker count (default `System.schedulers_online()`)
  """
  @spec build(Path.t(), CardPool.t(), keyword()) :: {:ok, result()} | {:error, term()}
  def build(proposed_path, %CardPool{} = pool, opts \\ []) when is_binary(proposed_path) do
    templates_dir = Keyword.get(opts, :templates_dir, Templates.default_dir())
    root = Keyword.get(opts, :root, File.cwd!())

    with :ok <- DryRun.validate_outside_templates_dir(proposed_path, templates_dir),
         {:ok, loaded} <- Loader.load_with_additions(templates_dir, proposed_path),
         {:ok, pool_meta} <- resolve_pool_meta(opts, root),
         {:ok, res} <-
           compute(
             loaded.base,
             loaded.merged,
             loaded.proposed_entries,
             loaded.proposed_ids,
             pool,
             Keyword.put(opts, :pool_meta, pool_meta)
           ) do
      {:ok, %{res | proposed_path: proposed_path}}
    end
  end

  @doc """
  Computes the greedy wave order directly from pre-loaded `base_lib`, `merged_lib`,
  `proposed_entries`, `proposed_ids`, and `pool`.

  Returns `{:error, {:newly_compiling_card_without_proposed_ids, cards}}` if any
  newly compiling card cannot be attributed to at least one proposed entry.
  """
  @spec compute(Library.t(), Library.t(), map(), MapSet.t(String.t()), CardPool.t(), keyword()) ::
          {:ok, result()} | {:error, term()}
  def compute(
        %Library{} = base_lib,
        %Library{} = merged_lib,
        proposed_entries,
        %MapSet{} = proposed_ids,
        %CardPool{} = pool,
        opts \\ []
      )
      when is_map(proposed_entries) do
    concurrency = Keyword.get(opts, :concurrency, System.schedulers_online())
    pool_meta = Keyword.get(opts, :pool_meta, %{})
    kinds_by_id = index_entry_kinds(proposed_entries)

    card_pairs = analyze_pool_pairs(pool.cards, base_lib, merged_lib, concurrency)
    line_card_counts = count_pool_cards_per_line(card_pairs)
    pool_ability_counts = count_pool_abilities_per_entry(card_pairs, proposed_ids)

    newly_cards =
      extract_newly_compiling_cards(card_pairs, proposed_ids, line_card_counts, pool_meta)

    with :ok <- validate_newly_compiling_cards(newly_cards) do
      {active_rows, completed_card_rows} =
        run_greedy_wave(newly_cards, kinds_by_id, pool_ability_counts)

      chosen_ids = MapSet.new(active_rows, & &1.id)
      last_cum = List.last(active_rows) |> then(&if(&1, do: &1.cumulative_cards, else: 0))

      trailing_rows =
        build_trailing_rows(
          proposed_ids,
          chosen_ids,
          kinds_by_id,
          pool_ability_counts,
          length(active_rows),
          last_cum
        )

      all_rows = active_rows ++ trailing_rows

      completing_entries = Enum.count(all_rows, &(&1.cards_completed > 0))
      bridge_entries = Enum.count(active_rows, &(&1.cards_completed == 0))
      non_completing_entries = length(trailing_rows)

      last_completing =
        all_rows
        |> Enum.filter(&(&1.cards_completed > 0))
        |> List.last()

      {:ok,
       %{
         proposed_path: nil,
         pool: pool.name,
         total_entries: length(all_rows),
         completing_entries: completing_entries,
         bridge_entries: bridge_entries,
         non_completing_entries: non_completing_entries,
         last_completing_rank: if(last_completing, do: last_completing.rank, else: 0),
         newly_compiling_count: length(newly_cards),
         cumulative_at_last_completing:
           if(last_completing, do: last_completing.cumulative_cards, else: 0),
         order: all_rows,
         cards: Enum.sort_by(completed_card_rows, &{&1.rank, &1.name, &1.oracle_id})
       }}
    end
  end

  @doc "Formats `result.order` as a deterministic tab-separated values string."
  @spec format_order_tsv(result()) :: String.t()
  def format_order_tsv(%{order: rows}) do
    header = Enum.join(@order_header, "\t")
    lines = Enum.map(rows, &format_order_row/1)
    Enum.join([header | lines], "\n") <> "\n"
  end

  @doc "Formats `result.cards` as a deterministic tab-separated values string."
  @spec format_cards_tsv(result()) :: String.t()
  def format_cards_tsv(%{cards: rows}) do
    header = Enum.join(@cards_header, "\t")
    lines = Enum.map(rows, &format_card_row/1)
    Enum.join([header | lines], "\n") <> "\n"
  end

  @doc """
  Validates that `out_path` does not target `templates/`, `oracle/`, or `lib/`
  under `root`, preventing planning outputs from overwriting source templates,
  scenarios, or engine code.
  """
  @spec validate_out_path(Path.t(), Path.t()) :: :ok | {:error, term()}
  def validate_out_path(out_path, root \\ File.cwd!())
      when is_binary(out_path) and is_binary(root) do
    expanded = Path.expand(out_path)

    bad =
      ["templates", "oracle", "lib"]
      |> Enum.map(&Path.expand(Path.join(root, &1)))
      |> Enum.find(fn dir -> expanded == dir or String.starts_with?(expanded, dir <> "/") end)

    if bad, do: {:error, {:forbidden_out_path, expanded, bad}}, else: :ok
  end

  @doc """
  Writes both `wave-order.tsv` and `wave-cards.tsv` to disk after verifying
  neither path targets `templates/`, `oracle/`, or `lib/` under `root`.
  """
  @spec write_tsvs(result(), Path.t(), Path.t(), keyword()) :: :ok | {:error, term()}
  def write_tsvs(result, order_path, cards_path, opts \\ [])
      when is_binary(order_path) and is_binary(cards_path) and is_list(opts) do
    root = Keyword.get(opts, :root, File.cwd!())

    with :ok <- validate_out_path(order_path, root),
         :ok <- validate_out_path(cards_path, root) do
      File.mkdir_p!(Path.dirname(order_path))
      File.mkdir_p!(Path.dirname(cards_path))
      File.write!(order_path, format_order_tsv(result))
      File.write!(cards_path, format_cards_tsv(result))
      :ok
    end
  end

  @doc "Formats a concise human-readable summary of the wave order."
  @spec format_summary(result()) :: String.t()
  def format_summary(res) do
    at_50 = cumulative_at(res.order, 50)
    at_100 = cumulative_at(res.order, 100)
    at_200 = cumulative_at(res.order, 200)

    [
      "Wave order: #{res.proposed_path || "(in-memory)"} (pool=#{res.pool})",
      "Staged entries:          #{res.total_entries}",
      "Entries completing >=1:  #{res.completing_entries} (+#{res.bridge_entries} co-required bridge entries, #{res.non_completing_entries} non-completing)",
      "Last completing rank:    #{res.last_completing_rank}",
      "Cards newly compiling:   #{res.newly_compiling_count}",
      "Cumulative at last step: #{res.cumulative_at_last_completing}",
      "Cumulative at 50/100/200: #{at_50} / #{at_100} / #{at_200}"
    ]
    |> Enum.join("\n")
  end

  @doc "Returns cumulative completed cards after the first `n` entries."
  @spec cumulative_at([entry_row()], pos_integer()) :: non_neg_integer()
  def cumulative_at([], _n), do: 0

  def cumulative_at(rows, n) when is_list(rows) and is_integer(n) and n > 0 do
    case Enum.at(rows, min(n, length(rows)) - 1) do
      nil -> 0
      row -> row.cumulative_cards
    end
  end

  # --- Pool Analysis ---

  defp resolve_pool_meta(opts, root) do
    case Keyword.fetch(opts, :pool_meta) do
      {:ok, meta} when is_map(meta) ->
        {:ok, meta}

      {:ok, other} ->
        {:error, {:invalid_pool_meta, other}}

      :error ->
        MeaningDump.load_pool_metadata(root)
    end
  end

  defp index_entry_kinds(proposed_entries) do
    kw_pairs =
      proposed_entries
      |> Map.get(:keywords, [])
      |> Enum.map(&{"keyword:#{&1.atom}", "keyword"})

    sp_pairs =
      proposed_entries
      |> Map.get(:subject_parts, [])
      |> Enum.map(fn part ->
        kind = if part.axis == :combinators, do: "combinator", else: "subject_part"
        {part.id, kind}
      end)

    section_pairs =
      Enum.flat_map(
        [
          {:subjects, "subject"},
          {:prefixes, "prefix"},
          {:clauses, "clause"},
          {:abilities, "ability"}
        ],
        fn {sec, label} ->
          proposed_entries
          |> Map.get(sec, [])
          |> Enum.map(&{&1.id, label})
        end
      )

    Map.new(kw_pairs ++ sp_pairs ++ section_pairs)
  end

  defp analyze_pool_pairs(cards, base_lib, merged_lib, concurrency) do
    cards
    |> Enum.chunk_every(@chunk_size)
    |> Task.async_stream(
      fn chunk ->
        Enum.map(chunk, fn raw ->
          b = PoolCoverage.analyze_card(raw, base_lib, MapSet.new(), false)
          m = PoolCoverage.analyze_card(raw, merged_lib, MapSet.new(), false)
          {b, m}
        end)
      end,
      max_concurrency: concurrency,
      ordered: true,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, items} -> items end)
  end

  defp count_pool_cards_per_line(card_pairs) do
    Enum.reduce(card_pairs, %{}, fn {_b, m}, acc ->
      m.abilities
      |> Enum.map(& &1.normalized)
      |> Enum.uniq()
      |> Enum.reduce(acc, fn norm, inner -> Map.update(inner, norm, 1, &(&1 + 1)) end)
    end)
  end

  defp count_pool_abilities_per_entry(card_pairs, proposed_ids) do
    Enum.reduce(card_pairs, %{}, fn {_b, m}, acc ->
      Enum.reduce(m.abilities, acc, fn ab, inner ->
        accumulate_ability_entry_uses(ab, proposed_ids, inner)
      end)
    end)
  end

  defp accumulate_ability_entry_uses(%{matched?: false}, _proposed_ids, acc), do: acc

  defp accumulate_ability_entry_uses(ab, proposed_ids, acc) do
    ab
    |> Matcher.all_used_template_ids()
    |> Enum.uniq()
    |> Enum.filter(&MapSet.member?(proposed_ids, &1))
    |> Enum.reduce(acc, fn id, inner -> Map.update(inner, id, 1, &(&1 + 1)) end)
  end

  defp extract_newly_compiling_cards(card_pairs, proposed_ids, line_card_counts, pool_meta) do
    for {b, m} <- card_pairs, not b.compiles? and m.compiles? do
      {needed_set, max_line_by_id} =
        collect_card_needed_entries(b.abilities, m.abilities, proposed_ids, line_card_counts)

      %{
        oracle_id: m.oracle_id,
        name: m.name,
        own_rulings?: card_has_own_ruling?(m.oracle_id, pool_meta),
        needed: needed_set,
        all_needed_sorted: needed_set |> MapSet.to_list() |> Enum.sort(),
        max_line_by_id: max_line_by_id
      }
    end
  end

  defp validate_newly_compiling_cards(newly_cards) do
    offenders =
      newly_cards
      |> Enum.filter(&(MapSet.size(&1.needed) == 0))
      |> Enum.map(&{&1.name, &1.oracle_id})
      |> Enum.sort()

    if offenders == [] do
      :ok
    else
      {:error, {:newly_compiling_card_without_proposed_ids, offenders}}
    end
  end

  defp collect_card_needed_entries(base_abs, merged_abs, proposed_ids, line_card_counts) do
    Enum.zip(base_abs, merged_abs)
    |> Enum.reduce({MapSet.new(), %{}}, fn pair, acc ->
      accumulate_card_needed_ability(pair, proposed_ids, line_card_counts, acc)
    end)
  end

  defp accumulate_card_needed_ability(
         {%{matched?: false}, %{matched?: true} = ma},
         proposed_ids,
         line_card_counts,
         acc
       ) do
    record_needed_ability(ma, proposed_ids, line_card_counts, acc)
  end

  defp accumulate_card_needed_ability(
         {%{matched?: true, ir_fingerprint: b_fp}, %{matched?: true, ir_fingerprint: m_fp} = ma},
         proposed_ids,
         line_card_counts,
         acc
       )
       when b_fp != m_fp do
    record_needed_ability(ma, proposed_ids, line_card_counts, acc)
  end

  defp accumulate_card_needed_ability(_pair, _proposed_ids, _line_card_counts, acc), do: acc

  defp record_needed_ability(ma, proposed_ids, line_card_counts, {need_acc, line_acc}) do
    line_cards = Map.get(line_card_counts, ma.normalized, 1)

    used =
      ma
      |> Matcher.all_used_template_ids()
      |> Enum.uniq()
      |> Enum.filter(&MapSet.member?(proposed_ids, &1))

    next_need = Enum.reduce(used, need_acc, &MapSet.put(&2, &1))

    next_line =
      Enum.reduce(used, line_acc, fn id, acc ->
        Map.update(acc, id, line_cards, &max(&1, line_cards))
      end)

    {next_need, next_line}
  end

  defp card_has_own_ruling?(oracle_id, pool_meta) do
    case Map.get(pool_meta, oracle_id) do
      %{rulings: rulings} when is_list(rulings) ->
        Enum.any?(rulings, fn r ->
          sharing = Map.get(r, :cards_sharing) || Map.get(r, "cards_sharing") || 0
          sharing < 3
        end)

      _ ->
        false
    end
  end

  # --- Greedy Wave Ordering ---

  defp run_greedy_wave(newly_cards, kinds_by_id, pool_ability_counts) do
    do_greedy_wave(newly_cards, kinds_by_id, pool_ability_counts, 0, 0, [], [])
  end

  defp do_greedy_wave([], _kinds_by_id, _pool_ability_counts, _rank, _cum, rows_acc, cards_acc) do
    {Enum.reverse(rows_acc), Enum.reverse(cards_acc)}
  end

  defp do_greedy_wave(
         remaining_cards,
         kinds_by_id,
         pool_ability_counts,
         rank,
         cum,
         rows_acc,
         cards_acc
       ) do
    stats = compute_remaining_entry_stats(remaining_cards)

    case pick_best_entry(stats, pool_ability_counts) do
      nil ->
        {Enum.reverse(rows_acc), Enum.reverse(cards_acc)}

      best_id ->
        next_rank = rank + 1

        {completed_now, still_remaining} =
          partition_completed_cards(remaining_cards, best_id)

        next_cum = cum + length(completed_now)
        cite = pick_citation_card(completed_now, best_id)

        row = %{
          rank: next_rank,
          id: best_id,
          kind: Map.get(kinds_by_id, best_id, "unknown"),
          cards_completed: length(completed_now),
          cumulative_cards: next_cum,
          pool_abilities: Map.get(pool_ability_counts, best_id, 0),
          cite_card: if(cite, do: cite.name, else: nil),
          cite_oracle_id: if(cite, do: cite.oracle_id, else: nil),
          cite_line_cards: if(cite, do: Map.fetch!(cite.max_line_by_id, best_id), else: nil),
          cite_own_rulings: if(cite, do: cite.own_rulings?, else: nil)
        }

        new_card_rows =
          Enum.map(completed_now, fn c ->
            %{
              rank: next_rank,
              name: c.name,
              oracle_id: c.oracle_id,
              own_rulings?: c.own_rulings?,
              needed_entries: c.all_needed_sorted
            }
          end)

        do_greedy_wave(
          still_remaining,
          kinds_by_id,
          pool_ability_counts,
          next_rank,
          next_cum,
          [row | rows_acc],
          Enum.reverse(new_card_rows) ++ cards_acc
        )
    end
  end

  defp compute_remaining_entry_stats(remaining_cards) do
    Enum.reduce(remaining_cards, %{}, &accumulate_card_entry_stats/2)
  end

  defp accumulate_card_entry_stats(card, acc) do
    sz = MapSet.size(card.needed)
    c1_inc = if sz == 1, do: 1, else: 0
    c2_inc = if sz == 2, do: 1, else: 0

    Enum.reduce(card.needed, acc, fn id, inner ->
      Map.update(inner, id, {c1_inc, c2_inc, 1}, fn {c1, c2, total} ->
        {c1 + c1_inc, c2 + c2_inc, total + 1}
      end)
    end)
  end

  defp pick_best_entry(stats, _pool_ability_counts) when map_size(stats) == 0, do: nil

  # Tie-break order: most immediate completions (`c1`), most cards reduced from
  # 2 remaining needs to 1 (`c2`), most total remaining dependent cards, highest
  # pool-wide matched ability count, then deterministic entry ID.
  defp pick_best_entry(stats, pool_ability_counts) do
    stats
    |> Enum.min_by(fn {id, {c1, c2, total}} ->
      {-c1, -c2, -total, -Map.get(pool_ability_counts, id, 0), id}
    end)
    |> elem(0)
  end

  defp partition_completed_cards(remaining_cards, chosen_id) do
    Enum.reduce(remaining_cards, {[], []}, fn card, {done_acc, rest_acc} ->
      next_needed = MapSet.delete(card.needed, chosen_id)

      if MapSet.size(next_needed) == 0 do
        {[card | done_acc], rest_acc}
      else
        {done_acc, [%{card | needed: next_needed} | rest_acc]}
      end
    end)
  end

  defp pick_citation_card([], _entry_id), do: nil

  defp pick_citation_card(completed_cards, entry_id) do
    completed_cards
    |> Enum.filter(&Map.has_key?(&1.max_line_by_id, entry_id))
    |> case do
      [] ->
        nil

      candidates ->
        Enum.min_by(candidates, fn c ->
          {-Map.fetch!(c.max_line_by_id, entry_id), c.own_rulings?, c.name, c.oracle_id}
        end)
    end
  end

  defp build_trailing_rows(
         proposed_ids,
         chosen_ids,
         kinds_by_id,
         pool_ability_counts,
         start_rank,
         final_cum
       ) do
    proposed_ids
    |> MapSet.difference(chosen_ids)
    |> MapSet.to_list()
    |> Enum.sort_by(fn id -> {-Map.get(pool_ability_counts, id, 0), id} end)
    |> Enum.with_index(start_rank + 1)
    |> Enum.map(fn {id, rank} ->
      %{
        rank: rank,
        id: id,
        kind: Map.get(kinds_by_id, id, "unknown"),
        cards_completed: 0,
        cumulative_cards: final_cum,
        pool_abilities: Map.get(pool_ability_counts, id, 0),
        cite_card: nil,
        cite_oracle_id: nil,
        cite_line_cards: nil,
        cite_own_rulings: nil
      }
    end)
  end

  # --- TSV Formatting ---

  defp format_order_row(row) do
    [
      Integer.to_string(row.rank),
      row.id,
      row.kind,
      Integer.to_string(row.cards_completed),
      Integer.to_string(row.cumulative_cards),
      Integer.to_string(row.pool_abilities),
      row.cite_card || "",
      row.cite_oracle_id || "",
      if(row.cite_line_cards, do: Integer.to_string(row.cite_line_cards), else: ""),
      format_optional_bool(row.cite_own_rulings)
    ]
    |> Enum.join("\t")
  end

  defp format_card_row(card) do
    [
      Integer.to_string(card.rank),
      card.name,
      card.oracle_id,
      if(card.own_rulings?, do: "yes", else: "no"),
      Enum.join(card.needed_entries, ",")
    ]
    |> Enum.join("\t")
  end

  defp format_optional_bool(nil), do: ""
  defp format_optional_bool(true), do: "yes"
  defp format_optional_bool(false), do: "no"
end
