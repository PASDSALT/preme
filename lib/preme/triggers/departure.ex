defmodule Preme.Triggers.Departure do
  @moduledoc """
  Leaves-the-battlefield look-back trigger domain (CR 603.10a, CR 603.6c,
  CR 603.2c).

  Registered in `Preme.Triggers.Definition` and orchestrated by
  `Preme.Triggers.Collection` on the pre-event board state. Indexes individual
  departures alongside simultaneous per-sacrificer sacrifice batches, schedules
  matched triggers back into the collection work stream (keeping individual
  departures in place and appending grouped sacrifice matches last), and
  extracts subjects for `:dies`, `:sacrificed`, `:sacrificed_batch`, and
  `:leaves_battlefield`.
  """
  use Preme.Templates.ClauseRecorder, functions: [:extract_subjects]
  alias Preme.Events

  @doc """
  Returns `true` if `event` represents a permanent leaving `:battlefield`
  (CR 603.6c, CR 603.10a) — either a `Preme.Events.MoveZone` off `:battlefield`
  or a `Preme.Events.CeaseToExist` whose last-known zone was `:battlefield`.
  """
  def move?(%Events.MoveZone{from: :battlefield, to: to, object_id: oid})
      when to != :battlefield and not is_nil(oid),
      do: true

  def move?(%Events.CeaseToExist{
        object_id: oid,
        lki_snapshot: %{zone: :battlefield}
      })
      when not is_nil(oid),
      do: true

  def move?(_), do: false

  @doc """
  Indexes all departure events in `work` and groups simultaneous sacrifices by
  their effective pre-departure controller (`chars`, falling back to `before`).

  Returns `%{moves: [{index, event}], groups: [{{:group, pid}, batch_map}]}`
  with `groups` ordered by first appearance of each sacrificer.
  """
  def index(work, before, chars) do
    moves = for {event, i} <- Enum.with_index(work), move?(event), do: {i, event}

    sacrifices =
      for {_, %Events.MoveZone{reason: :sacrifice, object_id: id} = move} <- moves,
          pid = sacrifice_player_id(id, before, chars),
          not is_nil(pid),
          do: {pid, move}

    order = sacrifices |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    grouped = Enum.group_by(sacrifices, &elem(&1, 0), &elem(&1, 1))

    groups =
      for pid <- order do
        events = Map.fetch!(grouped, pid)

        {{:group, pid},
         %{
           sacrificed_batch: true,
           sacrificer_id: pid,
           object_ids: Enum.map(events, & &1.object_id),
           events: events
         }}
      end

    %{moves: moves, groups: groups}
  end

  @doc """
  Returns the indexed `{slot_key, payload}` entries in `batch` corresponding to
  the requested observation `units` (`:object` for individual departures,
  `:sacrificer` for simultaneous sacrifice groups).
  """
  def candidates(batch, units) do
    individual = if :object in units, do: batch.moves, else: []
    if :sacrificer in units, do: individual ++ batch.groups, else: individual
  end

  @doc """
  Replaces each departure event in `work` with `{:matches, slot_matches}` at its
  original position and appends `{:matches, group_matches}` entries for each
  sacrificer group in `batch.groups`.
  """
  def schedule(batch, work, matches) do
    slots = Enum.group_by(matches, &elem(&1, 0), &elem(&1, 1))

    items =
      Enum.with_index(work, fn event, i ->
        if move?(event), do: {:matches, Map.get(slots, i, [])}, else: event
      end)

    items ++ for {key, _} <- batch.groups, do: {:matches, Map.get(slots, key, [])}
  end

  defp sacrifice_player_id(oid, before_state, pre_cm) do
    case Map.get(pre_cm, oid) do
      %{controller_id: c} when not is_nil(c) ->
        c

      _ ->
        case Map.get(before_state.objects, oid) do
          %{controller_id: c} -> c
          _ -> nil
        end
    end
  end

  @doc """
  Extracts look-back departure trigger occurrences for `matcher` from `event`.

  Supports `:dies`, `:sacrificed` (regardless of post-replacement destination
  zone per CR 614.6), `:sacrificed_batch`, and `:leaves_battlefield` (including
  permanents ceasing to exist when their owner leaves the game).
  """
  # CR 700.4 / CR 603.6c / CR 603.10a: Dies (battlefield -> graveyard).
  def extract_subjects(
        :dies,
        %Events.MoveZone{from: :battlefield, to: {:graveyard, _}, object_id: old_oid} = event,
        _scan_state
      )
      when not is_nil(old_oid) do
    [{{:object, old_oid}, event}]
  end

  # CR 603.10a / CR 701.17a / CR 614.6: Sacrificed permanent (regardless of post-replacement zone).
  def extract_subjects(
        :sacrificed,
        %Events.MoveZone{from: :battlefield, to: to, reason: :sacrifice, object_id: old_oid} =
          event,
        _scan_state
      )
      when to != :battlefield and not is_nil(old_oid) do
    [{{:object, old_oid}, event}]
  end

  # CR 603.2c / CR 603.10a: Simultaneous sacrifices aggregated per sacrificer.
  def extract_subjects(
        :sacrificed_batch,
        %{sacrificed_batch: true, sacrificer_id: sac_pid, object_ids: oids, events: [_ | _]} =
          batch_ev,
        _scan_state
      ) do
    [{{:sacrificed_batch, sac_pid, oids}, batch_ev}]
  end

  # CR 603.6c / CR 603.10a: Leaves-the-battlefield triggers fire on any MoveZone off `:battlefield`
  # or when a permanent ceases to exist because its owner leaves the game.
  def extract_subjects(
        :leaves_battlefield,
        %Events.MoveZone{from: :battlefield, to: to, object_id: oid} = event,
        _scan_state
      )
      when to != :battlefield and not is_nil(oid) do
    [{{:object, oid}, event}]
  end

  def extract_subjects(
        :leaves_battlefield,
        %Events.CeaseToExist{object_id: oid, lki_snapshot: %{zone: :battlefield}} = event,
        _scan_state
      )
      when not is_nil(oid) do
    [{{:object, oid}, event}]
  end

  def extract_subjects(_, _, _), do: []
end
