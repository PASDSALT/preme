defmodule Mix.Tasks.Preme.Coverage do
  @shortdoc "Run template coverage over any pool (foundations or vintage) and diff baselines"
  @moduledoc """
  Covers every card, face, and ability of a card pool (`foundations` or `vintage`),
  reporting matched/unmatched abilities, layout/mana/stat blockers, and optional
  baseline diffs.

  ## Usage

      HEX_OFFLINE=1 mix preme.coverage --pool vintage
      HEX_OFFLINE=1 mix preme.coverage --pool vintage --out-dir /tmp/cov
      HEX_OFFLINE=1 mix preme.coverage --pool vintage --diff
      HEX_OFFLINE=1 mix preme.coverage --pool vintage --write-baseline
      HEX_OFFLINE=1 mix preme.coverage --pool foundations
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

  defp print_summary(report, opts) do
    if Keyword.get(opts, :jsonl) == "-" do
      IO.puts(:stderr, PoolCoverage.format_summary(report))
    else
      Mix.shell().info(PoolCoverage.format_summary(report))
    end
  end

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

  defp enforce_diff_gate!(%{foundations_ok?: false, foundations_changes: changes}, _fail?) do
    Mix.raise("Baseline diff failed: #{length(changes)} Foundations card change(s) detected")
  end

  defp enforce_diff_gate!(%{clean?: false}, true) do
    Mix.raise("Baseline diff failed under --fail-on-diff")
  end

  defp enforce_diff_gate!(_diff, _fail?), do: :ok
end
