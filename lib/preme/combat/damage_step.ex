defmodule Preme.Combat.DamageStep do
  @moduledoc """
  Combat damage step participation predicates for first strike and double strike
  (CR 510.4, CR 702.4b, CR 702.7b).

  Called by `Preme.Combat.Damage` when initializing combat damage and filtering eligible
  damage sources in the `:first_strike` and `:regular` damage steps.

  Under CR 510.4, every attacking or blocking creature with first strike or double strike at
  the start of the first combat damage step is snapshotted regardless of its power. In the
  second (`:regular`) damage step, only creatures absent from that snapshot—plus any
  remaining combatants that currently have double strike—may assign combat damage.
  """

  @doc """
  Returns `true` if `keywords` includes `:first_strike` or `:double_strike` (CR 510.4).
  """
  @spec strikes_first?(MapSet.t()) :: boolean()
  def strikes_first?(keywords), do: :first_strike in keywords or :double_strike in keywords

  @doc """
  Returns `true` if a combatant is eligible to assign combat damage in the given damage
  step.

  ## Clauses

    * `:first_strike` — requires `:first_strike` or `:double_strike` in current `keywords`.
    * `:regular` — requires either `initially_fast?` to be `false` (did not have first
      strike or double strike when the first combat damage step began) or `:double_strike`
      in current `keywords`.
    * `:none` — returns `true` when no split damage step has been initialized yet.
  """
  @spec eligible?(:none | :first_strike | :regular, boolean(), MapSet.t()) :: boolean()
  def eligible?(:first_strike, _, keywords), do: strikes_first?(keywords)

  def eligible?(:regular, initially_fast?, keywords),
    do: not initially_fast? or :double_strike in keywords

  def eligible?(:none, _, _), do: true
end
