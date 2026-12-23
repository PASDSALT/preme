defmodule Mix.Tasks.Preme.Meaning do
  @shortdoc "Write a deterministic meaning-review dump for a list of card names"
  @moduledoc """
  Reads a newline-delimited list of card names and writes a deterministic
  Markdown meaning-review bundle under `--out-dir` via
  `Preme.Templates.MeaningDump`.

  Emits zero timestamps, durations, or absolute paths so repeated runs on the
  same input produce identical bytes.

  ## Usage

      HEX_OFFLINE=1 mix preme.meaning NAMES_FILE --out-dir /tmp/meaning_dump
      HEX_OFFLINE=1 mix preme.meaning NAMES_FILE --out-dir /tmp/meaning_dump --pool vintage
      HEX_OFFLINE=1 mix preme.meaning NAMES_FILE --out-dir /tmp/meaning_dump --by-ability

  ## Output layouts

    * **Default (template-grouped)**:
      * `index.md` — templates ranked by ability count, compiling cards with no
        template abilities (including CR 305.6 intrinsic land mana abilities),
        CR 607.2a linked-exile warnings, non-compiling cards, and unknown card
        names.
      * `templates/<file>.md` — one file per template ID used (in own, subject,
        or nested roles) with its pattern, raw IR, and every matching ability
        side by side with full Oracle text, official rulings, runtime semantics,
        and pretty-printed compiled IR.
    * **`--by-ability` (ability-deduplicated)**:
      * `index.md` — summary counts, ability-file table, CR 607.2a warnings,
        non-compiling/unknown cards, and an inline or sharded card index.
      * `abilities/<group>_NN.md` — abilities deduplicated by
        `{normalized_text, semantic_ir}` and packed under `--max-file-bytes`.
      * `cards/cards_NN.md` — sharded card index emitted when the card index
        exceeds `--max-file-bytes`.

  ## Options

    * `--out-dir DIR` — required output directory. Rejected if it targets the
      repository root or `templates/`, `oracle/`, or `lib/` (including via
      `DIR/templates`).
    * `--pool NAME` — target card pool: `vintage` (default) or `foundations`.
    * `--dir DIR` — template library directory (default `templates/`).
    * `--by-ability` — emit the deduplicated `--by-ability` bundle instead of
      template-grouped files (default `false`).
    * `--max-file-bytes N` — positive integer soft byte cap per output file in
      `--by-ability` mode (default `120_000`; ignored without `--by-ability`).

  ## Exit behavior

  Raises non-zero on invalid options, missing `NAMES_FILE` or `--out-dir`,
  forbidden output directories, unknown pool names, non-positive
  `--max-file-bytes` in `--by-ability` mode, or input/pool/library/metadata/write
  errors.
  """

  use Mix.Task

  alias Preme.CardPool
  alias Preme.Templates
  alias Preme.Templates.MeaningDump

  @switches [
    out_dir: :string,
    dir: :string,
    pool: :string,
    by_ability: :boolean,
    max_file_bytes: :integer
  ]

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")
    {names_file, out_dir, opts} = parse_args!(args)

    case MeaningDump.validate_out_dir(out_dir) do
      :ok ->
        :ok

      {:error, {:forbidden_out_dir, expanded, forbidden}} ->
        Mix.raise("Refusing to write meaning dump into #{expanded} (inside #{forbidden})")
    end

    pool_name = parse_pool_name!(Keyword.get(opts, :pool, "vintage"))
    templates_dir = Keyword.get(opts, :dir, Templates.default_dir())

    card_names = read_names!(names_file)
    library = load_library!(templates_dir)
    pool = load_pool!(pool_name)
    fdn_ids = load_fdn_ids!()
    pool_meta = load_pool_meta!()

    if Keyword.get(opts, :by_ability, false) do
      max_bytes = parse_max_file_bytes!(Keyword.get(opts, :max_file_bytes))

      dump =
        MeaningDump.build_by_ability(card_names, pool, library,
          foundations_ids: fdn_ids,
          pool_meta: pool_meta,
          max_file_bytes: max_bytes
        )

      :ok = MeaningDump.write_by_ability(dump, out_dir)
      {largest_path, largest_bytes} = dump.largest_file

      Mix.shell().info(
        "Wrote by-ability meaning dump to #{out_dir}: #{dump.found_count}/#{dump.requested_count} cards " <>
          "(#{dump.compiling_count} compiling, #{length(dump.non_compiling_cards)} non-compiling), " <>
          "#{length(dump.entries)} distinct ability entry(ies) across #{length(dump.ability_files)} ability file(s), " <>
          "#{dump.total_files} total file(s), #{dump.total_bytes} bytes " <>
          "(largest: #{largest_path} = #{largest_bytes} bytes), " <>
          "#{length(dump.exile_link_warnings)} CR 607.2a warning(s)"
      )
    else
      dump =
        MeaningDump.build(card_names, pool, library,
          foundations_ids: fdn_ids,
          pool_meta: pool_meta
        )

      case MeaningDump.write(dump, out_dir) do
        :ok ->
          Mix.shell().info(
            "Wrote meaning dump to #{out_dir}: #{dump.found_count}/#{dump.requested_count} cards " <>
              "(#{dump.compiling_count} compiling, #{length(dump.non_compiling_cards)} non-compiling), " <>
              "#{length(dump.templates)} template file(s), #{length(dump.exile_link_warnings)} CR 607.2a warning(s)"
          )

        {:error, reason} ->
          Mix.raise("Failed to write meaning dump: #{inspect(reason)}")
      end
    end
  end

  defp parse_args!(args) do
    {opts, positional, invalid} = OptionParser.parse(args, strict: @switches)

    if invalid != [] do
      Mix.raise("Invalid options for mix preme.meaning: #{inspect(invalid)}")
    end

    names_file =
      case positional do
        [path] ->
          path

        _ ->
          Mix.raise(
            "Usage: mix preme.meaning NAMES_FILE --out-dir DIR [--pool vintage|foundations] [--by-ability] [--max-file-bytes N]"
          )
      end

    out_dir =
      case Keyword.get(opts, :out_dir) do
        dir when is_binary(dir) and dir != "" -> dir
        _ -> Mix.raise("Missing required --out-dir DIR option for mix preme.meaning")
      end

    {names_file, out_dir, opts}
  end

  defp read_names!(path) do
    case MeaningDump.read_card_names(path) do
      {:ok, names} -> names
      {:error, reason} -> Mix.raise("Failed to read card names file: #{inspect(reason)}")
    end
  end

  defp load_library!(dir) do
    case Templates.load(dir) do
      {:ok, lib} -> lib
      {:error, reason} -> Mix.raise("Template library failed to load: #{inspect(reason)}")
    end
  end

  defp load_pool!(pool_name) do
    case CardPool.load(pool_name) do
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

  defp load_pool_meta! do
    case MeaningDump.load_pool_metadata() do
      {:ok, meta} -> meta
      {:error, reason} -> Mix.raise("Failed to load pool.json metadata: #{inspect(reason)}")
    end
  end

  defp parse_pool_name!("vintage"), do: :vintage
  defp parse_pool_name!("foundations"), do: :foundations

  defp parse_pool_name!(other) do
    Mix.raise("Unknown --pool #{inspect(other)} (expected vintage or foundations)")
  end

  defp parse_max_file_bytes!(nil), do: MeaningDump.ByAbility.default_max_file_bytes()
  defp parse_max_file_bytes!(n) when is_integer(n) and n > 0, do: n

  defp parse_max_file_bytes!(other) do
    Mix.raise("Invalid --max-file-bytes #{inspect(other)} (expected a positive integer)")
  end
end
