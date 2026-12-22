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
          Enum.with_index(arm, fn {subject, _} = event, i ->
            count = Enum.count(Enum.take(arm, i), &(elem(&1, 0) == subject))
            {{subject, count}, event}
          end)
        end)
        |> Enum.uniq_by(&elem(&1, 0))
        |> Enum.map(&elem(&1, 1))

      assert Occurrences.union(Enum.map(alternatives, fn arm -> {:test, arm} end)) == expected
    end
  end
end
