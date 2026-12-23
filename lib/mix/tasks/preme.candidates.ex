defmodule Mix.Tasks.Preme.Candidates do
  @shortdoc "Rank unmatched Vintage ability families and template candidates by coverage impact"
  @moduledoc """
  Ranks unmatched abilities from a coverage JSONL report or confirms newly
  compiling Vintage cards for a proposed template YAML file.

  ## Usage

      mix preme.candidates FILE [--top 25]
      mix preme.candidates FILE --structural [--kind KIND] [--json] [--top 25]
      mix preme.candidates --proposed PATH.yaml [--json] [--top 25]

  ## Modes

    * **Family mode** (default, `FILE` without `--structural`): reads a JSONL
      export produced by `mix preme.coverage --pool vintage --jsonl FILE` without
      starting the application. Groups unmatched normalized ability lines by
      collapsing trailing positive integers to `N`, and prints tab-separated
      `potential_cards`, `affected_cards`, and `unmatched_family` columns.
      A card counts toward `potential_cards` only when it has no compilation
      blockers and is missing solely that family.
    * **Structural mode** (`FILE --structural`): loads the local template
      library and probes unmatched abilities via `Preme.Templates.Candidates.rank/2`,
      ranking recurring unmatched fragments by how many blocker-free cards would
      match uniquely under a diagnostic stand-in.
    * **Proposed mode** (`--proposed PATH.yaml`): runs a Vintage dry run via
      `Preme.Templates.DryRun.run/2` and groups confirmed newly compiling cards
      by the combination of proposed template IDs they require.

  ## Options

    * `--top N` — maximum rows to display (default `25`; `0` prints all rows;
      must be non-negative).
    * `--structural` — enable structural fragment probing against the local
      template library.
    * `--kind KIND` — filter `--structural` output to one fragment kind:
      `trigger`, `condition`, `cost`, `restriction`, `effect`, `subject`, or
      `wording`.
    * `--proposed PATH` — evaluate a proposed template additions YAML file
      outside `templates/` against the Vintage pool.
    * `--json` — print one JSON object per row (including `oracle_id` lists,
      template evidence, and `"mode"` set to `"estimated"` or `"confirmed"`).
      Requires `--structural` or `--proposed`.

  ## Exit behavior

  Raises non-zero on invalid options, negative `--top`, unsupported mode
  combinations, `--json` in family mode, `--kind` outside `--structural` or
  with an unknown kind, pool/dry-run errors, or a proposal that fails dry-run
  checks or alters existing card or ability IR.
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

  # Exposed for unit tests; folds trailing positive integers into "N" and counts
  # blocker-free cards whose sole missing ability family is that group.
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
