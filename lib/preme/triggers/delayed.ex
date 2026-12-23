defmodule Preme.Triggers.Delayed do
  @moduledoc """
  Delayed triggered ability matching and consumption (CR 603.7, CR 106.6a,
  CR 400.7e).

  Invoked by `Preme.Triggers.Collection` after scanning object-resident
  triggers. Matches `%Preme.DelayedTrigger{}` registrations in
  `state.delayed_triggers` against executed events (spell casts, tagged mana
  spends, step boundaries, and battlefield-to-graveyard deaths), consumes
  one-shot registrations (`once?: true`), skips departed controllers
  (CR 800.4a), and queues matching triggers through `Preme.Triggers.Queue`.
  """
  alias Preme.Characteristics
  alias Preme.DelayedTrigger
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Predicate
  import Preme.Triggers.Queue, only: [player_lost?: 2, maybe_queue_trigger: 4]

  @doc """
  Matches `events` in order against `state.delayed_triggers`, removing consumed
  one-shot registrations and queuing triggered instances onto
  `state.pending_triggers`.

  Returns `{updated_state, trigger_queued_events}`.
  """
  def collect_delayed(%GameState{delayed_triggers: []} = state, _events), do: {state, []}

  def collect_delayed(%GameState{} = state, events) do
    Enum.reduce(events, {state, []}, fn ev, {acc, evs} -> match_delayed(acc, ev, evs) end)
  end

  # CR 603.7b: "When you next cast an instant or sorcery spell this turn".
  # Spell copies are not cast (CR 707.10), so they never emit CastSpell.
  defp match_delayed(state, %Events.CastSpell{player_id: caster, object_id: spell_oid} = ev, evs) do
    {fired, kept} =
      Enum.split_with(state.delayed_triggers, fn
        %DelayedTrigger{event: :cast_spell, controller_id: ^caster} = dt ->
          spell_matches?(state, spell_oid, dt)

        _ ->
          false
      end)

    retained = kept ++ Enum.filter(fired, &(&1.once? == false))
    queue_delayed(%{state | delayed_triggers: retained}, fired, ev, {:object, spell_oid}, evs)
  end

  # CR 106.6a: "When that mana is spent to cast ...". Any spend consumes the
  # tagged registration because that unit of mana can never be spent again.
  defp match_delayed(state, %Events.SpendMana{tags: [_ | _] = tags, spent_on: on} = ev, evs) do
    {spent, kept} =
      Enum.split_with(state.delayed_triggers, fn
        %DelayedTrigger{event: {:mana_spent, tag}} -> tag in tags
        _ -> false
      end)

    fired =
      if match?(%{kind: :spell}, ev.spend_context) and not is_nil(on) do
        Enum.filter(spent, &spell_matches?(state, on, &1))
      else
        []
      end

    retained = kept ++ Enum.filter(fired, &(&1.once? == false))
    subj = if is_integer(on), do: {:object, on}, else: nil
    queue_delayed(%{state | delayed_triggers: retained}, fired, ev, subj, evs)
  end

  # CR 603.7b: Step-based delayed triggers ("at the beginning of the next
  # upkeep", "at end of combat", "at the beginning of the next end step",
  # "at the beginning of the next cleanup step").
  defp match_delayed(state, %Events.StepChanged{step: step} = ev, evs)
       when step in [:upkeep, :end_of_combat, :end_step, :cleanup] do
    active_pid = state.active_player_id
    turn_num = state.turn_number

    {fired, kept} =
      Enum.split_with(state.delayed_triggers, fn
        %DelayedTrigger{
          event: {:step_begins, ^step},
          filter: filter,
          controller_id: ctrl,
          min_turn: min_t
        } ->
          (is_nil(min_t) or turn_num >= min_t) and
            delayed_step_filter_matches?(filter, active_pid, ctrl)

        _ ->
          false
      end)

    retained = kept ++ Enum.filter(fired, &(&1.once? == false))

    queue_delayed(
      %{state | delayed_triggers: retained},
      fired,
      ev,
      {:player, active_pid},
      evs
    )
  end

  # CR 603.7 / CR 400.7e: Tracked one-shot ("when that creature dies this turn")
  # and repeatable filtered ("whenever a creature dies this turn") delayed triggers.
  defp match_delayed(
         state,
         %Events.MoveZone{
           from: :battlefield,
           to: {:graveyard, _},
           object_id: old_oid,
           new_object_id: new_oid,
           lki_snapshot: lki
         } = ev,
         evs
       ) do
    {fired, kept} =
      Enum.split_with(state.delayed_triggers, fn
        %DelayedTrigger{event: :dies, tracked_object_ids: [_ | _] = tracked} ->
          old_oid in tracked

        %DelayedTrigger{event: :dies, filter: filter, controller_id: ctrl, source_object_id: src} ->
          delayed_dies_lki_matches?(lki, filter, ctrl, src)

        _ ->
          false
      end)

    retained = kept ++ Enum.filter(fired, &(&1.once? == false))
    # CR 400.7e: Expose the new graveyard object ID when present so return-from-graveyard
    # effects find the card in its destination zone.
    subj = if is_integer(new_oid), do: {:object, new_oid}, else: {:object, old_oid}
    queue_delayed(%{state | delayed_triggers: retained}, fired, ev, subj, evs)
  end

  defp match_delayed(state, _ev, evs), do: {state, evs}

  defp delayed_dies_lki_matches?(
         %Preme.LKI{characteristics: %Characteristics{} = chars} = lki,
         filter,
         ctrl,
         src_oid
       ) do
    ctx = Predicate.context_for_object(lki, %{controller_id: ctrl, source_object_id: src_oid})
    Predicate.matches_object?(chars, Predicate.normalize(filter), ctx)
  end

  defp delayed_dies_lki_matches?(_lki, _filter, _ctrl, _src_oid), do: false

  defp delayed_step_filter_matches?(filter, _active_pid, _ctrl) when filter in [nil, :any],
    do: true

  defp delayed_step_filter_matches?(filter, active_pid, ctrl) when filter in [:you, :controller],
    do: active_pid == ctrl

  defp delayed_step_filter_matches?(:opponent, active_pid, ctrl), do: active_pid != ctrl
  defp delayed_step_filter_matches?({:player, pid}, active_pid, _ctrl), do: active_pid == pid
  defp delayed_step_filter_matches?(_filter, _active_pid, _ctrl), do: false

  @doc """
  Returns the mana tags in `state.delayed_triggers` whose `{:mana_spent, tag}`
  delayed trigger would fire if spent on `spell_id` (CR 106.6a).

  Used during mana payment to identify tagged mana units whose spend trigger
  matches the spell currently on `:stack`.
  """
  def matching_mana_tags(state, spell_id) when is_integer(spell_id) do
    for %DelayedTrigger{event: {:mana_spent, tag}} = trigger <- state.delayed_triggers,
        spell_matches?(state, spell_id, trigger),
        do: tag
  end

  def matching_mana_tags(_, _), do: []

  defp spell_matches?(state, oid, %DelayedTrigger{filter: filter, controller_id: ctrl}) do
    case {Map.get(state.objects, oid), Characteristics.get(state, oid)} do
      {%GameObject{zone: :stack} = obj, {:ok, chars}} ->
        ctx = Predicate.context_for_object(obj, %{controller_id: ctrl})
        Predicate.matches_object?(chars, Predicate.normalize(filter), ctx)

      _ ->
        false
    end
  end

  defp queue_delayed(state, fired, ev, triggering_subject, evs) do
    Enum.reduce(fired, {state, evs}, fn %DelayedTrigger{} = dt, acc ->
      queue_single_delayed(acc, dt, ev, triggering_subject)
    end)
  end

  defp queue_single_delayed({acc, acc_evs}, %DelayedTrigger{} = dt, ev, triggering_subject) do
    # CR 800.4a: A player who has left the game does not put delayed triggers on the stack.
    if player_lost?(acc, dt.controller_id) do
      {acc, acc_evs}
    else
      ab = %{
        id: {:delayed, dt.id},
        line: dt.line,
        kind: :triggered,
        event: dt.event,
        filter: :any,
        targets: dt.targets,
        effect: dt.effect,
        text: dt.text
      }

      src_zone = object_zone(acc, dt.source_object_id)

      # CR 603.7d: Fall back to recorded LKI when the creating source has already left its zone.
      src_lki =
        if is_nil(src_zone) and is_integer(dt.source_object_id) do
          Map.get(acc.lki, dt.source_object_id)
        else
          nil
        end

      meta = %{
        controller_id: dt.controller_id,
        source_object_id: dt.source_object_id,
        source_entity_id: dt.source_entity_id,
        source_zone: src_zone,
        source_name: dt.source_name,
        triggering_event: ev,
        triggering_subject: triggering_subject,
        source_lki: src_lki,
        x_value: Map.get(dt, :x_value),
        tracked_object_ids: dt.tracked_object_ids || []
      }

      maybe_queue_trigger(acc, acc_evs, ab, meta)
    end
  end

  defp object_zone(state, oid) do
    case oid && Map.get(state.objects, oid) do
      %GameObject{zone: zone} -> zone
      _ -> nil
    end
  end
end
