defmodule Mix.Tasks.Preme.Manifest do
  @shortdoc "Emit the code-generated template compiler manifest, mechanical gaps, and ratchet check"
  @moduledoc """
  Generates the template compiler manifest directly from live compiler tables
  and compile-time recorded clauses via `Preme.Templates.Manifest`, computes
  mechanical gaps against `Preme.IR.Validator` and runtime modules via
  `Preme.Templates.ManifestGaps`, and verifies or updates the committed ratchet
  snapshot (`baselines/compiler_manifest.json`).

  ## Usage

      HEX_OFFLINE=1 mix preme.manifest
      HEX_OFFLINE=1 mix preme.manifest --format json
      HEX_OFFLINE=1 mix preme.manifest --gaps
      HEX_OFFLINE=1 mix preme.manifest --gaps-only
      HEX_OFFLINE=1 mix preme.manifest --check
      HEX_OFFLINE=1 mix preme.manifest --write-snapshot

  ## Options

    * `--format FORMAT` — output format when rendering: `text` (default) or
      `json`.
    * `--out PATH` — write rendered output to `PATH` (creating parent
      directories) instead of printing to stdout.
    * `--gaps` — append mechanical gap analysis to the rendered manifest.
    * `--gaps-only` — render only mechanical gap analysis (takes precedence
      over `--gaps`).
    * `--check` — compare the live manifest against the committed snapshot and
      fail on drift.
    * `--write-snapshot` — overwrite the snapshot JSON file with the live
      manifest (takes precedence over `--check` and rendering).
    * `--snapshot PATH` — override the snapshot file path (default
      `baselines/compiler_manifest.json`).

  ## Exit behavior

  Raises non-zero on invalid options, unexpected positional arguments, unknown
  `--format` values, snapshot read errors, or manifest drift under `--check`.
  """

  use Mix.Task

  alias Preme.Templates.Manifest
  alias Preme.Templates.ManifestGaps

  @switches [
    format: :string,
    out: :string,
    gaps: :boolean,
    gaps_only: :boolean,
    check: :boolean,
    write_snapshot: :boolean,
    snapshot: :string
  ]

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")
    {opts, rest, invalid} = OptionParser.parse(args, strict: @switches)

    if invalid != [] do
      Mix.raise("Invalid options for mix preme.manifest: #{inspect(invalid)}")
    end

    if rest != [] do
      Mix.raise("Unexpected arguments for mix preme.manifest: #{inspect(rest)}")
    end

    format = parse_format!(Keyword.get(opts, :format, "text"))
    snapshot_path = Keyword.get(opts, :snapshot, Manifest.default_snapshot_path())
    manifest = Manifest.build()

    cond do
      Keyword.get(opts, :write_snapshot, false) ->
        File.mkdir_p!(Path.dirname(snapshot_path))
        File.write!(snapshot_path, Manifest.to_json(manifest))
        Mix.shell().info("Wrote compiler manifest snapshot to #{snapshot_path}")

      Keyword.get(opts, :check, false) ->
        run_check!(snapshot_path)

      true ->
        output = render_output(manifest, format, opts)
        emit_output(output, Keyword.get(opts, :out))
    end
  end

  defp parse_format!("text"), do: :text
  defp parse_format!("json"), do: :json

  defp parse_format!(other) do
    Mix.raise("Unknown --format #{inspect(other)} (expected text or json)")
  end

  defp run_check!(snapshot_path) do
    case Manifest.check_snapshot(snapshot_path) do
      :ok ->
        Mix.shell().info("Compiler manifest ratchet: OK (#{snapshot_path})")

      {:error, {:manifest_drift, diffs}} ->
        Enum.each(diffs, fn diff ->
          Mix.shell().error("[MANIFEST DRIFT] #{inspect(diff)}")
        end)

        Mix.raise(
          "Compiler manifest differs from #{snapshot_path} (#{length(diffs)} difference(s)); " <>
            "run `HEX_OFFLINE=1 mix preme.manifest --write-snapshot` if intentional"
        )

      {:error, reason} ->
        Mix.raise("Compiler manifest check failed: #{inspect(reason)}")
    end
  end

  defp render_output(manifest, :json, opts) do
    cond do
      Keyword.get(opts, :gaps_only, false) ->
        Manifest.to_json(%{"gaps" => ManifestGaps.to_json_list(ManifestGaps.compute())})

      Keyword.get(opts, :gaps, false) ->
        manifest
        |> Map.put("gaps", ManifestGaps.to_json_list(ManifestGaps.compute()))
        |> Manifest.to_json()

      true ->
        Manifest.to_json(manifest)
    end
  end

  defp render_output(manifest, :text, opts) do
    cond do
      Keyword.get(opts, :gaps_only, false) ->
        ManifestGaps.format_text(ManifestGaps.compute())

      Keyword.get(opts, :gaps, false) ->
        Manifest.to_text(manifest) <> "\n\n" <> ManifestGaps.format_text(ManifestGaps.compute())

      true ->
        Manifest.to_text(manifest)
    end
  end

  defp emit_output(content, nil), do: IO.puts(content)

  defp emit_output(content, path) when is_binary(path) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    Mix.shell().info("Wrote manifest output to #{path}")
  end
end
