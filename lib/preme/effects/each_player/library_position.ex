defmodule Preme.Effects.EachPlayer.LibraryPosition do
  @moduledoc """
  Multi-player `:choose_option` question for `:owner_choice` library moves
  (CR 400.3 / CR 101.4).

  Each item is `{owner_id, object_id}` in APNAP order. Each live owner whose
  object is still pending chooses `:top` or `:bottom`, and all chosen library
  moves execute simultaneously in one batch.
  """

  @behaviour Preme.Effects.EachPlayer

  alias Preme.Effects.ZoneMove
  alias Preme.Prompt

  @impl true
  def ask(state, owner_id, oid, _params, _run_ctx) do
    if ZoneMove.pending?(state, owner_id, oid) do
      player = Map.fetch!(state.players, owner_id)

      {:ask,
       %{
         kind: :choose_option,
         message:
           "#{player.name}: Choose whether to put the card on the top or bottom of your library.",
         options: %{
           options: [:top, :bottom],
           reason: :library_position,
           object_id: oid
         }
       }}
    else
      :skip
    end
  end

  @impl true
  def accept(_state, %Prompt{kind: :choose_option}, choice, oid, _params, _run_ctx)
      when choice in [:top, :bottom],
      do: {:ok, %{object_id: oid, position: choice}}

  def accept(_state, _prompt, _answer, _oid, _params, _run_ctx),
    do: {:error, :invalid_option_choice}

  @impl true
  def finish(state, answers, _params, _run_ctx) do
    chosen =
      for %{player_id: owner_id, value: %{object_id: oid, position: choice}} <- answers do
        {owner_id, oid, choice}
      end

    {:events, ZoneMove.positioned(state, chosen)}
  end

  @impl true
  def public?(_answer_or_pending, _params), do: true

  @impl true
  def pinned_hidden_ids(_state, _each), do: []

  @impl true
  def map_hidden_ids(_state, _prompt, _each, _swap_id), do: :none
end
