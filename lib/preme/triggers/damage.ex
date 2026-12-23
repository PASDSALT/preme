defmodule Preme.Triggers.Damage do
  @moduledoc """
  Damage trigger domain (CR 120, CR 510).

  Registered in `Preme.Triggers.Definition` and paired with
  `Preme.Triggers.DamageBatch` and `Preme.IR.DamageTrigger`. Materializes
  trigger payloads for recipient totals, source totals, and individual hits
  during `Preme.Triggers.Collection`, then extracts `{subject_ref, payload}`
  occurrences via `Preme.Triggers.Occurrences.select/3`.
  """
  use Preme.Templates.ClauseRecorder, functions: [:extract_subjects]
  alias Preme.Events
  alias Preme.IR.DamageTrigger
  alias Preme.Triggers.DamageBatch

  @doc """
  Materializes the trigger event payload for `query` from `batch`.

  Produces the payload shapes consumed by `extract_subjects/3`,
  `Preme.IR.Eval`, and serialized prompt continuations:
    * `{:hit, index}` — the single `Preme.Events.DealDamage` hit struct.
    * `{:received, oid}` — `%{damage_received_by: oid, amount: total}`.
    * `{:dealt, src_oid, combat?}` —
      `%{damage_batch: true, source_id: src_oid, combat?: combat?, amount: total}`.

  These synthetic total payloads are created only for trigger matching and
  resolution; they are never fed back into the event pipeline.
  """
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

  @doc """
  Extracts damage trigger occurrences for a `{:damage, {status, recipient}}`
  matcher from a materialized `payload`.

  Handles recipient totals (`{:either, :self}`), combat-partitioned source
  totals (`{status, :any}`), and positive individual `Preme.Events.DealDamage`
  hits (`:creature`, `:player`, and `:opponent`). For `%Events.DealDamage{}`,
  the third argument is the `Preme.Triggers.Subjects` context map containing
  `:ctrl` so `:opponent` can compare the damaged player against the observer's
  controller.
  """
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

  # `Preme.Triggers.Subjects` enforces creature characteristics and any `other_filter` on the pair.
  defp subject(:creature, {:object, id}, src, hit, _) when is_integer(id),
    do: [{{:combat_pair, src, id}, hit}]

  defp subject(:player, {:player, _}, src, hit, _), do: [{{:object, src}, hit}]

  defp subject(:opponent, {:player, victim}, src, hit, ctx) when not is_nil(victim) do
    %{ctrl: ctrl} = ctx
    if victim != ctrl, do: [{{:object, src}, hit}], else: []
  end

  defp subject(_, _, _, _, _), do: []
end
