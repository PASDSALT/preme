defmodule Mix.Tasks.Preme.Candidates do
  @shortdoc "Rank unmatched Vintage ability families by potential coverage"
  @moduledoc """
  Rank a JSONL report produced by `mix preme.coverage --pool vintage --jsonl FILE`.

      mix preme.candidates FILE [--top 25]

      mix preme.candidates FILE --structural [--kind KIND] [--json] [--top 25]
      mix preme.candidates --proposed PATH.yaml [--json] [--top 25]

  Structural mode probes a fresh coverage export with the local templates.
  Filter with --kind trigger, condition, cost, restriction, effect, subject or wording.
  Proposed mode runs a new Vintage dry run and reports actual newly compiling
  cards, grouped by the set of new templates they used. With either mode,
  --json prints one JSON object per row with Oracle IDs and template evidence.

  Use `--top 0` for all families. A card contributes at most once per family.
  Potential cards need just that family and have no other blockers.
  """
  use Mix.Task
  alias Preme.Templates.{Candidates, DryRun}

  @impl true
  def run(args) do
    {opts, paths} =
      OptionParser.parse!(args,
        strict: [
          kind: :string,
          top: :integer,
          structural: :boolean,
          json: :boolean,
          proposed: :string
        ]
      )

    top = Keyword.get(opts, :top, 25)
    if top < 0, do: Mix.raise("--top must be nonnegative")

    kind = validate_kind(opts)

    case {paths, opts[:structural], opts[:proposed]} do
      {[file], true, nil} ->
        Mix.Task.run("app.start")
        rows = Candidates.rank(records(file), Preme.Templates.load!())
        filtered = if kind, do: Enum.filter(rows, &(Atom.to_string(&1.kind) == kind)), else: rows
        print_rows(filtered, top, opts[:json], "estimated")

      {[], nil, proposal} when is_binary(proposal) ->
        Mix.Task.run("app.start")
        print_rows(confirm(proposal), top, opts[:json], "confirmed")

      {[file], nil, nil} ->
        if opts[:json], do: Mix.raise("--json requires --structural or --proposed")
        IO.puts("potential_cards\taffected_cards\tunmatched_family")

        for {ready, total, family} <- limit(rank(records(file)), top) do
          IO.puts("#{ready}\t#{total}\t#{clean(family)}")
        end

      _ ->
        Mix.raise("Expected FILE [--structural] or --proposed YAML [--top N]")
    end
  end

  defp validate_kind(opts) do
    kind = opts[:kind]

    if kind &&
         !(opts[:structural] &&
             kind in ~w(trigger condition cost restriction effect subject wording)) do
      Mix.raise(
        "--kind requires --structural and a known component type (see mix help preme.candidates)"
      )
    end

    kind
  end

  defp records(file), do: File.stream!(file) |> Stream.map(&JSON.decode!/1)
  defp limit(rows, 0), do: rows
  defp limit(rows, top), do: Enum.take(rows, top)
  defp clean(s), do: String.replace(s, ["\n", "\r", "\t"], " ")

  defp confirm(path) do
    with {:ok, pool} <- Preme.CardPool.load(:vintage),
         {:ok, result} <- DryRun.run(path, pool) do
      unless result.ok? and result.changed_cards == [] and result.changed_abilities == [] do
        Mix.raise(
          "Proposal failed or changed existing IR. Inspect with mix preme.dry_run #{path}"
        )
      end

      Candidates.confirmed(result)
    else
      {:error, reason} -> Mix.raise("Could not run proposal: #{inspect(reason)}")
    end
  end

  defp print_rows(rows, top, json, mode) do
    unless json,
      do:
        IO.puts(
          "#{mode}_cards\taffected_cards\tkind\tcomponent\ttemplate_examples\tpredicate_slots"
        )

    for row <- limit(rows, top) do
      if json do
        IO.puts(JSON.encode!(Map.put(row, :mode, mode)))
      else
        templates = row.templates |> Enum.take(3) |> Enum.join(",")

        IO.puts(
          "#{length(row.cards)}\t#{length(row.affected)}\t#{row.kind}\t#{clean(row.component)}\t#{templates}\t#{Enum.join(row.predicates, ",")}"
        )
      end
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

      Enum.reduce(groups, counts, &increment(&2, &1, potential))
    end)
    |> Enum.map(fn {group, {n, total}} -> {n, total, group} end)
    |> Enum.sort_by(fn {n, total, group} -> {-n, -total, group} end)
  end

  defp increment(counts, group, potential) do
    Map.update(counts, group, {potential, 1}, fn {n, total} -> {n + potential, total + 1} end)
  end
end
