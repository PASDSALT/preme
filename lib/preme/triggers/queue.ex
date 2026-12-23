defmodule Preme.Triggers.Queue do
  @moduledoc """
  Shared trigger-queueing stage used by `Preme.Triggers.Collection`,
  `Preme.Triggers.Delayed`, `Preme.Triggers.Deferred`, and
  `Preme.Triggers.StateTriggers`.

  Enforces per-turn trigger limits against live `state.turn_history`, evaluates
  trigger-time and CR 603.4 intervening-`if` conditions against the observed
  board snapshot (`scan_state` for CR 603.10a look-back triggers), captures the
  triggering player and CR 400.7 event-object `entity_id`, allocates a trigger
  ID, appends `%Preme.PendingTrigger{}` to `state.pending_triggers`, and emits
  `%Preme.Events.TriggerQueued{}`.
  """
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.LKI
  alias Preme.PendingTrigger
  alias Preme.Player
  alias Preme.Triggers.EventObject
  alias Preme.TurnHistory

  @doc """
  Evaluates a CR 603.4 / CR 608.2a intervening-`if` condition against `state`
  and `ctx`. Returns `true` when `cond_expr` is `nil`.
  """
  @spec evaluate_condition(GameState.t(), term(), map()) :: boolean()
  def evaluate_condition(_state, nil, _ctx), do: true
  def evaluate_condition(state, cond_expr, ctx), do: Eval.eval_bool(state, cond_expr, ctx, %{})

  @doc "Returns `true` if `player_id` has left the game in `state` (CR 800.4a)."
  def player_lost?(state, player_id) do
    Player.lost?(state.players, player_id)
  end

  @doc """
  Returns `true` if `ab` on `source_object_id` has already reached its
  `:max_triggers_per_turn` cap in `state.turn_history`.
  """
  def over_turn_trigger_limit?(state, ab, source_object_id) do
    case Map.get(ab, :max_triggers_per_turn) do
      max_per_turn when is_integer(max_per_turn) ->
        TurnHistory.ability_trigger_count(state.turn_history, source_object_id, ab.id) >=
          max_per_turn

      _ ->
        false
    end
  end

  @doc """
  Returns `true` if both `ab.trigger_condition` (checked only at trigger time)
  and `ab.condition` (CR 603.4 intervening-`if`, re-checked at resolution) hold
  against `state` and `meta`.
  """
  def trigger_conditions_met?(state, ab, meta) do
    cond_ctx =
      Map.take(meta, [
        :controller_id,
        :source_object_id,
        :source_lki,
        :triggering_event,
        :triggering_subject,
        :triggering_player_id,
        :x_value
      ])

    evaluate_condition(state, Map.get(ab, :trigger_condition), cond_ctx) and
      evaluate_condition(state, Map.get(ab, :condition), cond_ctx)
  end

  @doc """
  Shorthand for `maybe_queue_trigger/5` when the observed board is `state` itself.
  """
  def maybe_queue_trigger(state, acc_events, ab, meta),
    do: maybe_queue_trigger(state, acc_events, ab, state, meta)

  @doc """
  Queues `ab` onto `state.pending_triggers` if it is under its per-turn trigger
  limit and its conditions hold on `scan_state`.

  CR 603.10a: `scan_state` is the observation snapshot (`before_state` for
  look-back triggers, live `state` otherwise) used for condition evaluation,
  while per-turn limits, post-event LKI lookup for `triggering_player_id`, and
  queue writes apply to the evolving live `state`.
  """
  def maybe_queue_trigger(state, acc_events, ab, scan_state, meta) do
    if over_turn_trigger_limit?(state, ab, meta.source_object_id) do
      {state, acc_events}
    else
      triggering_player_id =
        resolve_triggering_player_id(state, meta.triggering_subject, meta.triggering_event)

      meta = Map.put(meta, :triggering_player_id, triggering_player_id)

      # Only `ab.condition` (not `ab.trigger_condition`) is rechecked at resolution (CR 603.4).
      if trigger_conditions_met?(scan_state, ab, meta) do
        queue_trigger(state, acc_events, ab, meta)
      else
        {state, acc_events}
      end
    end
  end

  @doc """
  Allocates a trigger ID, updates per-turn trigger history when `ab` is capped,
  appends a `%Preme.PendingTrigger{}` to `state.pending_triggers`, and appends
  `%Preme.Events.TriggerQueued{}` to `acc_events`.
  """
  def queue_trigger(state, acc_events, ab, meta) do
    {tid, next_state} = GameState.allocate_trigger_id(state)
    line = Map.get(ab, :line, 1)
    max_per_turn = Map.get(ab, :max_triggers_per_turn)

    next_history =
      record_ability_trigger_if_limited(
        next_state.turn_history,
        max_per_turn,
        meta.source_object_id,
        ab.id
      )

    pending = build_pending_trigger(state, tid, ab, meta)

    queued_ev = %Events.TriggerQueued{
      trigger_id: tid,
      controller_id: meta.controller_id,
      source_object_id: meta.source_object_id,
      source_entity_id: meta.source_entity_id,
      source_zone: meta.source_zone,
      source_name: meta.source_name,
      ability_id: ab.id,
      line: line
    }

    {%{
       next_state
       | turn_history: next_history,
         pending_triggers: next_state.pending_triggers ++ [pending]
     }, acc_events ++ [queued_ev]}
  end

  defp record_ability_trigger_if_limited(turn_history, max_per_turn, source_object_id, ab_id)
       when is_integer(max_per_turn) do
    TurnHistory.record_ability_trigger(turn_history, source_object_id, ab_id)
  end

  defp record_ability_trigger_if_limited(turn_history, _max_per_turn, _source_object_id, _ab_id) do
    turn_history
  end

  defp build_pending_trigger(state, tid, ab, meta) do
    triggering_object_id =
      Eval.triggering_object_id(meta.triggering_subject, meta.triggering_event)

    %PendingTrigger{
      id: tid,
      controller_id: meta.controller_id,
      source_object_id: meta.source_object_id,
      source_entity_id: meta.source_entity_id,
      source_zone: meta.source_zone,
      source_name: meta.source_name,
      ability_id: ab.id,
      line: Map.get(ab, :line, 1),
      from_object_id: Map.get(ab, :from_object_id),
      from_entity_id: Map.get(ab, :from_entity_id),
      from_line: Map.get(ab, :from_line),
      text: Map.get(ab, :text),
      event: ab.event,
      filter: Map.get(ab, :filter, :self),
      targets: Map.get(ab, :targets, []),
      effect: Map.get(ab, :effect),
      modes: Map.get(ab, :modes, []),
      mode_count: Map.get(ab, :mode_count),
      allow_repeat_modes?: Map.get(ab, :allow_repeat_modes?, false),
      unique_modes: %{
        per_object?: Map.get(ab, :unique_modes_per_object?, false),
        prior_chosen: Map.get(meta, :prior_chosen_modes, MapSet.new())
      },
      condition: Map.get(ab, :condition),
      triggering_event: meta.triggering_event,
      triggering_subject: meta.triggering_subject,
      triggering_player_id: Map.get(meta, :triggering_player_id),
      event_object: %{
        object_id: triggering_object_id,
        entity_id: resolve_trigger_object_entity_id(state, triggering_object_id),
        refers?: EventObject.refers_to_event_object?(ab)
      },
      source_lki: meta.source_lki,
      x_value: Map.get(meta, :x_value),
      tracked_object_ids: Map.get(meta, :tracked_object_ids, [])
    }
  end

  # CR 400.7: The event object's physical `entity_id` is captured when the trigger is
  # queued, so it stays available after the object leaves its zone or was already in
  # `state.lki` (as for `:dies` / `:sacrificed` / `:leaves_battlefield`).
  defp resolve_trigger_object_entity_id(_state, oid) when not is_integer(oid), do: nil

  defp resolve_trigger_object_entity_id(state, oid) do
    case Map.get(state.objects, oid) do
      %GameObject{entity_id: eid} when not is_nil(eid) ->
        eid

      _ ->
        case Map.get(state.lki, oid) do
          %LKI{entity_id: eid} when not is_nil(eid) -> eid
          _ -> nil
        end
    end
  end

  @doc """
  Derives the triggering player ID ("that player") from `subj` and `ev` via
  `Preme.IR.Eval.resolve_triggering_player_id/3` (CR 603.3d, CR 608.2b).
  """
  def resolve_triggering_player_id(state, subj, ev) do
    Eval.resolve_triggering_player_id(state, subj, ev)
  end
end
