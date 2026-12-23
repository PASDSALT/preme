defmodule Preme.GameStart do
  @moduledoc """
  Pregame setup and London mulligan state machine (CR 103.1–103.5, CR 103.5c).

  Called by `Preme.Engine.new_game/1` to drive every pregame step prior to
  opening-hand actions:

    1. Validate the game specification (turn order, playable decks, PRNG seed,
       optional chooser, display names, and predefined token definitions) and
       build the initial `:pregame` `%Preme.GameState{}` with starting life 20
       (CR 103.4) and unshuffled libraries.
    2. Prompt the chooser (either supplied or selected uniformly at random) for
       the starting player (`:choose_starting_player`, CR 103.1), then rotate
       `turn_order` cyclically.
    3. Shuffle every active player's library (CR 103.3) and draw an initial
       7-card hand (CR 103.5).
    4. Run simultaneous London mulligan rounds (`:mulligan_decision` in turn
       order, simultaneous return/shuffle/draw-7, then `:mulligan_bottom` in
       turn order — bottoming `k` cards in 2-player games and `max(0, k - 1)`
       in multiplayer games per CR 103.5c).
    5. Hand off to `Preme.Turn.begin_opening_hand_actions/2` (CR 103.6).

  All pregame continuation state lives inside `%Preme.Prompt{}` continuations
  as plain terms so `%Preme.GameState{}` remains immutable and
  `:safe`-serializable with no extra pregame struct fields. Multiplayer
  concessions during pregame are handled via `handle_player_departed/5` and
  `handle_other_player_departed/5` (CR 800.4h).
  """

  alias Preme.CardDefinition
  alias Preme.Deck.Pool
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Player
  alias Preme.Prompt
  alias Preme.Turn
  alias Preme.Zones

  @starting_hand_size 7

  @typedoc "Standard engine transition result returned by `start/1` and pregame prompt continuations."
  @type result ::
          {:ok, GameState.t(), [Events.event()]}
          | {:awaiting_input, Player.id(), Prompt.t(), GameState.t(), [Events.event()]}
          | {:error, term()}

  @doc """
  Validates `spec`, builds the initial `:pregame` state with each player's deck
  in `{:library, pid}` (unshuffled prior to CR 103.3) and starting life 20
  (CR 103.4), resolves the CR 103.1 chooser, and pauses with a
  `:choose_starting_player` prompt.

  Expects a plain map matching `t:Preme.Engine.new_game_spec/0`:

    * `:turn_order` — list of at least two unique player IDs (non-empty strings
      or non-boolean, non-`nil`, non-`:spectator` atoms).
    * `:decks` — map keyed by every player ID in `:turn_order`, each mapping to
      a list of `%Preme.CardDefinition{}` structs satisfying
      `Preme.Deck.Pool.playable_card?/1`.
    * `:seed` — integer or 3-tuple integer PRNG seed.
    * `:chooser` — optional player ID in `:turn_order` (or `nil` to pick
      uniformly at random using the state's PRNG).
    * `:player_names` — optional map of player ID to non-empty display name.
    * `:predefined_tokens` — optional map of non-boolean, non-`nil` atom keys
      to `%Preme.CardDefinition{}` structs.

  Returns `{:awaiting_input, chooser_id, prompt, state, []}` on success, or
  `{:error, reason}` if any input fails validation.
  """
  @spec start(map()) :: result()
  def start(spec) when is_map(spec) and not is_struct(spec) do
    with {:ok, turn_order} <- validate_turn_order(Map.get(spec, :turn_order)),
         {:ok, decks} <- validate_decks(Map.get(spec, :decks), turn_order),
         {:ok, seed} <- validate_seed(Map.get(spec, :seed)),
         {:ok, chooser_opt} <- validate_chooser(Map.get(spec, :chooser), turn_order),
         {:ok, player_names} <- validate_player_names(Map.get(spec, :player_names), turn_order),
         {:ok, predefined_tokens} <-
           validate_predefined_tokens(Map.get(spec, :predefined_tokens)) do
      state = build_initial_state(turn_order, decks, seed, player_names, predefined_tokens)
      {chooser_id, state} = resolve_chooser(state, chooser_opt, turn_order)
      prompt_starting_player(state, chooser_id, turn_order, [])
    end
  end

  def start(_other), do: {:error, :invalid_new_game_spec}

  # Continuation for `:choose_starting_player` (CR 103.1, CR 103.3, CR 103.5):
  # rotates turn order, shuffles active players' libraries, draws 7, and enters mulligans.
  @doc false
  @spec handle_choose_starting_player(GameState.t(), Prompt.t(), term(), map()) :: result()
  def handle_choose_starting_player(
        %GameState{} = state,
        %Prompt{player_id: chooser_id, options: %{players: allowed}},
        starting_pid,
        _ctx
      ) do
    if starting_pid in allowed and live_player?(state, starting_pid) do
      rotated_order = GameState.rotate_to_first(state.turn_order, starting_pid)
      cleared = %{state | pending_prompt: nil, priority_player_id: nil}

      {state, chosen_events} =
        EventPipeline.apply_all(cleared, [
          %Events.StartingPlayerChosen{
            chooser_id: chooser_id,
            starting_player_id: starting_pid,
            turn_order: rotated_order
          }
        ])

      active_order = GameState.active_players(state)
      shuffle_reqs = Enum.map(active_order, &%Events.ShuffleLibrary{player_id: &1})
      {state, shuffle_events} = EventPipeline.apply_all(state, shuffle_reqs)

      draw_reqs =
        Enum.flat_map(active_order, fn pid ->
          List.duplicate(%Events.DrawCard{player_id: pid}, @starting_hand_size)
        end)

      {state, draw_events} = EventPipeline.apply_all(state, draw_reqs)
      events = chosen_events ++ shuffle_events ++ draw_events

      mulligans_taken = Map.new(state.turn_order, &{&1, 0})
      undecided = Enum.filter(active_order, &can_mulligan?(state, &1))

      mull_ctx = %{
        phase: :declare,
        undecided: undecided,
        declarations: %{},
        bottom_queue: [],
        next_undecided: [],
        mulligans_taken: mulligans_taken
      }

      advance_mulligans(state, mull_ctx, events)
    else
      {:error, :invalid_starting_player}
    end
  end

  # Continuation for `:mulligan_decision` (CR 103.5): records `:keep` or `:mulligan`
  # for one undecided player before simultaneous redraws run at the end of the round.
  @doc false
  @spec handle_mulligan_decision(GameState.t(), Prompt.t(), term(), map()) :: result()
  def handle_mulligan_decision(
        %GameState{} = state,
        %Prompt{player_id: pid},
        decision,
        %{phase: :declare, declarations: decls, mulligans_taken: taken_map} = ctx
      )
      when decision in [:keep, :mulligan] do
    if decision == :mulligan and not can_mulligan?(state, pid) do
      {:error, :cannot_mulligan}
    else
      cleared = %{state | pending_prompt: nil, priority_player_id: nil}

      {state, dec_events} =
        EventPipeline.apply_all(cleared, [
          %Events.MulliganDecision{
            player_id: pid,
            decision: decision,
            mulligans_taken: Map.get(taken_map, pid, 0)
          }
        ])

      next_ctx = %{ctx | declarations: Map.put(decls, pid, decision)}
      advance_mulligans(state, next_ctx, dec_events)
    end
  end

  def handle_mulligan_decision(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_mulligan_decision}
  end

  # Continuation for `:mulligan_bottom` (CR 103.5): validates chosen hand cards and moves
  # them to the bottom of the player's library in top-to-bottom order.
  @doc false
  @spec handle_mulligan_bottom(GameState.t(), Prompt.t(), term(), map()) :: result()
  def handle_mulligan_bottom(
        %GameState{} = state,
        %Prompt{player_id: pid, options: %{count: required_count}},
        chosen_ids,
        %{phase: :bottom, bottom_queue: [_done | rest_queue]} = ctx
      )
      when is_list(chosen_ids) do
    if List.improper?(chosen_ids) do
      {:error, :invalid_mulligan_bottom}
    else
      validate_and_apply_bottom(state, pid, required_count, chosen_ids, %{
        ctx
        | bottom_queue: rest_queue
      })
    end
  end

  def handle_mulligan_bottom(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_mulligan_bottom}
  end

  # Departure hook invoked via `Preme.Prompt.owner_departed/3` when the prompt owner concedes.
  @doc false
  @spec handle_player_departed(GameState.t(), Prompt.t(), atom(), map(), [Events.event()]) ::
          result() | :fallback
  def handle_player_departed(
        %GameState{} = state,
        %Prompt{player_id: departed_pid},
        :handle_choose_starting_player,
        _ctx,
        events
      ) do
    # CR 800.4h: When the chooser leaves before choosing, the next live player in
    # turn order (the list given before CR 103.1 is settled) makes the choice.
    case GameState.next_player(state, departed_pid) do
      nil ->
        {:ok, state, events}

      new_chooser ->
        active = GameState.active_players(state)
        prompt_starting_player(state, new_chooser, active, events)
    end
  end

  def handle_player_departed(
        %GameState{} = state,
        %Prompt{player_id: departed_pid},
        fun,
        ctx,
        events
      )
      when fun in [:handle_mulligan_decision, :handle_mulligan_bottom] do
    advance_mulligans(state, prune_mull_ctx(ctx, departed_pid), events)
  end

  def handle_player_departed(_state, _prompt, _fun, _ctx, _events), do: :fallback

  # Departure hook invoked by `Preme.Engine` when a non-owner player concedes during a
  # pregame prompt, pruning the departed player from candidate choices or mulligan state.
  @doc false
  @spec handle_other_player_departed(
          GameState.t(),
          Prompt.t(),
          atom(),
          {Player.id(), map()},
          [Events.event()]
        ) :: result()
  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{options: %{players: players}} = prompt,
        :handle_choose_starting_player,
        {departed_pid, _ctx},
        events
      ) do
    remaining = Enum.filter(players, &(&1 != departed_pid and live_player?(state, &1)))
    updated = %{prompt | options: Map.put(prompt.options, :players, remaining)}

    {:awaiting_input, updated.player_id, updated,
     %{state | priority_player_id: nil, pending_prompt: updated}, events}
  end

  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{} = prompt,
        fun,
        {departed_pid, ctx},
        events
      )
      when fun in [:handle_mulligan_decision, :handle_mulligan_bottom] do
    pruned = prune_mull_ctx(ctx, departed_pid)
    updated = %{prompt | continuation: {__MODULE__, fun, pruned}}

    {:awaiting_input, updated.player_id, updated,
     %{state | priority_player_id: nil, pending_prompt: updated}, events}
  end

  def handle_other_player_departed(state, %Prompt{} = prompt, _fun, _info, events) do
    {:awaiting_input, prompt.player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  # --- Mulligan state machine ---

  defp advance_mulligans(%GameState{status: :finished} = state, _ctx, events) do
    {:ok, state, events}
  end

  defp advance_mulligans(state, %{phase: :declare, undecided: undecided} = ctx, events) do
    live_undecided = Enum.filter(undecided, &live_player?(state, &1))
    ctx = %{ctx | undecided: live_undecided}

    case Enum.find(live_undecided, &(not Map.has_key?(ctx.declarations, &1))) do
      nil ->
        resolve_declare_round(state, ctx, events)

      pid ->
        prompt_mulligan_decision(state, pid, ctx, events)
    end
  end

  defp advance_mulligans(
         state,
         %{phase: :bottom, bottom_queue: [], next_undecided: next_raw} = ctx,
         events
       ) do
    next_undecided =
      Enum.filter(next_raw, &(live_player?(state, &1) and can_mulligan?(state, &1)))

    if next_undecided == [] do
      Turn.begin_opening_hand_actions(state, events)
    else
      next_ctx = %{
        ctx
        | phase: :declare,
          undecided: next_undecided,
          declarations: %{},
          bottom_queue: [],
          next_undecided: []
      }

      advance_mulligans(state, next_ctx, events)
    end
  end

  defp advance_mulligans(
         state,
         %{phase: :bottom, bottom_queue: [pid | rest]} = ctx,
         events
       ) do
    if live_player?(state, pid) do
      hand_oids = Zones.ids(state, {:hand, pid})
      taken = Map.get(ctx.mulligans_taken, pid, 0)
      actual_count = min(bottom_count(state, taken), length(hand_oids))

      if actual_count == 0 do
        advance_mulligans(state, %{ctx | bottom_queue: rest}, events)
      else
        prompt_mulligan_bottom(state, pid, hand_oids, actual_count, ctx, events)
      end
    else
      advance_mulligans(state, %{ctx | bottom_queue: rest}, events)
    end
  end

  defp resolve_declare_round(state, %{undecided: undecided, declarations: decls} = ctx, events) do
    mull_ids =
      Enum.filter(undecided, fn pid ->
        live_player?(state, pid) and Map.get(decls, pid) == :mulligan
      end)

    if mull_ids == [] do
      Turn.begin_opening_hand_actions(state, events)
    else
      {state, taken_map, mull_events} =
        execute_simultaneous_mulligans(state, mull_ids, ctx.mulligans_taken)

      bottom_queue =
        Enum.filter(mull_ids, fn pid ->
          min(bottom_count(state, Map.fetch!(taken_map, pid)), Zones.count(state, {:hand, pid})) >
            0
        end)

      next_ctx = %{
        phase: :bottom,
        undecided: [],
        declarations: %{},
        bottom_queue: bottom_queue,
        next_undecided: mull_ids,
        mulligans_taken: taken_map
      }

      advance_mulligans(state, next_ctx, events ++ mull_events)
    end
  end

  defp execute_simultaneous_mulligans(state, mull_ids, taken_map) do
    return_reqs =
      Enum.flat_map(mull_ids, fn pid ->
        state
        |> Zones.ids({:hand, pid})
        |> Enum.map(fn oid ->
          %Events.MoveZone{
            object_id: oid,
            to: {:library, pid},
            position: :top,
            controller_id: pid,
            reason: :mulligan_return
          }
        end)
      end)

    {state, return_events} = EventPipeline.apply_all(state, return_reqs)

    next_taken =
      Enum.reduce(mull_ids, taken_map, fn pid, acc ->
        Map.update(acc, pid, 1, &(&1 + 1))
      end)

    shuffle_reqs = Enum.map(mull_ids, &%Events.ShuffleLibrary{player_id: &1})
    {state, shuffle_events} = EventPipeline.apply_all(state, shuffle_reqs)

    draw_reqs =
      Enum.flat_map(mull_ids, fn pid ->
        List.duplicate(%Events.DrawCard{player_id: pid}, @starting_hand_size)
      end)

    {state, draw_events} = EventPipeline.apply_all(state, draw_reqs)
    {state, next_taken, return_events ++ shuffle_events ++ draw_events}
  end

  defp validate_and_apply_bottom(state, pid, required_count, chosen_ids, next_ctx) do
    hand_set = MapSet.new(Zones.ids(state, {:hand, pid}))
    uniq_ids = Enum.uniq(chosen_ids)

    cond do
      length(chosen_ids) != required_count ->
        {:error, {:invalid_mulligan_bottom_count, length(chosen_ids), required_count}}

      length(uniq_ids) != required_count ->
        {:error, :duplicate_mulligan_bottom_object}

      not Enum.all?(uniq_ids, &MapSet.member?(hand_set, &1)) ->
        {:error, :mulligan_bottom_object_not_in_hand}

      true ->
        move_reqs =
          Enum.map(chosen_ids, fn oid ->
            %Events.MoveZone{
              object_id: oid,
              to: {:library, pid},
              position: :bottom,
              controller_id: pid,
              reason: :mulligan_bottom
            }
          end)

        cleared = %{state | pending_prompt: nil, priority_player_id: nil}
        {state, move_events} = EventPipeline.apply_all(cleared, move_reqs)
        advance_mulligans(state, next_ctx, move_events)
    end
  end

  # --- Prompt builders ---

  defp prompt_starting_player(state, chooser_id, players, events) do
    chooser = Map.fetch!(state.players, chooser_id)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: chooser_id,
      kind: :choose_starting_player,
      message: "#{chooser.name}: Choose which player takes the first turn.",
      options: %{players: players},
      continuation: {__MODULE__, :handle_choose_starting_player, %{}},
      allow_mana_abilities?: false,
      visibility: :public
    }

    {:awaiting_input, chooser_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  defp prompt_mulligan_decision(state, pid, ctx, events) do
    player = Map.fetch!(state.players, pid)
    hand_oids = Zones.ids(state, {:hand, pid})
    hand_size = length(hand_oids)
    taken = Map.get(ctx.mulligans_taken, pid, 0)
    next_bottom = bottom_count(state, taken + 1)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: pid,
      kind: :mulligan_decision,
      message: "#{player.name}: Keep #{hand_size}-card hand or take a mulligan?",
      options: %{
        choices: [:keep, :mulligan],
        mulligans_taken: taken,
        hand_size: hand_size,
        bottom_count_if_mulligan: next_bottom,
        hand: hand_oids
      },
      continuation: {__MODULE__, :handle_mulligan_decision, ctx},
      allow_mana_abilities?: false,
      visibility: :public
    }

    {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
     events}
  end

  defp prompt_mulligan_bottom(state, pid, hand_oids, count, ctx, events) do
    player = Map.fetch!(state.players, pid)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: pid,
      kind: :mulligan_bottom,
      message:
        "#{player.name}: Choose #{count} card(s) from your hand to put on the bottom of your library.",
      options: %{
        count: count,
        hand: hand_oids,
        order: :top_to_bottom
      },
      continuation: {__MODULE__, :handle_mulligan_bottom, ctx},
      allow_mana_abilities?: false,
      visibility: :public
    }

    {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
     events}
  end

  # --- Helpers and rules ---

  # CR 103.5 / CR 103.5c: In 2-player games, the k-th mulligan bottoms k cards;
  # in multiplayer games (> 2 starting players), the first mulligan is free.
  defp bottom_count(%GameState{turn_order: order}, mulligans_taken) do
    if length(order) > 2 do
      max(0, mulligans_taken - 1)
    else
      mulligans_taken
    end
  end

  defp can_mulligan?(%GameState{} = state, pid) do
    Zones.count(state, {:hand, pid}) > 0
  end

  defp live_player?(%GameState{players: players}, pid) do
    Player.live?(players, pid)
  end

  defp prune_mull_ctx(ctx, departed_pid) do
    %{
      ctx
      | undecided: List.delete(ctx.undecided, departed_pid),
        declarations: Map.delete(ctx.declarations, departed_pid),
        bottom_queue: List.delete(ctx.bottom_queue, departed_pid),
        next_undecided: List.delete(ctx.next_undecided, departed_pid)
    }
  end

  defp resolve_chooser(state, nil, turn_order), do: GameState.pick_random(state, turn_order)
  defp resolve_chooser(state, chooser_id, _turn_order), do: {chooser_id, state}

  defp build_initial_state(turn_order, decks, seed, player_names, predefined_tokens) do
    players =
      Map.new(turn_order, fn pid ->
        name = Map.get(player_names, pid, to_string(pid))
        {pid, %Player{id: pid, name: name, life: 20, starting_life: 20}}
      end)

    base = %GameState{
      seed: seed,
      rng: GameState.init_rng(seed),
      status: :pregame,
      turn_number: 0,
      turn_order: turn_order,
      active_player_id: nil,
      priority_player_id: nil,
      phase: :pregame,
      step: :pregame,
      players: players,
      zones: Zones.init(turn_order),
      predefined_tokens: predefined_tokens
    }

    Enum.reduce(turn_order, base, fn pid, acc ->
      populate_player_deck(acc, pid, Map.fetch!(decks, pid))
    end)
  end

  defp populate_player_deck(state, pid, deck_defs) do
    zone_key = {:library, pid}

    {next_state, rev_oids} =
      Enum.reduce(deck_defs, {state, []}, fn %CardDefinition{} = card_def, {acc, oids} ->
        {oid, acc} = GameState.allocate_object_id(acc)
        {eid, acc} = GameState.allocate_entity_id(acc)
        {ts, acc} = GameState.allocate_timestamp(acc)

        obj = %GameObject{
          object_id: oid,
          entity_id: eid,
          kind: :card,
          definition_id: card_def.oracle_id,
          owner_id: pid,
          controller_id: pid,
          zone: zone_key,
          base: card_def,
          timestamp: ts,
          entered_turn: 0
        }

        {%{acc | objects: Map.put(acc.objects, oid, obj)}, [oid | oids]}
      end)

    %{next_state | zones: Map.put(next_state.zones, zone_key, Enum.reverse(rev_oids))}
  end

  # --- Input validation ---

  defp validate_turn_order(order) when is_list(order) do
    cond do
      List.improper?(order) ->
        {:error, :invalid_turn_order}

      length(order) < 2 ->
        {:error, :invalid_turn_order}

      not Enum.all?(order, &valid_player_id?/1) ->
        {:error, :invalid_turn_order}

      length(Enum.uniq(order)) != length(order) ->
        {:error, :duplicate_player_id}

      true ->
        {:ok, order}
    end
  end

  defp validate_turn_order(_), do: {:error, :invalid_turn_order}

  defp valid_player_id?(pid) when is_boolean(pid), do: false
  defp valid_player_id?(nil), do: false
  defp valid_player_id?(:spectator), do: false
  defp valid_player_id?(pid) when is_atom(pid), do: true
  defp valid_player_id?(pid) when is_binary(pid) and pid != "", do: true
  defp valid_player_id?(_), do: false

  defp validate_decks(decks, turn_order) when is_map(decks) and not is_struct(decks) do
    expected = MapSet.new(turn_order)
    actual = MapSet.new(Map.keys(decks))
    missing = MapSet.difference(expected, actual)
    extra = MapSet.difference(actual, expected)

    cond do
      MapSet.size(missing) > 0 ->
        {:error, {:missing_deck, MapSet.to_list(missing)}}

      MapSet.size(extra) > 0 ->
        {:error, {:unknown_deck_player, MapSet.to_list(extra)}}

      true ->
        validate_each_deck(decks, turn_order)
    end
  end

  defp validate_decks(_, _turn_order), do: {:error, :invalid_decks}

  defp validate_each_deck(decks, turn_order) do
    Enum.reduce_while(turn_order, {:ok, decks}, fn pid, {:ok, acc} ->
      case validate_deck_cards(pid, Map.fetch!(decks, pid)) do
        :ok -> {:cont, {:ok, acc}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_deck_cards(pid, cards) when is_list(cards) do
    if List.improper?(cards) do
      {:error, {:invalid_deck, pid}}
    else
      case Enum.find(cards, &(not Pool.playable_card?(&1))) do
        nil -> :ok
        bad -> {:error, {:invalid_deck_card, pid, bad}}
      end
    end
  end

  defp validate_deck_cards(pid, _other), do: {:error, {:invalid_deck, pid}}

  defp validate_seed(seed) when is_integer(seed), do: {:ok, seed}

  defp validate_seed({a, b, c} = seed)
       when is_integer(a) and is_integer(b) and is_integer(c),
       do: {:ok, seed}

  defp validate_seed(_other), do: {:error, :invalid_seed}

  defp validate_chooser(nil, _turn_order), do: {:ok, nil}

  defp validate_chooser(chooser, turn_order) do
    if chooser in turn_order do
      {:ok, chooser}
    else
      {:error, {:invalid_chooser, chooser}}
    end
  end

  defp validate_player_names(nil, _turn_order), do: {:ok, %{}}

  defp validate_player_names(names, turn_order) when is_map(names) and not is_struct(names) do
    order_set = MapSet.new(turn_order)

    valid? =
      Enum.all?(names, fn {k, v} ->
        MapSet.member?(order_set, k) and is_binary(v) and v != ""
      end)

    if valid?, do: {:ok, names}, else: {:error, :invalid_player_names}
  end

  defp validate_player_names(_, _turn_order), do: {:error, :invalid_player_names}

  defp validate_predefined_tokens(nil), do: {:ok, %{}}

  defp validate_predefined_tokens(tokens) when is_map(tokens) and not is_struct(tokens) do
    valid? =
      Enum.all?(tokens, fn {k, v} ->
        is_atom(k) and not is_boolean(k) and not is_nil(k) and match?(%CardDefinition{}, v)
      end)

    if valid?, do: {:ok, tokens}, else: {:error, :invalid_predefined_tokens}
  end

  defp validate_predefined_tokens(_), do: {:error, :invalid_predefined_tokens}

  @prompt_handlers [
    :handle_choose_starting_player,
    :handle_mulligan_bottom,
    :handle_mulligan_decision
  ]

  # Determinization hook invoked by `Preme.Determinize`: pregame prompts reference only
  # public turn order or the acting player's own visible hand, so no remapping is required.
  @doc false
  @spec determinize_prompt(GameState.t(), Prompt.t(), map()) ::
          {:ok, Prompt.t()} | {:error, :incompatible_checkpoint}
  def determinize_prompt(_state, %Prompt{continuation: {__MODULE__, fun, %{}}} = p, _m)
      when fun in @prompt_handlers,
      do: {:ok, p}

  def determinize_prompt(_state, _prompt, _moves), do: {:error, :incompatible_checkpoint}
end
