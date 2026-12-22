defmodule Preme.Triggers.Counters do
  @moduledoc "CR 122.6. Placements, time removals and the final removal."
  use Preme.Templates.ClauseRecorder, functions: [:extract_subjects]
  alias Preme.Events
  alias Preme.Triggers.CounterBatch

  # CR 122.6 / CR 122.6a: One or more counters put on a permanent (directly or on entry).
  def extract_subjects(
        :counters_put,
        %CounterBatch{object_id: oid} = batch,
        _scan_state
      ),
      do: [{{:object, oid}, batch}]

  def extract_subjects(
        :counters_put,
        %Events.AddCounter{object_id: oid, amount: amt} = event,
        _scan_state
      )
      when is_integer(amt) and amt > 0 and not is_nil(oid) do
    [{{:object, oid}, %CounterBatch{object_id: oid, entries: [event]}}]
  end

  def extract_subjects(
        :counters_put,
        %Events.MoveZone{
          from: from,
          to: :battlefield,
          new_object_id: oid,
          enters_with_counters: counters
        } = event,
        _scan_state
      )
      when from != :battlefield and not is_nil(oid) and is_map(counters) and
             map_size(counters) > 0 do
    [CounterBatch.entering(oid, event)]
  end

  def extract_subjects(
        :counters_put,
        %Events.CreateToken{object_ids: oids, enters_with_counters: counters} = event,
        _scan_state
      )
      when oids != [] and is_map(counters) and map_size(counters) > 0 do
    Enum.map(oids, fn oid -> CounterBatch.entering(oid, %{event | object_ids: [oid]}) end)
  end

  # CR 107.14 / CR 122.1: Player gains one or more counters of a kind (e.g. {E}).
  def extract_subjects(
        :player_counters_added,
        %Events.AddPlayerCounter{player_id: pid, amount: amt} = event,
        _scan_state
      )
      when not is_nil(pid) and is_integer(amt) and amt > 0 do
    [{{:player, pid}, event}]
  end

  # CR 702.62a: One or more time counters removed from an object.
  def extract_subjects(
        :time_counter_removed,
        %Events.RemoveCounter{object_id: oid, kind: "time", amount: amt} = event,
        _scan_state
      )
      when not is_nil(oid) and is_integer(amt) and amt > 0 do
    List.duplicate({{:object, oid}, event}, amt)
  end

  # CR 702.62a: Last time counter removed from an object (remaining time counters == 0).
  def extract_subjects(
        :last_time_counter_removed,
        %Events.RemoveCounter{object_id: oid, kind: "time", amount: amt} = event,
        scan_state
      )
      when not is_nil(oid) and is_integer(amt) and amt > 0 do
    case Map.get(scan_state.objects, oid) do
      %{counters: counters} ->
        if Map.get(counters, "time", 0) == 0 do
          [{{:object, oid}, event}]
        else
          []
        end

      _ ->
        []
    end
  end

  def extract_subjects(_, _, _), do: []
end
