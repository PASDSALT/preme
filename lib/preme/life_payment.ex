defmodule Preme.LifePayment do
  @moduledoc """
  Shared feasibility predicate for paying life as a cost (CR 119.4, CR 119.4b).

  Used across `Preme.Stack.CostFeasibility`, `Preme.Effects.OptionalPayment`,
  and `Preme.Replacements` so every subsystem enforces the same rule: a player
  can always pay `0` life regardless of their current life total (including at
  `0` or negative life), and can pay a positive life cost only when their
  available life total is at least that amount.
  """

  @doc """
  Returns `true` if a player with `life` available life can pay `amount` life
  (CR 119.4, CR 119.4b).

  Paying zero (or non-positive) life is always permitted even when `life` is
  zero or negative. Paying a positive amount requires `life` to be at least
  `amount`.
  """
  @spec payable?(integer(), non_neg_integer()) :: boolean()
  def payable?(life, amount), do: amount <= 0 or life >= amount
end
