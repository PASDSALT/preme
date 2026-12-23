defmodule Preme.Turn do
  @moduledoc """
  Coordinator for turn structure (CR 500–514), the priority loop (CR 117),
  opening-hand actions (CR 103.6, CR 103.8a), and immediate turn termination
  (CR 725.1).

  ## Opening-hand entry and turn progression

    * `begin_game/1` and `begin_opening_hand_actions/2` prompt every live
      player in APNAP order for CR 103.6 opening-hand battlefield actions, set
      the CR 103.8a two-player Turn 1 draw skip on `%Preme.GameState.TurnSchedule{}`,
      and start Turn 1 via `start_turn/4`.
    * `start_turn/4` applies turn/phase/step transitions alongside untap
      phasing (`Preme.Phasing.untap_events/2`), untaps eligible permanents
      simultaneously through the pausable pipeline (CR 502.3, CR 616.1),
      expires one-shot untap-prevention effects, and enters `:upkeep` without
      granting priority in `:untap` (CR 502.4).
    * `advance_step/2` empties all players' mana pools (CR 500.5) and advances
      through `:beginning` (`:untap`, `:upkeep`, `:draw`), `:precombat_main`,
      `:combat` (`:beginning_of_combat`, `:declare_attackers`,
      `:declare_blockers`, `:combat_damage` with CR 510.4 first-strike/regular
      split, `:end_of_combat`), `:postcombat_main`, and `:ending` (`:end_step`,
      `:cleanup`).
    * Phase boundaries drain LIFO extra phases anchored on
      `state.turn_schedule.extra_phases_after` while preserving normal turn
      progression in `pending_phase_queue` (CR 500.8). Cleanup steps repeat
      when `extra_cleanup?` is set (CR 514.3a), and end-of-turn transitions
      prune dead object-locked continuous effects and unreferenced last-known
      information before starting the next player's turn.

  ## Priority loop and timing

    * `pass_priority/2` records priority passes, checks SBAs and triggers before
      passing priority to the next player (CR 117.3d, CR 117.5), and resolves
      the top of `:stack` (`Preme.Stack.resolve_top/2`) or advances the step
      once all active players have passed (CR 117.4).
    * `grant_priority_with_sba/3` and `grant_priority_preserving_passes/3` run
      the `Preme.SBA` fixed point before awarding priority; used by
      `Preme.Engine`, `Preme.Stack`, `Preme.Combat`, and `Preme.SpecialActions`.
    * `sorcery_timing_check/2` delegates CR 307.1 / CR 305.1 sorcery-speed
      precondition checks to `Preme.Turn.Timing`.

  ## Ending the turn and prompt integration

    * `end_turn_now/2` implements CR 725.1 immediate turn termination by
      discarding prior waiting triggers, exiling all stack objects without
      countering, checking SBAs without flushing triggers, emptying mana pools,
      clearing combat and scheduled extra phases, and entering `:cleanup`.
    * Exports serialized prompt continuations (`handle_opening_hand/4`,
      `handle_cleanup_discard/4`), pipeline/SBA callbacks (`after_*`),
      multiplayer departure hooks (`handle_player_departed/5`,
      `handle_other_player_departed/5`), and checkpoint determinization
      (`determinize_prompt/3`) for `Preme.Engine`, `Preme.EventPipeline`,
      `Preme.SBA`, and `Preme.Determinize`.
  """

  alias Preme.Characteristics
  alias Preme.Combat
  alias Preme.CombatState
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.GameState.TurnSchedule
  alias Preme.Prompt
  alias Preme.RuleEffects
  alias Preme.SBA
  alias Preme.Stack
  alias Preme.Zones

  # --- Opening-hand actions (CR 103.6, CR 103.8a) ---

  @doc """
  Starts Turn 1 from a `:pregame` state by running CR 103.6 opening-hand
  actions in APNAP order and entering the starting player's first turn
  (applying the CR 103.8a draw-step skip in two-player games).

  Returns `{:error, :prompt_pending}` if a prompt is already active,
  `{:error, :not_in_pregame}` if `state.status` is not `:pregame`, or the
  result of `begin_opening_hand_actions/2`.
  """
  @spec begin_game(GameState.t()) :: term()
  def begin_game(%GameState{status: :pregame, pending_prompt: %Prompt{}}),
    do: {:error, :prompt_pending}

  def begin_game(%GameState{status: :pregame} = state) do
    begin_opening_hand_actions(state, [])
  end

  def begin_game(%GameState{}), do: {:error, :not_in_pregame}

  @doc """
  Runs CR 103.6 opening-hand actions in APNAP order starting with the starting
  player, then starts Turn 1 (CR 103.8), preserving `prior_events`.

  Called directly by `Preme.GameStart` after mulligans complete and by
  `begin_game/1`. Returns `{:error, :no_active_players}` if no active players
  remain, or `{:awaiting_input, player_id, prompt, state, events}` for the
  first live player's opening-hand prompt.
  """
  @spec begin_opening_hand_actions(GameState.t(), [Events.event()]) :: term()
  def begin_opening_hand_actions(%GameState{status: :pregame} = state, prior_events) do
    case GameState.active_players(state) do
      [] ->
        {:error, :no_active_players}

      _ ->
        order = GameState.apnap_order(state, include_lost?: false)
        process_opening_hand_players(state, order, prior_events)
    end
  end

  # Prompt continuation for `:opening_hand` (CR 103.6): validates chosen candidate
  # card IDs, moves them to `:battlefield` via the pausable pipeline, and advances
  # to the remaining players.
  @doc false
  def handle_opening_hand(
        %GameState{} = state,
        %Prompt{player_id: pid, options: %{candidates: candidates}},
        chosen_ids,
        %{remaining_players: rest_players}
      )
      when is_list(chosen_ids) do
    cand_set = MapSet.new(candidates)

    valid? =
      not List.improper?(chosen_ids) and
        length(Enum.uniq(chosen_ids)) == length(chosen_ids) and
        Enum.all?(chosen_ids, &MapSet.member?(cand_set, &1))

    if valid? do
      cleared = %{state | pending_prompt: nil}

      move_events =
        Enum.map(chosen_ids, fn oid ->
          %Events.MoveZone{
            object_id: oid,
            to: :battlefield,
            controller_id: pid,
            reason: :opening_hand,
            position: :bottom
          }
        end)

      if move_events == [] do
        process_opening_hand_players(cleared, rest_players, [])
      else
        EventPipeline.apply_all_and_continue(
          cleared,
          move_events,
          {__MODULE__, :after_opening_hand_move, %{remaining_players: rest_players}},
          []
        )
      end
    else
      {:error, :invalid_opening_hand_choice}
    end
  end

  def handle_opening_hand(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_opening_hand_choice}

  # Multiplayer departure hook called by `Preme.Engine` when the prompted player
  # leaves during `:opening_hand` or `:cleanup_discard` (CR 800.4h).
  @doc false
  def handle_player_departed(
        %GameState{} = state,
        %Prompt{},
        :handle_opening_hand,
        %{remaining_players: rest},
        events
      ) do
    process_opening_hand_players(state, rest, events)
  end

  def handle_player_departed(
        %GameState{} = state,
        %Prompt{},
        :handle_cleanup_discard,
        _ctx,
        events
      ) do
    finish_cleanup(state, events)
  end

  def handle_player_departed(_state, _prompt, _fun, _ctx, _events), do: :fallback

  # Multiplayer departure hook called by `Preme.Engine` when another player
  # leaves while a turn prompt is active; prunes departed seats from remaining
  # opening-hand turns and leaves `:cleanup_discard` prompts unchanged.
  @doc false
  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{} = prompt,
        :handle_opening_hand,
        {departed_pid, %{remaining_players: rest} = ctx},
        events
      ) do
    live_rest =
      Enum.filter(rest, fn pid ->
        pid != departed_pid and Preme.Player.live?(state.players, pid)
      end)

    updated_ctx = %{ctx | remaining_players: live_rest}
    updated_prompt = %{prompt | continuation: {__MODULE__, :handle_opening_hand, updated_ctx}}

    {:awaiting_input, updated_prompt.player_id, updated_prompt,
     %{state | priority_player_id: nil, pending_prompt: updated_prompt}, events}
  end

  def handle_other_player_departed(%GameState{} = state, %Prompt{} = prompt, _fun, _info, events) do
    {:awaiting_input, prompt.player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  # Pipeline continuation invoked after opening-hand battlefield moves resolve;
  # resumes prompting any remaining players in APNAP order.
  @doc false
  def after_opening_hand_move(%GameState{status: :finished} = state, _ctx, events) do
    {:ok, state, events}
  end

  def after_opening_hand_move(%GameState{} = state, %{remaining_players: rest_players}, events) do
    process_opening_hand_players(state, rest_players, events)
  end

  defp process_opening_hand_players(%GameState{status: :finished} = state, _players, events) do
    {:ok, state, events}
  end

  defp process_opening_hand_players(state, [], events) do
    starting_pid =
      case Map.get(state.players, state.active_player_id) do
        %Preme.Player{lost?: false} -> state.active_player_id
        _ -> GameState.next_player(state, state.active_player_id)
      end

    skip_draw? = length(state.turn_order) == 2

    next_state = %{
      state
      | status: :in_progress,
        turn_schedule: %{state.turn_schedule | skip_first_draw?: skip_draw?},
        passed_priority: MapSet.new(),
        priority_player_id: nil
    }

    start_turn(next_state, 1, starting_pid, events)
  end

  defp process_opening_hand_players(state, [pid | rest], events) do
    if Preme.Player.lost?(state.players, pid) do
      process_opening_hand_players(state, rest, events)
    else
      # Prompt every live player even when `candidates` is empty so opponents
      # cannot infer whether a player holds an opening-hand card.
      hand_oids = Zones.ids(state, {:hand, pid})
      candidates = opening_hand_candidates(state, hand_oids)
      player = Map.fetch!(state.players, pid)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: pid,
        kind: :opening_hand,
        message:
          "#{player.name}: Choose any opening-hand cards to begin the game on the battlefield.",
        options: %{
          candidates: candidates,
          hand: hand_oids
        },
        continuation: {__MODULE__, :handle_opening_hand, %{remaining_players: rest}},
        allow_mana_abilities?: false,
        visibility: :public
      }

      {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
       events}
    end
  end

  defp opening_hand_candidates(state, hand_oids) do
    Enum.filter(hand_oids, &opening_hand_battlefield_card?(state, &1))
  end

  defp opening_hand_battlefield_card?(state, oid) do
    case Characteristics.get(state, oid) do
      {:ok, %{abilities: abilities}} ->
        Enum.any?(abilities, fn
          %{kind: :opening_hand, action: :begin_on_battlefield} -> true
          _ -> false
        end)

      _ ->
        false
    end
  end

  # --- Priority loop and timing (CR 117, CR 307.1) ---

  @doc """
  Checks whether `player_id` currently satisfies sorcery-speed timing
  preconditions (CR 307.1, CR 305.1): active player, main phase, empty stack.

  Delegates to `Preme.Turn.Timing.sorcery_timing_check/2`. Returns `:ok` or an
  error tuple naming the unmet precondition.
  """
  @spec sorcery_timing_check(GameState.t(), term()) :: :ok | {:error, atom()}
  defdelegate sorcery_timing_check(state, player_id), to: Preme.Turn.Timing

  @doc """
  Passes priority for `player_id` (CR 117.3d, CR 117.4).

  Returns `{:error, :not_priority_player}` if `player_id` does not currently
  hold priority. When all active players have passed in succession, clears
  `passed_priority` and either resolves the top object on `:stack`
  (`Preme.Stack.resolve_top/2`) or transitions to the next step/phase
  (`advance_step/2`). Otherwise runs SBAs and flushes pending triggers
  (CR 117.5) before granting priority to the next player in turn order,
  clearing `passed_priority` if any SBA or event occurred.
  """
  @spec pass_priority(GameState.t(), term()) :: term()
  def pass_priority(%GameState{priority_player_id: pid}, player_id)
      when pid != player_id do
    {:error, :not_priority_player}
  end

  def pass_priority(%GameState{} = state, player_id) do
    passed = MapSet.put(state.passed_priority, player_id)
    active = GameState.active_players(state)
    all_passed? = Enum.all?(active, &MapSet.member?(passed, &1))

    if all_passed? do
      cleared = %{state | passed_priority: MapSet.new(), priority_player_id: nil}

      if Zones.count(cleared, :stack) > 0 do
        Stack.resolve_top(cleared, [])
      else
        advance_step(cleared, [])
      end
    else
      # CR 117.3d / CR 117.5: Perform SBAs and flush pending triggers before the next
      # player receives priority.
      next_pid = GameState.next_player(state, player_id)

      SBA.check_and_continue(
        %{state | passed_priority: passed, priority_player_id: nil},
        [],
        {__MODULE__, :after_pass_priority_sba, %{player_id: next_pid, passed: passed}}
      )
    end
  end

  # SBA continuation for `pass_priority/2`: hands priority to the next live
  # player and resets `passed_priority` if any SBA or event occurred.
  @doc false
  def after_pass_priority_sba(%GameState{status: :finished} = state, _ctx, events, _any_sba?) do
    {:ok, state, events}
  end

  def after_pass_priority_sba(
        %GameState{} = state,
        %{player_id: pid, passed: passed},
        events,
        any_sba?
      ) do
    target_pid = live_or_next_player(state, pid)
    next_passed = if any_sba? or events != [], do: MapSet.new(), else: passed
    next_state = %{state | priority_player_id: target_pid, passed_priority: next_passed}
    {:ok, next_state, events}
  end

  @doc """
  Runs the SBA and trigger-flushing fixed point (CR 117.5) and grants priority
  to `player_id` (falling back to the next live player in turn order if
  `player_id` has left the game), clearing `passed_priority`.

  Preserves `prior_events` and may return `{:ok, state, events}` or
  `{:awaiting_input, player_id, prompt, state, events}` if SBAs, replacements,
  or trigger stacking require a player choice.
  """
  @spec grant_priority_with_sba(GameState.t(), term(), [Events.event()]) :: term()
  def grant_priority_with_sba(%GameState{} = state, player_id, prior_events \\ []) do
    SBA.check_and_continue(
      state,
      prior_events,
      {__MODULE__, :after_priority_sba, %{player_id: player_id}}
    )
  end

  # SBA continuation for `grant_priority_with_sba/3`.
  @doc false
  def after_priority_sba(%GameState{status: :finished} = state, _ctx, events, _any_sba?) do
    {:ok, state, events}
  end

  def after_priority_sba(%GameState{} = state, %{player_id: pid}, events, _any_sba?) do
    target_pid = live_or_next_player(state, pid)
    next_state = %{state | priority_player_id: target_pid, passed_priority: MapSet.new()}
    {:ok, next_state, events}
  end

  @doc """
  Runs the SBA and trigger-flushing fixed point (CR 117.5) and grants priority
  to `player_id` (or the next live player in turn order), preserving
  `state.passed_priority` unless SBAs fire or new events are emitted beyond
  `prior_events` (CR 117.3d, CR 117.4, CR 800.4a).

  Used after multiplayer departures when priority passes without resetting the
  pass round; deletes the new priority holder from `passed_priority` if
  priority wraps around to a player who had already passed.
  """
  @spec grant_priority_preserving_passes(GameState.t(), term(), [Events.event()]) :: term()
  def grant_priority_preserving_passes(%GameState{} = state, player_id, prior_events \\ []) do
    SBA.check_and_continue(
      state,
      prior_events,
      {__MODULE__, :after_preserved_priority_sba,
       %{player_id: player_id, prior_count: length(prior_events)}}
    )
  end

  # SBA continuation for `grant_priority_preserving_passes/3`.
  @doc false
  def after_preserved_priority_sba(%GameState{status: :finished} = state, _ctx, events, _any_sba?) do
    {:ok, state, events}
  end

  def after_preserved_priority_sba(
        %GameState{} = state,
        %{player_id: pid, prior_count: prior_count},
        events,
        any_sba?
      ) do
    target_pid = live_or_next_player(state, pid)

    next_passed =
      if any_sba? or length(events) > prior_count do
        MapSet.new()
      else
        MapSet.delete(state.passed_priority, target_pid)
      end

    next_state = %{state | priority_player_id: target_pid, passed_priority: next_passed}
    {:ok, next_state, events}
  end

  defp live_or_next_player(state, pid) do
    case Map.fetch(state.players, pid) do
      {:ok, %{lost?: false}} -> pid
      _ -> GameState.next_player(state, pid)
    end
  end

  # --- Turn, phase, and step progression (CR 500–513) ---

  @doc """
  Starts turn `turn_number` for `active_pid`, running the untap step (CR 502)
  and advancing directly into `:upkeep`, preserving `prior_events`.

  Executes untap phasing (`Preme.Phasing.untap_events/2`, CR 502.1), untaps all
  eligible tapped permanents controlled by `active_pid` simultaneously through
  the pausable pipeline (CR 502.3, CR 614.7, CR 616.1), expires one-shot
  untap-prevention effects (CR 611.2a), and enters `:upkeep` without granting
  priority during `:untap` (CR 502.4).
  """
  @spec start_turn(GameState.t(), pos_integer(), term(), [Events.event()]) :: term()
  def start_turn(%GameState{} = state, turn_number, active_pid, prior_events) do
    {state, start_events} =
      EventPipeline.apply_all(state, [
        %Events.TurnStarted{turn_number: turn_number, active_player_id: active_pid},
        %Events.PhaseChanged{phase: :beginning},
        %Events.StepChanged{phase: :beginning, step: :untap}
        | Preme.Phasing.untap_events(state, active_pid)
      ])

    # CR 502.3 / CR 614.7: Active player untaps all permanents they effectively control
    # simultaneously, excluding permanents with "doesn't untap during its controller's untap step"
    # so no UntapPermanent event occurs (and stun counters are not consumed).
    rules = Characteristics.rule_effects(state)
    active_bf_objs = Characteristics.battlefield_for(state, active_pid)
    active_controlled_oids = MapSet.new(active_bf_objs, & &1.object_id)

    untap_events =
      active_bf_objs
      |> Enum.filter(&(&1.tapped? and RuleEffects.can_untap_in_untap_step?(rules, &1.object_id)))
      |> Enum.map(&%Events.UntapPermanent{object_id: &1.object_id, player_id: active_pid})

    # CR 616.1: untapping may be replaced (CR 122.1d stun counters), so the batch goes
    # through the pausable pipeline.
    EventPipeline.apply_all_and_continue(
      state,
      untap_events,
      {__MODULE__, :after_untap, %{active_controlled_oids: active_controlled_oids}},
      prior_events ++ start_events
    )
  end

  # Pipeline continuation invoked after untap-step untapping finishes; expires
  # one-shot untap-prevention effects and advances directly to `:upkeep`.
  @doc false
  def after_untap(%GameState{status: :finished} = state, _ctx, events), do: {:ok, state, events}

  def after_untap(%GameState{} = state, ctx, events) do
    # CR 502.3 / CR 611.2a: Expire one-shot "doesn't untap during next untap step" effects
    # whose untap step just occurred before entering upkeep.
    {state, exp_events} =
      EventPipeline.apply_all(state, [
        %Events.ExpireContinuousEffects{
          duration: {:until_next_untap_step, state.active_player_id},
          controlled_oids: Map.get(ctx, :active_controlled_oids, MapSet.new())
        }
      ])

    # CR 502.4: No player receives priority during untap; advance directly to upkeep.
    enter_step(state, :beginning, :upkeep, events ++ exp_events)
  end

  @doc """
  Exits the current step or phase, empties all players' mana pools (CR 500.5),
  and transitions to the next step, phase, or turn while preserving
  `prior_events`.

  Handles Turn 1 draw skipping (CR 103.8a), empty-combat skipping (CR 508.8),
  second combat damage steps (CR 510.4), combat cleanup (CR 511.3), repeating
  cleanup steps (CR 514.3a), and LIFO extra phases anchored via
  `state.turn_schedule` (CR 500.8).
  """
  @spec advance_step(GameState.t(), [Events.event()]) :: term()
  def advance_step(%GameState{} = state, prior_events) do
    # CR 500.5: Unspent mana empties from all players' mana pools as each step/phase ends.
    empty_events = Enum.map(state.turn_order, &%Events.EmptyManaPool{player_id: &1})
    {state, emptied} = EventPipeline.apply_all(state, empty_events)
    events = prior_events ++ emptied

    advance_from_step(state.phase, state.step, state, events)
  end

  defp advance_from_step(:beginning, :untap, state, events),
    do: enter_step(state, :beginning, :upkeep, events)

  defp advance_from_step(:beginning, :upkeep, state, events) do
    if state.turn_schedule.skip_first_draw? do
      # CR 103.8a / CR 500.8: Starting player skips first draw step in a 2-player game,
      # leaving the beginning phase via leave_phase/4 so any extra phases anchored after
      # :beginning still occur.
      next_schedule = %{state.turn_schedule | skip_first_draw?: false}

      leave_phase(
        %{state | turn_schedule: next_schedule},
        :beginning,
        :precombat_main,
        events
      )
    else
      enter_step(state, :beginning, :draw, events)
    end
  end

  defp advance_from_step(:beginning, :draw, state, events),
    do: leave_phase(state, :beginning, :precombat_main, events)

  defp advance_from_step(:precombat_main, nil, state, events),
    do: leave_phase(state, :precombat_main, :combat, events)

  defp advance_from_step(:combat, :beginning_of_combat, state, events),
    do: enter_step(state, :combat, :declare_attackers, events)

  defp advance_from_step(:combat, :declare_attackers, state, events) do
    if CombatState.any_attacker_declared?(state.combat) do
      enter_step(state, :combat, :declare_blockers, events)
    else
      # CR 508.8: No attackers declared or put onto battlefield attacking ->
      # skip declare blockers and combat damage.
      enter_step(state, :combat, :end_of_combat, events)
    end
  end

  defp advance_from_step(:combat, :declare_blockers, state, events),
    do: enter_step(state, :combat, :combat_damage, events)

  defp advance_from_step(:combat, :combat_damage, state, events) do
    if match?(%CombatState{damage_step: :first_strike}, state.combat) do
      # CR 510.4: After first-strike combat damage step, enter the regular combat damage step.
      next_combat = %{state.combat | damage_step: :regular}
      enter_step(%{state | combat: next_combat}, :combat, :combat_damage, events)
    else
      enter_step(state, :combat, :end_of_combat, events)
    end
  end

  defp advance_from_step(:combat, :end_of_combat, state, events) do
    # CR 511.3: Creatures are removed from combat as end of combat ends.
    leave_phase(%{state | combat: nil}, :combat, :postcombat_main, events)
  end

  defp advance_from_step(:postcombat_main, nil, state, events),
    do: leave_phase(state, :postcombat_main, :ending, events)

  defp advance_from_step(:ending, :end_step, state, events),
    do: enter_step(state, :ending, :cleanup, events)

  defp advance_from_step(:ending, :cleanup, state, events) do
    if state.turn_schedule.extra_cleanup? do
      # CR 514.3a: Run another cleanup step.
      next_schedule = %{state.turn_schedule | extra_cleanup?: false}
      enter_step(%{state | turn_schedule: next_schedule}, :ending, :cleanup, events)
    else
      leave_phase(state, :ending, :next_turn, events)
    end
  end

  # CR 500.8: At any phase boundary, drain LIFO extra phases anchored after `cur_phase`,
  # preserving the normal next phase (or remaining queued phases) to resume afterward.
  defp leave_phase(%GameState{turn_schedule: schedule} = state, cur_phase, normal_next, events) do
    extras = Map.get(schedule.extra_phases_after, cur_phase, [])
    next_extras = Map.delete(schedule.extra_phases_after, cur_phase)

    base_queue =
      case schedule.pending_phase_queue do
        [] -> [normal_next]
        existing -> existing
      end

    [next_phase | rest_queue] = extras ++ base_queue

    next_schedule = %{
      schedule
      | extra_phases_after: next_extras,
        pending_phase_queue: rest_queue
    }

    next_state = %{state | turn_schedule: next_schedule}

    case next_phase do
      :next_turn ->
        # End of turn: prune dead floating effects and unreferenced LKI, then begin next turn.
        # CR 103.8a: Defensively ensure skip_first_draw? never leaks past turn 1.
        pruned =
          %{next_state | turn_schedule: %{next_schedule | skip_first_draw?: false}}
          |> prune_dead_continuous_effects()
          |> GameState.prune_lki()

        next_pid = GameState.next_player(pruned, pruned.active_player_id)
        start_turn(pruned, pruned.turn_number + 1, next_pid, events)

      phase ->
        force_change? = extras != [] or phase == cur_phase

        enter_step(
          next_state,
          phase,
          first_step_of_phase(phase),
          events,
          force_phase_change?: force_change?
        )
    end
  end

  defp first_step_of_phase(:beginning), do: :upkeep
  defp first_step_of_phase(:precombat_main), do: nil
  defp first_step_of_phase(:combat), do: :beginning_of_combat
  defp first_step_of_phase(:postcombat_main), do: nil
  defp first_step_of_phase(:ending), do: :end_step

  defp enter_step(%GameState{} = state, phase, step, prior_events, opts \\ []) do
    # Reset CR 733.4 mandatory-loop tracking across step/phase boundaries.
    state = %{state | mandatory_loop_tracker: nil}
    force_phase? = Keyword.get(opts, :force_phase_change?, false)

    phase_ev =
      if force_phase? or state.phase != phase do
        [%Events.PhaseChanged{phase: phase}]
      else
        []
      end

    step_ev = [%Events.StepChanged{phase: phase, step: step}]
    {state, trans_events} = EventPipeline.apply_all(state, phase_ev ++ step_ev)
    events = prior_events ++ trans_events

    run_step_entry(phase, step, state, events)
  end

  defp run_step_entry(:beginning, :draw, state, events) do
    # CR 504.1 / CR 800.4j / CR 616.1: Active player draws a card as a turn-based action
    # unless they have already left the game (turn continues without them).
    if Preme.Player.live?(state.players, state.active_player_id) do
      EventPipeline.apply_all_and_continue(
        state,
        [%Events.DrawCard{player_id: state.active_player_id}],
        {__MODULE__, :after_draw_step_draw, %{}},
        events
      )
    else
      after_draw_step_draw(state, %{}, events)
    end
  end

  defp run_step_entry(:combat, :beginning_of_combat, state, events) do
    state = %{state | combat: CombatState.new()}
    grant_priority_with_sba(state, state.active_player_id, events)
  end

  defp run_step_entry(:combat, :declare_attackers, state, events),
    do: Combat.enter_declare_attackers(state, events)

  defp run_step_entry(:combat, :declare_blockers, state, events),
    do: Combat.enter_declare_blockers(state, events)

  defp run_step_entry(:combat, :combat_damage, state, events),
    do: Combat.enter_combat_damage(state, events)

  defp run_step_entry(:ending, :cleanup, state, events),
    do: enter_cleanup(state, events)

  defp run_step_entry(_phase, _step, state, events),
    do: grant_priority_with_sba(state, state.active_player_id, events)

  # Pipeline continuation after the draw-step turn-based draw (CR 504.1);
  # grants priority to the active player.
  @doc false
  def after_draw_step_draw(%GameState{status: :finished} = state, _ctx, events),
    do: {:ok, state, events}

  def after_draw_step_draw(%GameState{} = state, _ctx, events),
    do: grant_priority_with_sba(state, state.active_player_id, events)

  # --- Immediate turn termination (CR 725.1) ---

  @doc """
  Ends the current turn immediately (CR 725.1a–f), preserving `prior_events`.

  Discards waiting triggers queued prior to termination, exiles every object on
  `:stack` without countering, runs SBAs without granting priority or flushing
  newly queued triggers (leaving any triggers raised during termination for the
  cleanup step per CR 725.2), empties mana pools, clears combat and scheduled
  extra phases, and enters a fresh `:cleanup` step.
  """
  @spec end_turn_now(GameState.t(), [Events.event()]) :: term()
  def end_turn_now(%GameState{} = state, prior_events \\ []) do
    # CR 725.1a: Cease any waiting triggers queued prior to ending the turn.
    cleared = %{state | pending_triggers: [], mandatory_loop_tracker: nil}

    # CR 725.1b: Exile every object on the stack (including the resolving spell/ability).
    stack_exiles =
      cleared
      |> Zones.ids(:stack)
      |> Enum.map(fn oid ->
        %Events.MoveZone{
          object_id: oid,
          to: :exile,
          reason: :end_turn,
          position: :top
        }
      end)

    EventPipeline.apply_all_and_continue(
      cleared,
      stack_exiles,
      {__MODULE__, :after_end_turn_exile, %{}},
      prior_events
    )
  end

  # Pipeline continuation for `end_turn_now/2` after stack objects are exiled;
  # checks SBAs without flushing triggers (CR 725.1c).
  @doc false
  def after_end_turn_exile(%GameState{status: :finished} = state, _ctx, events),
    do: {:ok, state, events}

  def after_end_turn_exile(%GameState{} = state, _ctx, events) do
    # CR 725.1c: Check SBAs (ceasing exiled copies/abilities); no player gets priority
    # and no triggered abilities are put onto the stack (any newly triggered wait for cleanup).
    SBA.check_and_continue(
      state,
      events,
      {__MODULE__, :after_end_turn_sba, %{}},
      flush_triggers?: false
    )
  end

  # SBA continuation for `end_turn_now/2`: empties mana pools, clears combat and
  # scheduled extra phases, and jumps directly into `:cleanup` (CR 725.1d–e).
  @doc false
  def after_end_turn_sba(%GameState{status: :finished} = state, _ctx, events, _any_sba?),
    do: {:ok, state, events}

  def after_end_turn_sba(%GameState{} = state, _ctx, events, _any_sba?) do
    # CR 725.1d: Clear combat, remaining extra phases/queue, extra_cleanup?, and mana pools,
    # then jump directly to a fresh cleanup step (skipping end step, CR 725.1e).
    empty_req = Enum.map(state.turn_order, &%Events.EmptyManaPool{player_id: &1})
    {state, empty_events} = EventPipeline.apply_all(state, empty_req)

    cleared = %{
      state
      | combat: nil,
        turn_schedule: %TurnSchedule{},
        priority_player_id: nil,
        passed_priority: MapSet.new(),
        mandatory_loop_tracker: nil
    }

    enter_step(cleared, :ending, :cleanup, events ++ empty_events,
      force_phase_change?: cleared.phase != :ending
    )
  end

  # --- Cleanup step (CR 514) ---

  defp enter_cleanup(%GameState{active_player_id: active_pid} = state, prior_events) do
    active_player = Map.fetch!(state.players, active_pid)
    hand_ids = Zones.ids(state, {:hand, active_pid})
    hand_count = length(hand_ids)
    rules = Characteristics.rule_effects(state)

    cond do
      active_player.lost? ->
        finish_cleanup(state, prior_events)

      RuleEffects.no_max_hand_size?(rules, active_pid) ->
        finish_cleanup(state, prior_events)

      is_integer(active_player.max_hand_size) and hand_count > active_player.max_hand_size ->
        discard_count = hand_count - active_player.max_hand_size
        {prompt_id, state} = GameState.allocate_prompt_id(state)

        prompt = %Prompt{
          id: prompt_id,
          player_id: active_pid,
          kind: :cleanup_discard,
          message: "#{active_player.name}: Discard #{discard_count} card(s) to hand size.",
          options: %{count: discard_count, hand: hand_ids},
          continuation: {__MODULE__, :handle_cleanup_discard, %{count: discard_count}}
        }

        {:awaiting_input, active_pid, prompt,
         %{state | priority_player_id: nil, pending_prompt: prompt}, prior_events}

      true ->
        finish_cleanup(state, prior_events)
    end
  end

  # Prompt continuation for `:cleanup_discard` (CR 514.1): validates the chosen
  # hand cards and applies simultaneous cleanup discards through the pipeline.
  @doc false
  def handle_cleanup_discard(
        %GameState{active_player_id: active_pid} = state,
        _prompt,
        answer,
        %{count: required_count}
      )
      when is_list(answer) do
    if List.improper?(answer) do
      {:error, :invalid_cleanup_discard}
    else
      validate_and_apply_cleanup_discard(state, active_pid, answer, required_count)
    end
  end

  def handle_cleanup_discard(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_cleanup_discard}
  end

  defp validate_and_apply_cleanup_discard(state, active_pid, answer, required_count) do
    hand_set = MapSet.new(Zones.ids(state, {:hand, active_pid}))
    uniq_answer = Enum.uniq(answer)

    cond do
      length(answer) != required_count ->
        {:error, {:invalid_discard_count, length(answer), required_count}}

      length(uniq_answer) != required_count ->
        {:error, :duplicate_discard_object}

      not Enum.all?(uniq_answer, &MapSet.member?(hand_set, &1)) ->
        {:error, :discard_object_not_in_hand}

      true ->
        discard_events =
          Enum.map(uniq_answer, fn oid ->
            %Events.DiscardCard{player_id: active_pid, object_id: oid, reason: :cleanup}
          end)

        state = %{state | pending_prompt: nil}

        # CR 616.1: a discarded card's move may face a replacement choice.
        EventPipeline.apply_all_and_continue(
          state,
          discard_events,
          {__MODULE__, :after_cleanup_discard, %{}}
        )
    end
  end

  # Pipeline continuation after cleanup discards finish; proceeds to CR 514.2
  # damage removal and effect expiration.
  @doc false
  def after_cleanup_discard(%GameState{status: :finished} = state, _ctx, events),
    do: {:ok, state, events}

  def after_cleanup_discard(%GameState{} = state, _ctx, events), do: finish_cleanup(state, events)

  defp finish_cleanup(%GameState{} = state, prior_events) do
    # CR 514.2: Remove all damage marked on permanents simultaneously with
    # "until end of turn" continuous effect expiration before cleanup SBAs.
    {state, clear_events} =
      EventPipeline.apply_all(state, [
        %Events.ClearDamage{},
        %Events.ExpireContinuousEffects{duration: :until_end_of_turn}
      ])

    SBA.check_and_continue(
      state,
      prior_events ++ clear_events,
      {__MODULE__, :after_cleanup_sba, %{}}
    )
  end

  # Drop object-locked continuous effects whose targets have all left the game
  # (retaining any that still reference a phased-out permanent, CR 702.26d).
  defp prune_dead_continuous_effects(%GameState{continuous_effects: []} = state), do: state

  defp prune_dead_continuous_effects(
         %GameState{continuous_effects: effects, objects: objs} = state
       ) do
    kept =
      Enum.filter(effects, fn
        %{affected_object_ids: %MapSet{} = oids} ->
          Enum.any?(oids, &(Map.has_key?(objs, &1) or Map.has_key?(state.phased_out, &1)))

        _ ->
          true
      end)

    %{state | continuous_effects: kept}
  end

  # SBA continuation for cleanup (CR 514.3, CR 514.3a): grants priority and
  # schedules an extra cleanup step if any SBA, trigger, or stack object occurred.
  @doc false
  def after_cleanup_sba(%GameState{status: :finished} = state, _ctx, events, _any_sba?) do
    {:ok, state, events}
  end

  def after_cleanup_sba(%GameState{} = state, _ctx, events, any_sba?) do
    if any_sba? or state.pending_triggers != [] or Zones.ids(state, :stack) != [] do
      # CR 514.3a: Active player gets priority and another cleanup step follows.
      next_state = %{
        state
        | turn_schedule: %{state.turn_schedule | extra_cleanup?: true},
          priority_player_id: live_or_next_player(state, state.active_player_id),
          passed_priority: MapSet.new()
      }

      {:ok, next_state, events}
    else
      # CR 514.3: Normally no player receives priority in cleanup; end turn.
      advance_step(state, events)
    end
  end

  # --- Determinization hook ---

  @prompt_handlers [:handle_cleanup_discard, :handle_opening_hand]

  # Checkpoint determinization hook called by `Preme.Determinize`. Both prompts
  # reference only the prompted viewer's own visible hand, which determinization
  # does not permute, so they pass through unchanged.
  @doc false
  @spec determinize_prompt(GameState.t(), Prompt.t(), map()) ::
          {:ok, Prompt.t()} | {:error, :incompatible_checkpoint}
  def determinize_prompt(_state, %Prompt{continuation: {__MODULE__, fun, %{}}} = p, _m)
      when fun in @prompt_handlers,
      do: {:ok, p}

  def determinize_prompt(_state, _prompt, _moves), do: {:error, :incompatible_checkpoint}
end
