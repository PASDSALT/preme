defmodule Preme.Effects.EachPlayer.Surveil do
  @moduledoc """
  Multi-player `:surveil` question for `{:surveil, subj, count}` (CR 701.25a–d, CR 101.4).

  Top library cards are captured for every participating player via
  `Preme.Effects.LibraryChoice.look/4` before the loop starts. Items are
  `{player_id, card_ids}` in APNAP order; empty libraries record an automatic
  completion without prompting (CR 701.25a), and surviving live players'
  `%Preme.Events.SurveilCompleted{}` events apply together in one batch.
  """

  @behaviour Preme.Effects.EachPlayer

  alias Preme.Effects.LibraryChoice
  alias Preme.Events
  alias Preme.Prompt

  @empty_value %{top: [], graveyard: [], looked_count: 0}

  @impl true
  def ask(_state, _pid, [], _params, _run_ctx), do: {:auto, @empty_value}

  def ask(state, pid, cards, _params, _run_ctx) when is_list(cards) do
    player = Map.fetch!(state.players, pid)
    count = length(cards)

    {:ask,
     %{
       kind: :surveil,
       message: "#{player.name}: Surveil #{count} (choose graveyard and top order).",
       options: %{cards: cards, count: count}
     }}
  end

  @impl true
  def accept(
        _state,
        %Prompt{kind: :surveil, options: %{cards: expected_cards}},
        %{top: top_ids, graveyard: gy_ids},
        _cards,
        _params,
        _run_ctx
      )
      when is_list(top_ids) and is_list(gy_ids) do
    if LibraryChoice.partition?(top_ids, gy_ids, expected_cards) do
      {:ok, %{top: top_ids, graveyard: gy_ids, looked_count: length(expected_cards)}}
    else
      {:error, :invalid_surveil_choice}
    end
  end

  def accept(_state, _prompt, _answer, _cards, _params, _run_ctx),
    do: {:error, :invalid_surveil_choice}

  @impl true
  def finish(_state, answers, _params, _run_ctx) do
    batch =
      for %{player_id: pid, value: %{top: top, graveyard: gy, looked_count: count}} <- answers do
        %Events.SurveilCompleted{
          player_id: pid,
          top: top,
          graveyard: gy,
          looked_count: count
        }
      end

    {:events, batch}
  end

  @impl true
  def public?(_answer_or_pending, _params), do: false

  @impl true
  def pinned_hidden_ids(_state, _each), do: []

  @impl true
  def map_hidden_ids(state, prompt, each, swap_id) do
    LibraryChoice.map_hidden_ids(state, prompt, each, swap_id, :surveil, @empty_value)
  end
end
