defmodule Preme.Effects.LibraryChoice do
  @moduledoc """
  Shared library look-capture, partition validation, and hidden-slot checking
  helpers used by `Preme.Effects.EachPlayer.Scry`,
  `Preme.Effects.EachPlayer.Surveil`, and `Preme.Effects.LibraryActions`.
  """

  alias Preme.Events
  alias Preme.Zones

  @doc """
  Captures up to the top `n` library object IDs for each player in `pids` and builds private
  `%Preme.Events.CardsShown{}` events for non-empty captures (CR 701.22c, CR 701.25a).

  All libraries are snapshotted before any private reveals are emitted.
  """
  def look(state, kind, pids, n) do
    looked_by_player =
      Enum.map(pids, fn pid ->
        {pid, Enum.take(Zones.card_ids(state, {:library, pid}), n)}
      end)

    shown_events =
      Enum.flat_map(looked_by_player, fn
        {_pid, []} ->
          []

        {pid, oids} ->
          eids = Enum.map(oids, &Map.fetch!(state.objects, &1).entity_id)
          [%Events.CardsShown{entity_ids: eids, viewers: [pid], reason: kind}]
      end)

    {looked_by_player, shown_events}
  end

  @doc """
  Returns `true` when `first` and `second` are proper lists whose concatenation contains every
  card ID in `expected` exactly once.
  """
  def partition?(first, second, expected) when is_list(first) and is_list(second) do
    if List.improper?(first) or List.improper?(second) do
      false
    else
      combined = first ++ second

      length(combined) == length(expected) and
        length(Enum.uniq(combined)) == length(expected) and
        MapSet.new(combined) == MapSet.new(expected)
    end
  end

  def partition?(_, _, _), do: false

  @doc """
  Validates and remaps saved top-library card IDs for `EachPlayer.Scry` and
  `EachPlayer.Surveil` during hidden-information resampling.
  """
  def map_hidden_ids(state, prompt, each, swap_id, expected_kind, empty_value) do
    cond do
      prompt.kind != expected_kind ->
        {:error, :incompatible_checkpoint}

      not current_slots?(state, each.current) ->
        {:error, :incompatible_checkpoint}

      not Enum.all?(each.answers, &automatic_empty?(state, &1, empty_value)) ->
        {:error, :incompatible_checkpoint}

      not Enum.all?(each.waiting, &current_slots?(state, &1)) ->
        {:error, :incompatible_checkpoint}

      true ->
        updated_waiting =
          for {pid, ids} <- each.waiting, do: {pid, Enum.map(ids, swap_id)}

        {:ok, prompt, %{each | waiting: updated_waiting}}
    end
  end

  defp automatic_empty?(state, %{player_id: pid, subject: [], value: val, auto?: true}, empty_val) do
    val == empty_val and current_slots?(state, {pid, []})
  end

  defp automatic_empty?(_, _, _), do: false

  defp current_slots?(state, {pid, ids}) when is_list(ids) do
    not List.improper?(ids) and Map.has_key?(state.zones, {:library, pid}) and
      case Zones.card_ids(state, {:library, pid}) do
        [] -> ids == []
        cards -> ids != [] and Enum.take(cards, length(ids)) == ids
      end
  end

  defp current_slots?(_, _), do: false
end
