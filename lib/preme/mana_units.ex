defmodule Preme.ManaUnits do
  @moduledoc """
  Exact special-unit preservation check for replaying recorded mana payments
  under illegal-action reversal (CR 734.1).

  Called by `Preme.ManaPool.replay_spend/3` when replaying a previously
  completed payment against a reconstructed pool. Because `%Preme.ManaPool{}`
  counts every special unit inside its per-type `mana` totals, two invariants
  must hold after subtracting the recorded spend:

  1. Every recorded special unit in `spent` exists in `units` (multiset
     containment).
  2. Each mana type's remaining pool total in `after_counts` is large enough to
     cover all surviving unspent special units of that type; otherwise an
     ordinary mana unit would silently be replaced by a restricted, tagged,
     persistent, on-spend-effect, or snow-source unit.
  """

  @doc """
  Computes the surviving special mana units after removing `spent` from `units`
  and verifying that `after_counts` still covers every unspent special unit by
  mana type (CR 734.1).

  `after_counts` must contain an integer entry for every mana type present in
  the surviving units (as guaranteed by `%Preme.ManaPool{}.mana`). Returns
  `{:ok, surviving_units}` when both multiset containment and per-type coverage
  hold, or `:error` otherwise.
  """
  @spec remaining([map()], [map()], map()) :: {:ok, [map()]} | :error
  def remaining(units, spent, after_counts) do
    remaining = units -- spent

    if length(remaining) + length(spent) == length(units) and
         Enum.all?(Enum.frequencies_by(remaining, & &1.type), fn {type, n} ->
           Map.fetch!(after_counts, type) >= n
         end), do: {:ok, remaining}, else: :error
  end
end
