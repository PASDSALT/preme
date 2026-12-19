defmodule Preme.Effects.LibraryChoice do
  @moduledoc """
  Collects scry and surveil choices in the supplied APNAP order. Each player
  sees the cards captured at the start of the effect. The caller applies the
  completed batch only after every remaining player has answered.

  Prompt continuations retain their original owners and saved field names.
  """

  alias Preme.Events
  alias Preme.GameState
  alias Preme.Player
  alias Preme.Prompt
  alias Preme.Zones

  # CR 701.22c / 701.25a: Capture all libraries before emitting any private reveals.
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

  @doc "Every displayed card must occur exactly once across the two ordered lists."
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

  # A player can leave after answering, before a later player responds.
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

  defp live?(state, pid), do: match?(%Player{lost?: false}, Map.get(state.players, pid))

  defp message(:scry, name, count), do: "#{name}: Scry #{count} (choose top and bottom order)."

  defp message(:surveil, name, count),
    do: "#{name}: Surveil #{count} (choose graveyard and top order)."

  defp continuation(kind, resume, chosen, {module, callback}) do
    key =
      case kind do
        :scry -> :chosen_scries
        :surveil -> :chosen_surveils
      end

    {module, callback, Map.put(resume, key, chosen)}
  end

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
