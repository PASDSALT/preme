defmodule Preme.Effects.EachPlayer.OrderLibraryCards do
  @moduledoc """
  Multi-player `:order_library_cards` question for placing remaining looked-at
  cards on the top or bottom of a library in any order (CR 401.2, CR 401.4,
  CR 101.4).

  Items are `{player_id, %{player_id, library_owner_id, cards}}` in APNAP order
  (`order: :given`). Empty groups are skipped, single-card groups auto-order
  without prompting, and surviving live library owners' cards are placed
  together in one batch.
  """

  @behaviour Preme.Effects.EachPlayer

  alias Preme.Events
  alias Preme.Player
  alias Preme.Prompt

  @impl true
  def ask(state, pid, %{library_owner_id: lib_owner, cards: cards}, %{rest_dest: rest_dest}, _) do
    cond do
      not Player.live?(state.players, lib_owner) or cards == [] ->
        :skip

      length(cards) == 1 ->
        {:auto, cards}

      true ->
        player = Map.fetch!(state.players, pid)

        where =
          if rest_dest == :top_any_order,
            do: "on top of library",
            else: "on the bottom of library"

        {:ask,
         %{
           kind: :order_library_cards,
           message: "#{player.name}: Order #{length(cards)} cards to put #{where}.",
           options: %{
             cards: cards,
             destination: rest_dest,
             library_owner_id: lib_owner
           }
         }}
    end
  end

  @impl true
  def accept(
        _state,
        %Prompt{kind: :order_library_cards, options: %{cards: expected_cards}},
        ordered_ids,
        _plan,
        _params,
        _run_ctx
      )
      when is_list(ordered_ids) do
    valid? =
      not List.improper?(ordered_ids) and
        length(ordered_ids) == length(expected_cards) and
        length(Enum.uniq(ordered_ids)) == length(expected_cards) and
        MapSet.new(ordered_ids) == MapSet.new(expected_cards)

    if valid?, do: {:ok, ordered_ids}, else: {:error, :invalid_library_order}
  end

  def accept(_state, _prompt, _answer, _plan, _params, _run_ctx),
    do: {:error, :invalid_library_order}

  @impl true
  def finish(state, answers, %{rest_dest: rest_dest}, _run_ctx) do
    rest_events =
      Enum.flat_map(answers, fn %{subject: %{library_owner_id: lib_owner}, value: oids} ->
        if Player.live?(state.players, lib_owner) and oids != [] do
          build_ordered_library_events(lib_owner, oids, rest_dest)
        else
          []
        end
      end)

    {:events, rest_events}
  end

  @impl true
  def public?(_answer_or_pending, _params), do: false

  @impl true
  def pinned_hidden_ids(_state, _each), do: []

  @impl true
  def map_hidden_ids(_state, _prompt, _each, _swap_id), do: :none

  defp build_ordered_library_events(lib_owner, ordered_ids, :top_any_order) do
    [%Events.LibraryTopPut{player_id: lib_owner, object_ids: ordered_ids}]
  end

  defp build_ordered_library_events(lib_owner, ordered_ids, :bottom_any_order) do
    [%Events.LibraryBottomPut{player_id: lib_owner, object_ids: ordered_ids, random?: false}]
  end
end
