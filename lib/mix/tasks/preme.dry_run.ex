defmodule Mix.Tasks.Preme.DryRun do
  @shortdoc "Dry-run proposed YAML template additions without writing templates/"
  @moduledoc """
  Loads proposed template additions from a YAML file kept outside `templates/`,
  runs D18/D19 template checks (including pool-wide card-name and zero-ambiguity
  checks), compiles the target pool in parallel, reports newly matched abilities
  with their IR for human sampling, and fails if any Foundations card/token/emblem
  changes.

  ## Usage

      HEX_OFFLINE=1 mix preme.dry_run /tmp/proposed.yaml
      HEX_OFFLINE=1 mix preme.dry_run /tmp/proposed.yaml --pool foundations
      HEX_OFFLINE=1 mix preme.dry_run /tmp/proposed.yaml --out /tmp/dry_run.jsonl --sample 8
  """

  use Mix.Task

  alias Preme.CardPool
  alias Preme.Templates
  alias Preme.Templates.DryRun

  @switches [
    pool: :string,
    out: :string,
    sample: :integer,
    ungrouped: :boolean,
    dir: :string
  ]

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")
    {proposed_path, opts} = parse_args!(args)
    pool_name = parse_pool_name!(Keyword.get(opts, :pool, "vintage"))
    templates_dir = Keyword.get(opts, :dir, Templates.default_dir())
    pool = load_pool!(pool_name)

    case DryRun.run(proposed_path, pool, templates_dir: templates_dir) do
      {:error, reason} -> Mix.raise("Dry run failed: #{inspect(reason)}")
      {:ok, res} -> emit_dry_run_result!(res, opts)
    end
  end

  defp parse_args!(args) do
    {opts, positional, invalid} = OptionParser.parse(args, strict: @switches)

    if invalid != [] do
      Mix.raise("Invalid options for mix preme.dry_run: #{inspect(invalid)}")
    end

    case positional do
      [path] -> {path, opts}
      _ -> Mix.raise("Usage: mix preme.dry_run PATH/TO/proposed.yaml [options]")
    end
  end

  defp load_pool!(pool_name) do
    case CardPool.load(pool_name) do
      {:ok, p} -> p
      {:error, reason} -> Mix.raise("Failed to load pool #{pool_name}: #{inspect(reason)}")
    end
  end

  defp emit_dry_run_result!(res, opts) do
    case Keyword.get(opts, :out) do
      out_path when is_binary(out_path) ->
        DryRun.write_jsonl(res, out_path)
        Mix.shell().info("Wrote dry-run JSONL to #{out_path}")

      nil ->
        :ok
    end

    sample_n = Keyword.get(opts, :sample, 5)
    ungrouped? = Keyword.get(opts, :ungrouped, false)
    Mix.shell().info(DryRun.format(res, sample: sample_n, ungrouped: ungrouped?))

    unless res.ok? do
      Mix.raise("Dry run failed (see errors above)")
    end
  end

  defp parse_pool_name!("vintage"), do: :vintage
  defp parse_pool_name!("foundations"), do: :foundations

  defp parse_pool_name!(other) do
    Mix.raise("Unknown --pool #{inspect(other)} (expected vintage or foundations)")
  end
end
