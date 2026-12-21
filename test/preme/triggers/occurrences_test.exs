defmodule Preme.Triggers.OccurrencesTest do
  use ExUnit.Case, async: true
  alias Preme.Triggers.Occurrences

  test "overlap preserves each subject, payload and repetition in first discovery order" do
    events = [{{:object, 1}, :left}, {{:object, 1}, :removed}, {{:object, 2}, :removed}]
    arms = [[]] ++ for(a <- events, do: [a]) ++ for a <- events, b <- events, do: [a, b]

    assert Occurrences.union([]) == []

    for first <- arms, second <- arms, third <- arms do
      alternatives = [first, second, third]
      # Give each occurrence an ordinal within its own arm, then deduplicate identities.
      expected =
        alternatives
        |> Enum.flat_map(fn arm ->
          Enum.with_index(arm, fn event, i ->
            {event, Enum.count(Enum.take(arm, i), &(&1 == event))}
          end)
        end)
        |> Enum.uniq()
        |> Enum.map(&elem(&1, 0))

      assert Occurrences.union(alternatives) == expected
    end
  end
end
