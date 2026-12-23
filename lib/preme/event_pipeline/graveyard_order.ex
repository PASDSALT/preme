defmodule Preme.EventPipeline.GraveyardOrder do
  @moduledoc """
  Simultaneous graveyard ordering planner and prompt resolver (CR 404.3) for
  `Preme.EventPipeline`.

  After a simultaneous batch finishes Stage 2 execution and Stage 3 trigger
  collection, groups cards newly put into each surviving owner's graveyard in
  APNAP order (CR 101.4), prompts each owner with two or more cards (excluding
  tokens per CR 111.6) to order them top first, applies the chosen order above
  existing graveyard cards (CR 404.1–404.2), and refreshes or advances pending
  plans when another player departs mid-prompt (CR 800.4a).
  """
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Player
  alias Preme.Prompt
  alias Preme.Zones

  @doc """
  Computes ordered graveyard-arrangement plans (`%{player_id: pid, cards: [oid]}`)
  in APNAP order (CR 101.4) for every active player who had two or more `:card`
  objects simultaneously enter their graveyard in `new_events` (CR 404.3,
  CR 111.6).
  """
  def plans(%GameState{} = state, new_events) do
    moved = moved_to_graveyards(new_events)

    state
    |> GameState.apnap_order(include_lost?: false)
    |> Enum.flat_map(fn pid -> graveyard_order_plan_for(state, pid, moved) end)
  end

  defp graveyard_order_plan_for(state, pid, moved) do
    cards = simultaneous_graveyard_cards(state, pid, Map.get(moved, pid, MapSet.new()))

    if length(cards) >= 2, do: [%{player_id: pid, cards: cards}], else: []
  end

  defp moved_to_graveyards(new_events) do
    Enum.reduce(new_events, %{}, fn ev, acc ->
      case ev do
        %Events.MoveZone{from: from_zone, to: {:graveyard, owner_id}, new_object_id: new_oid}
        when from_zone != {:graveyard, owner_id} and is_integer(new_oid) ->
          Map.update(acc, owner_id, MapSet.new([new_oid]), &MapSet.put(&1, new_oid))

        _ev ->
          acc
      end
    end)
  end

  # Reads a batch's graveyard arrivals back out of the pile, top first (CR 404.1: every
  # arrival prepends), keeping only cards (CR 404.3, CR 111.6) still in that graveyard.
  defp simultaneous_graveyard_cards(%GameState{} = state, owner_id, moved) do
    state
    |> Zones.ids({:graveyard, owner_id})
    |> Enum.filter(fn oid ->
      MapSet.member?(moved, oid) and
        match?(
          %GameObject{kind: :card, zone: {:graveyard, ^owner_id}, owner_id: ^owner_id},
          Map.get(state.objects, oid)
        )
    end)
  end

  @doc """
  Steps through pending owner plans, re-validating player liveness and
  surviving graveyard cards.

  Returns `{:pause, state, pid, live_cards, rest_plans, cont, emit_events}` for
  the next owner with at least two surviving cards, or
  `{:resume, state, cont, emit_events}` when no prompts remain. `emit_events`
  is handed out only on the transition that produces them so subsequent pauses
  pass `[]` and never double-deliver events.
  """
  def advance(state, [], cont, emit_events) do
    {:resume, state, cont, emit_events}
  end

  def advance(
        state,
        [%{player_id: pid, cards: cards} | rest_plans],
        cont,
        emit_events
      ) do
    live_cards = still_in_graveyard(state, pid, cards)

    if not live_player?(state, pid) or length(live_cards) < 2 do
      advance(state, rest_plans, cont, emit_events)
    else
      {:pause, state, pid, live_cards, rest_plans, cont, emit_events}
    end
  end

  defp still_in_graveyard(state, pid, cards) do
    zone = {:graveyard, pid}
    present = MapSet.new(Zones.ids(state, zone))

    cards
    |> Enum.filter(fn oid ->
      MapSet.member?(present, oid) and
        match?(
          %GameObject{kind: :card, zone: {:graveyard, ^pid}, owner_id: ^pid},
          Map.get(state.objects, oid)
        )
    end)
  end

  @doc """
  Validates `ordered_ids` as an exact proper-list permutation of
  `prompt.options.cards` (top first), places those cards on top of the owner's
  graveyard above all previously present cards (CR 404.1–404.3), and advances
  to remaining plans.

  Returns `{:error, :invalid_graveyard_order}` on any invalid answer.
  """
  def answer(
        %GameState{} = state,
        %Prompt{player_id: pid, options: %{cards: expected}},
        ordered_ids,
        ctx
      ) do
    if valid_graveyard_order?(ordered_ids, expected) do
      cont = Map.take(ctx, [:k, :with_batch?, :batch_events])
      rest_plans = Map.get(ctx, :pending_plans, [])
      cleared = %{state | pending_prompt: nil}

      advance(
        reorder_graveyard(cleared, pid, ordered_ids),
        rest_plans,
        cont,
        []
      )
    else
      {:error, :invalid_graveyard_order}
    end
  end

  def answer(_state, _prompt, _answer, _ctx),
    do: {:error, :invalid_graveyard_order}

  defp valid_graveyard_order?(ordered_ids, expected)
       when is_list(ordered_ids) and is_list(expected) do
    not List.improper?(ordered_ids) and
      length(ordered_ids) == length(expected) and
      length(Enum.uniq(ordered_ids)) == length(expected) and
      MapSet.new(ordered_ids) == MapSet.new(expected)
  end

  defp valid_graveyard_order?(_ordered_ids, _expected), do: false

  # CR 404.1–404.3: The arranged cards go on top of the graveyard, in the order chosen,
  # above every card already there, whose order CR 404.2 keeps. Any token that arrived in
  # the same batch stays until the next state-based action pass removes it (CR 704.5d).
  defp reorder_graveyard(state, pid, ordered_ids) do
    zone = {:graveyard, pid}
    chosen = MapSet.new(ordered_ids)
    remaining = Enum.reject(Zones.ids(state, zone), &MapSet.member?(chosen, &1))

    %{state | zones: Map.put(state.zones, zone, ordered_ids ++ remaining)}
  end

  @doc """
  Updates an in-flight `:order_graveyard_cards` prompt when another player
  departs the game (CR 800.4a).

  Prunes departed players from `pending_plans` and re-checks the prompt owner's
  surviving cards: clears the prompt and advances if fewer than two remain, or
  returns `{:refresh, state, prompt, live_cards, ctx, rest_plans, events}` so
  `Preme.EventPipeline` rewrites the prompt and continuation in lockstep.
  """
  def handle_departure(
        %GameState{} = state,
        %Prompt{player_id: pid, options: %{cards: cards}} = prompt,
        {departed_pid, ctx},
        events
      ) do
    rest_plans =
      prune_graveyard_order_plans(Map.get(ctx, :pending_plans, []), departed_pid, state)

    live_cards = still_in_graveyard(state, pid, cards)

    if length(live_cards) < 2 do
      advance(
        %{state | pending_prompt: nil, priority_player_id: nil},
        rest_plans,
        ctx,
        events
      )
    else
      {:refresh, state, prompt, live_cards, ctx, rest_plans, events}
    end
  end

  defp prune_graveyard_order_plans(plans, departed_pid, state) do
    Enum.filter(plans, fn %{player_id: pid} ->
      pid != departed_pid and live_player?(state, pid)
    end)
  end

  defp live_player?(%GameState{players: players}, pid) do
    Player.live?(players, pid)
  end
end
