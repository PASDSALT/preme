defmodule Preme.Triggers.CounterBatch do
  @moduledoc """
  One simultaneous group per recipient (CR 603.2c, 122.6).
  Keep the original placements in execution order until a watcher selects one.
  Entry counters use the evaluated controller and retain the originating event.
  """
  alias Preme.Events.{AddCounter, RemoveCounter}

  @enforce_keys [:object_id, :entries]
  defstruct @enforce_keys

  defmodule Entry do
    @moduledoc "Trigger payload for one kind of counter on a permanent entering play."
    @enforce_keys [:object_id, :kind, :amount, :event]
    defstruct @enforce_keys ++ [:by_player_id]
  end

  # Emit each group at its first occurrence without moving unrelated events.
  def group(events) do
    batches = events |> Enum.filter(&placement?/1) |> Enum.group_by(& &1.object_id)

    removals =
      for %RemoveCounter{kind: "time", object_id: id, amount: n} <- events,
          is_integer(n) and n > 0 and not is_nil(id),
          do: id

    if map_size(batches) == 0 and removals == [] do
      events
    else
      # Only the last removal for an object can see the batch's final zero.
      # Keep each ordinary removal at its original position with its payload.
      counts = Enum.frequencies(removals)
      Enum.flat_map_reduce(events, {batches, counts}, &emit/2) |> elem(0)
    end
  end

  defp placement?(%AddCounter{object_id: oid, amount: n}),
    do: not is_nil(oid) and is_integer(n) and n > 0

  defp placement?(_), do: false

  defp emit(%RemoveCounter{kind: "time", object_id: id, amount: n} = event, {batches, counts})
       when is_integer(n) and n > 0 and not is_nil(id) do
    left = Map.fetch!(counts, id) - 1
    item = if left == 0, do: event, else: {:earlier_time_removal, event}
    {[item], {batches, Map.put(counts, id, left)}}
  end

  defp emit(event, {batches, counts} = acc) do
    if placement?(event) do
      case Map.pop(batches, event.object_id) do
        {nil, _} ->
          {[], acc}

        {entries, rest} ->
          {[%__MODULE__{object_id: event.object_id, entries: entries}], {rest, counts}}
      end
    else
      {[event], acc}
    end
  end

  def entering(oid, event) do
    entries =
      for {kind, n} <- Enum.sort(event.enters_with_counters), is_integer(n) and n > 0 do
        %Entry{object_id: oid, kind: kind, amount: n, event: event}
      end

    {{:object, oid}, %__MODULE__{object_id: oid, entries: entries}}
  end

  # Consumers of spell choices still need the zone change, including X and payments.
  def origin(%Entry{event: event}), do: event
  def origin(event), do: event

  def select(batch, ability, controller, chars) do
    kind = Map.get(ability, :counter_kind)
    by_you = Map.get(ability, :by_you?)

    Enum.find_value(batch.entries, fn entry ->
      placement = resolve_placer(entry, chars)

      if (kind in [nil, :any] or kind == placement.kind) and
           (by_you != true or placement.by_player_id == controller) do
        placement
      end
    end)
  end

  defp resolve_placer(%Entry{object_id: oid} = entry, chars),
    do: %{entry | by_player_id: get_in(chars, [oid, Access.key(:controller_id)])}

  defp resolve_placer(%AddCounter{} = event, _chars), do: event
end
