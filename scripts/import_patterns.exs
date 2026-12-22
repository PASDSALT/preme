# Materialize exact-match grammar from the locally imported card file.
# Only the digest and the authored template structure belong in source control.
defmodule Preme.PatternImport do
  @reference ~r/^    local_pattern_sha256: ([a-f0-9]{64})((?: [0-9]+ [0-9]+ (?:keep|upper))?)$/m

  defp extract(line, ""), do: line

  defp extract(line, slice) do
    [start, count, mode] = String.split(slice)
    count = String.to_integer(count)
    text = String.slice(line, String.to_integer(start), count)
    if count == 0 or String.length(text) != count, do: raise("Invalid local pattern range")
    {first, rest} = String.split_at(text, 1)
    if mode == "upper", do: String.upcase(first) <> rest, else: text
  end

  def run!(snapshot) do
    recipes =
      for name <- ["abilities", "clauses"] do
        path = Path.join("templates", name <> ".yaml")
        {path, File.read!(path <> ".in")}
      end

    wanted =
      for {_, text} <- recipes,
          [_, digest, _] <- Regex.scan(@reference, text),
          into: MapSet.new(),
          do: digest

    if MapSet.size(wanted) == 0, do: raise("No local pattern references found")

    found =
      snapshot
      |> File.stream!(:line, [:compressed])
      |> Enum.reduce(%{}, fn line, acc ->
        card = JSON.decode!(line)

        for face <- [card | Map.get(card, "card_faces", [])],
            text <- String.split(face["oracle_text"] || "", ~r/\R/, trim: true),
            digest = :crypto.hash(:sha256, text) |> Base.encode16(case: :lower),
            MapSet.member?(wanted, digest),
            reduce: acc do
          matches -> Map.put(matches, digest, text)
        end
      end)

    missing = MapSet.difference(wanted, MapSet.new(Map.keys(found)))
    if MapSet.size(missing) > 0, do: raise("Missing local patterns: #{inspect(missing)}")

    outputs =
      for {path, source} <- recipes do
        rendered =
          Regex.replace(@reference, source, fn _, digest, slice ->
            "    pattern: " <> JSON.encode!(extract(Map.fetch!(found, digest), slice))
          end)

        if String.contains?(rendered, "local_pattern_sha256:"),
          do: raise("Invalid reference in #{path}.in")

        if File.exists?(path) and File.read!(path) != rendered,
          do: raise("Move #{path} aside before regenerating")

        stamp = :crypto.hash(:sha256, [source, 0, rendered]) |> Base.encode16(case: :lower)
        {path, rendered, stamp}
      end

    for {path, rendered, stamp} <- outputs do
      unless File.exists?(path), do: File.write!(path, rendered, [:exclusive])
      File.write!(path <> ".sha256", stamp)
    end

    IO.puts("Resolved #{map_size(found)} local grammar patterns")
  end
end

case System.argv() do
  [snapshot] -> Preme.PatternImport.run!(snapshot)
  _ -> raise "Usage: elixir scripts/import_patterns.exs ORACLE_CARDS.jsonl.gz"
end
