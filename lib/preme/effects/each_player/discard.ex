defmodule Preme.Effects.EachPlayer.Discard do
  @moduledoc """
  Multi-player discard question for `{:discard_cards, ...}` (CR 701.9a–b,
  CR 101.4, CR 101.4a).

  Each resolved live player chooses `min(count, hand_size)` cards from their
  hand privately, then all chosen cards are discarded simultaneously.
  """

  @behaviour Preme.Effects.EachPlayer

  alias Preme.Events
  alias Preme.Prompt
  alias Preme.Zones

  @impl true
  def ask(state, pid, _subject, %{count: count}, _run_ctx) do
    hand = Zones.ids(state, {:hand, pid})
    req = min(count, length(hand))

    if req == 0 do
      :skip
    else
      player = Map.fetch!(state.players, pid)

      {:ask,
       %{
         kind: :discard,
         message: "#{player.name}: Discard #{req} card(s).",
         options: %{hand: hand, count: req}
       }}
    end
  end

  @impl true
  def accept(_state, %Prompt{options: %{hand: expected_hand, count: req}}, answer, _, _, _) do
    if Prompt.valid_selection?(answer, expected_hand, req, req),
      do: {:ok, answer},
      else: {:error, :invalid_discard_choice}
  end

  @impl true
  def finish(_state, answers, _params, %{ctx: ctx}) do
    cause_ctrl = Map.get(ctx, :controller_id)

    discard_events =
      for %{player_id: pid, value: oids} <- answers,
          oid <- oids do
        %Events.DiscardCard{
          player_id: pid,
          object_id: oid,
          reason: :effect,
          caused_by_controller_id: cause_ctrl
        }
      end

    {:events, discard_events}
  end

  @impl true
  def public?(_answer_or_pending, _params), do: false

  @impl true
  def pinned_hidden_ids(_state, _each), do: []

  @impl true
  def map_hidden_ids(_state, _prompt, _each, _swap_id), do: :none
end
