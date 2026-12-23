defmodule Mix.Tasks.Preme.Coverage do
  @shortdoc "Run template coverage over a card pool and diff or update baselines"
  @moduledoc """
  Analyzes every card, face, and normalized ability in a card pool
  (`vintage` or `foundations`) against the template library via
  `Preme.Templates.PoolCoverage`, reporting matched and unmatched abilities,
  compilation blockers, optional JSONL exports, and optional baseline diffs or
  updates via `Preme.Templates.Baseline`.

  ## Usage

      HEX_OFFLINE=1 mix preme.coverage --pool vintage
      HEX_OFFLINE=1 mix preme.coverage --pool vintage --out-dir /tmp/cov
      HEX_OFFLINE=1 mix preme.coverage --pool vintage --jsonl /tmp/cov.jsonl
      HEX_OFFLINE=1 mix preme.coverage --pool vintage --diff
      HEX_OFFLINE=1 mix preme.coverage --pool vintage --fail-on-diff
      HEX_OFFLINE=1 mix preme.coverage --pool vintage --write-baseline
      HEX_OFFLINE=1 mix preme.coverage --pool foundations

  ## Options

    * `--pool NAME` — card pool to analyze: `vintage` (default) or
      `foundations`.
    * `--include-un` — include silver-bordered / acorn cards when loading the
      pool (default `false`). Cannot be combined with `--write-baseline`,
      `--diff`, or `--fail-on-diff`.
    * `--out-dir DIR` — write `cards.jsonl`, `abilities.jsonl`, and
      `summary.json` into `DIR`.
    * `--jsonl PATH` — write combined card and ability JSONL records to `PATH`,
      or `-` to stream JSONL to stdout (which routes the text summary to stderr).
    * `--top N` — number of top unmatched abilities and blockers to include in
      the printed summary (default `20`).
    * `--diff` — compare compiling cards and IR fingerprints against the
      baseline TSV and print the diff.
    * `--fail-on-diff` — run the baseline diff and raise if any card change is
      detected.
    * `--write-baseline` — write the baseline TSV after verifying that 100% of
      Foundations cards compiled.
    * `--baseline PATH` — baseline TSV path (default
      `baselines/pool_coverage.tsv`).
    * `--dir DIR` — template library directory (default `templates/`).

  ## Exit behavior

  Raises non-zero on invalid options, unexpected positional arguments, unknown
  pool names, `--include-un` combined with baseline flags, library/pool/baseline
  load errors, refusing `--write-baseline` when any Foundations card fails to
  compile, baseline pool mismatches, any Foundations change during `--diff` or
  `--fail-on-diff`, or any diff at all under `--fail-on-diff`.
  """

  use Mix.Task

  alias Preme.CardPool
  alias Preme.Templates
  alias Preme.Templates.Baseline
  alias Preme.Templates.PoolCoverage

  @switches [
    pool: :string,
    include_un: :boolean,
    out_dir: :string,
    jsonl: :string,
    top: :integer,
    diff: :boolean,
    fail_on_diff: :boolean,
    write_baseline: :boolean,
    baseline: :string,
    dir: :string
  ]

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")
    {opts, rest, invalid} = OptionParser.parse(args, strict: @switches)

    if invalid != [] do
      Mix.raise("Invalid options for mix preme.coverage: #{inspect(invalid)}")
    end

    if rest != [] do
      Mix.raise("Unexpected arguments for mix preme.coverage: #{inspect(rest)}")
    end

    pool_name = parse_pool_name!(Keyword.get(opts, :pool, "vintage"))
    include_un? = Keyword.get(opts, :include_un, false)
    validate_baseline_opts!(include_un?, opts)
    top_n = Keyword.get(opts, :top, 20)
    templates_dir = Keyword.get(opts, :dir, Templates.default_dir())
    baseline_path = Keyword.get(opts, :baseline, Baseline.default_path())

    library = load_library!(templates_dir)
    pool = load_pool!(pool_name, include_un?: include_un?)
    fdn_ids = load_fdn_ids!()

    report = PoolCoverage.analyze(pool, library, foundations_ids: fdn_ids, top: top_n)

    maybe_write_outputs(report, opts)
    print_summary(report, opts)
    maybe_write_baseline(report, fdn_ids, baseline_path, opts)
    maybe_diff_baseline(report, pool_name, fdn_ids, baseline_path, opts)
  end

  defp parse_pool_name!("vintage"), do: :vintage
  defp parse_pool_name!("foundations"), do: :foundations

  defp parse_pool_name!(other) do
    Mix.raise("Unknown --pool #{inspect(other)} (expected vintage or foundations)")
  end

  defp validate_baseline_opts!(true, opts) do
    if Keyword.get(opts, :write_baseline, false) or Keyword.get(opts, :diff, false) or
         Keyword.get(opts, :fail_on_diff, false) do
      Mix.raise(
        "--include-un cannot be combined with --write-baseline, --diff, or --fail-on-diff"
      )
    end
  end

  defp validate_baseline_opts!(false, _opts), do: :ok

  defp load_library!(dir) do
    case Templates.load(dir) do
      {:ok, lib} -> lib
      {:error, reason} -> Mix.raise("Template library failed to load: #{inspect(reason)}")
    end
  end

  defp load_pool!(pool_name, opts) do
    case CardPool.load(pool_name, opts) do
      {:ok, pool} -> pool
      {:error, reason} -> Mix.raise("Failed to load pool #{pool_name}: #{inspect(reason)}")
    end
  end

  defp load_fdn_ids! do
    case CardPool.foundations_oracle_ids() do
      {:ok, ids} -> ids
      {:error, reason} -> Mix.raise("Failed to load Foundations IDs: #{inspect(reason)}")
    end
  end

  defp maybe_write_outputs(report, opts) do
    case Keyword.get(opts, :out_dir) do
      dir when is_binary(dir) ->
        PoolCoverage.write_out_dir(report, dir)
        Mix.shell().info("Wrote JSONL + summary to #{dir}")

      nil ->
        :ok
    end

    case Keyword.get(opts, :jsonl) do
      path when is_binary(path) ->
        PoolCoverage.write_combined_jsonl(report, path)

      nil ->
        :ok
    end
  end

  # Keep stdout pure JSONL when streaming combined records to "-".
  defp print_summary(report, opts) do
    if Keyword.get(opts, :jsonl) == "-" do
      IO.puts(:stderr, PoolCoverage.format_summary(report))
    else
      Mix.shell().info(PoolCoverage.format_summary(report))
    end
  end

  # Guard baseline updates so an incomplete Foundations compile can never be
  # committed as the new reference snapshot.
  defp maybe_write_baseline(report, fdn_ids, baseline_path, opts) do
    if Keyword.get(opts, :write_baseline, false) do
      fdn_compiled =
        report.cards
        |> Enum.count(&(&1.compiles? and MapSet.member?(fdn_ids, &1.oracle_id)))

      if fdn_compiled != MapSet.size(fdn_ids) do
        Mix.raise(
          "Refusing to write baseline: only #{fdn_compiled}/#{MapSet.size(fdn_ids)} Foundations cards compiled"
        )
      end

      Baseline.write(report, fdn_ids, baseline_path)
      Mix.shell().info("Wrote baseline to #{baseline_path}")
    end
  end

  defp maybe_diff_baseline(report, pool_name, fdn_ids, baseline_path, opts) do
    if Keyword.get(opts, :diff, false) or Keyword.get(opts, :fail_on_diff, false) do
      run_baseline_diff!(report, pool_name, fdn_ids, baseline_path, opts)
    end
  end

  defp run_baseline_diff!(report, pool_name, fdn_ids, baseline_path, opts) do
    baseline_doc = read_baseline!(baseline_path)

    if baseline_doc.pool != Atom.to_string(pool_name) do
      Mix.raise(
        "Baseline pool mismatch: baseline #{baseline_path} is for pool=#{baseline_doc.pool}, " <>
          "but --pool #{pool_name} was requested"
      )
    end

    diff = Baseline.diff(report.cards, baseline_doc, fdn_ids)
    Mix.shell().info("")
    Mix.shell().info(Baseline.format_diff(diff))
    enforce_diff_gate!(diff, Keyword.get(opts, :fail_on_diff, false))
  end

  defp read_baseline!(baseline_path) do
    case Baseline.read(baseline_path) do
      {:ok, doc} -> doc
      {:error, reason} -> Mix.raise("Failed to read baseline: #{inspect(reason)}")
    end
  end

  # Foundations invariance is always enforced during diffing; other pool diffs
  # only fail the task when --fail-on-diff is explicitly requested.
  defp enforce_diff_gate!(%{foundations_ok?: false, foundations_changes: changes}, _fail?) do
    Mix.raise("Baseline diff failed: #{length(changes)} Foundations card change(s) detected")
  end

  defp enforce_diff_gate!(%{clean?: false}, true) do
    Mix.raise("Baseline diff failed under --fail-on-diff")
  end

  defp enforce_diff_gate!(_diff, _fail?), do: :ok
end
