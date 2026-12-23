defmodule Preme.Templates.Baseline do
  @moduledoc """
  Serialization, parsing, and diffing for the committed pool compilation baseline
  (`baselines/pool_coverage.tsv`), with a hard Foundations invariance gate.

  The baseline TSV records every compiling card in a pool as a sorted list of
  `oracle_id`, `ir_fingerprint`, and `name` columns beneath a `# schema=1 ...`
  metadata header. Diffing a fresh `Preme.Templates.PoolCoverage` run against
  the committed baseline surfaces newly compiling cards, regressions, and IR
  fingerprint drift, while failing `foundations_ok?` if any card in the
  Foundations baseline set is added, lost, changed, or absent from both the
  baseline and the current run.
  """

  alias Preme.Templates.PoolCoverage

  @default_path "baselines/pool_coverage.tsv"

  @typedoc "A single compiling card row parsed from a baseline TSV file."
  @type baseline_entry :: %{
          oracle_id: String.t(),
          ir_fingerprint: String.t(),
          name: String.t()
        }

  @typedoc "Parsed baseline TSV metadata and entries indexed by `oracle_id`."
  @type baseline_doc :: %{
          schema: pos_integer(),
          pool: String.t(),
          pool_size: non_neg_integer(),
          compiling: non_neg_integer(),
          foundations: non_neg_integer(),
          entries: %{optional(String.t()) => baseline_entry()}
        }

  @typedoc """
  Comparison result between a current compilation run and a baseline document.

  `foundations_ok?` is `true` only when `foundations_changes` is empty, and
  `clean?` is `true` only when all four change lists are empty.
  """
  @type diff_result :: %{
          newly_compiling: [map()],
          no_longer_compiling: [map()],
          changed_ir: [map()],
          foundations_changes: [map()],
          foundations_ok?: boolean(),
          clean?: boolean()
        }

  @doc "Default relative path of the committed pool compilation baseline."
  @spec default_path(Path.t()) :: Path.t()
  def default_path(root \\ File.cwd!()), do: Path.join(root, @default_path)

  @doc """
  Formats a `PoolCoverage.report()` as a deterministic TSV baseline document.

  Only cards with `compiles?: true` are emitted, sorted ascending by
  `oracle_id` with tabs and line breaks normalized out of card names.
  """
  @spec encode(PoolCoverage.report(), MapSet.t(String.t())) :: String.t()
  def encode(report, foundations_ids) when is_map(report) do
    compiling =
      report.cards
      |> Enum.filter(& &1.compiles?)
      |> Enum.sort_by(& &1.oracle_id)

    fdn_compiling = Enum.count(compiling, &MapSet.member?(foundations_ids, &1.oracle_id))

    header =
      "# schema=1 pool=#{report.pool} pool_size=#{length(report.cards)} " <>
        "compiling=#{length(compiling)} foundations=#{fdn_compiling}\n"

    rows =
      Enum.map(compiling, fn card ->
        safe_name = String.replace(card.name, ~r/[\t\r\n]+/, " ")
        "#{card.oracle_id}\t#{card.ir_fingerprint}\t#{safe_name}\n"
      end)

    IO.iodata_to_binary([header | rows])
  end

  @doc """
  Encodes `report` with `encode/2` and writes the baseline TSV to `path`,
  creating parent directories as needed.
  """
  @spec write(PoolCoverage.report(), MapSet.t(String.t()), Path.t()) :: :ok
  def write(report, foundations_ids, path \\ default_path()) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, encode(report, foundations_ids))
  end

  @doc """
  Reads and parses a baseline TSV file into a `baseline_doc()`.

  Returns `{:error, {:baseline_read_error, path, reason}}` on file I/O failure
  or any parse error returned by `parse/1`.
  """
  @spec read(Path.t()) :: {:ok, baseline_doc()} | {:error, term()}
  def read(path \\ default_path()) when is_binary(path) do
    case File.read(path) do
      {:ok, content} -> parse(content)
      {:error, reason} -> {:error, {:baseline_read_error, path, reason}}
    end
  end

  @doc """
  Parses raw TSV baseline content into a `baseline_doc()`.

  Rejects empty input, malformed schema-1 headers, rows missing non-empty
  `oracle_id` or `ir_fingerprint` columns, and duplicate `oracle_id` rows.
  """
  @spec parse(String.t()) :: {:ok, baseline_doc()} | {:error, term()}
  def parse(content) when is_binary(content) do
    lines =
      content
      |> String.split(~r/\r?\n/, trim: true)

    case lines do
      [header | rows] ->
        with {:ok, meta} <- parse_header(header),
             {:ok, entries} <- parse_rows(rows) do
          {:ok, Map.put(meta, :entries, entries)}
        end

      [] ->
        {:error, :empty_baseline}
    end
  end

  @doc """
  Diffs `current_cards` (`[PoolCoverage.card_result()]`) against `baseline_doc`,
  checking Foundations invariance against `foundations_ids`.

  Any Foundations card that newly compiles, stops compiling, changes its IR
  fingerprint, or is missing from both `current_cards` and `baseline_doc` is
  recorded in `foundations_changes` and sets `foundations_ok?: false`.
  """
  @spec diff([PoolCoverage.card_result()], baseline_doc(), MapSet.t(String.t())) :: diff_result()
  def diff(current_cards, %{entries: base_entries}, foundations_ids)
      when is_list(current_cards) do
    curr_compiling =
      current_cards
      |> Enum.filter(& &1.compiles?)
      |> Map.new(&{&1.oracle_id, &1})

    do_diff(curr_compiling, base_entries, foundations_ids)
  end

  @doc """
  Diffs only the Foundations subset of `current_cards` against the Foundations
  entries of `baseline_doc` for fast regression checks over the Foundations set.
  """
  @spec diff_foundations([PoolCoverage.card_result()], baseline_doc(), MapSet.t(String.t())) ::
          diff_result()
  def diff_foundations(current_cards, %{entries: base_entries}, foundations_ids)
      when is_list(current_cards) do
    curr_compiling =
      current_cards
      |> Enum.filter(&(&1.compiles? and MapSet.member?(foundations_ids, &1.oracle_id)))
      |> Map.new(&{&1.oracle_id, &1})

    fdn_base =
      base_entries
      |> Enum.filter(fn {oid, _} -> MapSet.member?(foundations_ids, oid) end)
      |> Map.new()

    do_diff(curr_compiling, fdn_base, foundations_ids)
  end

  @doc """
  Formats a `diff_result()` as a human-readable summary for stdout.

  Options:
    * `:limit` — maximum rows displayed per diff section (default `25`)
  """
  @spec format_diff(diff_result(), keyword()) :: String.t()
  def format_diff(diff, opts \\ []) do
    limit = Keyword.get(opts, :limit, 25)

    summary = [
      "Baseline diff:",
      "  Newly compiling:     #{length(diff.newly_compiling)}",
      "  No longer compiling: #{length(diff.no_longer_compiling)}",
      "  Changed IR:          #{length(diff.changed_ir)}",
      "  Foundations changes: #{length(diff.foundations_changes)} (#{if diff.foundations_ok?, do: "OK", else: "FAIL"})"
    ]

    sections =
      format_section("Foundations changes (FAILURE)", diff.foundations_changes, limit) ++
        format_section("Newly compiling", diff.newly_compiling, limit) ++
        format_section("No longer compiling", diff.no_longer_compiling, limit) ++
        format_section("Changed IR", diff.changed_ir, limit)

    Enum.join(summary ++ sections, "\n")
  end

  # --- Helpers ---

  defp do_diff(curr_compiling, base_entries, foundations_ids) do
    newly =
      curr_compiling
      |> Enum.reject(fn {oid, _} -> Map.has_key?(base_entries, oid) end)
      |> Enum.map(fn {oid, card} ->
        %{
          kind: :newly_compiling,
          oracle_id: oid,
          name: card.name,
          current_fingerprint: card.ir_fingerprint,
          foundations?: MapSet.member?(foundations_ids, oid)
        }
      end)
      |> Enum.sort_by(&{&1.name, &1.oracle_id})

    lost =
      base_entries
      |> Enum.reject(fn {oid, _} -> Map.has_key?(curr_compiling, oid) end)
      |> Enum.map(fn {oid, entry} ->
        %{
          kind: :no_longer_compiling,
          oracle_id: oid,
          name: entry.name,
          baseline_fingerprint: entry.ir_fingerprint,
          foundations?: MapSet.member?(foundations_ids, oid)
        }
      end)
      |> Enum.sort_by(&{&1.name, &1.oracle_id})

    changed =
      curr_compiling
      |> Enum.flat_map(fn {oid, card} ->
        case Map.fetch(base_entries, oid) do
          {:ok, %{ir_fingerprint: base_fp}} when base_fp != card.ir_fingerprint ->
            [
              %{
                kind: :changed_ir,
                oracle_id: oid,
                name: card.name,
                baseline_fingerprint: base_fp,
                current_fingerprint: card.ir_fingerprint,
                foundations?: MapSet.member?(foundations_ids, oid)
              }
            ]

          _ ->
            []
        end
      end)
      |> Enum.sort_by(&{&1.name, &1.oracle_id})

    # Flag Foundations cards absent from both current and baseline so an empty
    # or truncated baseline cannot silently pass the invariance gate.
    missing_fdn =
      foundations_ids
      |> Enum.reject(fn oid ->
        Map.has_key?(curr_compiling, oid) or Map.has_key?(base_entries, oid)
      end)
      |> Enum.sort()
      |> Enum.map(fn oid ->
        %{
          kind: :missing_foundations,
          oracle_id: oid,
          name: oid,
          foundations?: true
        }
      end)

    fdn_changes =
      Enum.filter(newly ++ lost ++ changed, & &1.foundations?) ++ missing_fdn

    %{
      newly_compiling: newly,
      no_longer_compiling: lost,
      changed_ir: changed,
      foundations_changes: fdn_changes,
      foundations_ok?: fdn_changes == [],
      clean?: newly == [] and lost == [] and changed == [] and fdn_changes == []
    }
  end

  defp parse_header("# " <> rest) do
    kv =
      rest
      |> String.split(~r/\s+/, trim: true)
      |> Enum.reduce_while({:ok, %{}}, fn token, {:ok, acc} ->
        case String.split(token, "=", parts: 2) do
          [k, v] -> {:cont, {:ok, Map.put(acc, k, v)}}
          _ -> {:halt, {:error, {:invalid_baseline_header_token, token}}}
        end
      end)

    with {:ok, map} <- kv,
         "1" <- Map.get(map, "schema"),
         pool when is_binary(pool) and pool != "" <- Map.get(map, "pool"),
         {pool_size, ""} <- Integer.parse(Map.get(map, "pool_size", "")),
         {compiling, ""} <- Integer.parse(Map.get(map, "compiling", "")),
         {foundations, ""} <- Integer.parse(Map.get(map, "foundations", "")) do
      {:ok,
       %{
         schema: 1,
         pool: pool,
         pool_size: pool_size,
         compiling: compiling,
         foundations: foundations
       }}
    else
      {:error, _} = err -> err
      _ -> {:error, {:invalid_baseline_header, rest}}
    end
  end

  defp parse_header(other), do: {:error, {:invalid_baseline_header, other}}

  defp parse_rows(rows) do
    Enum.reduce_while(rows, {:ok, %{}}, &parse_one_row/2)
  end

  defp parse_one_row(row, {:ok, acc}) do
    case String.split(row, "\t", parts: 3) do
      [oid, fp, name] when oid != "" and fp != "" ->
        insert_baseline_row(acc, oid, fp, name)

      _ ->
        {:halt, {:error, {:invalid_baseline_row, row}}}
    end
  end

  defp insert_baseline_row(acc, oid, fp, name) do
    if Map.has_key?(acc, oid) do
      {:halt, {:error, {:duplicate_baseline_oracle_id, oid}}}
    else
      {:cont, {:ok, Map.put(acc, oid, %{oracle_id: oid, ir_fingerprint: fp, name: name})}}
    end
  end

  defp format_section(_title, [], _limit), do: []

  defp format_section(title, items, limit) do
    shown = Enum.take(items, limit)
    more = length(items) - length(shown)

    lines =
      Enum.map(shown, fn item ->
        case item.kind do
          :changed_ir ->
            "  - #{item.name} (#{item.oracle_id}): #{item.baseline_fingerprint} -> #{item.current_fingerprint}"

          :newly_compiling ->
            "  + #{item.name} (#{item.oracle_id}): #{item.current_fingerprint}"

          :no_longer_compiling ->
            "  - #{item.name} (#{item.oracle_id}): was #{item.baseline_fingerprint}"

          :missing_foundations ->
            "  ! missing Foundations card #{item.oracle_id}"
        end
      end)

    tail = if more > 0, do: ["  ... and #{more} more"], else: []
    ["", "#{title} (#{length(items)}):"] ++ lines ++ tail
  end
end
