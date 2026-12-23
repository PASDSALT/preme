defmodule Preme.Phasing do
  @moduledoc """
  CR 702.26 phasing status transitions and multiplayer departure handling.

  Phasing changes a permanent's status without moving it between zones, creating
  last-known information, or assigning a new timestamp (CR 702.26d). Because
  phased-out permanents are treated as though they do not exist (CR 702.26b),
  they are removed from `state.objects`, `state.zones.battlefield`, and
  `state.combat`, and preserved intact in `state.phased_out` as
  `%{object_id => {schedule, %Preme.GameObject{}}}`:

    * Direct phase-outs record `controller_id`, scheduling phase-in at the
      beginning of that player's next untap step (reassigned to the next live
      player in turn order if that player leaves the game, CR 702.26n).
    * Indirect phase-outs (attachments phasing out with their host, CR 702.26g)
      record `{:indirect, controller_id}` so they phase back in only alongside
      their host rather than on an independent schedule.

  Called by `Preme.EventPipeline` (`phase_out/2`, `phase_in/2`, `player_left/2`,
  `prepare_departure_exiles/2`) and `Preme.Turn.start_turn/4` (`untap_events/2`).
  """

  alias Preme.{Characteristics, CombatState, Events, GameState, Zones}

  @doc """
  Executes `%Preme.Events.PhaseOut{}` for a permanent currently on `:battlefield`
  (CR 702.26b, CR 702.26g).

  Transitively collects every Aura, Equipment, or Fortification attached to the
  target (and anything attached to those attachments) so they phase out
  indirectly with their host regardless of controller. Removes all affected
  objects from `state.objects`, `state.zones.battlefield`, and `state.combat`,
  stores them in `state.phased_out`, and returns `{next_state, phase_out_events}`.
  Returns `{state, []}` if `object_id` is not on `:battlefield`.
  """
  def phase_out(state, %Events.PhaseOut{object_id: oid}) do
    case state.objects[oid] do
      %{zone: :battlefield} ->
        pid = Characteristics.get!(state, oid).controller_id
        ids = with_attachments(Zones.objects(state, :battlefield), MapSet.new([oid]))
        {out, live} = Enum.split_with(state.zones.battlefield, &MapSet.member?(ids, &1))

        phased =
          Enum.reduce(out, state.phased_out, fn id, acc ->
            return = phase_schedule(state, id, oid, pid)
            Map.put(acc, id, {return, Map.fetch!(state.objects, id)})
          end)

        next = %{
          state
          | phased_out: phased,
            objects: Map.drop(state.objects, out),
            zones: %{state.zones | battlefield: live},
            combat: Enum.reduce(out, state.combat, &CombatState.remove_from_combat(&2, &1))
        }

        {next, Enum.map(out, &%Events.PhaseOut{object_id: &1})}

      _ ->
        {state, []}
    end
  end

  # The root object gets a direct schedule owned by its current effective controller;
  # any attachment pulled along with it gets an indirect schedule (CR 702.26g).
  defp phase_schedule(_, id, id, pid), do: pid

  defp phase_schedule(state, id, _, _),
    do: {:indirect, Characteristics.get!(state, id).controller_id}

  # CR 702.26g: Attached permanents follow their host, even if controlled by
  # another player. Iterate to a fixed point to include attachments on attachments.
  defp with_attachments(objects, ids) do
    expanded =
      Enum.reduce(objects, ids, fn obj, acc ->
        if obj.attached_to in ids, do: MapSet.put(acc, obj.object_id), else: acc
      end)

    if expanded == ids, do: ids, else: with_attachments(objects, expanded)
  end

  @doc """
  Builds the sorted list of `%Preme.Events.PhaseIn{}` events to execute during
  `pid`'s untap step (CR 502.1, CR 702.26a, CR 702.26g, CR 702.26i).

  Selects every directly phased-out permanent scheduled for `pid`, then expands
  through surviving indirect attachment chains in `state.phased_out`. Results
  are sorted by `object_id` for deterministic execution order.
  """
  def untap_events(state, pid) do
    # CR 702.26g / CR 702.26i: Only directly phased-out permanents hold an untap
    # schedule; follow surviving indirect attachment chains alongside them.
    direct = for {id, {^pid, _}} <- state.phased_out, into: MapSet.new(), do: id
    indirect = for {_, {{:indirect, _}, obj}} <- state.phased_out, do: obj

    indirect
    |> with_attachments(direct)
    |> Enum.map(&%Events.PhaseIn{object_id: &1})
    |> Enum.sort_by(& &1.object_id)
  end

  @doc """
  Executes `%Preme.Events.PhaseIn{}` for a phased-out permanent (CR 702.26a,
  CR 702.26d).

  Restores the stored `%Preme.GameObject{}` to `state.objects` and
  `state.zones.battlefield` without changing its timestamp or triggering
  enters-the-battlefield events, and refreshes `controlled_since_turn_start`
  when its stored controller matches its scheduled controller (CR 302.6).
  Returns `{next_state, [event]}`, or `{state, []}` if `object_id` is not in
  `state.phased_out`.
  """
  def phase_in(state, %Events.PhaseIn{object_id: oid} = event) do
    case Map.pop(state.phased_out, oid) do
      {nil, _} ->
        {state, []}

      {{return, obj}, phased} ->
        pid =
          case return do
            {:indirect, controller} -> controller
            controller -> controller
          end

        # CR 302.6 / CR 702.26d: TurnStarted ran before PhaseIn while this object
        # was absent from `state.objects`, so stamp continuous control when unchanged.
        obj =
          if (obj.observed_controller_id || obj.controller_id) == pid,
            do: %{obj | controlled_since_turn_start: pid},
            else: obj

        next = %{
          state
          | phased_out: phased,
            objects: Map.put(state.objects, oid, obj),
            zones: %{state.zones | battlefield: state.zones.battlefield ++ [oid]}
        }

        {next, [event]}
    end
  end

  @doc """
  Updates `state.phased_out` when player `pid` leaves a multiplayer game
  (CR 702.26k, CR 702.26n, CR 800.4a).

  Drops all phased-out permanents owned by `pid` and transfers any direct
  phase-in schedule assigned to `pid` to `Preme.GameState.next_player/2` so
  surviving non-owned permanents still phase in on the appropriate turn.
  """
  def player_left(state, pid) do
    phased =
      for {oid, {return_pid, obj}} <- state.phased_out, obj.owner_id != pid, into: %{} do
        next = if return_pid == pid, do: GameState.next_player(state, pid), else: return_pid
        {oid, {next, obj}}
      end

    %{state | phased_out: phased}
  end

  @doc """
  Temporarily re-indexes phased-out permanents that must be exiled when player
  `pid` leaves a multiplayer game (CR 702.26n, CR 800.4a).

  Called by `Preme.EventPipeline` after `pid`'s owned objects and control
  effects have already been removed. Probes effective characteristics for
  remaining phased-out permanents whose default controller is `pid`; any that
  are still controlled by `pid` (not overridden by another player's control
  effect) are moved back into `state.objects` and `state.zones.battlefield`
  without emitting a phase-in event so the caller can exile them normally.
  Returns `{next_state, exiled_ids}`.
  """
  def prepare_departure_exiles(state, pid) do
    ids =
      for {id, {_, %{controller_id: ^pid}}} <- state.phased_out, do: id

    if ids == [] do
      {state, []}
    else
      # Probe effective Layer 2 controllers on a scratch state before mutating
      # `state.phased_out` for only the permanents still controlled by `pid`.
      probe = index_for_exile(state, ids)
      chars = Characteristics.all(probe)
      exiled = Enum.filter(ids, &(chars[&1].controller_id == pid))
      {index_for_exile(state, exiled), exiled}
    end
  end

  defp index_for_exile(state, ids) do
    objects =
      Enum.reduce(ids, state.objects, fn id, acc ->
        {_, obj} = Map.fetch!(state.phased_out, id)
        Map.put(acc, id, obj)
      end)

    %{
      state
      | objects: objects,
        phased_out: Map.drop(state.phased_out, ids),
        zones: %{state.zones | battlefield: state.zones.battlefield ++ ids}
    }
  end
end
