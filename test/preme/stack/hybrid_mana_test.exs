defmodule Preme.HybridManaTest do
  use ExUnit.Case, async: true
  alias Preme.HybridMana

  test "group order, first color first, and additions to existing amounts" do
    for n <- 0..5,
        {symbol, other, units} <- [{{:hybrid, :W, :U}, :U, 1}, {{:hybrid_2, :W}, :generic, 2}] do
      bases = [%{}, %{W: 1, U: 1, generic: 1, S: 2}]

      expected =
        for base <- bases, k <- 0..n do
          base
          |> Map.to_list()
          |> Enum.flat_map(fn {t, count} -> List.duplicate(t, count) end)
          |> Kernel.++(List.duplicate(:W, n - k) ++ List.duplicate(other, k * units))
          |> Enum.frequencies()
        end

      assert HybridMana.expand({symbol, n}, bases) == expected
    end
  end
end
