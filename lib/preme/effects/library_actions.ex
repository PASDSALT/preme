defmodule Preme.Effects.LibraryActions do
  @moduledoc """
  Library and hand action handlers dispatched from `Preme.Effects.VM` and
  resuming via `Preme.Effects.VM.resume/6` or `Preme.Effects.VM.apply_and_resume/7`.

  ## Handled effect actions

    * **Surveil (`run_surveil/8`, CR 701.25)** — captures each live player's
      top library cards simultaneously via `Preme.Effects.LibraryChoice`,
      emits private `%Preme.Events.CardsShown{}` events, gathers top/graveyard
      partitions in APNAP order (CR 101.4), and applies all
      `%Preme.Events.SurveilCompleted{}` results in one batch.
    * **Mill (`run_mill/8`, `mill_events_for_player/3`, CR 701.17)** — builds
      graveyard `%Preme.Events.MoveZone{reason: :mill}` events for up to `n`
      top library cards per live player and runs them through the pausable
      replacement pipeline (CR 616.1). `mill_events_for_player/3` is also
      reused by `Preme.EventPipeline.Dredge`.
    * **Discard (`run_discard/8`, CR 701.9)** — gathers hand selections in
      APNAP order (CR 101.4) and applies all `%Preme.Events.DiscardCard{}`
      events simultaneously.
    * **Search library (`run_search_library/6`, CR 701.23, CR 701.24)** — shows
      each searching player their entire library simultaneously, gathers
      selections in APNAP order (always prompting, even on an empty library),
      optionally reveals found cards, moves them to `:battlefield`, `:hand`,
      `:graveyard`, `:exile`, or `:library_top`, and shuffles remaining
      libraries.
    * **Look at top cards and pick (`run_look_top_and_pick/7`, CR 701.20,
      CR 401.2, CR 401.4)** — privately looks at or publicly reveals the top
      `n` cards of each player's (or `:library_owner`'s) library, gathers
      selections in APNAP order (auto-resolving pure reorders and forced
      all-revealed picks), moves chosen cards in a first pausable batch, and
      then moves or prompts to order the remaining library cards in a second
      batch.
    * **Reveal until match and move (`run_reveal_until_and_move/6`, CR 701.20)**
      — reveals cards from the top of each player's library until a card
      matches the predicate (or the library runs out) and moves either
      matched/unmatched groups separately or all revealed cards to `:graveyard`.
    * **Reveal hand and choose (`run_reveal_hand_and_choose/6`, CR 701.20a,
      CR 701.9b)** — reveals every affected player's hand simultaneously,
      prompts the chooser for one matching card per victim, and executes all
      discards (`:reveal_hand_and_choose_discard`) or exiles
      (`:reveal_hand_and_choose_exile`) in a single batch.
    * **Shuffle zone into library (`run_shuffle_zone_into_library/8`,
      CR 701.24a)** — moves all cards from each live player's hand or graveyard
      into their library and shuffles in one batch.
    * **Look at top cards and split into piles
      (`run_look_top_and_pile_split/7`, CR 700.3, CR 701.20e)** — lets each
      chooser privately look at their top `n` cards, separate them into a
      face-down pile and a publicly revealed face-up pile, pick an opponent if
      multiple exist, have that opponent choose a pile, and then apply all
      choosers' pile moves in one pausable batch.

  ## Option normalization, departures, and determinization

    * `effective_search_library_opts/2`, `effective_look_top_and_pick_opts/2`,
      and `effective_pile_split_opts/1` expose the exact runtime option defaults
      and rule overrides shared with `Preme.Templates.RuntimeSemantics`.
    * Exports `Preme.Prompt` / `Preme.Engine` multiplayer departure hooks
      (`handle_player_departed/5`, `handle_other_player_departed/5`, CR 800.4a,
      CR 800.4g) and `Preme.Determinize` checkpoint support
      (`determinize_prompt/3`).
  """

  alias Preme.Characteristics
  alias Preme.Effects.ExecutionContext
  alias Preme.Effects.LibraryChoice
  alias Preme.Effects.VM
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.Player
  alias Preme.Predicate
  alias Preme.Projection.Descriptions
  alias Preme.Prompt
  alias Preme.Zones

  use Preme.Templates.ClauseRecorder,
    functions: [
      :run_look_top_and_pick,
      :build_look_pick_plan,
      :gather_look_pick_choices,
      :run_search_library,
      :gather_search_choices,
      :build_search_move_event,
      :run_reveal_until_and_move,
      :run_look_top_and_pile_split,
      :run_pile_split_for_choosers,
      :handle_choose_pile,
      :effective_search_library_opts,
      :effective_look_top_and_pick_opts,
      :effective_pile_split_opts
    ]

  # --- Multiplayer departure recovery (CR 800.4) ---

  # `Preme.Prompt` departure callback invoked when the currently prompted player
  # leaves the game (CR 800.4a). Skips the departed seat in APNAP loops,
  # re-dispatches to another live opponent when the pile-choosing opponent leaves
  # (CR 800.4g), or resumes remaining VM frames for unhandled continuations.
  @doc false
  @spec handle_player_departed(GameState.t(), Prompt.t(), atom(), map(), [Events.event()]) ::
          term()
  def handle_player_departed(
        %GameState{} = state,
        %Prompt{},
        :handle_surveil,
        %{
          pending_players: rest_players,
          chosen_surveils: chosen_surveils,
          frames: rest_frames,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        },
        events
      ) do
    gather_surveil_choices(
      state,
      rest_players,
      chosen_surveils,
      rest_frames,
      ctx,
      env,
      events,
      on_complete
    )
  end

  def handle_player_departed(
        %GameState{} = state,
        %Prompt{},
        :handle_discard,
        %{
          pending_players: rest_players,
          chosen_discards: chosen_discards,
          frames: rest_frames,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        },
        events
      ) do
    gather_discard_choices(
      state,
      rest_players,
      chosen_discards,
      rest_frames,
      ctx,
      env,
      events,
      on_complete
    )
  end

  def handle_player_departed(
        %GameState{} = state,
        %Prompt{},
        :handle_search_library,
        %{
          pending_plans: rest_plans,
          chosen_searches: chosen_searches,
          filter_pred: filter_pred,
          opts: opts,
          frames: rest_frames,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        },
        events
      ) do
    cont = %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete}
    gather_search_choices(state, rest_plans, chosen_searches, filter_pred, opts, events, cont)
  end

  def handle_player_departed(
        %GameState{} = state,
        %Prompt{},
        :handle_choose_objects,
        %{
          pending_plans: rest_plans,
          chosen_picks: chosen_picks,
          opts: opts,
          frames: rest_frames,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        },
        events
      ) do
    cont = %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete}
    gather_look_pick_choices(state, rest_plans, chosen_picks, opts, events, cont)
  end

  def handle_player_departed(
        %GameState{} = state,
        %Prompt{},
        :handle_order_library_cards,
        %{
          pending_plans: rest_plans,
          ordered_entries: ordered_entries,
          rest_dest: rest_dest,
          frames: rest_frames,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        },
        events
      ) do
    cont = %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete}
    gather_library_order_choices(state, rest_plans, ordered_entries, rest_dest, events, cont)
  end

  def handle_player_departed(
        %GameState{} = state,
        %Prompt{},
        :handle_reveal_discard_choice,
        %{
          chooser_id: chooser_pid,
          pred: pred,
          chosen_pairs: chosen_pairs,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        } = meta,
        events
      ) do
    cont = %{
      hand_action: hand_action(meta),
      frames: rest,
      ctx: ctx,
      env: env,
      on_complete: on_complete
    }

    gather_reveal_discard_choices(state, chooser_pid, [], pred, chosen_pairs, events, cont)
  end

  def handle_player_departed(
        %GameState{} = state,
        %Prompt{},
        fun,
        %{
          rest_choosers: rest_choosers,
          pile_acc: pile_acc,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        },
        events
      )
      when fun in [:handle_separate_piles, :handle_choose_pile_opponent] do
    run_pile_split_for_choosers(
      state,
      rest_choosers,
      pile_acc,
      rest,
      ctx,
      env,
      events,
      on_complete
    )
  end

  def handle_player_departed(
        %GameState{} = state,
        %Prompt{},
        :handle_choose_pile,
        %{
          chooser_id: chooser_pid,
          rest_choosers: rest_choosers,
          pile_acc: %{opp_subj: opp_subj} = pile_acc,
          face_down: fd_ids,
          face_up: fu_ids,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        },
        events
      ) do
    if live_player?(state, chooser_pid) do
      # CR 800.4g: If the chosen opponent left the game, the controller chooses another
      # opponent to make the choice if possible.
      opponents =
        Eval.resolve_live_players_apnap(state, opp_subj, %{ctx | controller_id: chooser_pid}, env)

      pile_ctx = %{
        chooser_id: chooser_pid,
        rest_choosers: rest_choosers,
        pile_acc: pile_acc,
        face_down: fd_ids,
        face_up: fu_ids
      }

      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
      dispatch_pile_opponents(state, opponents, pile_ctx, events, cont)
    else
      run_pile_split_for_choosers(
        state,
        rest_choosers,
        pile_acc,
        rest,
        ctx,
        env,
        events,
        on_complete
      )
    end
  end

  def handle_player_departed(
        %GameState{} = state,
        %Prompt{},
        _fun,
        %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete},
        events
      ) do
    VM.resume(state, rest_frames, ctx, env, events, on_complete)
  end

  def handle_player_departed(_state, _prompt, _fun, _ctx, _events), do: :fallback

  # `Preme.Engine` departure callback invoked when another player leaves the game
  # while a prompt owned by this module is pending (CR 800.4a). Prunes departed
  # seats from queued plans/opponents and cancels/advances the prompt if the
  # target victim, pile chooser, or looked-at library owner left the game.
  @doc false
  @spec handle_other_player_departed(GameState.t(), Prompt.t(), atom(), term(), [Events.event()]) ::
          term()
  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{} = prompt,
        :handle_choose_pile_opponent,
        {departed_pid,
         %{
           chooser_id: chooser_pid,
           rest_choosers: rest_choosers,
           pile_acc: pile_acc,
           opponents: opponents,
           face_down: fd_ids,
           face_up: fu_ids,
           frames: rest,
           ctx: ctx,
           env: env,
           on_complete: on_complete
         }},
        events
      ) do
    live_opps = Enum.filter(opponents, &(&1 != departed_pid and live_player?(state, &1)))
    cleared = %{state | pending_prompt: nil}

    pile_ctx = %{
      chooser_id: chooser_pid,
      rest_choosers: rest_choosers,
      pile_acc: pile_acc,
      face_down: fd_ids,
      face_up: fu_ids
    }

    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

    case live_opps do
      [_, _ | _] ->
        updated = %{
          prompt
          | options: %{players: live_opps, reason: :choose_pile_opponent},
            continuation:
              {__MODULE__, :handle_choose_pile_opponent,
               pile_ctx |> Map.put(:opponents, live_opps) |> Map.merge(cont)}
        }

        {:awaiting_input, prompt.player_id, updated,
         %{state | priority_player_id: nil, pending_prompt: updated}, events}

      _ ->
        dispatch_pile_opponents(cleared, live_opps, pile_ctx, events, cont)
    end
  end

  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{} = prompt,
        :handle_reveal_discard_choice,
        {_departed_pid,
         %{
           chooser_id: chooser_pid,
           victim_id: victim_pid,
           rest_victims: rest_victims,
           pred: pred,
           chosen_pairs: chosen_pairs,
           frames: rest,
           ctx: ctx,
           env: env,
           on_complete: on_complete
         } = meta},
        events
      ) do
    live_rest = Enum.filter(rest_victims, &live_player?(state, &1))

    if not live_player?(state, victim_pid) do
      cont = %{
        hand_action: hand_action(meta),
        frames: rest,
        ctx: ctx,
        env: env,
        on_complete: on_complete
      }

      gather_reveal_discard_choices(
        %{state | pending_prompt: nil},
        chooser_pid,
        live_rest,
        pred,
        chosen_pairs,
        events,
        cont
      )
    else
      updated_meta = %{meta | rest_victims: live_rest}

      updated = %{
        prompt
        | continuation: {__MODULE__, :handle_reveal_discard_choice, updated_meta}
      }

      {:awaiting_input, prompt.player_id, updated,
       %{state | priority_player_id: nil, pending_prompt: updated}, events}
    end
  end

  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{} = prompt,
        :handle_choose_pile,
        {_departed_pid,
         %{
           chooser_id: chooser_pid,
           rest_choosers: rest_choosers,
           pile_acc: pile_acc,
           frames: rest,
           ctx: ctx,
           env: env,
           on_complete: on_complete
         } = meta},
        events
      ) do
    live_rest = Enum.filter(rest_choosers, &live_player?(state, &1))

    if not live_player?(state, chooser_pid) do
      run_pile_split_for_choosers(
        %{state | pending_prompt: nil},
        live_rest,
        pile_acc,
        rest,
        ctx,
        env,
        events,
        on_complete
      )
    else
      updated_meta = %{meta | rest_choosers: live_rest}
      updated = %{prompt | continuation: {__MODULE__, :handle_choose_pile, updated_meta}}

      {:awaiting_input, prompt.player_id, updated,
       %{state | priority_player_id: nil, pending_prompt: updated}, events}
    end
  end

  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{} = prompt,
        :handle_choose_objects,
        {_departed_pid,
         %{
           plan: plan,
           pending_plans: rest_plans,
           chosen_picks: chosen_picks,
           opts: opts,
           frames: rest_frames,
           ctx: ctx,
           env: env,
           on_complete: on_complete
         } = meta},
        events
      ) do
    lib_owner = Map.get(plan, :library_owner_id, plan.player_id)

    live_rest_plans =
      Enum.filter(rest_plans, fn p ->
        live_player?(state, p.player_id) and
          live_player?(state, Map.get(p, :library_owner_id, p.player_id))
      end)

    if not live_player?(state, lib_owner) do
      cont = %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete}

      gather_look_pick_choices(
        %{state | pending_prompt: nil},
        live_rest_plans,
        chosen_picks,
        opts,
        events,
        cont
      )
    else
      updated_meta = %{meta | pending_plans: live_rest_plans}
      updated = %{prompt | continuation: {__MODULE__, :handle_choose_objects, updated_meta}}

      {:awaiting_input, prompt.player_id, updated,
       %{state | priority_player_id: nil, pending_prompt: updated}, events}
    end
  end

  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{} = prompt,
        :handle_order_library_cards,
        {_departed_pid,
         %{
           library_owner_id: lib_owner,
           pending_plans: rest_plans,
           ordered_entries: ordered_entries,
           rest_dest: rest_dest,
           frames: rest_frames,
           ctx: ctx,
           env: env,
           on_complete: on_complete
         } = meta},
        events
      ) do
    live_rest_plans =
      Enum.filter(rest_plans, fn p ->
        live_player?(state, p.player_id) and live_player?(state, p.library_owner_id)
      end)

    if not live_player?(state, lib_owner) do
      cont = %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete}

      gather_library_order_choices(
        %{state | pending_prompt: nil},
        live_rest_plans,
        ordered_entries,
        rest_dest,
        events,
        cont
      )
    else
      updated_meta = %{meta | pending_plans: live_rest_plans}
      updated = %{prompt | continuation: {__MODULE__, :handle_order_library_cards, updated_meta}}

      {:awaiting_input, prompt.player_id, updated,
       %{state | priority_player_id: nil, pending_prompt: updated}, events}
    end
  end

  def handle_other_player_departed(state, %Prompt{} = prompt, _fun, _info, events) do
    {:awaiting_input, prompt.player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  # --- Surveil (CR 701.25a–d, CR 701.20e) ---

  @doc """
  Executes `{:surveil, subj, count_expr}` for all resolved live players in
  APNAP order (CR 701.25a–d, CR 101.4).

  Captures each player's top cards simultaneously via
  `Preme.Effects.LibraryChoice.look/4`, emits private
  `%Preme.Events.CardsShown{}` events (CR 701.20e), gathers top/graveyard
  partitions sequentially, and applies all `%Preme.Events.SurveilCompleted{}`
  events together. A count `<= 0` or `:no_information` is a no-op
  (CR 701.25c, CR 608.2b).
  """
  @spec run_surveil(GameState.t(), term(), term(), list(), map(), map(), [Events.event()], term()) ::
          term()
  def run_surveil(state, subj, count_expr, rest, ctx, env, events, on_complete) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      {:ok, n} when n > 0 ->
        pids = Eval.resolve_live_players_apnap(state, subj, ctx, env)

        {looked_by_player, shown_events} = LibraryChoice.look(state, :surveil, pids, n)
        {after_shown, emitted_shown} = EventPipeline.apply_all(state, shown_events)

        gather_surveil_choices(
          after_shown,
          looked_by_player,
          [],
          rest,
          ctx,
          env,
          events ++ emitted_shown,
          on_complete
        )

      _ ->
        # CR 701.25c / CR 608.2b: Surveil <= 0 or :no_information is a no-op.
        VM.resume(state, rest, ctx, env, events, on_complete)
    end
  end

  # Serialized prompt continuation for `:surveil` (CR 701.25a). Expects
  # `%{top: [oid], graveyard: [oid]}` forming an exact partition of
  # `prompt.options.cards`; returns `{:error, :invalid_surveil_choice}` otherwise.
  @doc false
  @spec handle_surveil(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_surveil(
        %GameState{} = state,
        %Prompt{player_id: pid, options: %{cards: expected_cards}},
        %{top: top_ids, graveyard: gy_ids},
        %{
          pending_players: rest_players,
          chosen_surveils: chosen_surveils,
          frames: rest_frames,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when is_list(top_ids) and is_list(gy_ids) do
    if LibraryChoice.partition?(top_ids, gy_ids, expected_cards) do
      cleared = %{state | pending_prompt: nil}

      entry = %{
        player_id: pid,
        top: top_ids,
        graveyard: gy_ids,
        looked_count: length(expected_cards)
      }

      gather_surveil_choices(
        cleared,
        rest_players,
        chosen_surveils ++ [entry],
        rest_frames,
        ctx,
        env,
        [],
        on_complete
      )
    else
      {:error, :invalid_surveil_choice}
    end
  end

  def handle_surveil(_state, _prompt, _answer, _meta), do: {:error, :invalid_surveil_choice}

  defp gather_surveil_choices(state, pending, chosen, rest, ctx, env, events, on_complete) do
    resume = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

    case LibraryChoice.collect(
           state,
           :surveil,
           pending,
           chosen,
           resume,
           {__MODULE__, :handle_surveil},
           events
         ) do
      {:complete, batch} -> VM.apply_and_resume(state, batch, rest, ctx, env, events, on_complete)
      {:awaiting_input, _, _, _, _} = paused -> paused
    end
  end

  # --- Mill (CR 701.17a–b) ---

  @doc """
  Executes `{:mill, subj, count_expr}` for all resolved live players in APNAP
  order (CR 701.17a–b).

  Moves up to `n` cards from the top of each player's library directly into
  their graveyard via `Preme.Effects.VM.apply_and_resume/7` so replacement
  effects (CR 616.1) can intervene. A count `<= 0` or `:no_information` is a
  no-op.
  """
  @spec run_mill(GameState.t(), term(), term(), list(), map(), map(), [Events.event()], term()) ::
          term()
  def run_mill(state, subj, count_expr, rest, ctx, env, events, on_complete) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      {:ok, n} when n > 0 ->
        pids = Eval.resolve_live_players_apnap(state, subj, ctx, env)

        # CR 701.17a–b: Move up to N top library cards directly into graveyard (no reveal, no loss).
        mill_events = Enum.flat_map(pids, &mill_events_for_player(state, &1, n))

        # CR 616.1: milled cards may face a replacement choice.
        VM.apply_and_resume(state, mill_events, rest, ctx, env, events, on_complete)

      _ ->
        VM.resume(state, rest, ctx, env, events, on_complete)
    end
  end

  @doc """
  Builds `%Preme.Events.MoveZone{reason: :mill}` events moving up to `n` cards
  from the top of `pid`'s library to `{:graveyard, pid}` (CR 701.17a–b).

  Shared by `run_mill/8` and `Preme.EventPipeline.Dredge`.
  """
  def mill_events_for_player(state, pid, n) do
    state
    |> Zones.card_ids({:library, pid})
    |> Enum.take(n)
    |> Enum.map(fn oid ->
      %Events.MoveZone{
        object_id: oid,
        to: {:graveyard, pid},
        controller_id: pid,
        reason: :mill,
        position: :top
      }
    end)
  end

  # --- Discard (CR 701.9a–b, CR 101.4) ---

  @doc """
  Executes `{:discard_cards, subj, count_expr}` for all resolved live players
  in APNAP order (CR 701.9a–b, CR 101.4).

  Snapshots each player's hand and required discard count (`min(n, hand_size)`),
  gathers choices sequentially without leaking other players' choices, and
  applies all `%Preme.Events.DiscardCard{}` events simultaneously through the
  replacement pipeline (CR 616.1). A count `<= 0` or `:no_information` is a
  no-op.
  """
  @spec run_discard(GameState.t(), term(), term(), list(), map(), map(), [Events.event()], term()) ::
          term()
  def run_discard(state, subj, count_expr, rest, ctx, env, events, on_complete) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      {:ok, n} when n > 0 ->
        pids = Eval.resolve_live_players_apnap(state, subj, ctx, env)

        pending =
          Enum.map(pids, fn pid ->
            hand = Zones.ids(state, {:hand, pid})
            {pid, hand, min(n, length(hand))}
          end)

        gather_discard_choices(state, pending, [], rest, ctx, env, events, on_complete)

      _ ->
        VM.resume(state, rest, ctx, env, events, on_complete)
    end
  end

  # Serialized prompt continuation for `:discard` (CR 701.9a–b, CR 101.4).
  # Validates `count` distinct object IDs from `prompt.options.hand`; returns
  # `{:error, :invalid_discard_choice}` on mismatch.
  @doc false
  @spec handle_discard(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_discard(
        %GameState{} = state,
        %Prompt{player_id: pid, options: %{hand: expected_hand, count: req}},
        chosen_ids,
        %{
          pending_players: rest_players,
          chosen_discards: chosen_discards,
          frames: rest_frames,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when is_list(chosen_ids) do
    if Prompt.valid_selection?(chosen_ids, expected_hand, req, req) do
      cleared = %{state | pending_prompt: nil}

      gather_discard_choices(
        cleared,
        rest_players,
        chosen_discards ++ [{pid, chosen_ids}],
        rest_frames,
        ctx,
        env,
        [],
        on_complete
      )
    else
      {:error, :invalid_discard_choice}
    end
  end

  def handle_discard(_state, _prompt, _answer, _meta), do: {:error, :invalid_discard_choice}

  defp gather_discard_choices(
         state,
         [],
         chosen_discards,
         rest_frames,
         ctx,
         env,
         events,
         on_complete
       ) do
    # CR 101.4: Execute all players' chosen discards simultaneously after every choice is gathered.
    discard_events =
      chosen_discards
      |> Enum.filter(fn {pid, _} -> live_player?(state, pid) end)
      |> Enum.flat_map(fn {pid, oids} ->
        Enum.map(oids, fn oid ->
          %Events.DiscardCard{
            player_id: pid,
            object_id: oid,
            reason: :effect,
            caused_by_controller_id: Map.get(ctx, :controller_id)
          }
        end)
      end)

    # CR 616.1: discarded cards may face a replacement choice.
    VM.apply_and_resume(state, discard_events, rest_frames, ctx, env, events, on_complete)
  end

  defp gather_discard_choices(
         state,
         [{pid, hand, req} | rest_players],
         chosen_discards,
         rest_frames,
         ctx,
         env,
         events,
         on_complete
       ) do
    if live_player?(state, pid) and req != 0 do
      player = Map.fetch!(state.players, pid)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: pid,
        kind: :discard,
        message: "#{player.name}: Discard #{req} card(s).",
        options: %{
          hand: hand,
          count: req
        },
        continuation:
          {__MODULE__, :handle_discard,
           %{
             pending_players: rest_players,
             chosen_discards: chosen_discards,
             frames: rest_frames,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }},
        allow_mana_abilities?: false
      }

      {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
       events}
    else
      gather_discard_choices(
        state,
        rest_players,
        chosen_discards,
        rest_frames,
        ctx,
        env,
        events,
        on_complete
      )
    end
  end

  # --- Search library and shuffle (CR 701.23a–e, CR 701.23i, CR 701.24a–e) ---

  @doc """
  Executes `{:search_library, subj, filter_pred, opts}` for all resolved live
  players in APNAP order (CR 701.23a–e, CR 701.23i, CR 701.24a–e, CR 101.4).

  Every searching player views their full library simultaneously via private
  `%Preme.Events.CardsShown{reason: :search}` events before choosing in APNAP
  order. Always prompts each live player (even with an empty library) so
  explicit empty choices are consumed cleanly and illegal selections are
  rejected.

  After all choices are collected, optionally reveals found cards (CR 701.23e),
  moves them to `opts.destination` (`:battlefield`, `:hand`, `:graveyard`,
  `:exile`, or `:library_top` — shuffling first per CR 701.24b when putting on
  top), and shuffles each live player's library when `shuffle?` is enabled.
  """
  @spec run_search_library(GameState.t(), term(), term(), map(), [Events.event()], map()) ::
          term()
  def run_search_library(
        state,
        subj,
        filter_pred,
        opts,
        events,
        %{frames: rest, ctx: ctx, env: env, on_complete: on_complete} = cont
      ) do
    pids = Eval.resolve_live_players_apnap(state, subj, ctx, env)

    case {pids, Eval.eval_int_checked(state, Map.fetch!(opts, :max), ctx, env)} do
      {[], _} ->
        VM.resume(state, rest, ctx, env, events, on_complete)

      {_, :no_information} ->
        VM.resume(state, rest, ctx, env, events, on_complete)

      {_, {:ok, raw_max}} ->
        chars_map = Characteristics.all(state)
        max_n = max(raw_max, 0)
        eff_opts = effective_search_library_opts(filter_pred, opts)

        # CR 701.23a / CR 701.23i: Every searching player looks at all cards in
        # their library simultaneously via private CardsShown events before deciding in APNAP order.
        search_plans =
          Enum.map(
            pids,
            &build_search_plan(state, &1, chars_map, filter_pred, {max_n, eff_opts}, ctx)
          )

        shown_events = search_shown_events(state, search_plans)
        {after_shown, emitted_shown} = EventPipeline.apply_all(state, shown_events)

        gather_search_choices(
          after_shown,
          search_plans,
          [],
          filter_pred,
          opts,
          events ++ emitted_shown,
          cont
        )
    end
  end

  @doc """
  Computes the effective runtime options for
  `{:search_library, subj, filter_pred, opts}` (CR 701.23b, CR 701.23d).

  Applies defaults (`up_to?: false`, `reveal?: false`, `shuffle?: true`,
  `destination: :battlefield`, `tapped?: false`, `link_to_source?: false`) and
  sets `allows_zero?: true` whenever `up_to?` is `true` or `filter_pred` states
  a card quality (anything other than `:any` or `:card`), per CR 701.23b.
  """
  @spec effective_search_library_opts(term(), map()) :: %{
          up_to?: boolean(),
          allows_zero?: boolean(),
          reveal?: boolean(),
          shuffle?: boolean(),
          destination: atom(),
          tapped?: boolean(),
          link_to_source?: boolean()
        }
  def effective_search_library_opts(filter_pred, opts) when is_map(opts) do
    up_to? = Map.get(opts, :up_to?, false)

    %{
      up_to?: up_to?,
      allows_zero?: up_to? or filter_pred not in [:any, :card],
      reveal?: Map.get(opts, :reveal?, false),
      shuffle?: Map.get(opts, :shuffle?, true),
      destination: Map.get(opts, :destination, :battlefield),
      tapped?: Map.get(opts, :tapped?, false),
      link_to_source?: Map.get(opts, :link_to_source?, false)
    }
  end

  @doc """
  Computes the effective runtime options for
  `{:look_top_and_pick, subj, count, filter_pred, opts}` (CR 701.20).

  Applies defaults (`max: 1`, `up_to?: true`, `reveal_all?: false`,
  `reveal?: false`, `destination: :hand`, `rest_destination: :bottom_random`,
  `tapped?: false`). Marks `hidden_filtered?: true` when the looked-at cards
  are not revealed to all players and either `filter_pred` states a quality or
  `:max_mv` is set, which allows choosing zero cards (`allows_zero?: true`)
  even if `up_to?` is `false`. Suppresses `reveal?` when `reveal_all?` is
  already `true`.
  """
  @spec effective_look_top_and_pick_opts(term(), map()) :: %{
          max: non_neg_integer() | :any_number,
          up_to?: boolean(),
          allows_zero?: boolean(),
          hidden_filtered?: boolean(),
          reveal_all?: boolean(),
          reveal?: boolean(),
          destination: atom(),
          rest_destination: atom(),
          tapped?: boolean()
        }
  def effective_look_top_and_pick_opts(filter_pred, opts) when is_map(opts) do
    reveal_all? = Map.get(opts, :reveal_all?, false)
    up_to? = Map.get(opts, :up_to?, true)
    has_max_mv? = not is_nil(Map.get(opts, :max_mv))
    hidden_filtered? = not reveal_all? and (filter_pred not in [:any, :card] or has_max_mv?)

    %{
      max: Map.get(opts, :max, 1),
      up_to?: up_to?,
      allows_zero?: up_to? or hidden_filtered?,
      hidden_filtered?: hidden_filtered?,
      reveal_all?: reveal_all?,
      reveal?: Map.get(opts, :reveal?, false) and not reveal_all?,
      destination: Map.get(opts, :destination, :hand),
      rest_destination: Map.get(opts, :rest_destination, :bottom_random),
      tapped?: Map.get(opts, :tapped?, false)
    }
  end

  @doc """
  Computes the effective runtime options for
  `{:look_top_and_pile_split, subj, count, opts}` (CR 700.3).

  Applies defaults (`piles: [:face_down, :face_up]`, `chosen_dest: :hand`,
  `other_dest: :graveyard`).
  """
  @spec effective_pile_split_opts(map()) :: %{
          piles: [atom()],
          chosen_dest: atom(),
          other_dest: atom()
        }
  def effective_pile_split_opts(opts) when is_map(opts) do
    %{
      piles: Map.get(opts, :piles, [:face_down, :face_up]),
      chosen_dest: Map.get(opts, :chosen_dest, :hand),
      other_dest: Map.get(opts, :other_dest, :graveyard)
    }
  end

  defp build_search_plan(state, pid, chars_map, filter_pred, {max_n, eff_opts}, ctx) do
    lib_ids = Zones.card_ids(state, {:library, pid})
    candidates = filter_library_candidates(state, pid, lib_ids, chars_map, filter_pred, ctx)

    # CR 701.23b vs CR 701.23d: Stated quality or "up to" allows finding 0;
    # quantity-only (:any or :card) requires min(max_n, length(lib_ids)).
    effective_max = min(max_n, length(candidates))
    min_n = if eff_opts.allows_zero?, do: 0, else: effective_max

    %{
      player_id: pid,
      library: lib_ids,
      candidates: candidates,
      min: min_n,
      max: effective_max,
      declared_max: max_n
    }
  end

  defp filter_library_candidates(state, pid, oids, chars_map, filter_pred, ctx) do
    src_oid = Map.get(ctx, :source_object_id)

    Enum.filter(oids, fn oid ->
      obj = Map.fetch!(state.objects, oid)
      chars = Map.fetch!(chars_map, oid)

      pred_ctx =
        Predicate.context_for_object(state, obj, %{
          controller_id: pid,
          source_object_id: src_oid,
          source_entity_id: Map.get(ctx, :source_entity_id),
          triggering_player_id: Eval.eval_triggering_player_id(state, ctx),
          x_value: Map.get(ctx, :x_value),
          choices: source_choices_map(state, src_oid, ctx)
        })

      Predicate.matches_object?(chars, filter_pred, pred_ctx)
    end)
  end

  defp search_shown_events(state, search_plans) do
    Enum.flat_map(search_plans, fn
      %{library: []} ->
        []

      %{player_id: pid, library: lib_ids} ->
        eids = Enum.map(lib_ids, &Map.fetch!(state.objects, &1).entity_id)
        [%Events.CardsShown{entity_ids: eids, viewers: [pid], reason: :search}]
    end)
  end

  # Serialized prompt continuation for `:search_library` (CR 701.23a–e).
  # Validates distinct candidate IDs within `min..max`; returns
  # `{:error, :invalid_search_choice}` otherwise.
  @doc false
  @spec handle_search_library(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_search_library(
        %GameState{} = state,
        %Prompt{player_id: pid, options: %{candidates: candidates, min: min_n, max: max_n}},
        chosen_ids,
        %{
          pending_plans: rest_plans,
          chosen_searches: chosen_searches,
          filter_pred: filter_pred,
          opts: opts,
          frames: rest_frames,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when is_list(chosen_ids) do
    if Prompt.valid_selection?(chosen_ids, candidates, min_n, max_n) do
      cleared = %{state | pending_prompt: nil}
      cont = %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete}

      gather_search_choices(
        cleared,
        rest_plans,
        chosen_searches ++ [{pid, chosen_ids}],
        filter_pred,
        opts,
        [],
        cont
      )
    else
      {:error, :invalid_search_choice}
    end
  end

  def handle_search_library(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_search_choice}

  defp gather_search_choices(
         state,
         [],
         chosen_searches,
         filter_pred,
         opts,
         events,
         %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    live_searches = Enum.filter(chosen_searches, fn {pid, _} -> live_player?(state, pid) end)
    eff = effective_search_library_opts(filter_pred, opts)

    # CR 701.23e: Only reveal found cards if the effect explicitly instructs to reveal them.
    reveal_events =
      reveal_library_card_groups(state, Enum.map(live_searches, &elem(&1, 1)), eff.reveal?)

    {s1, rev_emitted} = EventPipeline.apply_all(state, reveal_events)

    # Move all found cards simultaneously in one batch (CR 305.4: not a land play).
    dest = eff.destination
    shuffle_pids = if eff.shuffle?, do: Enum.map(live_searches, &elem(&1, 0)), else: []
    cont = %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete}

    if dest == :library_top do
      finish_search_to_library_top(s1, live_searches, shuffle_pids, events ++ rev_emitted, cont)
    else
      finish_search_to_zone(
        s1,
        live_searches,
        shuffle_pids,
        dest,
        opts,
        events ++ rev_emitted,
        cont
      )
    end
  end

  defp gather_search_choices(
         state,
         [plan | rest_plans],
         chosen_searches,
         filter_pred,
         opts,
         events,
         %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete} = cont
       ) do
    pid = plan.player_id

    if live_player?(state, pid) do
      # Always prompt :search_library (even on empty libraries with min: 0, max: 0)
      # so explicit `search: []` choices are consumed cleanly and illegal picks are validated.
      player = Map.fetch!(state.players, pid)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: pid,
        kind: :search_library,
        message:
          "#{player.name}: Search your library (choose #{Descriptions.format_card_range(plan.min, plan.max)}).",
        options: %{
          library: plan.library,
          candidates: plan.candidates,
          min: plan.min,
          max: plan.max,
          filter: filter_pred
        },
        continuation:
          {__MODULE__, :handle_search_library,
           %{
             pending_plans: rest_plans,
             chosen_searches: chosen_searches,
             filter_pred: filter_pred,
             opts: opts,
             frames: rest_frames,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }},
        allow_mana_abilities?: false
      }

      {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
       events}
    else
      gather_search_choices(state, rest_plans, chosen_searches, filter_pred, opts, events, cont)
    end
  end

  defp reveal_library_card_groups(_state, _oid_groups, false), do: []

  defp reveal_library_card_groups(state, oid_groups, true) do
    Enum.flat_map(oid_groups, &reveal_library_card_group(state, &1))
  end

  defp reveal_library_card_group(state, oids) do
    eids =
      Enum.flat_map(oids, fn oid ->
        case Map.fetch(state.objects, oid) do
          {:ok, obj} -> [obj.entity_id]
          :error -> []
        end
      end)

    if eids == [] do
      []
    else
      [
        %Events.CardsShown{
          entity_ids: eids,
          viewers: state.turn_order,
          reason: :reveal,
          from_library?: true
        }
      ]
    end
  end

  defp finish_search_to_library_top(
         state,
         live_searches,
         shuffle_pids,
         events,
         %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    # CR 701.24b: "reveal it, then shuffle and put that card on top."
    shuffle_events = Enum.map(shuffle_pids, &%Events.ShuffleLibrary{player_id: &1})
    {s2, shuf_emitted} = EventPipeline.apply_all(state, shuffle_events)
    {ctx, next_env} = ExecutionContext.after_batch(ctx, env, events, shuf_emitted)

    top_events =
      Enum.flat_map(live_searches, fn
        {_pid, []} -> []
        {pid, oids} -> [%Events.LibraryTopPut{player_id: pid, object_ids: oids}]
      end)

    VM.apply_and_resume(
      s2,
      top_events,
      rest_frames,
      ctx,
      next_env,
      events ++ shuf_emitted,
      on_complete
    )
  end

  defp finish_search_to_zone(
         state,
         live_searches,
         shuffle_pids,
         dest,
         opts,
         events,
         %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    move_events =
      Enum.flat_map(live_searches, fn {pid, oids} ->
        Enum.map(oids, &build_search_move_event(dest, pid, &1, opts, ctx))
      end)

    # CR 616.1 / CR 614.12a: a card put onto the battlefield may make an "as enters"
    # choice or face a replacement choice, so the moves go through the pausable pipeline
    # with isolated batch events for lexical `:let` and CR 400.7j tracking.
    EventPipeline.apply_all_with_batch_events(
      state,
      move_events,
      {__MODULE__, :after_search_moves,
       %{
         shuffle_pids: shuffle_pids,
         frames: rest_frames,
         ctx: ctx,
         env: env,
         on_complete: on_complete
       }},
      events
    )
  end

  defp build_search_move_event(:hand, pid, oid, _opts, _ctx) do
    %Events.MoveZone{
      object_id: oid,
      to: {:hand, pid},
      controller_id: pid,
      enters_tapped?: false,
      reason: :search,
      position: :bottom
    }
  end

  defp build_search_move_event(:graveyard, pid, oid, _opts, _ctx) do
    %Events.MoveZone{
      object_id: oid,
      to: {:graveyard, pid},
      controller_id: pid,
      reason: :search,
      position: :top
    }
  end

  defp build_search_move_event(:exile, pid, oid, opts, ctx) do
    eff = effective_search_library_opts(:any, opts)
    link_id = if eff.link_to_source?, do: Map.get(ctx, :source_object_id), else: nil

    %Events.MoveZone{
      object_id: oid,
      to: :exile,
      controller_id: pid,
      reason: :search,
      position: :bottom,
      link_to_source_id: link_id
    }
  end

  defp build_search_move_event(:battlefield, pid, oid, opts, _ctx) do
    eff = effective_search_library_opts(:any, opts)

    %Events.MoveZone{
      object_id: oid,
      to: :battlefield,
      controller_id: pid,
      enters_tapped?: eff.tapped?,
      reason: :search,
      position: :bottom
    }
  end

  # Serialized `EventPipeline` continuation invoked after search zone moves
  # finish. Shuffles each live player's library when requested, records batch
  # events and non-reversibility, and resumes the VM.
  @doc false
  @spec after_search_moves(GameState.t(), map(), [Events.event()], [Events.event()]) :: term()
  def after_search_moves(state, %{shuffle_pids: pids} = k, events, batch_events) do
    # CR 701.24a–b / CR 701.24e: Shuffle remaining library for live players after moves.
    shuffle_events =
      pids
      |> Enum.filter(&live_player?(state, &1))
      |> Enum.map(&%Events.ShuffleLibrary{player_id: &1})

    {next_state, shuf_emitted} = EventPipeline.apply_all(state, shuffle_events)
    all_batch = batch_events ++ shuf_emitted
    {next_ctx, next_env} = ExecutionContext.after_batch(k.ctx, k.env, events, all_batch)

    VM.resume(next_state, k.frames, next_ctx, next_env, events ++ shuf_emitted, k.on_complete)
  end

  # --- Look at top cards and pick (CR 701.20, CR 401.2, CR 401.4) ---

  @doc """
  Executes `{:look_top_and_pick, subj, count_expr, filter_pred, opts}` for all
  resolved live players in APNAP order (CR 701.20, CR 101.4).

  Supports optional `:library_owner` (looking at another player's library) and
  `:max_mv` mana-value upper bounds. Emits private `:look` or public `:reveal`
  `%Preme.Events.CardsShown{}` events simultaneously, then gathers selections:

    * Skips `:choose_objects` when `max == 0` (pure reorder of looked cards).
    * Auto-picks all matching candidates when `reveal_all?: true`,
      `up_to?: false`, all candidates are forced, and library-top ordering is
      not needed (`destination != :library_top` or at most one candidate).
    * Applies chosen-card moves in a first pausable batch (CR 608.2c,
      CR 616.1, CR 303.4f), then places `:library_top` picks and remaining
      looked cards into `rest_destination` (`:graveyard`, `:bottom_random`,
      `:bottom_any_order`, `:top_any_order`, or ordered bottom) via
      `after_look_pick_chosen_moves/4`.

  A count `<= 0`, empty player/owner resolution, or `:no_information` resumes
  immediately without emitting events.
  """
  @spec run_look_top_and_pick(
          GameState.t(),
          term(),
          term(),
          term(),
          map(),
          [Events.event()],
          map()
        ) :: term()
  def run_look_top_and_pick(
        state,
        subj,
        count_expr,
        filter_pred,
        opts,
        events,
        %{frames: rest, ctx: ctx, env: env, on_complete: on_complete} = cont
      ) do
    with {:ok, n} when n > 0 <- Eval.eval_int_checked(state, count_expr, ctx, env),
         [_ | _] = pids <- Eval.resolve_live_players_apnap(state, subj, ctx, env),
         {:ok, lib_owners} <- resolve_look_library_owners(state, opts, ctx, env),
         {:ok, max_mv_limit} <- eval_optional_max_mv(state, opts, ctx, env) do
      chars_map = Characteristics.all(state)

      plans =
        for pid <- pids,
            owner_pid <- lib_owners || [pid] do
          build_look_pick_plan(
            state,
            {pid, owner_pid},
            n,
            chars_map,
            filter_pred,
            max_mv_limit,
            opts,
            ctx
          )
        end

      # CR 701.20e: Looking shows cards only to the looking player; revealing all shows them to everyone.
      eff = effective_look_top_and_pick_opts(filter_pred, opts)
      shown_events = look_pick_shown_events(state, plans, eff.reveal_all?)
      {after_shown, emitted_shown} = EventPipeline.apply_all(state, shown_events)
      gather_look_pick_choices(after_shown, plans, [], opts, events ++ emitted_shown, cont)
    else
      _ -> VM.resume(state, rest, ctx, env, events, on_complete)
    end
  end

  defp resolve_look_library_owners(state, opts, ctx, env) do
    case Map.get(opts, :library_owner) do
      nil ->
        {:ok, nil}

      owner_subj ->
        case Eval.resolve_live_players_apnap(state, owner_subj, ctx, env) do
          [_ | _] = owners -> {:ok, owners}
          [] -> :none
        end
    end
  end

  defp eval_optional_max_mv(state, opts, ctx, env) do
    case Map.get(opts, :max_mv) do
      nil -> {:ok, nil}
      expr -> Eval.eval_int_checked(state, expr, ctx, env)
    end
  end

  defp build_look_pick_plan(
         state,
         {pid, lib_owner_pid},
         n,
         chars_map,
         filter_pred,
         max_mv_limit,
         opts,
         ctx
       ) do
    looked = Enum.take(Zones.card_ids(state, {:library, lib_owner_pid}), n)
    src_oid = Map.get(ctx, :source_object_id)
    eff = effective_look_top_and_pick_opts(filter_pred, opts)

    candidates =
      if eff.max == 0 do
        []
      else
        Enum.filter(looked, fn oid ->
          obj = Map.fetch!(state.objects, oid)
          chars = Map.fetch!(chars_map, oid)
          mv_ok? = is_nil(max_mv_limit) or chars.mana_value <= max_mv_limit

          pred_ctx =
            Predicate.context_for_object(state, obj, %{
              controller_id: pid,
              source_object_id: src_oid,
              source_entity_id: Map.get(ctx, :source_entity_id),
              triggering_player_id: Eval.eval_triggering_player_id(state, ctx),
              x_value: Map.get(ctx, :x_value),
              choices: source_choices_map(state, src_oid, ctx)
            })

          mv_ok? and Predicate.matches_object?(chars, filter_pred, pred_ctx)
        end)
      end

    eff_max = effective_look_pick_max(eff.max, length(candidates))
    min_n = if eff.allows_zero?, do: 0, else: eff_max

    %{
      player_id: pid,
      library_owner_id: lib_owner_pid,
      looked: looked,
      candidates: candidates,
      min: min_n,
      max: eff_max,
      pure_reorder?: eff.max == 0
    }
  end

  defp effective_look_pick_max(:any_number, count), do: count
  defp effective_look_pick_max(k, count) when is_integer(k), do: min(k, count)

  defp look_pick_shown_events(state, plans, reveal_all?) do
    Enum.flat_map(plans, fn
      %{looked: []} ->
        []

      %{player_id: pid, looked: oids} ->
        eids = Enum.map(oids, &Map.fetch!(state.objects, &1).entity_id)
        [look_pick_cards_shown_event(state, pid, eids, reveal_all?)]
    end)
  end

  defp look_pick_cards_shown_event(state, _pid, eids, true) do
    %Events.CardsShown{
      entity_ids: eids,
      viewers: state.turn_order,
      reason: :reveal,
      from_library?: true
    }
  end

  defp look_pick_cards_shown_event(_state, pid, eids, false) do
    %Events.CardsShown{entity_ids: eids, viewers: [pid], reason: :look}
  end

  # Serialized prompt continuation for `:choose_objects` raised by
  # `run_look_top_and_pick/7`. Validates distinct candidate IDs within `min..max`
  # and returns `{:error, :invalid_object_choice}` on mismatch.
  @doc false
  @spec handle_choose_objects(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_choose_objects(
        %GameState{} = state,
        %Prompt{player_id: pid, options: %{candidates: candidates, min: min_n, max: max_n}},
        chosen_ids,
        %{
          plan: plan,
          pending_plans: rest_plans,
          chosen_picks: chosen_picks,
          opts: opts,
          frames: rest_frames,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when is_list(chosen_ids) do
    if Prompt.valid_selection?(chosen_ids, candidates, min_n, max_n) do
      cleared = %{state | pending_prompt: nil}

      entry = %{
        player_id: pid,
        library_owner_id: Map.get(plan, :library_owner_id, pid),
        looked: plan.looked,
        chosen: chosen_ids,
        rest: plan.looked -- chosen_ids
      }

      cont = %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete}
      gather_look_pick_choices(cleared, rest_plans, chosen_picks ++ [entry], opts, [], cont)
    else
      {:error, :invalid_object_choice}
    end
  end

  def handle_choose_objects(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_object_choice}

  defp gather_look_pick_choices(
         state,
         [],
         chosen_picks,
         opts,
         events,
         %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    live_picks =
      Enum.filter(chosen_picks, fn pick ->
        live_player?(state, pick.player_id) and
          live_player?(state, Map.get(pick, :library_owner_id, pick.player_id))
      end)

    eff = effective_look_top_and_pick_opts(:any, opts)
    reveal? = eff.reveal?
    dest = eff.destination
    rest_dest = eff.rest_destination
    tapped? = eff.tapped?

    # CR 701.20a: Reveal any chosen card(s) to all players unless all looked cards were already revealed.
    reveal_events = reveal_library_card_groups(state, Enum.map(live_picks, & &1.chosen), reveal?)
    {s1, rev_emitted} = EventPipeline.apply_all(state, reveal_events)

    move_events = look_pick_chosen_move_events(live_picks, dest, tapped?)

    # CR 608.2c / CR 616.1 / CR 303.4f: Put chosen cards into their destination first
    # (pausable for ETB/Aura-attach/replacement choices), then move remaining looked cards
    # in a second batch ("Then put all cards revealed this way ... into your graveyard").
    EventPipeline.apply_all_with_batch_events(
      s1,
      move_events,
      {__MODULE__, :after_look_pick_chosen_moves,
       %{
         live_picks: live_picks,
         dest: dest,
         rest_dest: rest_dest,
         frames: rest_frames,
         ctx: ctx,
         env: env,
         on_complete: on_complete
       }},
      events ++ rev_emitted
    )
  end

  defp gather_look_pick_choices(
         state,
         [plan | rest_plans],
         chosen_picks,
         opts,
         events,
         %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete} = cont
       ) do
    pid = plan.player_id
    lib_owner = Map.get(plan, :library_owner_id, pid)

    cond do
      not live_player?(state, pid) or not live_player?(state, lib_owner) or plan.looked == [] ->
        gather_look_pick_choices(state, rest_plans, chosen_picks, opts, events, cont)

      Map.get(plan, :pure_reorder?, false) ->
        pick = %{
          player_id: pid,
          library_owner_id: Map.get(plan, :library_owner_id, pid),
          looked: plan.looked,
          chosen: [],
          rest: plan.looked
        }

        gather_look_pick_choices(state, rest_plans, chosen_picks ++ [pick], opts, events, cont)

      forced_all_revealed_look_pick?(plan, opts) ->
        chosen = plan.candidates

        pick = %{
          player_id: pid,
          library_owner_id: Map.get(plan, :library_owner_id, pid),
          looked: plan.looked,
          chosen: chosen,
          rest: plan.looked -- chosen
        }

        gather_look_pick_choices(state, rest_plans, chosen_picks ++ [pick], opts, events, cont)

      true ->
        player = Map.fetch!(state.players, pid)
        {prompt_id, state} = GameState.allocate_prompt_id(state)

        eff = effective_look_top_and_pick_opts(:any, opts)

        dest_label =
          look_pick_destination(eff.destination, Map.get(plan, :library_owner_id, pid), pid)

        prompt = %Prompt{
          id: prompt_id,
          player_id: pid,
          kind: :choose_objects,
          message:
            "#{player.name}: Choose #{Descriptions.format_card_range(plan.min, plan.max)} to put #{dest_label}.",
          options: %{
            cards: plan.looked,
            candidates: plan.candidates,
            min: plan.min,
            max: plan.max,
            reason: :look_top_and_pick
          },
          continuation:
            {__MODULE__, :handle_choose_objects,
             %{
               plan: plan,
               pending_plans: rest_plans,
               chosen_picks: chosen_picks,
               opts: opts,
               frames: rest_frames,
               ctx: ctx,
               env: env,
               on_complete: on_complete
             }},
          allow_mana_abilities?: false
        }

        {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
         events}
    end
  end

  defp look_pick_destination(:battlefield, _, _), do: "onto the battlefield"
  defp look_pick_destination(:library_top, pid, pid), do: "back on top of your library"
  defp look_pick_destination(:library_top, _, _), do: "back on top of that player's library"
  defp look_pick_destination(_, _, _), do: "into your hand"

  defp forced_all_revealed_look_pick?(plan, opts) do
    eff = effective_look_top_and_pick_opts(:any, opts)

    eff.reveal_all? and not eff.up_to? and plan.min == plan.max and
      plan.max == length(plan.candidates) and
      (eff.destination != :library_top or length(plan.candidates) <= 1)
  end

  defp look_pick_chosen_move_events(_live_picks, :library_top, _tapped?), do: []

  defp look_pick_chosen_move_events(live_picks, dest, tapped?) do
    Enum.flat_map(live_picks, fn %{player_id: pid, chosen: oids} ->
      Enum.map(oids, &build_look_pick_move_event(dest, pid, &1, tapped?))
    end)
  end

  defp build_look_pick_move_event(:battlefield, pid, oid, tapped?) do
    %Events.MoveZone{
      object_id: oid,
      to: :battlefield,
      controller_id: pid,
      enters_tapped?: tapped?,
      reason: :effect,
      position: :bottom
    }
  end

  defp build_look_pick_move_event(:hand, pid, oid, _tapped?) do
    %Events.MoveZone{
      object_id: oid,
      to: {:hand, pid},
      controller_id: pid,
      reason: :effect,
      position: :bottom
    }
  end

  # Serialized `EventPipeline` continuation invoked after chosen-card zone moves
  # in `:look_top_and_pick`. Places kept `:library_top` picks on top, then
  # prompts `:order_library_cards` (for `:top_any_order` / `:bottom_any_order`)
  # or immediately moves remaining library cards to `rest_dest`.
  @doc false
  @spec after_look_pick_chosen_moves(GameState.t(), map(), [Events.event()], [Events.event()]) ::
          term()
  def after_look_pick_chosen_moves(
        state,
        %{
          live_picks: live_picks,
          rest_dest: rest_dest,
          frames: rest_frames,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        } = k,
        events,
        batch_events
      ) do
    {ctx, next_env} = ExecutionContext.after_batch(ctx, env, events, batch_events)
    dest = Map.get(k, :dest)

    # CR 701.20e / CR 800.4a: When `dest == :library_top`, keep chosen card(s) at the head
    # of the library via `%Events.LibraryTopPut{}` (skipping any player who left during the
    # chosen moves) and move remaining looked cards to `rest_dest`.
    still_live_picks =
      Enum.filter(live_picks, fn pick ->
        live_player?(state, pick.player_id) and
          live_player?(state, Map.get(pick, :library_owner_id, pick.player_id))
      end)

    top_events = look_pick_top_events(dest, still_live_picks)

    if rest_dest in [:top_any_order, :bottom_any_order] do
      order_plans =
        Enum.map(still_live_picks, fn pick ->
          lib_owner = Map.get(pick, :library_owner_id, pick.player_id)
          still_in_lib = look_pick_remaining_in_library(state, pick, dest, lib_owner)

          %{
            player_id: pick.player_id,
            library_owner_id: lib_owner,
            cards: still_in_lib
          }
        end)

      {s1, top_emitted} = EventPipeline.apply_all(state, top_events)

      gather_library_order_choices(
        s1,
        order_plans,
        [],
        rest_dest,
        events ++ top_emitted,
        %{frames: rest_frames, ctx: ctx, env: next_env, on_complete: on_complete}
      )
    else
      rest_events =
        Enum.flat_map(
          still_live_picks,
          &look_pick_rest_events_for_pick(state, &1, dest, rest_dest)
        )

      VM.apply_and_resume(
        state,
        top_events ++ rest_events,
        rest_frames,
        ctx,
        next_env,
        events,
        on_complete
      )
    end
  end

  defp look_pick_remaining_in_library(state, pick, dest, lib_owner) do
    chosen_set = if dest == :library_top, do: MapSet.new(pick.chosen), else: MapSet.new()

    Enum.filter(pick.looked, fn oid ->
      not MapSet.member?(chosen_set, oid) and
        match?(%GameObject{zone: {:library, ^lib_owner}}, Map.get(state.objects, oid))
    end)
  end

  defp gather_library_order_choices(
         state,
         [],
         ordered_entries,
         rest_dest,
         events,
         %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    rest_events =
      Enum.flat_map(ordered_entries, fn %{library_owner_id: lib_owner, ordered: oids} ->
        if live_player?(state, lib_owner) and oids != [] do
          build_ordered_library_events(lib_owner, oids, rest_dest)
        else
          []
        end
      end)

    VM.apply_and_resume(state, rest_events, rest_frames, ctx, env, events, on_complete)
  end

  defp gather_library_order_choices(
         state,
         [%{player_id: pid, library_owner_id: lib_owner, cards: cards} | rest_plans],
         ordered_entries,
         rest_dest,
         events,
         cont
       ) do
    cond do
      not live_player?(state, pid) or not live_player?(state, lib_owner) or cards == [] ->
        gather_library_order_choices(state, rest_plans, ordered_entries, rest_dest, events, cont)

      length(cards) == 1 ->
        entry = %{player_id: pid, library_owner_id: lib_owner, ordered: cards}

        gather_library_order_choices(
          state,
          rest_plans,
          ordered_entries ++ [entry],
          rest_dest,
          events,
          cont
        )

      true ->
        player = Map.fetch!(state.players, pid)
        {prompt_id, state} = GameState.allocate_prompt_id(state)

        where =
          if rest_dest == :top_any_order,
            do: "on top of library",
            else: "on the bottom of library"

        prompt = %Prompt{
          id: prompt_id,
          player_id: pid,
          kind: :order_library_cards,
          message: "#{player.name}: Order #{length(cards)} cards to put #{where}.",
          options: %{
            cards: cards,
            destination: rest_dest,
            library_owner_id: lib_owner
          },
          continuation:
            {__MODULE__, :handle_order_library_cards,
             %{
               library_owner_id: lib_owner,
               pending_plans: rest_plans,
               ordered_entries: ordered_entries,
               rest_dest: rest_dest,
               frames: cont.frames,
               ctx: cont.ctx,
               env: cont.env,
               on_complete: cont.on_complete
             }},
          allow_mana_abilities?: false
        }

        {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
         events}
    end
  end

  # Serialized prompt continuation for `:order_library_cards` (CR 401.2,
  # CR 401.4). Expects an exact permutation of `prompt.options.cards` in
  # top-to-bottom order; returns `{:error, :invalid_library_order}` otherwise.
  @doc false
  @spec handle_order_library_cards(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_order_library_cards(
        %GameState{} = state,
        %Prompt{player_id: pid, options: %{cards: expected_cards}},
        ordered_ids,
        %{
          library_owner_id: lib_owner,
          pending_plans: rest_plans,
          ordered_entries: ordered_entries,
          rest_dest: rest_dest,
          frames: rest_frames,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when is_list(ordered_ids) do
    valid? =
      not List.improper?(ordered_ids) and
        length(ordered_ids) == length(expected_cards) and
        length(Enum.uniq(ordered_ids)) == length(expected_cards) and
        MapSet.new(ordered_ids) == MapSet.new(expected_cards)

    if valid? do
      cleared = %{state | pending_prompt: nil}
      entry = %{player_id: pid, library_owner_id: lib_owner, ordered: ordered_ids}
      cont = %{frames: rest_frames, ctx: ctx, env: env, on_complete: on_complete}

      gather_library_order_choices(
        cleared,
        rest_plans,
        ordered_entries ++ [entry],
        rest_dest,
        [],
        cont
      )
    else
      {:error, :invalid_library_order}
    end
  end

  def handle_order_library_cards(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_library_order}

  defp build_ordered_library_events(lib_owner, ordered_ids, :top_any_order) do
    [%Events.LibraryTopPut{player_id: lib_owner, object_ids: ordered_ids}]
  end

  defp build_ordered_library_events(lib_owner, ordered_ids, :bottom_any_order) do
    [%Events.LibraryBottomPut{player_id: lib_owner, object_ids: ordered_ids, random?: false}]
  end

  defp look_pick_top_events(:library_top, live_picks) do
    Enum.flat_map(live_picks, fn
      %{chosen: []} ->
        []

      %{player_id: pid, chosen: oids} = pick ->
        lib_owner = Map.get(pick, :library_owner_id, pid)
        [%Events.LibraryTopPut{player_id: lib_owner, object_ids: oids}]
    end)
  end

  defp look_pick_top_events(_dest, _live_picks), do: []

  defp look_pick_rest_events_for_pick(
         state,
         %{player_id: pid, looked: looked_oids, chosen: chosen_oids} = pick,
         dest,
         rest_dest
       ) do
    lib_owner = Map.get(pick, :library_owner_id, pid)
    chosen_set = if dest == :library_top, do: MapSet.new(chosen_oids), else: MapSet.new()

    # Any looked card still in the library owner's library (excluding kept `:library_top` picks,
    # and including any card that failed CR 303.4g Aura entry) goes to `rest_dest`.
    still_in_lib =
      Enum.filter(looked_oids, fn oid ->
        not MapSet.member?(chosen_set, oid) and
          match?(%GameObject{zone: {:library, ^lib_owner}}, Map.get(state.objects, oid))
      end)

    build_library_rest_events(lib_owner, still_in_lib, rest_dest)
  end

  defp build_library_rest_events(_pid, [], _rest_dest), do: []

  defp build_library_rest_events(pid, oids, :graveyard) do
    Enum.map(oids, fn oid ->
      %Events.MoveZone{
        object_id: oid,
        to: {:graveyard, pid},
        controller_id: pid,
        reason: :effect,
        position: :top
      }
    end)
  end

  defp build_library_rest_events(pid, oids, rest_dest) do
    [
      %Events.LibraryBottomPut{
        player_id: pid,
        object_ids: oids,
        random?: rest_dest == :bottom_random
      }
    ]
  end

  # --- Reveal until matching card and move (CR 701.20) ---

  @doc """
  Executes `{:reveal_until_and_move, subj, pred, dest}` for all resolved live
  players in APNAP order (CR 701.20a).

  Reveals cards from the top of each player's library until a card matches
  `pred` (or the library is exhausted), emitting public
  `%Preme.Events.CardsShown{reason: :reveal, from_library?: true}` events
  before applying the zone moves through `Preme.Effects.VM.apply_and_resume/7`:

    * `%{match_dest: match_dest, rest_dest: rest_dest}` (with `match_dest` in
      `[:hand, :graveyard]` and `rest_dest` in `[:bottom_random, :graveyard]`)
      — moves the first matching card (if any) to `match_dest` and all earlier
      revealed cards to `rest_dest`.
    * `:graveyard` — moves all revealed cards (up to and including the first
      match) into the player's graveyard.
  """
  @spec run_reveal_until_and_move(GameState.t(), term(), term(), term(), [Events.event()], map()) ::
          term()
  def run_reveal_until_and_move(
        state,
        subj,
        pred,
        %{match_dest: match_dest, rest_dest: rest_dest},
        events,
        %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
      )
      when match_dest in [:hand, :graveyard] and rest_dest in [:bottom_random, :graveyard] do
    pids = Eval.resolve_live_players_apnap(state, subj, ctx, env)

    if pids == [] do
      VM.resume(state, rest, ctx, env, events, on_complete)
    else
      chars_map = Characteristics.all(state)
      norm_pred = Predicate.normalize(pred)

      revealed_by_player =
        Enum.map(pids, &reveal_until_split_for_player(state, &1, chars_map, norm_pred, ctx))

      shown_events =
        reveal_library_card_groups(state, Enum.map(revealed_by_player, &elem(&1, 3)), true)

      {after_shown, shown_emitted} = EventPipeline.apply_all(state, shown_events)

      move_events =
        Enum.flat_map(
          revealed_by_player,
          &reveal_until_split_move_events(&1, match_dest, rest_dest)
        )

      VM.apply_and_resume(
        after_shown,
        move_events,
        rest,
        ctx,
        env,
        events ++ shown_emitted,
        on_complete
      )
    end
  end

  def run_reveal_until_and_move(
        state,
        subj,
        pred,
        :graveyard,
        events,
        %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
      ) do
    pids = Eval.resolve_live_players_apnap(state, subj, ctx, env)

    if pids == [] do
      VM.resume(state, rest, ctx, env, events, on_complete)
    else
      chars_map = Characteristics.all(state)
      norm_pred = Predicate.normalize(pred)

      revealed_by_player =
        Enum.map(pids, &reveal_until_inclusive_for_player(state, &1, chars_map, norm_pred, ctx))

      shown_events =
        reveal_library_card_groups(state, Enum.map(revealed_by_player, &elem(&1, 1)), true)

      {after_shown, shown_emitted} = EventPipeline.apply_all(state, shown_events)

      move_events =
        Enum.flat_map(revealed_by_player, fn {pid, oids} ->
          build_library_rest_events(pid, oids, :graveyard)
        end)

      VM.apply_and_resume(
        after_shown,
        move_events,
        rest,
        ctx,
        env,
        events ++ shown_emitted,
        on_complete
      )
    end
  end

  defp reveal_until_split_for_player(state, pid, chars_map, norm_pred, ctx) do
    lib_ids = Zones.card_ids(state, {:library, pid})

    {matched_oid, rest_rev} =
      Enum.reduce_while(lib_ids, {nil, []}, fn oid, {nil, acc} ->
        if library_card_matches?(state, pid, oid, chars_map, norm_pred, ctx) do
          {:halt, {oid, acc}}
        else
          {:cont, {nil, [oid | acc]}}
        end
      end)

    rest_oids = Enum.reverse(rest_rev)
    all_revealed = if matched_oid, do: rest_oids ++ [matched_oid], else: rest_oids
    {pid, matched_oid, rest_oids, all_revealed}
  end

  defp reveal_until_inclusive_for_player(state, pid, chars_map, norm_pred, ctx) do
    lib_ids = Zones.card_ids(state, {:library, pid})

    taken =
      lib_ids
      |> Enum.reduce_while([], fn oid, acc ->
        if library_card_matches?(state, pid, oid, chars_map, norm_pred, ctx) do
          {:halt, [oid | acc]}
        else
          {:cont, [oid | acc]}
        end
      end)
      |> Enum.reverse()

    {pid, taken}
  end

  defp library_card_matches?(state, pid, oid, chars_map, norm_pred, ctx) do
    src_oid = Map.get(ctx, :source_object_id)
    obj = Map.fetch!(state.objects, oid)
    chars = Map.fetch!(chars_map, oid)

    pctx =
      Predicate.context_for_object(state, obj, %{
        controller_id: pid,
        source_object_id: src_oid,
        source_entity_id: Map.get(ctx, :source_entity_id),
        triggering_player_id: Eval.eval_triggering_player_id(state, ctx),
        x_value: Map.get(ctx, :x_value),
        choices: source_choices_map(state, src_oid, ctx)
      })

    Predicate.matches_object?(chars, norm_pred, pctx)
  end

  defp reveal_until_split_move_events({pid, matched_oid, rest_oids, _all}, match_dest, rest_dest) do
    reveal_until_match_event(pid, matched_oid, match_dest) ++
      build_library_rest_events(pid, rest_oids, rest_dest)
  end

  defp reveal_until_match_event(_pid, nil, _match_dest), do: []

  defp reveal_until_match_event(pid, matched_oid, match_dest) do
    {to_zone, pos} =
      case match_dest do
        :hand -> {{:hand, pid}, :bottom}
        :graveyard -> {{:graveyard, pid}, :top}
      end

    [
      %Events.MoveZone{
        object_id: matched_oid,
        to: to_zone,
        controller_id: pid,
        reason: :effect,
        position: pos
      }
    ]
  end

  # --- Reveal hand and choose discard or exile (CR 701.20a, CR 701.9b, CR 101.4) ---

  # Backwards-compatible default for serialized prompts saved before exile support was added.
  defp hand_action(meta), do: Map.get(meta, :hand_action, :reveal_hand_and_choose_discard)

  @doc """
  Executes `{:reveal_hand_and_choose_discard, chooser, victim, pred}` and
  `{:reveal_hand_and_choose_exile, chooser, victim, pred}` (CR 701.20a,
  CR 701.9b, CR 101.4).

  Reveals all resolved live victims' hands simultaneously via a public
  `%Preme.Events.CardsShown{reason: :reveal}` event, then prompts the first
  resolved live chooser once per victim that has at least one card matching
  `pred`. Once every victim is processed, executes all chosen discards or
  exiles in a single batch (controlled by `cont.hand_action`).
  """
  @spec run_reveal_hand_and_choose(
          GameState.t(),
          term(),
          term(),
          term(),
          [Events.event()],
          map()
        ) :: term()
  def run_reveal_hand_and_choose(
        state,
        chooser_subj,
        victim_subj,
        pred,
        events,
        %{frames: rest, ctx: ctx, env: env, on_complete: on_complete} = cont
      ) do
    choosers = Eval.resolve_live_players_apnap(state, chooser_subj, ctx, env)
    victims = Eval.resolve_live_players_apnap(state, victim_subj, ctx, env)

    case {choosers, victims} do
      {[chooser_pid | _], [_ | _]} ->
        # CR 101.4 / CR 701.20a: Reveal all affected players' hands simultaneously
        # before gathering choices and executing all resulting moves in one batch.
        all_hand_eids =
          Enum.flat_map(victims, fn v_pid ->
            state
            |> Zones.ids({:hand, v_pid})
            |> Enum.map(&Map.fetch!(state.objects, &1).entity_id)
          end)

        shown_events =
          if all_hand_eids == [] do
            []
          else
            [
              %Events.CardsShown{
                entity_ids: all_hand_eids,
                viewers: state.turn_order,
                reason: :reveal
              }
            ]
          end

        {after_shown, shown_emitted} = EventPipeline.apply_all(state, shown_events)

        gather_reveal_discard_choices(
          after_shown,
          chooser_pid,
          victims,
          pred,
          [],
          events ++ shown_emitted,
          cont
        )

      _ ->
        VM.resume(state, rest, ctx, env, events, on_complete)
    end
  end

  defp gather_reveal_discard_choices(
         state,
         _chooser_pid,
         [],
         _pred,
         chosen_pairs,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete, hand_action: action}
       ) do
    choice_events =
      chosen_pairs
      |> Enum.filter(fn {v_pid, oid} ->
        live_player?(state, v_pid) and Map.has_key?(state.objects, oid)
      end)
      |> Enum.map(fn {v_pid, oid} ->
        if action == :reveal_hand_and_choose_exile do
          %Events.MoveZone{object_id: oid, to: :exile, reason: :effect, position: :bottom}
        else
          %Events.DiscardCard{
            player_id: v_pid,
            object_id: oid,
            reason: :effect,
            caused_by_controller_id: Map.get(ctx, :controller_id)
          }
        end
      end)

    if choice_events == [] do
      VM.resume(state, rest, ctx, env, events, on_complete)
    else
      VM.apply_and_resume(state, choice_events, rest, ctx, env, events, on_complete)
    end
  end

  defp gather_reveal_discard_choices(
         state,
         chooser_pid,
         [victim_pid | rest_victims],
         pred,
         chosen_pairs,
         events,
         %{ctx: ctx} = cont
       ) do
    cond do
      not live_player?(state, chooser_pid) ->
        gather_reveal_discard_choices(state, chooser_pid, [], pred, chosen_pairs, events, cont)

      not live_player?(state, victim_pid) ->
        gather_reveal_discard_choices(
          state,
          chooser_pid,
          rest_victims,
          pred,
          chosen_pairs,
          events,
          cont
        )

      true ->
        hand_oids = Zones.ids(state, {:hand, victim_pid})
        candidates = reveal_discard_candidates(state, hand_oids, chooser_pid, pred, ctx)

        if candidates == [] do
          gather_reveal_discard_choices(
            state,
            chooser_pid,
            rest_victims,
            pred,
            chosen_pairs,
            events,
            cont
          )
        else
          prompt_reveal_discard(
            state,
            chooser_pid,
            victim_pid,
            rest_victims,
            {hand_oids, candidates, pred, chosen_pairs},
            events,
            cont
          )
        end
    end
  end

  defp reveal_discard_candidates(state, hand_oids, chooser_pid, pred, ctx) do
    chars_map = Characteristics.all(state)
    norm_pred = Predicate.normalize(pred)
    src_oid = Map.get(ctx, :source_object_id)

    base_ctx = %{
      controller_id: chooser_pid,
      source_object_id: src_oid,
      source_entity_id: Map.get(ctx, :source_entity_id),
      triggering_player_id: Eval.eval_triggering_player_id(state, ctx),
      x_value: Map.get(ctx, :x_value),
      choices: source_choices_map(state, src_oid, ctx)
    }

    Enum.filter(hand_oids, fn oid ->
      case {Map.get(state.objects, oid), Map.get(chars_map, oid)} do
        {%GameObject{} = obj, %Characteristics{} = chars} ->
          Predicate.matches_object?(
            chars,
            norm_pred,
            Predicate.context_for_object(state, obj, base_ctx)
          )

        _ ->
          false
      end
    end)
  end

  defp prompt_reveal_discard(
         state,
         chooser_pid,
         victim_pid,
         rest_victims,
         {hand_oids, candidates, pred, chosen_pairs},
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete, hand_action: action}
       ) do
    exile? = action == :reveal_hand_and_choose_exile
    verb = if exile?, do: "exiled", else: "discarded"
    chooser = Map.fetch!(state.players, chooser_pid)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: chooser_pid,
      kind: :choose_objects,
      message: "#{chooser.name}: Choose a card from revealed hand to be #{verb}.",
      allow_mana_abilities?: false,
      options: %{
        candidates: candidates,
        revealed_hand: hand_oids,
        min: 1,
        max: 1,
        reason: if(exile?, do: :choose_reveal_exile, else: :choose_reveal_discard)
      },
      continuation:
        {__MODULE__, :handle_reveal_discard_choice,
         %{
           hand_action: action,
           chooser_id: chooser_pid,
           victim_id: victim_pid,
           rest_victims: rest_victims,
           pred: pred,
           candidates: candidates,
           chosen_pairs: chosen_pairs,
           frames: rest,
           ctx: ctx,
           env: env,
           on_complete: on_complete
         }}
    }

    {:awaiting_input, chooser_pid, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  # Serialized prompt continuation for `:choose_objects` raised by
  # `run_reveal_hand_and_choose/6`. Accepts either `[oid]` or bare `oid` from
  # `meta.candidates` and returns `{:error, :invalid_choose_objects}` otherwise.
  @doc false
  @spec handle_reveal_discard_choice(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_reveal_discard_choice(
        %GameState{} = state,
        %Prompt{},
        answer,
        %{
          chooser_id: chooser_pid,
          victim_id: victim_pid,
          candidates: candidates,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        } = meta
      ) do
    chosen =
      case answer do
        [oid] when is_integer(oid) -> oid
        oid when is_integer(oid) -> oid
        _ -> nil
      end

    if chosen != nil and chosen in candidates do
      cleared = %{state | pending_prompt: nil}
      prior_pairs = Map.get(meta, :chosen_pairs, [])

      cont = %{
        hand_action: hand_action(meta),
        frames: rest,
        ctx: ctx,
        env: env,
        on_complete: on_complete
      }

      gather_reveal_discard_choices(
        cleared,
        chooser_pid,
        Map.get(meta, :rest_victims, []),
        meta.pred,
        prior_pairs ++ [{victim_pid, chosen}],
        [],
        cont
      )
    else
      {:error, :invalid_choose_objects}
    end
  end

  defp source_choices_map(state, src_oid, ctx) do
    VM.effective_vm_choices(state, src_oid, ctx)
  end

  # --- Shuffle a zone into the library (CR 701.24a) ---

  @doc """
  Executes `{:shuffle_zone_into_library, subj, zone}` for all resolved live
  players in APNAP order (CR 701.24a).

  Moves every card from each player's hand (when `zone == :your_hand`) or
  graveyard (otherwise, e.g. `:your_graveyard`) to `{:library, pid}` and
  shuffles each player's library in one pausable batch.
  """
  @spec run_shuffle_zone_into_library(
          GameState.t(),
          term(),
          atom(),
          list(),
          map(),
          map(),
          [Events.event()],
          term()
        ) :: term()
  def run_shuffle_zone_into_library(
        state,
        subj,
        zone,
        rest,
        ctx,
        env,
        events,
        on_complete
      ) do
    pids = Eval.resolve_live_players_apnap(state, subj, ctx, env)

    if pids == [] do
      VM.resume(state, rest, ctx, env, events, on_complete)
    else
      from =
        case zone do
          :your_hand -> :hand
          :your_graveyard -> :graveyard
        end

      move_events = Enum.flat_map(pids, &zone_to_library_events(state, &1, from))
      shuffle_events = Enum.map(pids, &%Events.ShuffleLibrary{player_id: &1})

      VM.apply_and_resume(
        state,
        move_events ++ shuffle_events,
        rest,
        ctx,
        env,
        events,
        on_complete
      )
    end
  end

  defp zone_to_library_events(state, pid, from) do
    state
    |> Zones.ids({from, pid})
    |> Enum.map(fn oid ->
      %Events.MoveZone{
        object_id: oid,
        to: {:library, pid},
        controller_id: pid,
        reason: :effect,
        position: :bottom
      }
    end)
  end

  # --- Look at top cards and separate into piles (CR 700.3, CR 701.20e) ---

  @doc """
  Executes `{:look_top_and_pile_split, chooser_subj, opp_subj, count_expr, opts}`
  for all resolved live choosers in APNAP order (CR 700.3, CR 701.20e).

  For each live chooser with at least one card in library, emits a private
  `%Preme.Events.CardsShown{reason: :look, from_library?: true}` event for the
  top `n` cards, prompts `:separate_piles` into `:face_down` and `:face_up`
  piles, publicly reveals the `:face_up` pile, prompts `:choose_player` if
  multiple live opponents match `opp_subj`, and prompts the opponent with
  `:choose_pile`. After all choosers finish, applies every chooser's pile moves
  to `chosen_dest` and `other_dest` in one pausable batch via
  `after_pile_moves/4`.
  """
  @spec run_look_top_and_pile_split(
          GameState.t(),
          term(),
          term(),
          term(),
          map(),
          [Events.event()],
          map()
        ) :: term()
  def run_look_top_and_pile_split(
        state,
        chooser_subj,
        opp_subj,
        count_expr,
        opts,
        events,
        %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
      ) do
    case {Eval.resolve_live_players_apnap(state, chooser_subj, ctx, env),
          Eval.eval_int_checked(state, count_expr, ctx, env)} do
      {[_ | _] = choosers, {:ok, n}} when n > 0 ->
        run_pile_split_for_choosers(
          state,
          choosers,
          %{opp_subj: opp_subj, count: n, opts: opts, pending_moves: []},
          rest,
          ctx,
          env,
          events,
          on_complete
        )

      _ ->
        VM.resume(state, rest, ctx, env, events, on_complete)
    end
  end

  defp run_pile_split_for_choosers(
         state,
         [],
         %{pending_moves: pending_moves},
         rest,
         ctx,
         env,
         events,
         on_complete
       ) do
    live_moves =
      Enum.flat_map(pending_moves, fn {chooser_pid, chosen_ids, other_ids, chosen_dest,
                                       other_dest} ->
        if live_player?(state, chooser_pid) do
          pile_move_events(chooser_pid, chosen_ids, chosen_dest) ++
            pile_move_events(chooser_pid, other_ids, other_dest)
        else
          []
        end
      end)

    EventPipeline.apply_all_with_batch_events(
      state,
      live_moves,
      {__MODULE__, :after_pile_moves,
       %{
         frames: rest,
         ctx: ctx,
         env: env,
         on_complete: on_complete
       }},
      events
    )
  end

  defp run_pile_split_for_choosers(
         state,
         [chooser_pid | rest_choosers],
         %{count: n, opts: opts} = pile_acc,
         rest,
         ctx,
         env,
         events,
         on_complete
       ) do
    looked = Enum.take(Zones.card_ids(state, {:library, chooser_pid}), n)

    if live_player?(state, chooser_pid) and looked != [] do
      looked_eids = Enum.map(looked, &Map.fetch!(state.objects, &1).entity_id)

      {after_look, look_evs} =
        EventPipeline.apply_all(state, [
          %Events.CardsShown{
            entity_ids: looked_eids,
            viewers: [chooser_pid],
            reason: :look,
            from_library?: true
          }
        ])

      chooser = Map.fetch!(after_look.players, chooser_pid)
      {prompt_id, after_look} = GameState.allocate_prompt_id(after_look)

      prompt = %Prompt{
        id: prompt_id,
        player_id: chooser_pid,
        kind: :separate_piles,
        message:
          "#{chooser.name}: Separate the looked-at cards into a face-down pile and a face-up pile.",
        allow_mana_abilities?: false,
        options: %{
          cards: looked,
          piles: effective_pile_split_opts(opts).piles
        },
        continuation:
          {__MODULE__, :handle_separate_piles,
           %{
             chooser_id: chooser_pid,
             rest_choosers: rest_choosers,
             pile_acc: pile_acc,
             looked: looked,
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }}
      }

      {:awaiting_input, chooser_pid, prompt,
       %{after_look | priority_player_id: nil, pending_prompt: prompt}, events ++ look_evs}
    else
      run_pile_split_for_choosers(
        state,
        rest_choosers,
        pile_acc,
        rest,
        ctx,
        env,
        events,
        on_complete
      )
    end
  end

  # Serialized prompt continuation for `:separate_piles` (CR 700.3). Validates
  # that `%{face_down: [oid], face_up: [oid]}` partitions `looked`, publicly
  # reveals the face-up pile, and dispatches opponent pile selection.
  @doc false
  @spec handle_separate_piles(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_separate_piles(
        %GameState{} = state,
        %Prompt{},
        %{face_down: fd_ids, face_up: fu_ids},
        %{
          chooser_id: chooser_pid,
          rest_choosers: rest_choosers,
          pile_acc: %{opp_subj: opp_subj} = pile_acc,
          looked: looked,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when is_list(fd_ids) and is_list(fu_ids) do
    if LibraryChoice.partition?(fd_ids, fu_ids, looked) do
      cleared = %{state | pending_prompt: nil}

      # CR 700.3 / CR 701.20a: Reveal face-up pile to all players; face-down pile stays visible only to chooser.
      {after_show, show_evs} = show_face_up_pile(cleared, fu_ids)

      opponents =
        Eval.resolve_live_players_apnap(
          after_show,
          opp_subj,
          %{ctx | controller_id: chooser_pid},
          env
        )

      pile_ctx = %{
        chooser_id: chooser_pid,
        rest_choosers: rest_choosers,
        pile_acc: pile_acc,
        face_down: fd_ids,
        face_up: fu_ids
      }

      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
      dispatch_pile_opponents(after_show, opponents, pile_ctx, show_evs, cont)
    else
      {:error, :invalid_pile_split}
    end
  end

  def handle_separate_piles(_state, _prompt, _answer, _meta), do: {:error, :invalid_pile_split}

  defp show_face_up_pile(state, []), do: {state, []}

  defp show_face_up_pile(state, fu_ids) do
    fu_eids = Enum.map(fu_ids, &Map.fetch!(state.objects, &1).entity_id)

    EventPipeline.apply_all(state, [
      %Events.CardsShown{
        entity_ids: fu_eids,
        viewers: state.turn_order,
        reason: :face_up_pile,
        from_library?: true
      }
    ])
  end

  defp dispatch_pile_opponents(
         state,
         [],
         %{rest_choosers: rest_choosers, pile_acc: pile_acc},
         show_evs,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    run_pile_split_for_choosers(
      state,
      rest_choosers,
      pile_acc,
      rest,
      ctx,
      env,
      show_evs,
      on_complete
    )
  end

  defp dispatch_pile_opponents(state, [only_opp], pile_ctx, show_evs, cont) do
    prompt_choose_pile(state, only_opp, pile_ctx, show_evs, cont)
  end

  defp dispatch_pile_opponents(
         state,
         many,
         %{chooser_id: chooser_pid} = pile_ctx,
         show_evs,
         cont
       ) do
    chooser = Map.fetch!(state.players, chooser_pid)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: chooser_pid,
      kind: :choose_player,
      message: "#{chooser.name}: Choose an opponent to choose a pile.",
      allow_mana_abilities?: false,
      options: %{players: many, reason: :choose_pile_opponent},
      continuation:
        {__MODULE__, :handle_choose_pile_opponent,
         pile_ctx |> Map.put(:opponents, many) |> Map.merge(cont)}
    }

    {:awaiting_input, chooser_pid, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, show_evs}
  end

  # Serialized prompt continuation for `:choose_player` when multiple opponents
  # are eligible to choose a pile. Validates a live opponent from `opponents`
  # and prompts them with `:choose_pile`.
  @doc false
  @spec handle_choose_pile_opponent(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_choose_pile_opponent(
        %GameState{} = state,
        %Prompt{},
        opp_pid,
        %{
          chooser_id: chooser_pid,
          rest_choosers: rest_choosers,
          pile_acc: pile_acc,
          opponents: opponents,
          face_down: fd_ids,
          face_up: fu_ids,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      ) do
    if opp_pid in opponents and live_player?(state, opp_pid) do
      cleared = %{state | pending_prompt: nil}

      pile_ctx = %{
        chooser_id: chooser_pid,
        rest_choosers: rest_choosers,
        pile_acc: pile_acc,
        face_down: fd_ids,
        face_up: fu_ids
      }

      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
      prompt_choose_pile(cleared, opp_pid, pile_ctx, [], cont)
    else
      {:error, :invalid_player_choice}
    end
  end

  defp prompt_choose_pile(
         state,
         opp_pid,
         %{face_down: fd_ids, face_up: fu_ids} = pile_ctx,
         events,
         cont
       ) do
    opp = Map.fetch!(state.players, opp_pid)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: opp_pid,
      kind: :choose_pile,
      message: "#{opp.name}: Choose either the face-down pile or the face-up pile.",
      allow_mana_abilities?: false,
      options: %{
        piles: [:face_down, :face_up],
        face_up: fu_ids,
        face_down_count: length(fd_ids)
      },
      continuation: {__MODULE__, :handle_choose_pile, Map.merge(pile_ctx, cont)}
    }

    {:awaiting_input, opp_pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
     events}
  end

  # Serialized prompt continuation for `:choose_pile` (CR 700.3). Accepts
  # `:face_down` or `:face_up`, queues the chooser's pile moves, and advances
  # to the next chooser.
  @doc false
  @spec handle_choose_pile(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_choose_pile(
        %GameState{} = state,
        %Prompt{},
        choice,
        %{
          chooser_id: chooser_pid,
          rest_choosers: rest_choosers,
          pile_acc: %{opts: opts, pending_moves: pending_moves} = pile_acc,
          face_down: fd_ids,
          face_up: fu_ids,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when choice in [:face_down, :face_up] do
    cleared = %{state | pending_prompt: nil}

    {chosen_ids, other_ids} =
      if choice == :face_up, do: {fu_ids, fd_ids}, else: {fd_ids, fu_ids}

    eff = effective_pile_split_opts(opts)
    entry = {chooser_pid, chosen_ids, other_ids, eff.chosen_dest, eff.other_dest}
    next_acc = %{pile_acc | pending_moves: pending_moves ++ [entry]}

    run_pile_split_for_choosers(
      cleared,
      rest_choosers,
      next_acc,
      rest,
      ctx,
      env,
      [],
      on_complete
    )
  end

  def handle_choose_pile(_state, _prompt, _answer, _meta), do: {:error, :invalid_pile_choice}

  # Serialized `EventPipeline` continuation invoked after all pile-split moves
  # complete. Records batch events and non-reversibility, then resumes the VM.
  @doc false
  @spec after_pile_moves(GameState.t(), map(), [Events.event()], [Events.event()]) :: term()
  def after_pile_moves(
        %GameState{} = state,
        %{
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        },
        events,
        batch_events
      ) do
    {next_ctx, next_env} = ExecutionContext.after_batch(ctx, env, events, batch_events)

    VM.resume(state, rest, next_ctx, next_env, events, on_complete)
  end

  defp pile_move_events(pid, oids, dest) do
    {to, pos} =
      case dest do
        :hand -> {{:hand, pid}, :bottom}
        :graveyard -> {{:graveyard, pid}, :top}
        :exile -> {:exile, :bottom}
      end

    Enum.map(oids, fn oid ->
      %Events.MoveZone{
        object_id: oid,
        to: to,
        controller_id: pid,
        reason: :effect,
        position: pos
      }
    end)
  end

  # --- Determinization and helpers ---

  # `Preme.Determinize` checkpoint callback for prompts owned by this module.
  # Delegates `:handle_surveil` to `Preme.Effects.LibraryChoice.resample/3`,
  # sorts library/candidate lists for single-player `:handle_search_library` so
  # pre-sample slot order does not leak, remaps hidden `face_down` IDs for
  # `:handle_choose_pile`, accepts public-hand `:handle_reveal_discard_choice`
  # and single-seat prompts, and fails closed with `:batched_private_choices`
  # or `:incompatible_checkpoint` otherwise.
  @doc false
  @spec determinize_prompt(GameState.t(), Prompt.t(), map()) ::
          {:ok, Prompt.t()} | {:error, :batched_private_choices | :incompatible_checkpoint}
  def determinize_prompt(state, %Prompt{continuation: {__MODULE__, :handle_surveil, _}} = p, m) do
    LibraryChoice.resample(state, p, m)
  end

  def determinize_prompt(
        _state,
        %Prompt{
          continuation: {__MODULE__, :handle_discard, %{pending_players: [], chosen_discards: []}}
        } = p,
        _m
      ),
      do: {:ok, p}

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_discard, %{}}},
        _m
      ),
      do: {:error, :batched_private_choices}

  def determinize_prompt(
        _state,
        %Prompt{
          options: %{library: lib, candidates: cands} = opts,
          continuation:
            {__MODULE__, :handle_search_library, %{pending_plans: [], chosen_searches: []}}
        } = p,
        _m
      ) do
    {:ok, %{p | options: %{opts | library: Enum.sort(lib), candidates: Enum.sort(cands)}}}
  end

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_search_library, %{}}},
        _m
      ),
      do: {:error, :batched_private_choices}

  def determinize_prompt(
        _state,
        %Prompt{
          continuation:
            {__MODULE__, :handle_choose_objects, %{pending_plans: [], chosen_picks: []}}
        } = p,
        _m
      ),
      do: {:ok, p}

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_choose_objects, %{}}},
        _m
      ),
      do: {:error, :batched_private_choices}

  def determinize_prompt(
        _state,
        %Prompt{
          continuation:
            {__MODULE__, :handle_order_library_cards, %{pending_plans: [], ordered_entries: []}}
        } = p,
        _m
      ),
      do: {:ok, p}

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_order_library_cards, %{}}},
        _m
      ),
      do: {:error, :batched_private_choices}

  def determinize_prompt(
        _state,
        %Prompt{
          continuation: {__MODULE__, fun, %{rest_choosers: [], pile_acc: %{pending_moves: []}}}
        } = p,
        _m
      )
      when fun in [:handle_separate_piles, :handle_choose_pile_opponent],
      do: {:ok, p}

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, fun, %{}}},
        _m
      )
      when fun in [:handle_separate_piles, :handle_choose_pile_opponent],
      do: {:error, :batched_private_choices}

  def determinize_prompt(
        _state,
        %Prompt{
          continuation:
            {__MODULE__, :handle_choose_pile,
             %{rest_choosers: [], pile_acc: %{pending_moves: []}, face_down: fd} = ctx}
        } = p,
        m
      )
      when is_list(fd) do
    updated_ctx = %{ctx | face_down: Enum.map(fd, &Map.get(m, &1, &1))}
    {:ok, %{p | continuation: {__MODULE__, :handle_choose_pile, updated_ctx}}}
  end

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_choose_pile, %{}}},
        _m
      ),
      do: {:error, :batched_private_choices}

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_reveal_discard_choice, %{}}} = p,
        _m
      ),
      do: {:ok, p}

  def determinize_prompt(_state, _prompt, _moves), do: {:error, :incompatible_checkpoint}

  defp live_player?(state, pid) do
    Player.live?(state.players, pid)
  end
end
