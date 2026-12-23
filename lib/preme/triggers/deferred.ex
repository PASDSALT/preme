defmodule Preme.Triggers.Deferred do
  @moduledoc """
  Deferred becomes-targeted trigger collection (CR 601.2c, CR 601.2i,
  CR 603.2c).

  Targets are chosen at CR 601.2c before costs are paid at CR 601.2g–h, so a
  targeted permanent can leave the battlefield (for example, as a sacrifice
  cost) or change abilities before the spell or ability finishes being cast or
  activated. Delegated through `Preme.Triggers.Collection` and `Preme.Triggers`:

    * `collect_becomes_targeted/4` snapshots matching triggers and their
      source last-known information at target-selection time without mutating
      `state.pending_triggers`.
    * `enqueue_deferred/2` commits those snapshots onto `state.pending_triggers`
      at CR 601.2i; if the cast or activation is cancelled (CR 734.1), the
      caller simply discards the deferred list.
  """
  alias Preme.Characteristics
  alias Preme.Events
  alias Preme.GameState
  alias Preme.Player
  alias Preme.TargetSpec
  alias Preme.Zones
  alias Preme.Triggers.Subjects
  import Preme.Triggers.Source

  import Preme.Triggers.Queue,
    only: [
      player_lost?: 2,
      queue_trigger: 4,
      resolve_triggering_player_id: 3,
      trigger_conditions_met?: 3,
      over_turn_trigger_limit?: 3
    ]

  @doc """
  Snapshots becomes-targeted triggers (such as ward) at CR 601.2c target
  selection, before CR 601.2g–h cost payment.

  Considers only distinct `{:object, oid}` entries in `target_refs` so a spell
  or ability that targets the same permanent multiple times triggers at most
  once per object (CR 603.2c). Returns deferred `{ability, meta}` tuples with
  captured source LKI and evaluated trigger conditions, ready to be passed to
  `enqueue_deferred/2` at CR 601.2i or discarded on CR 734.1 cancellation.
  Returns `[]` when the game is `:finished` or no object targets were chosen.
  """
  @spec collect_becomes_targeted(
          GameState.t(),
          [TargetSpec.target_ref()],
          Preme.GameObject.object_id(),
          Player.id()
        ) :: [map()]
  def collect_becomes_targeted(%GameState{status: :finished}, _refs, _stack_oid, _ctrl),
    do: []

  def collect_becomes_targeted(%GameState{} = state, target_refs, stack_oid, controller_id)
      when is_list(target_refs) do
    object_refs =
      target_refs
      |> Enum.filter(&match?({:object, _}, &1))
      |> Enum.uniq()

    if object_refs == [] do
      []
    else
      chars_map = Characteristics.all(state)

      Enum.flat_map(object_refs, fn {:object, _target_oid} = ref ->
        collect_becomes_targeted_for_ref(state, chars_map, ref, stack_oid, controller_id)
      end)
    end
  end

  defp collect_becomes_targeted_for_ref(state, chars_map, ref, stack_oid, controller_id) do
    ev = %Events.BecomesTargeted{
      target_ref: ref,
      stack_object_id: stack_oid,
      controller_id: controller_id
    }

    state.objects
    |> Map.keys()
    |> Enum.sort()
    |> Enum.flat_map(&collect_deferred_for_object(state, chars_map, &1, ev))
  end

  @doc """
  Enqueues deferred CR 601.2c becomes-targeted triggers onto
  `state.pending_triggers` once the spell or activated ability commits at
  CR 601.2i.

  Skips any trigger whose source has already reached its per-turn trigger limit
  or whose controller has left the game (CR 800.4a). Returns
  `{updated_state, trigger_queued_events}`.
  """
  @spec enqueue_deferred(GameState.t(), [map()]) :: {GameState.t(), [Events.event()]}
  def enqueue_deferred(%GameState{} = state, []), do: {state, []}

  def enqueue_deferred(%GameState{} = state, deferred_list) when is_list(deferred_list) do
    Enum.reduce(deferred_list, {state, []}, &enqueue_single_deferred/2)
  end

  defp enqueue_single_deferred({ab, meta}, {acc_state, acc_evs}) do
    # Per-turn limits are checked and recorded at commitment time so cancelled
    # casts never consume a trigger limit.
    if over_turn_trigger_limit?(acc_state, ab, meta.source_object_id) or
         player_lost?(acc_state, meta.controller_id) do
      {acc_state, acc_evs}
    else
      queue_trigger(acc_state, acc_evs, ab, meta)
    end
  end

  defp collect_deferred_for_object(state, chars_map, oid, ev) do
    obj = Map.fetch!(state.objects, oid)
    chars = Map.fetch!(chars_map, oid)
    source = observer(:deferred, oid, obj, chars)

    if player_lost?(state, source.identity.controller_id) do
      []
    else
      zone_kind = Zones.zone_kind(obj.zone)

      chars
      |> triggered_abilities_for_pass(zone_kind, false)
      |> Enum.flat_map(&collect_deferred_for_ability(state, chars_map, source, &1, ev))
    end
  end

  defp collect_deferred_for_ability(state, chars_map, source, ab, ev) do
    subjects =
      Subjects.matching_subjects(
        ab,
        ev,
        false,
        source.oid,
        source.identity.controller_id,
        state,
        chars_map
      )

    if subjects == [] do
      []
    else
      source_lki = observer_lki(state, source)

      Enum.flat_map(subjects, fn subject ->
        maybe_build_deferred_trigger(state, source, source_lki, ab, subject)
      end)
    end
  end

  defp maybe_build_deferred_trigger(state, source, source_lki, ab, {subj_ref, sub_event}) do
    trig_pid = resolve_triggering_player_id(state, subj_ref, sub_event)

    meta =
      Map.merge(source.identity, %{
        source_lki: source_lki,
        triggering_event: sub_event,
        triggering_subject: subj_ref,
        triggering_player_id: trig_pid
      })

    if trigger_conditions_met?(state, ab, meta) do
      [{ab, meta}]
    else
      []
    end
  end
end
