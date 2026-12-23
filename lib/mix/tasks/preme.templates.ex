defmodule Mix.Tasks.Preme.Templates do
  @shortdoc "Validate the template library and scenario gate, then print Foundations coverage"
  @moduledoc """
  Validates the template library against the Foundations corpus
  (`data/derived/fdn.json`) via `Preme.Templates.check/2`, enforces template
  scenario coverage and reference integrity via
  `Preme.Templates.ScenarioGate.check/5`, and prints the Foundations coverage
  report via `Preme.Templates.Coverage.format/1`.

  ## Usage

      HEX_OFFLINE=1 mix preme.templates
      HEX_OFFLINE=1 mix preme.templates --top 15

  ## Options

    * `--top N` — number of top unmatched abilities to include in the
      Foundations coverage summary (default `20`).
    * `--dir DIR` — template library directory (default `templates/`).
    * `--scenarios-dir DIR` — directory containing template scenario YAML files
      (default `<oracle_dir>/scenarios/templates`).
    * `--exceptions PATH` — shrinking template-scenario exception list (default
      `baselines/template_scenario_exceptions.txt`).
    * `--pending PATH` — pending-scenarios TSV used to exempt unknown template
      IDs referenced only by pending uncompiled-card scenarios (default
      `baselines/oracle_pending.tsv`, optional when absent).

  ## Exit behavior

  Raises non-zero on invalid options, a missing `data/derived/fdn.json` corpus,
  library/exception/pending load errors, any template check error, or any
  template scenario gate failure.
  """

  use Mix.Task

  alias Preme.Oracle.Pending
  alias Preme.Templates
  alias Preme.Templates.Coverage
  alias Preme.Templates.ScenarioGate

  @switches [
    top: :integer,
    dir: :string,
    scenarios_dir: :string,
    exceptions: :string,
    pending: :string
  ]

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")
    {opts, _rest, invalid} = OptionParser.parse(args, strict: @switches)

    if invalid != [] do
      Mix.raise("Invalid options for mix preme.templates: #{inspect(invalid)}")
    end

    dir = Keyword.get(opts, :dir, Templates.default_dir())
    top = Keyword.get(opts, :top, 20)

    scenarios_dir =
      Keyword.get_lazy(opts, :scenarios_dir, fn ->
        Path.join(Preme.Oracle.Source.directory!(File.cwd!()), "scenarios/templates")
      end)

    exceptions_path = Keyword.get(opts, :exceptions, ScenarioGate.default_exceptions_path())
    pending_path = Keyword.get(opts, :pending, Pending.default_path())

    fdn_path = Path.join([File.cwd!(), "data", "derived", "fdn.json"])

    unless File.exists?(fdn_path) do
      Mix.raise("Foundations corpus not found at #{fdn_path}")
    end

    fdn = fdn_path |> File.read!() |> JSON.decode!()
    library = load_library!(dir)
    exceptions = load_exceptions!(exceptions_path)
    pending = load_pending!(pending_path)

    run_template_checks!(library, fdn)
    run_scenario_gate!(library, fdn, scenarios_dir, exceptions, pending)

    report = Templates.coverage(library, fdn, top: top)
    Mix.shell().info("")
    Mix.shell().info(Coverage.format(report))
  end

  defp load_library!(dir) do
    case Templates.load(dir) do
      {:ok, lib} -> lib
      {:error, reason} -> Mix.raise("Template library failed to load: #{inspect(reason)}")
    end
  end

  defp load_exceptions!(path) do
    case ScenarioGate.read_exceptions(path) do
      {:ok, list} ->
        list

      {:error, reason} ->
        Mix.raise("Template scenario exceptions failed to load: #{inspect(reason)}")
    end
  end

  defp load_pending!(path) do
    case Pending.read(path, allow_missing?: true) do
      {:ok, entries} ->
        entries

      {:error, reason} ->
        Mix.raise("Oracle pending list failed to load: #{inspect(reason)}")
    end
  end

  defp run_template_checks!(library, fdn) do
    case Templates.check(library, fdn) do
      :ok ->
        Mix.shell().info("Template checks: OK")

      {:error, errors} ->
        Enum.each(errors, fn err ->
          Mix.shell().error("[CHECK FAIL] #{inspect(err)}")
        end)

        Mix.raise("Template checks failed with #{length(errors)} error(s)")
    end
  end

  defp run_scenario_gate!(library, fdn, scenarios_dir, exceptions, pending) do
    case ScenarioGate.check(library, fdn, scenarios_dir, exceptions, pending: pending) do
      :ok ->
        Mix.shell().info("Template scenario gate (D5): OK (#{length(exceptions)} exception(s))")

      {:error, errors} ->
        Enum.each(errors, fn err ->
          Mix.shell().error("[SCENARIO GATE FAIL] #{inspect(err)}")
        end)

        Mix.raise("Template scenario gate failed with #{length(errors)} error(s)")
    end
  end
end
