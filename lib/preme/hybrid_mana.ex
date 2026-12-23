defmodule Preme.HybridMana do
  @moduledoc """
  Single-group expansion for hybrid mana symbols (CR 107.4e).

  Used as the reduction step by `Preme.ManaCost` and `Preme.ManaPool` to expand
  two-color hybrid groups (`{:hybrid, a, b}`) and monocolored two-generic hybrid
  groups (`{:hybrid_2, c}`) into concrete non-hybrid cost alternatives.

  For a group of `count` identical symbols, `expand/2` produces `count + 1`
  branches per incoming accumulator map, starting with all `count` symbols paid
  as the first color (`a` or `c`) and stepping through to all `count` symbols
  paid as the alternative (`b` or two generic mana per symbol). Callers own
  key normalization, symbol-group ordering, and deduplication.
  """

  @doc """
  Expands one hybrid symbol group (`{{:hybrid, a, b}, count}` or
  `{{:hybrid_2, c}, count}`) across every partial cost map in `acc` (CR 107.4e).

  For each map in `acc` and each split `k` from `0` to `count`, adds `count - k`
  units of the first color (`a` or `c`) and either `k` units of the second color
  `b` or twice `k` units of `:generic` mana, omitting zero-count additions.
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
