defmodule Preme.QualityPredicatesTest do
  use ExUnit.Case, async: true
  alias Preme.QualityPredicates

  test "color cardinality over every subset of the five colors" do
    sets =
      Enum.reduce([:white, :blue, :black, :red, :green], [[]], fn c, sets ->
        sets ++ Enum.map(sets, &[c | &1])
      end)

    terms = QualityPredicates.hexproof(:printed)

    for colors <- sets do
      for {name, expected} <- [
            {"colored", colors != []},
            {"colorless", colors == []},
            {"monocolored", length(colors) == 1},
            {"multicolored", length(colors) > 1}
          ] do
        assert matches?(Map.fetch!(terms, name), colors) == expected
      end
    end
  end

  test "emitted pairs retain traversal and operand order" do
    assert QualityPredicates.color_pairs() == [
             [:blue, :white],
             [:blue, :red],
             [:blue, :green],
             [:black, :white],
             [:black, :blue],
             [:black, :red],
             [:black, :green],
             [:red, :white],
             [:green, :white],
             [:green, :red]
           ]
  end

  defp matches?({:color, c}, colors), do: c in colors
  defp matches?({:not, p}, colors), do: not matches?(p, colors)
  defp matches?({:or, ps}, colors), do: Enum.any?(ps, &matches?(&1, colors))
  defp matches?({:and, ps}, colors), do: Enum.all?(ps, &matches?(&1, colors))
end
