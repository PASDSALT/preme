defmodule Preme.Combat.DamageStep do
  @moduledoc """
  CR 510.4. Snapshot strike abilities even on creatures without power.
  Regular damage depends on the initial snapshot and current double strike.
  """
  @spec strikes_first?(MapSet.t()) :: boolean()
  def strikes_first?(keywords), do: :first_strike in keywords or :double_strike in keywords

  @spec eligible?(:none | :first_strike | :regular, boolean(), MapSet.t()) :: boolean()
  def eligible?(:first_strike, _, keywords), do: strikes_first?(keywords)

  def eligible?(:regular, initially_fast?, keywords),
    do: not initially_fast? or :double_strike in keywords

  def eligible?(:none, _, _), do: true
end
