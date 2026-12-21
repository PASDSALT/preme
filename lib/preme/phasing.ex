defmodule Preme.Phasing do
  @moduledoc """
  CR 702.26: Phasing changes status without moving zones. The live object
  and battlefield indexes exclude phased-out permanents. Retain their full
  state separately until the appropriate untap step, without creating LKI,
  generating zone changes, or assigning new timestamps.
  """

  alias Preme.{Characteristics, CombatState, Events, GameState, Zones}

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

  defp phase_schedule(_, id, id, pid), do: pid

  defp phase_schedule(state, id, _, _),
    do: {:indirect, Characteristics.get!(state, id).controller_id}

  # CR 702.26g: Attached permanents follow their host, even if controlled by
  # another player. Include attachments on those attachments as well.
  defp with_attachments(objects, ids) do
    expanded =
      Enum.reduce(objects, ids, fn obj, acc ->
        if obj.attached_to in ids, do: MapSet.put(acc, obj.object_id), else: acc
      end)

    if expanded == ids, do: ids, else: with_attachments(objects, expanded)
  end

  def untap_events(state, pid) do
    # CR 702.26g/i: Only direct phase-outs have their own schedule.
    # Follow surviving attachment chains, even after a player leaves.
    direct = for {id, {^pid, _}} <- state.phased_out, into: MapSet.new(), do: id
    indirect = for {_, {{:indirect, _}, obj}} <- state.phased_out, do: obj

    indirect
    |> with_attachments(direct)
    |> Enum.map(&%Events.PhaseIn{object_id: &1})
    |> Enum.sort_by(& &1.object_id)
  end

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

        # CR 302.6 / 702.26d: Continuous control started before this turn.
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

  # CR 702.26k/n: Owned permanents leave, and the next surviving player
  # after the departing player takes over their scheduled phase-in.
  def player_left(state, pid) do
    phased =
      for {oid, {return_pid, obj}} <- state.phased_out, obj.owner_id != pid, into: %{} do
        next = if return_pid == pid, do: GameState.next_player(state, pid), else: return_pid
        {oid, {next, obj}}
      end

    %{state | phased_out: phased}
  end

  # CR 702.26n / 800.4a: After control effects end, a permanent whose
  # default controller left may still need to be exiled. Make just those
  # objects available to the ordinary exile move without a phase-in event.
  def prepare_departure_exiles(state, pid) do
    ids =
      for {id, {_, %{controller_id: ^pid}}} <- state.phased_out, do: id

    if ids == [] do
      {state, []}
    else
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
