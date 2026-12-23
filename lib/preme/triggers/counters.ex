defmodule Preme.Triggers.Counters do
  @moduledoc """
  Counter placement and time-counter removal trigger domain (CR 122.6,
  CR 107.14, CR 702.62a).

  Registered in `Preme.Triggers.Definition` and invoked by
  `Preme.Triggers.Occurrences.select/3` to extract `{subject_ref, payload}`
  occurrences for permanent counter placements (direct or on battlefield entry),
  player counter gains, and `"time"` counter removals. Simultaneous placements
  and multi-removal batches are preprocessed by `Preme.Triggers.CounterBatch`.
  """
  use Preme.Templates.ClauseRecorder, functions: [:extract_subjects]
  alias Preme.Events
  alias Preme.Triggers.CounterBatch

  @doc """
  Extracts counter trigger occurrences for `matcher` from `event` using
  `scan_state`.

  Supports:
    * `:counters_put` — batched `%Preme.Triggers.CounterBatch{}`, standalone
      positive `Preme.Events.AddCounter`, and battlefield entries with
      non-empty `enters_with_counters` (`Preme.Events.MoveZone` and
      `Preme.Events.CreateToken`).
    * `:player_counters_added` — positive `Preme.Events.AddPlayerCounter`.
    * `:time_counter_removed` — emits one occurrence per removed `"time"`
      counter.
    * `:last_time_counter_removed` — emits once when the object has zero
      `"time"` counters remaining in `scan_state` (earlier removals in a batch
      are suppressed by `Preme.Triggers.Occurrences`).
  """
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

  # CR 107.14 / CR 122.1: Player gains one or more counters of a kind (e.g. energy or poison).
  def extract_subjects(
        :player_counters_added,
        %Events.AddPlayerCounter{player_id: pid, amount: amt} = event,
        _scan_state
      )
      when not is_nil(pid) and is_integer(amt) and amt > 0 do
    [{{:player, pid}, event}]
  end

  # CR 702.62a: One or more time counters removed from an object (fires once per counter).
  def extract_subjects(
        :time_counter_removed,
        %Events.RemoveCounter{object_id: oid, kind: "time", amount: amt} = event,
        _scan_state
      )
      when not is_nil(oid) and is_integer(amt) and amt > 0 do
    List.duplicate({{:object, oid}, event}, amt)
  end

  # CR 702.62a: Last time counter removed from an object (zero remaining in `scan_state`).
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
