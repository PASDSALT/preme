defmodule Preme.Effects.Division do
  @moduledoc """
  CR 601.2d and 608.2b. Keep shares keyed to the original tagged targets.
  Resolve recipient eligibility first. Never redistribute an absent share.
  """
  @type target :: {:player, term()} | {:object, integer()}
  @spec remaining([target()], map()) :: [{target(), pos_integer()}]
  def remaining(targets, shares) do
    for target <- targets,
        amount = Map.get(shares, target),
        is_integer(amount) and amount > 0,
        do: {target, amount}
  end
end
