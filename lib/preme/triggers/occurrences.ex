defmodule Preme.Triggers.Occurrences do
  @moduledoc """
  Extracts and deduplicates triggering occurrences within a single observation
  (one event stream position or one batch query) for `Preme.Triggers.Subjects`
  (CR 603.2c, CR 700.1).

  Within a single observation, each occurrence is identified by its
  `{unit, subject, ordinal}` triple independently of payload so overlapping
  `{:any_of, arms}` matchers fire only once per logical event while repeated
  occurrences within the same event (such as multiple time counters removed
  together) keep distinct ordinals. Occurrences are never merged across
  different observations or different abilities.
  """
  alias Preme.Triggers.Definition

  @typedoc "A matched triggering subject paired with the event payload exposed to filters and effects."
  @type occurrence :: {subject :: term(), payload :: term()}

  @doc """
  Extracts matching occurrences for `arms` against `event` and `state` (the
  observed `%Preme.GameState{}`, or the subjects context map for `DealDamage`
  queries).

  For a single arm, delegates directly to the arm's domain module. For multiple
  arms, normalizes them via `Preme.Triggers.Definition.predicates/1` and
  deduplicates across arms with `union/1`. Earlier entries in a multi-counter
  time-counter removal (`{:earlier_time_removal, event}`) are excluded from
  `:last_time_counter_removed` and unwrapped for all other matchers.
  """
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

  @doc """
  Deduplicates extracted occurrences across matcher arms by `{unit, subject, ordinal}`,
  retaining the first arm's payload for each identity.

  Each arm assigns per-subject ordinals (`0, 1, ...`) in extraction order, so a
  repeated time-counter removal keeps distinct ordinals while overlapping arms
  matching the same occurrence collapse to one entry.
  """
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
