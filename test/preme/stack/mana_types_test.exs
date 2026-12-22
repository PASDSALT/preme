defmodule Preme.ManaTypesTest do
  use ExUnit.Case, async: true
  alias Preme.ManaTypes

  test "canonical demand order includes colorless after the five colors" do
    assert ManaTypes.types() == [:W, :U, :B, :R, :G, :C]
    assert Enum.map(ManaTypes.types(), &ManaTypes.rank/1) == Enum.to_list(0..5)
    assert ManaTypes.colors() == [:white, :blue, :black, :red, :green]
    assert ManaTypes.by_symbol() == Map.new(Enum.zip([:W, :U, :B, :R, :G], ManaTypes.colors()))
  end

  test "only a positive typed component enables typed reductions" do
    amounts =
      Enum.reduce([:W, :U, :B, :R, :G, :C], [%{}], fn type, maps ->
        for m <- maps, n <- -1..1, do: Map.put(m, type, n)
      end)

    refute ManaTypes.typed_reduction?(%{generic: 2, S: 1, X: 1})

    for m <- amounts do
      assert ManaTypes.typed_reduction?(Map.put(m, :generic, 1)) == 1 in Map.values(m)
    end
  end
end
