defmodule Preme.Triggers.Damage do
  @moduledoc "CR 120 and 510. Source totals, object totals and individual hits."
  use Preme.Templates.ClauseRecorder, functions: [:extract_subjects]
  alias Preme.Events
  alias Preme.Triggers.DamageBatch

  # These are the historical trigger payloads used by IR.Eval and saved
  # continuations. They never go back through the event scan.
  def payload(batch, {:hit, _} = key), do: hd(DamageBatch.hits(batch, key))

  def payload(batch, {:received, id} = key),
    do: %{damage_received_by: id, amount: DamageBatch.amount(batch, key)}

  def payload(batch, {:dealt, src, combat?} = key),
    do: %{
      damage_batch: true,
      source_id: src,
      combat?: combat?,
      amount: DamageBatch.amount(batch, key)
    }

  def extract_subjects(:is_dealt_damage, %{damage_received_by: id} = event, _state),
    do: [{{:object, id}, event}]

  # CR 510.3a: Deals combat damage to a creature (once per damaged creature).
  def extract_subjects(
        :deals_combat_damage_to_creature,
        %Events.DealDamage{combat?: true, amount: amt, source_id: src, target: {:object, tgt}} =
          event,
        _scan_state
      )
      when is_integer(amt) and amt > 0 and is_integer(src) and is_integer(tgt) do
    [{{:combat_pair, src, tgt}, event}]
  end

  # CR 510.2: Deals combat damage to a player (once per player dealt combat damage).
  def extract_subjects(
        :deals_combat_damage_to_player,
        %Events.DealDamage{combat?: true, amount: amt, source_id: src, target: {:player, _}} =
          event,
        _scan_state
      )
      when is_integer(amt) and amt > 0 and not is_nil(src) do
    [{{:object, src}, event}]
  end

  # CR 120.3 / CR 603.2: "Whenever a source you control deals noncombat damage to an opponent".
  def extract_subjects(
        :deals_noncombat_damage_to_opponent,
        %Events.DealDamage{
          combat?: false,
          amount: amt,
          source_id: src,
          target: {:player, victim}
        } =
          event,
        _scan_state
      )
      when is_integer(amt) and amt > 0 and not is_nil(src) and not is_nil(victim) do
    [{{:noncombat_damage, src, victim}, event}]
  end

  def extract_subjects(:deals_damage, %{damage_batch: true, source_id: src} = event, _state),
    do: [{{:object, src}, event}]

  def extract_subjects(
        :deals_combat_damage,
        %{damage_batch: true, combat?: true, source_id: src} = event,
        _state
      ),
      do: [{{:object, src}, event}]

  def extract_subjects(_, _, _), do: []
end
