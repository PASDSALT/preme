defmodule Preme.IR.TriggerAmounts do
  @moduledoc """
  Amount references available to a trigger and their runtime interpretation.
  Every alternative must supply the requested value, even when the alternatives
  use different payloads. A counter trigger reads its selected placement.
  """
  alias Preme.Events

  @damage [
    :deals_damage,
    :deals_combat_damage,
    :is_dealt_damage,
    :deals_combat_damage_to_player,
    :deals_combat_damage_to_creature,
    :deals_noncombat_damage_to_opponent
  ]
  @life [:life_gained, :life_lost]
  @counters [:player_counters_added, :counters_put]

  def supports?({:any_of, events}, ref) when is_list(events),
    do: events != [] and Enum.all?(events, &supports?(&1, ref))

  def supports?(event, :triggering_damage_amount), do: event in @damage
  def supports?(event, :triggering_life_amount), do: event in @life
  def supports?(event, :triggering_event_amount), do: event in (@damage ++ @life ++ @counters)

  def read(%Events.LifeChange{delta: d}, ref)
      when ref in [:triggering_life_amount, :triggering_event_amount] and is_integer(d),
      do: abs(d)

  def read(%{amount: n}, ref)
      when ref in [:triggering_damage_amount, :triggering_event_amount] and is_integer(n) and
             n >= 0,
      do: n

  def read(_, _), do: 0
end
