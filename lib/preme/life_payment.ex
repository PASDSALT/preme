defmodule Preme.LifePayment do
  @moduledoc "CR 119.4 and 119.4b. Zero life can be paid even at a negative balance."
  @spec payable?(integer(), non_neg_integer()) :: boolean()
  def payable?(life, amount), do: amount <= 0 or life >= amount
end
