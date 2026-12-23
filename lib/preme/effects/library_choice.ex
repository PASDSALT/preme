defmodule Preme.Effects.LibraryChoice do
  @moduledoc """
  Shared scry (CR 701.22) and surveil (CR 701.25) look-and-collect workflow for
  `Preme.Effects.VM` (scry) and `Preme.Effects.LibraryActions` (surveil and card-partition
  validation).

  Top library cards are captured for all participating players before any private reveals or
  prompts are emitted. Completion events are returned only after every remaining live player
  has answered, while prompt continuations keep their original owner modules and field names.
  """

  alias Preme.Events
  alias Preme.GameState
  alias Preme.Player
  alias Preme.Prompt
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
  Collects scry or surveil answers sequentially across `[{player_id, cards}]` entries.

  Empty libraries record an automatic completion without prompting (CR 701.22d, CR 701.25a),
  and players who leave the game before all responses finish are omitted from the final
  `{:complete, batch}` event list.
  """
  def collect(state, kind, [], chosen, _resume, _callback, _events) do
    batch = for entry <- chosen, live?(state, entry.player_id), do: completion(kind, entry)
    {:complete, batch}
  end

  def collect(state, kind, [{pid, cards} | rest], chosen, resume, callback, events) do
    cond do
      not live?(state, pid) ->
        collect(state, kind, rest, chosen, resume, callback, events)

      # CR 701.22d and 701.25a: An empty library still produces a completion event.
      cards == [] ->
        collect(state, kind, rest, chosen ++ [empty_choice(kind, pid)], resume, callback, events)

      true ->
        player = Map.fetch!(state.players, pid)
        {id, state} = GameState.allocate_prompt_id(state)
        count = length(cards)

        prompt = %Prompt{
          id: id,
          player_id: pid,
          kind: kind,
          message: message(kind, player.name, count),
          options: %{cards: cards, count: count},
          continuation:
            continuation(kind, Map.put(resume, :pending_players, rest), chosen, callback),
          allow_mana_abilities?: false
        }

        {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
         events}
    end
  end

  defp live?(state, pid), do: Player.live?(state.players, pid)

  defp message(:scry, name, count), do: "#{name}: Scry #{count} (choose top and bottom order)."

  defp message(:surveil, name, count),
    do: "#{name}: Surveil #{count} (choose graveyard and top order)."

  defp continuation(kind, resume, chosen, {module, callback}) do
    {module, callback, Map.put(resume, choice_key(kind), chosen)}
  end

  defp choice_key(:scry), do: :chosen_scries
  defp choice_key(:surveil), do: :chosen_surveils

  @doc """
  Remaps future players' captured library object IDs through `moves` during hidden-information
  resampling.

  Allows automatic empty-library completions already recorded in `chosen`, but returns
  `{:error, :batched_private_choices}` if any real player decision has already been recorded,
  or `{:error, :incompatible_checkpoint}` if the prompt continuation shape or library prefixes
  do not match expected invariants.
  """
  @spec resample(GameState.t(), Prompt.t(), map()) ::
          {:ok, Prompt.t()} | {:error, :incompatible_checkpoint | :batched_private_choices}
  def resample(
        state,
        %Prompt{
          kind: kind,
          continuation:
            {mod, fun,
             %{pending_players: pending, frames: _, ctx: _, env: _, on_complete: _} = ctx}
        } = prompt,
        moves
      )
      when {kind, mod, fun} in [
             {:scry, Preme.Effects.VM, :handle_scry},
             {:surveil, Preme.Effects.LibraryActions, :handle_surveil}
           ] and
             map_size(ctx) == 6 and is_list(pending) do
    chosen = Map.get(ctx, choice_key(kind))

    cond do
      not is_list(chosen) or List.improper?(chosen) or List.improper?(pending) ->
        {:error, :incompatible_checkpoint}

      not Enum.all?(chosen, &automatic_empty?(state, kind, &1)) ->
        {:error, :batched_private_choices}

      not Enum.all?(pending, &current_slots?(state, &1)) ->
        {:error, :incompatible_checkpoint}

      true ->
        updated = for {pid, ids} <- pending, do: {pid, Enum.map(ids, &Map.get(moves, &1, &1))}
        {:ok, %{prompt | continuation: {mod, fun, %{ctx | pending_players: updated}}}}
    end
  end

  def resample(_, _, _), do: {:error, :incompatible_checkpoint}

  defp automatic_empty?(state, kind, %{player_id: pid} = entry) do
    entry == empty_choice(kind, pid) and current_slots?(state, {pid, []})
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

  defp empty_choice(:scry, pid), do: %{player_id: pid, top: [], bottom: [], looked_count: 0}
  defp empty_choice(:surveil, pid), do: %{player_id: pid, top: [], graveyard: [], looked_count: 0}

  defp completion(:scry, entry) do
    %Events.ScryCompleted{
      player_id: entry.player_id,
      top: entry.top,
      bottom: entry.bottom,
      looked_count: entry.looked_count
    }
  end

  defp completion(:surveil, entry) do
    %Events.SurveilCompleted{
      player_id: entry.player_id,
      top: entry.top,
      graveyard: entry.graveyard,
      looked_count: entry.looked_count
    }
  end
end
