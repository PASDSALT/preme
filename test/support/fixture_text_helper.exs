defmodule Preme.TestText do
  @moduledoc """
  Resolve test phrases against the local Oracle card file. References are
  hashes of entire lines, including punctuation and capitalization.
  """

  def load!(file) do
    keys =
      Path.expand("../fixtures/line_digests.tsv", __DIR__)
      |> File.stream!()
      |> Map.new(fn entry ->
        [key, digest] = String.split(String.trim_trailing(entry), "\t")
        {Base.decode16!(digest, case: :lower), key}
      end)

    found =
      file
      |> File.stream!(:line, [:compressed])
      |> Enum.reduce(%{}, fn row, acc ->
        record = JSON.decode!(row)

        for face <- [record | Map.get(record, "card_faces", [])],
            text <- String.split(face["oracle_text"] || "", ~r/\R/, trim: true),
            key = Map.get(keys, :crypto.hash(:sha256, text)),
            reduce: acc do
          lines -> Map.put(lines, key, text)
        end
      end)

    case Map.values(keys) -- Map.keys(found) do
      [] -> :persistent_term.put(__MODULE__, found)
      missing -> raise "Unresolved fixture lines: #{inspect(missing)}. Run scripts/data.sh."
    end
  end

  def line!(key) do
    :persistent_term.get(__MODULE__) |> Map.fetch!(Atom.to_string(key))
  end
end
