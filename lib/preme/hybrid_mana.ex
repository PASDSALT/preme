defmodule Preme.HybridMana do
  @moduledoc """
  CR 107.4. Enumerate a single hybrid symbol group, first color first.
  Callers own normalization, source order and when to discard duplicates.
  """
  @spec expand({tuple(), non_neg_integer()}, [map()]) :: [map()]
  def expand({{:hybrid, a, b}, count}, acc) do
    for acc_map <- acc, k <- 0..count do
      acc_map
      |> add_opt_mana(a, count - k)
      |> add_opt_mana(b, k)
    end
  end

  def expand({{:hybrid_2, c}, count}, acc) do
    for acc_map <- acc, k <- 0..count do
      acc_map
      |> add_opt_mana(c, count - k)
      |> add_opt_mana(:generic, 2 * k)
    end
  end

  defp add_opt_mana(map, _key, 0), do: map
  defp add_opt_mana(map, key, n) when n > 0, do: Map.update(map, key, n, &(&1 + n))
end
