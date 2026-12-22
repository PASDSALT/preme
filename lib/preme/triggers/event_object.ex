defmodule Preme.Triggers.EventObject do
  @moduledoc "Compute the referenced event object before choices narrow the ability."
  alias Preme.GameObject
  alias Preme.ModeSpec
  alias Preme.PendingTrigger
  alias Preme.TargetSpec

  @doc """
  CR 603.2: whether a triggered ability's IR refers to the object its trigger event
  names (`:triggering_object`, a delayed trigger tracking the triggering move, or a
  target restriction such as `{:same_name_as, :triggering_object}`), inspected over the
  full unchosen ability: effect, condition, target specs and mode specs.

  `trigger_condition` is not inspected (it is checked at trigger time only and never
  re-checked at resolution), and neither are `filter` / `other_filter` (trigger-matching
  predicates). Nested ability scopes (granted abilities, custom specs, reflexive
  triggers, ...) are never falsely attributed to the outer trigger.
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
  The oracle adapter's `for` key (SCENARIOS.md, 2026-12-10): the `entity_id` of the
  object an instance's trigger event names, iff the ability's text refers to that object
  and the trigger event is not a self-only `:self` event (Persist, Undying, Cascade,
  Storm, whose IR uses `:triggering_object` as a synonym for `:self`). `nil` otherwise.

  A map that already carries the computed `for_entity_id` — a prompt summary or a
  `stack_data` — returns it as it stands: those carry `:event` and `:filter` no more once
  the trigger is on the stack, so recomputing `self_only_event_trigger?/2` over them would
  read `nil` for both and hand a self-only trigger (Persist, Undying, Cascade, Storm) an
  identity it does not have.

  CR 603.3 / CR 603.3c: the ability on the stack has the text of the ability that created
  it, so a trigger judged by the cached field it carries — `%PendingTrigger.event_object.refers?`
  or a prompt summary's `refers_to_event_object?` — is never recomputed over narrowed IR:
  `handle_trigger_choose_modes/4` clears `modes` and replaces them with the chosen mode's
  IR, so a modal trigger whose *other* mode refers to the event object would otherwise lose
  its `for` identity at `:choose_targets` and on `:stack`.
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

  # CR 509.3 / CR 603.2: The two-object events whose `filter: :self` matches the
  # source while the trigger event names the *other* object; every other `:self` event
  # names the source itself, so its `:triggering_object` is a synonym for `:self`.
  @two_object_events [
    :enlist,
    :blocks_creature,
    :becomes_blocked_by,
    :deals_combat_damage_to_creature,
    :becomes_targeted
  ]

  defp self_only_event_trigger?(event, :self), do: not event_names_other_object?(event)
  defp self_only_event_trigger?(_event, _filter), do: false

  defp event_names_other_object?(ev) when is_atom(ev), do: ev in @two_object_events

  defp event_names_other_object?({:any_of, evs}) when is_list(evs),
    do: Enum.any?(evs, &event_names_other_object?/1)

  defp event_names_other_object?(_), do: false

  # Scope boundaries mirror `Preme.IR.Validator.validate_trigger_referents/3`.
  defp ir_references_event_object?(:triggering_object), do: true

  defp ir_references_event_object?(
         {:create_delayed_trigger, %{tracked_source: :triggering_move}}
       ),
       do: true

  defp ir_references_event_object?({:create_delayed_trigger, %{tracked_subject: subj}}),
    do: ir_references_event_object?(subj)

  defp ir_references_event_object?({:create_delayed_trigger, _spec}), do: false

  defp ir_references_event_object?({:layer6, {:grant_ability, _ab}}), do: false
  defp ir_references_event_object?({:custom, _spec, _kws}), do: false
  defp ir_references_event_object?({:rule, _rule}), do: false
  defp ir_references_event_object?({:queue_reflexive_trigger, _body}), do: false

  defp ir_references_event_object?({:copy_of, obj_subj, _exc}),
    do: ir_references_event_object?(obj_subj)

  defp ir_references_event_object?({:create_emblem, subj, _inner_ab}),
    do: ir_references_event_object?(subj)

  defp ir_references_event_object?({:add_mana, _m, mult, _opts}),
    do: ir_references_event_object?(mult)

  defp ir_references_event_object?({:add_mana_choice, _a, mult, _opts}),
    do: ir_references_event_object?(mult)

  defp ir_references_event_object?({:add_mana_tracked, _m, mult, _spec}),
    do: ir_references_event_object?(mult)

  defp ir_references_event_object?({:register_effect, :continuous, spec}) when is_map(spec),
    do: ir_references_event_object?(Map.delete(spec, :filter))

  defp ir_references_event_object?({:register_effect, :replacement, %{affected: subj}}),
    do: ir_references_event_object?(subj)

  # CR 603.12: a reflexive trigger is its own triggered ability; only payer & cost here.
  defp ir_references_event_object?({:may_pay_cost, payer, cost, {:reflexive_trigger, _body}}),
    do: ir_references_event_object?(payer) or ir_references_event_object?(cost)

  defp ir_references_event_object?(%TargetSpec{filter: filter}),
    do: ir_references_event_object?(filter)

  defp ir_references_event_object?(%ModeSpec{targets: targets, effect: effect}),
    do: ir_references_event_object?(targets) or ir_references_event_object?(effect)

  defp ir_references_event_object?(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.any?(&ir_references_event_object?/1)

  defp ir_references_event_object?(term) when is_list(term),
    do: Enum.any?(term, &ir_references_event_object?/1)

  defp ir_references_event_object?(term) when is_map(term) and not is_struct(term),
    do: term |> Map.values() |> Enum.any?(&ir_references_event_object?/1)

  defp ir_references_event_object?(_other), do: false
end
