defmodule Preme.TestCardStore do
  @moduledoc false
  @key {__MODULE__, :default_store}

  def start! do
    case Agent.start_link(fn -> nil end, name: __MODULE__) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end
  end

  @doc """
  Loads the default Scryfall CardStore at most once per test VM and shares
  the immutable struct via `:persistent_term` so concurrent test modules do
  not parse and compile all ~39k cards simultaneously.
  """
  def default! do
    case :persistent_term.get(@key, :missing) do
      :missing ->
        if Path.wildcard("data/scryfall/oracle-cards-*.jsonl.gz") == [] do
          raise "Missing card snapshot. Run scripts/data.sh first."
        end

        Agent.get(__MODULE__, fn _ -> fetch_or_load_default() end, 120_000)

      store ->
        store
    end
  end

  defp fetch_or_load_default do
    case :persistent_term.get(@key, :missing) do
      :missing ->
        store = load_default_parallel!()
        :persistent_term.put(@key, store)
        store

      store ->
        store
    end
  end

  defp load_default_parallel! do
    root = File.cwd!()
    {:ok, lib} = Preme.Templates.load(Preme.Templates.default_dir(root))

    path =
      [root, "data", "scryfall", "oracle-cards-*.jsonl.gz"]
      |> Path.join()
      |> Path.wildcard()
      |> Enum.sort()
      |> List.last()

    modes = if String.ends_with?(path, ".gz"), do: [:compressed], else: []

    path
    |> File.stream!(:line, modes)
    |> Stream.chunk_every(500)
    |> Task.async_stream(&parse_chunk(&1, lib),
      ordered: true,
      max_concurrency: System.schedulers_online(),
      timeout: 120_000
    )
    |> Enum.reduce(%Preme.CardStore{}, &merge_chunk_entries/2)
  end

  defp parse_chunk(lines, lib) do
    Enum.flat_map(lines, fn line ->
      case Preme.CardLoader.parse_jsonl_line_with_priority(line, lib) do
        nil -> []
        parsed -> [parsed]
      end
    end)
  end

  defp merge_chunk_entries({:ok, entries}, acc) do
    Enum.reduce(entries, acc, fn {card_def, valid_names, valid_ids, low_priority?}, store ->
      store
      |> Preme.CardStore.put(card_def, low_priority?: low_priority?)
      |> Preme.CardStore.put_valid_card_names(valid_names)
      |> Preme.CardStore.put_valid_oracle_ids(valid_ids)
    end)
  end
end

Code.require_file("support/fixture_text_helper.exs", __DIR__)

case Path.wildcard("data/scryfall/oracle-cards-*.jsonl.gz") do
  [] -> :ok
  [file] -> Preme.TestText.load!(file)
  _ -> raise "Expected a single card snapshot. Run scripts/data.sh."
end

Preme.TestCardStore.start!()

# Fail early when the full test command is used before importing the snapshot.
unless File.regular?("templates/abilities.yaml") and File.regular?("templates/clauses.yaml") do
  raise "Run scripts/test_offline.sh or prepare the full library with scripts/data.sh"
end

if Path.wildcard("data/scryfall/oracle-cards-*.jsonl.gz") != [] do
  ExUnit.configure(timeout: 300_000, max_cases: min(5, System.schedulers_online()))
  Preme.TestCardStore.default!()
end

ExUnit.start(
  exclude:
    if(Path.wildcard("data/scryfall/oracle-cards-*.jsonl.gz") == [], do: [:snapshot], else: [])
)

Code.require_file("support/vintage_helper.exs", __DIR__)
Code.require_file("support/branch_helper.exs", __DIR__)
Code.require_file("support/validator_examples_helper.exs", __DIR__)
