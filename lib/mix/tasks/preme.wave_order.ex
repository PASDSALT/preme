defmodule Mix.Tasks.Preme.WaveOrder do
  @shortdoc "Compute greedy wave order and per-card completion TSVs for staged templates"
  @moduledoc """
  Computes the greedy wave order over staged template additions (prefixes,
  clauses, abilities, flat subjects, subject parts, combinators, and keywords)
  from a YAML file kept strictly outside `templates/` against a target card
  pool via `Preme.Templates.WaveOrder`, and writes ranked entry and per-card
  completion TSVs.

  ## Usage

      HEX_OFFLINE=1 mix preme.wave_order data/pass/wave-proposed.yaml
      HEX_OFFLINE=1 mix preme.wave_order data/pass/wave-proposed.yaml --pool vintage \\
        --order-out data/pass/wave-order.tsv --cards-out data/pass/wave-cards.tsv

  ## Options

    * `--pool NAME` — target card pool: `vintage` (default) or `foundations`.
    * `--order-out PATH` — output TSV path for ranked staged template entries
      (default `data/pass/wave-order.tsv`).
    * `--cards-out PATH` — output TSV path for newly compiling cards and their
      completion ranks (default `data/pass/wave-cards.tsv`).
    * `--dir DIR` — base template library directory (default `templates/`).

  ## Exit behavior

  Refuses `--order-out` or `--cards-out` paths targeting `templates/`,
  `oracle/`, or `lib/` before loading the pool. Raises non-zero on invalid
  options, missing or extra positional arguments, unknown pool names, proposed
  files inside `--dir`, pool/build errors, or TSV write errors.
  """

  use Mix.Task

  alias Preme.CardPool
  alias Preme.Templates
  alias Preme.Templates.WaveOrder

  @switches [
    pool: :string,
    order_out: :string,
    cards_out: :string,
    dir: :string
  ]

  @default_order_out "data/pass/wave-order.tsv"
  @default_cards_out "data/pass/wave-cards.tsv"

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")
    {proposed_path, opts} = parse_args!(args)
    pool_name = parse_pool_name!(Keyword.get(opts, :pool, "vintage"))
    templates_dir = Keyword.get(opts, :dir, Templates.default_dir())
    order_out = Keyword.get(opts, :order_out, @default_order_out)
    cards_out = Keyword.get(opts, :cards_out, @default_cards_out)

    # Fail fast on forbidden output paths before loading the card pool.
    validate_out_path!(order_out)
    validate_out_path!(cards_out)

    pool = load_pool!(pool_name)

    case WaveOrder.build(proposed_path, pool, templates_dir: templates_dir) do
      {:error, reason} ->
        Mix.raise("Wave order failed: #{inspect(reason)}")

      {:ok, result} ->
        case WaveOrder.write_tsvs(result, order_out, cards_out) do
          :ok ->
            Mix.shell().info(WaveOrder.format_summary(result))
            Mix.shell().info("Wrote #{order_out} and #{cards_out}")

          {:error, reason} ->
            Mix.raise("Wave order write failed: #{inspect(reason)}")
        end
    end
  end

  defp validate_out_path!(path) do
    case WaveOrder.validate_out_path(path) do
      :ok -> :ok
      {:error, reason} -> Mix.raise("Refusing forbidden output path #{path}: #{inspect(reason)}")
    end
  end

  defp parse_args!(args) do
    {opts, positional, invalid} = OptionParser.parse(args, strict: @switches)

    if invalid != [] do
      Mix.raise("Invalid options for mix preme.wave_order: #{inspect(invalid)}")
    end

    case positional do
      [path] -> {path, opts}
      _ -> Mix.raise("Usage: mix preme.wave_order PATH/TO/proposed.yaml [options]")
    end
  end

  defp load_pool!(pool_name) do
    case CardPool.load(pool_name) do
      {:ok, p} -> p
      {:error, reason} -> Mix.raise("Failed to load pool #{pool_name}: #{inspect(reason)}")
    end
  end

  defp parse_pool_name!("vintage"), do: :vintage
  defp parse_pool_name!("foundations"), do: :foundations

  defp parse_pool_name!(other) do
    Mix.raise("Unknown --pool #{inspect(other)} (expected vintage or foundations)")
  end
end
