defmodule Preme.Triggers.CounterBatch do
  @moduledoc """
  Simultaneous counter-event batching for trigger collection (CR 603.2c,
  CR 122.6, CR 702.62a).

  Called by `Preme.Triggers.Collection` before scanning an executed event list,
  by `Preme.Triggers.Counters` for permanents entering with counters, and by
  `Preme.Triggers.Subjects` when resolving a watcher's matching placement:

    * Simultaneous positive `Preme.Events.AddCounter` events for the same
      permanent are combined into one `%Preme.Triggers.CounterBatch{}` emitted
      at the first occurrence while preserving execution order in `entries`.
    * Simultaneous positive `Preme.Events.AddPlayerCounter` events for the same
      `{player_id, kind}` are summed into a single event at the first
      occurrence.
    * Earlier `"time"` counter removals for the same object in a batch are
      tagged `{:earlier_time_removal, event}` so only the final removal can
      satisfy `:last_time_counter_removed`.
    * Enters-with-counters entries are wrapped in `%Preme.Triggers.CounterBatch.Entry{}`
      so the originating zone-change or token-creation event remains accessible
      via `origin/1` and placer attribution uses evaluated characteristics.
  """
  alias Preme.Events.{AddCounter, AddPlayerCounter, RemoveCounter}

  @enforce_keys [:object_id, :entries]
  defstruct @enforce_keys

  defmodule Entry do
    @moduledoc """
    Trigger payload representing one counter kind placed on a permanent as it
    enters the battlefield (CR 122.6a).

    Retains the originating `event` (`Preme.Events.MoveZone` or
    `Preme.Events.CreateToken`) so downstream consumers can read spell choices
    and `X` values via `Preme.Triggers.CounterBatch.origin/1`. `:by_player_id`
    is populated from the permanent's evaluated controller during
    `Preme.Triggers.CounterBatch.select/4`.
    """
    @enforce_keys [:object_id, :kind, :amount, :event]
    defstruct @enforce_keys ++ [:by_player_id]
  end

  @doc """
  Groups simultaneous counter placements and tags earlier `"time"` counter
  removals in `events`.

  Each grouped permanent or player counter batch is emitted at the position of
  its first constituent event without moving unrelated events. Non-final
  `"time"` counter removals for the same object are wrapped in
  `{:earlier_time_removal, event}` while keeping every removal in place.
  """
  def group(events) do
    batches =
      Enum.reduce(events, %{}, fn event, acc ->
        case group_key(event) do
          nil -> acc
          key -> Map.update(acc, key, [event], &[event | &1])
        end
      end)

    if map_size(batches) == 0 do
      events
    else
      Enum.flat_map_reduce(events, batches, &emit/2) |> elem(0)
    end
  end

  defp group_key(%AddCounter{object_id: id, amount: n})
       when not is_nil(id) and is_integer(n) and n > 0,
       do: {:object, id}

  defp group_key(%AddPlayerCounter{player_id: id, kind: kind, amount: n})
       when not is_nil(id) and is_integer(n) and n > 0,
       do: {:player, id, kind}

  defp group_key(%RemoveCounter{object_id: id, kind: "time", amount: n})
       when not is_nil(id) and is_integer(n) and n > 0,
       do: {:time, id}

  defp group_key(_), do: nil

  defp emit(event, batches) do
    case group_key(event) do
      nil ->
        {[event], batches}

      {:time, _} = key ->
        # Only the final removal for this object can observe a post-batch zero
        # count; keep every removal in place with its original payload.
        [_ | rest] = Map.fetch!(batches, key)
        item = if rest == [], do: event, else: {:earlier_time_removal, event}
        {[item], Map.put(batches, key, rest)}

      key ->
        case Map.pop(batches, key) do
          {nil, rest} -> {[], rest}
          {entries, rest} -> {[placement(key, Enum.reverse(entries))], rest}
        end
    end
  end

  defp placement({:object, id}, entries), do: %__MODULE__{object_id: id, entries: entries}

  defp placement({:player, _, _}, entries) do
    Enum.reduce(entries, fn event, acc ->
      # Preserve `by_player_id` only when every merged placement shares the same placer.
      by = if event.by_player_id == acc.by_player_id, do: acc.by_player_id
      %{acc | amount: acc.amount + event.amount, by_player_id: by}
    end)
  end

  @doc """
  Builds a `{{:object, oid}, %CounterBatch{}}` occurrence from an entering
  permanent's `enters_with_counters` map (CR 122.6a).

  Counter kinds are sorted deterministically, retaining only positive integer
  counts and preserving `event` inside each `%Entry{}`.
  """
  def entering(oid, event) do
    entries =
      for {kind, n} <- Enum.sort(event.enters_with_counters), is_integer(n) and n > 0 do
        %Entry{object_id: oid, kind: kind, amount: n, event: event}
      end

    {{:object, oid}, %__MODULE__{object_id: oid, entries: entries}}
  end

  @doc """
  Unwraps a `%CounterBatch.Entry{}` back to its originating zone-change or
  token-creation event, returning any other event unchanged.

  Consumers that inspect spell choices, `X` values, or payment metadata call
  this so enters-with-counters triggers still see the originating entry event.
  """
  def origin(%Entry{event: event}), do: event
  def origin(event), do: event

  @doc """
  Selects the first entry in `batch` that satisfies `ability`'s `:counter_kind`
  and `:by_you?` constraints for `controller`, or returns `nil` if none match.

  For enters-with-counters `%Entry{}` items, `:by_player_id` is resolved from
  the permanent's evaluated controller in `chars`.
  """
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
