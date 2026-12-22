defmodule Preme.Triggers.Madness do
  @moduledoc "CR 702.35a. Queue the trigger for a card exiled by the discard replacement."
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.PendingTrigger
  import Preme.Triggers.Queue, only: [player_lost?: 2]

  # CR 702.35a: When a card is exiled via the madness discard replacement, queue its
  # exile-zone madness trigger for its owner.
  def collect_madness_triggers(state, executed_events) do
    Enum.reduce(executed_events, {state, []}, fn
      %Events.MoveZone{
        to: :exile,
        reason: :madness_exile,
        object_id: old_hand_oid,
        new_object_id: exiled_oid,
        meta: move_meta
      } = ev,
      {acc_state, acc_evs}
      when is_integer(exiled_oid) ->
        maybe_queue_madness_trigger(
          acc_state,
          acc_evs,
          ev,
          old_hand_oid,
          exiled_oid,
          move_meta
        )

      _, acc ->
        acc
    end)
  end

  defp maybe_queue_madness_trigger(state, acc_evs, ev, old_hand_oid, exiled_oid, move_meta) do
    case Map.get(state.objects, exiled_oid) do
      %GameObject{owner_id: owner_id} = obj ->
        if player_lost?(state, owner_id) do
          {state, acc_evs}
        else
          queue_madness_trigger(state, acc_evs, ev, obj, old_hand_oid, exiled_oid, move_meta)
        end

      _ ->
        {state, acc_evs}
    end
  end

  defp queue_madness_trigger(
         acc_state,
         acc_evs,
         ev,
         %GameObject{owner_id: owner_id, entity_id: eid} = obj,
         old_hand_oid,
         exiled_oid,
         move_meta
       ) do
    {trig_id, s1} = GameState.allocate_trigger_id(acc_state)
    name = obj.base.name
    mc = Map.get(move_meta, :madness_cost)
    src_info = Map.get(move_meta, :madness_source) || %{}
    line = Map.get(src_info, :line) || 1
    from_oid = Map.get(src_info, :from_object_id)
    from_eid = Map.get(src_info, :from_entity_id)
    from_line = Map.get(src_info, :from_line)

    pending = %PendingTrigger{
      id: trig_id,
      controller_id: owner_id,
      source_object_id: exiled_oid,
      source_entity_id: eid,
      source_zone: :exile,
      source_name: name,
      ability_id: {:keyword_trigger, :madness, 0},
      line: line,
      from_object_id: from_oid,
      from_entity_id: from_eid,
      from_line: from_line,
      text:
        "When #{name} is exiled this way, you may cast it by paying its madness cost rather than paying its mana cost. If you don't, put it into your graveyard.",
      event: :discards_card,
      triggering_event: ev,
      triggering_subject: {:object, exiled_oid},
      event_object: %{object_id: exiled_oid, entity_id: eid, refers?: false},
      targets: [],
      effect: {:madness_trigger, exiled_oid, old_hand_oid, mc}
    }

    queued_ev = %Events.TriggerQueued{
      trigger_id: trig_id,
      controller_id: owner_id,
      source_object_id: exiled_oid,
      source_entity_id: eid,
      ability_id: {:keyword_trigger, :madness, 0},
      line: line
    }

    {%{s1 | pending_triggers: s1.pending_triggers ++ [pending]}, acc_evs ++ [queued_ev]}
  end
end
