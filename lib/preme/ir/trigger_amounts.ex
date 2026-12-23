defmodule Preme.IR.TriggerAmounts do
  @moduledoc """
  Static capability checks and runtime extraction for numeric trigger-amount
  references (`:triggering_damage_amount`, `:triggering_life_amount`, and
  `:triggering_event_amount`).

  Used by `Preme.IR.TriggerReferences` during IR validation to ensure every arm
  of a trigger event supplies any amount reference used by its condition or
  effect, and by `Preme.IR.Eval` at resolution time to read the numeric amount
  from the triggering event payload (damage hits/batches, life-change events,
  or selected counter-placement records).
  """

  alias Preme.Events

  @life [:life_gained, :life_lost]
  @counters [:player_counters_added, :counters_put]

  @doc """
  Returns `true` if `event` supplies numeric amount reference `ref`.

  For `{:any_of, events}`, the list must be non-empty and every arm must
  support `ref`—even when arms carry different runtime payload shapes.
  """
  def supports?({:any_of, events}, ref) when is_list(events),
    do: events != [] and Enum.all?(events, &supports?(&1, ref))

  def supports?({:damage, _} = event, ref), do: Preme.IR.DamageTrigger.supports?(event, ref)
  def supports?(_, :triggering_damage_amount), do: false
  def supports?(event, :triggering_life_amount), do: event in @life
  def supports?(event, :triggering_event_amount), do: event in (@life ++ @counters)

  @doc """
  Reads the non-negative numeric amount for `ref` from a triggering `event`
  payload, returning `0` when the payload does not carry a matching amount.

  Life-change events return the magnitude of `delta`; damage hits/batches and
  counter-placement payloads read their non-negative integer `:amount` field.
  """
  def read(%Events.LifeChange{delta: d}, ref)
      when ref in [:triggering_life_amount, :triggering_event_amount] and is_integer(d),
      do: abs(d)

  def read(%{amount: n}, ref)
      when ref in [:triggering_damage_amount, :triggering_event_amount] and is_integer(n) and
             n >= 0,
      do: n

  def read(_, _), do: 0
end
