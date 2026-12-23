defmodule Preme.Triggers.Damage do
  @moduledoc "CR 120 and 510. Source totals, object totals and individual hits."
  use Preme.Templates.ClauseRecorder, functions: [:extract_subjects]
  alias Preme.Events
  alias Preme.IR.DamageTrigger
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

  def extract_subjects({:damage, {:either, :self}}, %{damage_received_by: id} = event, _state),
    do: [{{:object, id}, event}]

  def extract_subjects({:damage, {status, :any}}, %{damage_batch: true} = event, _) do
    if DamageTrigger.matches?(status, event.combat?),
      do: [{{:object, event.source_id}, event}],
      else: []
  end

  def extract_subjects(
        {:damage, {status, recipient}},
        %Events.DealDamage{amount: n, source_id: src} = hit,
        ctx
      )
      when is_integer(n) and n > 0 and is_integer(src) do
    if DamageTrigger.matches?(status, hit.combat?) do
      subject(recipient, hit.target, src, hit, ctx)
    else
      []
    end
  end

  def extract_subjects(_, _, _), do: []

  # Subjects checks creature characteristics and other_filter on the pair.
  defp subject(:creature, {:object, id}, src, hit, _) when is_integer(id),
    do: [{{:combat_pair, src, id}, hit}]

  defp subject(:player, {:player, _}, src, hit, _), do: [{{:object, src}, hit}]

  defp subject(:opponent, {:player, victim}, src, hit, ctx) when not is_nil(victim) do
    cond do
      victim == Map.get(ctx, :ctrl) -> []
      # Preserve the subject in saved controller-filtered triggers. Subjects
      # resolves control from characteristics or last known information.
      Map.get(ctx, :filter) == :controller -> [{{:noncombat_damage, src, victim}, hit}]
      true -> [{{:object, src}, hit}]
    end
  end

  defp subject(_, _, _, _, _), do: []
end
