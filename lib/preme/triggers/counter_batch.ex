defmodule Preme.Triggers.CounterBatch do
  @moduledoc """
  One simultaneous group per recipient (CR 603.2c, 122.6).
  Keep the original placements in execution order until a watcher selects one.
  Entry counters use the evaluated controller and retain the originating event.
  """
  alias Preme.Events.{AddCounter, AddPlayerCounter, RemoveCounter}

  @enforce_keys [:object_id, :entries]
  defstruct @enforce_keys

  defmodule Entry do
    @moduledoc "Trigger payload for one kind of counter on a permanent entering play."
    @enforce_keys [:object_id, :kind, :amount, :event]
    defstruct @enforce_keys ++ [:by_player_id]
  end

  # Emit each group at its first occurrence without moving unrelated events.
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
        # Only the final removal can see the batch's final zero. Preserve
        # every ordinary removal in place with its original payload.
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
      by = if event.by_player_id == acc.by_player_id, do: acc.by_player_id
      %{acc | amount: acc.amount + event.amount, by_player_id: by}
    end)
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
