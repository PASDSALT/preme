defmodule Preme.Triggers.EventObject do
  @moduledoc """
  Event-object reference analysis and identity projection for triggered abilities
  (CR 603.2, CR 603.3, CR 603.3c).

  Called by `Preme.Triggers.Queue` when building a `%Preme.PendingTrigger{}` and
  delegated through `Preme.Triggers.Collection` and `Preme.Triggers` for order
  prompts, mode/target prompts, and stack entries. Evaluates references against
  the full unchosen ability before modal choices narrow the IR, so simultaneous
  triggers from the same source targeting or referring to different event
  objects keep a stable `for_entity_id` identity through stacking and
  resolution.
  """
  alias Preme.GameObject
  alias Preme.IR.EffectScope
  alias Preme.ModeSpec
  alias Preme.PendingTrigger
  alias Preme.TargetSpec

  @doc """
  Returns `true` if a triggered ability's IR refers to the object named by its
  trigger event (CR 603.2) — either `:triggering_object`, a delayed trigger
  with `tracked_source: :triggering_move`, or a target filter referencing
  `:triggering_object` (such as `{:same_name_as, :triggering_object}`).

  Inspects the full unchosen ability (`:effect`, `:condition`, `:targets`, and
  `:modes`) while respecting nested ability scope boundaries via
  `Preme.IR.EffectScope.classify/1` so granted abilities, reflexive triggers,
  and custom ability specs are never attributed to the outer trigger.
  `:trigger_condition` (checked only at trigger time) and `:filter` /
  `:other_filter` (trigger-matching predicates) are intentionally skipped.
  """
  @spec refers_to_event_object?(map()) :: boolean()
  def refers_to_event_object?(ab_or_trigger) do
    Enum.any?(
      [
        Map.get(ab_or_trigger, :effect),
        Map.get(ab_or_trigger, :condition),
        Map.get(ab_or_trigger, :targets, []),
        Map.get(ab_or_trigger, :modes, [])
      ],
      &ir_references_event_object?/1
    )
  end

  @doc """
  Returns the `entity_id` of the object a trigger instance's event names, or
  `nil` when the instance has no distinct event-object identity.

  Returns a non-nil `entity_id` only when the ability's full text refers to the
  event object and the trigger is not a self-only `:self` event (such as
  persist, undying, cascade, or storm, whose IR uses `:triggering_object` as a
  synonym for `:self`).

  Maps that already store `:for_entity_id` — such as prompt summaries and
  `stack_data` — return the stored value directly (even if `nil`): once a
  trigger reaches the stack it no longer carries `:event` or `:filter`, so
  re-evaluating `self_only_event_trigger?/2` would misread both as `nil` and
  falsely assign an identity to self-only triggers.

  Similarly, per CR 603.3 and CR 603.3c, a `%Preme.PendingTrigger{}` or prompt
  summary with a cached `refers?` / `refers_to_event_object?` boolean uses that
  cached result rather than re-walking narrowed IR: choosing modes clears
  `modes` and substitutes the chosen mode's IR, which would otherwise drop the
  identity when an unchosen mode referenced the event object.
  """
  @spec for_entity_id(map()) :: GameObject.entity_id() | nil
  def for_entity_id(%{for_entity_id: cached}), do: cached

  def for_entity_id(trigger_or_summary) do
    cond do
      not refers_to_event_object_cached?(trigger_or_summary) ->
        nil

      self_only_event_trigger?(
        Map.get(trigger_or_summary, :event),
        Map.get(trigger_or_summary, :filter)
      ) ->
        nil

      true ->
        cached_event_object_entity_id(trigger_or_summary)
    end
  end

  # The cached answer wins when present (CR 603.3c); a plain map without it is recomputed.
  defp refers_to_event_object_cached?(%PendingTrigger{event_object: %{refers?: cached}}),
    do: cached

  defp refers_to_event_object_cached?(%{refers_to_event_object?: cached})
       when is_boolean(cached),
       do: cached

  defp refers_to_event_object_cached?(trigger_or_summary),
    do: refers_to_event_object?(trigger_or_summary)

  defp cached_event_object_entity_id(%PendingTrigger{event_object: %{entity_id: eid}}), do: eid

  defp cached_event_object_entity_id(trigger_or_summary) do
    case Map.get(trigger_or_summary, :triggering_object_entity_id) do
      eid when is_integer(eid) -> eid
      _ -> nil
    end
  end

  # CR 509.3 / CR 603.2: Two-object events where `filter: :self` matches the
  # source while the trigger event names the *other* object; every other `:self`
  # event names the source itself, making `:triggering_object` synonymous with `:self`.
  @two_object_events [
    :enlist,
    :blocks_creature,
    :becomes_blocked_by,
    :becomes_targeted
  ]

  defp self_only_event_trigger?(event, :self), do: not event_names_other_object?(event)
  defp self_only_event_trigger?(_event, _filter), do: false

  defp event_names_other_object?(ev) when is_atom(ev), do: ev in @two_object_events

  defp event_names_other_object?({:any_of, evs}) when is_list(evs),
    do: Enum.any?(evs, &event_names_other_object?/1)

  defp event_names_other_object?(ev), do: Preme.IR.DamageTrigger.names_creature?(ev)

  # Nested ability scope boundaries are owned by `Preme.IR.EffectScope`.
  defp ir_references_event_object?(:triggering_object), do: true

  defp ir_references_event_object?(
         {:create_delayed_trigger, %{tracked_source: :triggering_move}}
       ),
       do: true

  defp ir_references_event_object?(%TargetSpec{filter: filter}),
    do: ir_references_event_object?(filter)

  defp ir_references_event_object?(%ModeSpec{targets: targets, effect: effect}),
    do: ir_references_event_object?(targets) or ir_references_event_object?(effect)

  defp ir_references_event_object?(term) do
    case EffectScope.classify(term) do
      {_, %{outer: outer}} ->
        Enum.any?(outer, &ir_references_event_object?/1)

      # Walkers also visit non-effect operands (subjects, predicates, and values).
      kind when kind in [:transparent, :unknown] ->
        transparent_references_event_object?(term)
    end
  end

  defp transparent_references_event_object?(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.any?(&ir_references_event_object?/1)

  defp transparent_references_event_object?(term) when is_list(term),
    do: Enum.any?(term, &ir_references_event_object?/1)

  defp transparent_references_event_object?(term) when is_map(term) and not is_struct(term),
    do: term |> Map.values() |> Enum.any?(&ir_references_event_object?/1)

  defp transparent_references_event_object?(_other), do: false
end
