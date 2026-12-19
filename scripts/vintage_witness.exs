# Machine-readable ExUnit outcome. A crash, skipped test or empty suite cannot
# count as a detected mutant. Keep the CLI output alongside the witness.
defmodule VintageWitness do
  use GenServer
  defp record(line), do: File.write!(System.fetch_env!("WITNESS_FILE"), line <> "\n", [:append])
  def init(_), do: {:ok, 0}

  def handle_cast({:test_finished, %{state: nil}}, n), do: {:noreply, n + 1}

  def handle_cast({:test_finished, %{state: {:failed, failures}, name: name}}, n) do
    if Enum.all?(failures, &match?({:error, %ExUnit.AssertionError{}, _}, &1)) do
      record("ASSERTION #{name}")
    else
      record("ERROR")
    end

    {:noreply, n + 1}
  end

  def handle_cast({:test_finished, _}, n) do
    record("ERROR")
    {:noreply, n}
  end

  def handle_cast({:suite_finished, _}, n) when n > 0 do
    record("COMPLETE")
    {:noreply, n}
  end

  def handle_cast(_, n), do: {:noreply, n}
end

{:ok, _} = Application.ensure_all_started(:stream_data)

ExUnit.configure(
  seed: 17,
  formatters: [VintageWitness, ExUnit.CLIFormatter],
  colors: [enabled: false]
)
