defmodule Preme.Triggers.Occurrences do
  @moduledoc """
  CR 603.2c and 700.1. Select subjects for one observation (a single
  event position or a batch query). Within that scope an occurrence is
  identified by its unit, subject and repetition, independently of its
  payload. Never merge across different observations or different abilities.
  """
  alias Preme.Triggers.Definition

  @type occurrence :: {subject :: term(), payload :: term()}

  @spec select([term()], term(), map()) :: [occurrence()]
  def select([], _, _), do: []
  def select([one], event, state), do: extract(Definition.lookup(one), one, event, state)

  def select(arms, event, state) do
    arms
    |> Definition.predicates()
    |> Enum.map(fn arm ->
      unit = Definition.lookup(arm)
      {unit, extract(unit, arm, event, state)}
    end)
    |> union()
  end

  defp extract(nil, _, _, _), do: []
  defp extract(_, :last_time_counter_removed, {:earlier_time_removal, _}, _), do: []

  defp extract(unit, matcher, {:earlier_time_removal, event}, state),
    do: extract(unit, matcher, event, state)

  defp extract({domain, _}, matcher, event, state),
    do: domain.extract_subjects(matcher, event, state)

  @doc "Keep the first payload per identity. A repeated time removal has its own ordinal."
  @spec union([{term(), [occurrence()]}]) :: [occurrence()]
  def union(arms) do
    arms
    |> Enum.flat_map(fn {unit, matches} ->
      {indexed, _} =
        Enum.map_reduce(matches, %{}, fn {subject, _} = match, counts ->
          ordinal = Map.get(counts, subject, 0)
          {{{unit, subject, ordinal}, match}, Map.put(counts, subject, ordinal + 1)}
        end)

      indexed
    end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end
end
