defmodule Mix.Tasks.Preme.Candidates do
  @shortdoc "Rank unmatched Vintage ability families by potential coverage"
  @moduledoc """
  Rank a JSONL report produced by `mix preme.coverage --pool vintage --jsonl FILE`.

      mix preme.candidates FILE [--top 25]

  Use `--top 0` for all families. A card contributes at most once per family.
  Potential cards need just that family and have no other blockers.
  """
  use Mix.Task

  @impl true
  def run(args) do
    {opts, paths} = OptionParser.parse!(args, strict: [top: :integer])
    top = Keyword.get(opts, :top, 25)
    unless match?([_], paths) and top >= 0, do: Mix.raise("Expected FILE [--top N] with N >= 0")
    rows = hd(paths) |> File.stream!() |> Stream.map(&JSON.decode!/1) |> rank()
    IO.puts("potential_cards\taffected_cards\tunmatched_family")

    for {ready, total, family} <- if(top == 0, do: rows, else: Enum.take(rows, top)) do
      IO.puts("#{ready}\t#{total}\t#{String.replace(family, ["\n", "\t"], " ")}")
    end
  end

  @doc false
  def rank(records) do
    {cards, missing} =
      Enum.reduce(records, {%{}, %{}}, fn
        %{"record" => "card", "oracle_id" => id, "blockers" => blockers}, {cards, missing} ->
          {Map.put(cards, id, blockers == []), missing}

        %{"record" => "ability", "oracle_id" => id, "matched" => false, "normalized" => text},
        {cards, missing} ->
          family = Regex.replace(~r/\A([A-Za-z][A-Za-z' -]*) [1-9][0-9]*\z/, text, "\\1 N")
          {cards, Map.update(missing, id, MapSet.new([family]), &MapSet.put(&1, family))}

        _, acc ->
          acc
      end)

    missing
    |> Enum.reduce(%{}, fn {id, groups}, counts ->
      potential = if MapSet.size(groups) == 1 and Map.fetch!(cards, id), do: 1, else: 0

      Enum.reduce(groups, counts, fn group, acc ->
        Map.update(acc, group, {potential, 1}, fn {n, total} -> {n + potential, total + 1} end)
      end)
    end)
    |> Enum.map(fn {group, {n, total}} -> {n, total, group} end)
    |> Enum.sort_by(fn {n, total, group} -> {-n, -total, group} end)
  end
end
