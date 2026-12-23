defmodule Mix.Tasks.Preme.Oracle do
  @shortdoc "Runs PREME oracle scenarios and deck cases against the rules engine"
  @moduledoc """
  Runs oracle scenario and deck-legality YAML files against `Preme.Engine` and
  `Preme.Deck`.

  ## Usage

      HEX_OFFLINE=1 mix preme.oracle [PATH...]

  ## Arguments

    * With no paths, discovers and executes every scenario under
      `oracle/scenarios/` (cards, core, interactions, and templates) and every
      deck case under `oracle/decks/`, and checks `baselines/oracle_pending.tsv`
      for stale entries.
    * With one or more `PATH` arguments, runs only those YAML files or
      directories (forwarding arguments directly to `Runner.run/1` and skipping
      full-suite stale-pending checks).

  ## Output and exit behavior

  Prints one line per non-passing item (`[FAIL]`, `[PENDING]`, `[BLOCKED]`),
  followed by overall totals and a per-kind breakdown (`scenarios`,
  `template scenarios`, `tier1`, `tier2`, and `decks`). Raises non-zero if the
  runner returns an error or if one or more items finish with status `:fail`
  (pending and blocked items do not raise on their own).
  """

  use Mix.Task

  alias Preme.Oracle.Runner

  @kind_labels [
    {:scenario, "scenarios"},
    {:template_scenario, "template scenarios"},
    {:tier1, "tier1"},
    {:tier2, "tier2"},
    {:deck, "decks"}
  ]

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")

    case Runner.run(args) do
      {:ok, results} ->
        Enum.each(results, &print_non_pass/1)

        Mix.shell().info("\n" <> format_totals(results))

        failed = Enum.count(results, &(&1.status == :fail))

        if failed > 0 do
          Mix.raise("#{failed} oracle scenario(s) failed")
        end

      {:error, reason} ->
        Mix.raise("Oracle runner failed: #{inspect(reason)}")
    end
  end

  defp print_non_pass(%{status: :pass}), do: :ok

  defp print_non_pass(%{status: :fail, file: file, id: id, reason: reason}) do
    Mix.shell().info("[FAIL] #{file}##{id}: #{reason}")
  end

  defp print_non_pass(%{
         status: :pending,
         file: file,
         id: id,
         pending_reason: "challenge",
         reason: reason
       }) do
    Mix.shell().info("[PENDING] #{file}##{id}: challenge (#{reason})")
  end

  defp print_non_pass(%{status: :pending, file: file, id: id} = res) do
    label = Map.get(res, :pending_reason) || res.reason
    Mix.shell().info("[PENDING] #{file}##{id}: #{label}")
  end

  defp print_non_pass(%{status: :blocked, file: file, id: id, reason: reason}) do
    Mix.shell().info("[BLOCKED] #{file}##{id}: #{reason}")
  end

  @doc "Formats overall totals and per-kind breakdown lines for `results`."
  @spec format_totals([Runner.scenario_result()]) :: String.t()
  def format_totals(results) when is_list(results) do
    {passed, failed, pending, blocked} = count_statuses(results)

    header =
      "Totals: #{passed} passed, #{failed} failed, #{pending} pending, #{blocked} blocked (#{length(results)} total)"

    by_kind = Enum.group_by(results, &Map.get(&1, :kind, :scenario))

    breakdown =
      Enum.map(@kind_labels, fn {kind, label} ->
        group = Map.get(by_kind, kind, [])
        {p, f, pend, b} = count_statuses(group)
        "  #{label}: #{p} passed, #{f} failed, #{pend} pending, #{b} blocked"
      end)

    Enum.join([header | breakdown], "\n")
  end

  defp count_statuses(results) do
    {
      Enum.count(results, &(&1.status == :pass)),
      Enum.count(results, &(&1.status == :fail)),
      Enum.count(results, &(&1.status == :pending)),
      Enum.count(results, &(&1.status == :blocked))
    }
  end
end
