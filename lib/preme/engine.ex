defmodule Preme.Engine do
  @moduledoc """
  Single pure entry point for the PREME rules engine.

  Every state transition flows through `new_game/1`, `begin_game/1`, or
  `handle_action/4`, returning a `t:result/0` tuple:

    * `{:ok, new_state, events}` — transition completed.
    * `{:awaiting_input, player_id, prompt, new_state, events}` — transition
      paused for a decision from `player_id`; resume by passing
      `{:respond, answer}` or `{:respond, prompt.id, answer}` to
      `handle_action/4`.
    * `{:error, reason}` — illegal action or invalid input; caller keeps the
      unmodified prior `state`.

  ## Entry points

    * `new_game/1` and `begin_game/1` — run the standard CR 103 pregame flow
      (starting-player choice, shuffles, mulligans) and enter Turn 1.
    * `from_setup/1` — construct a starting `%Preme.GameState{}` directly from
      a structured setup specification for scenario drivers and tests.
    * `handle_action/4` — advance the game on a player action, prompt response,
      cancellable rollback (`:cancel` / `{:cancel, [keep: ...]}`, CR 734.1), or
      concession (`:concede`, CR 104.3a, accepted at any time regardless of
      priority or pending prompts).
    * `legal_actions/2` and `legal_actions_with_stats/2` — pure queries listing
      every legal action available to a player.
    * `quiescent?/1` — rollout stopping predicate outside combat with an empty
      stack and no pending prompt.

  ## Hidden information

  Events returned by `new_game/1`, `begin_game/1`, and `handle_action/4` are
  omniscient (unredacted). Drivers must project state with
  `Preme.Projection.for_player/2` and filter events with
  `Preme.Projection.filter_events/4` before presenting them to players or
  spectators.
  """

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.CombatState
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameStart
  alias Preme.GameState
  alias Preme.LegalActions
  alias Preme.Player
  alias Preme.Prompt
  alias Preme.Prompt.Announcement
  alias Preme.Prompt.PaymentResume
  alias Preme.RuleEffects
  alias Preme.SBA
  alias Preme.SpecialActions
  alias Preme.Stack
  alias Preme.Turn
  alias Preme.TurnHistory
  alias Preme.Zones

  @doc """
  Returns `true` when `state` is `:in_progress`, outside the `:combat` phase,
  with an empty stack and no `pending_prompt`.

  Intended as a rollout stopping condition where no combat or mid-action choice
  is in flight. Returns `false` for `:pregame` or `:finished` games, during
  `:combat`, while any object is on the stack, or while a prompt is pending.
  """
  @spec quiescent?(GameState.t()) :: boolean()
  def quiescent?(%GameState{status: :in_progress, pending_prompt: nil, phase: phase} = s),
    do: phase != :combat and Zones.ids(s, :stack) == []

  def quiescent?(%GameState{}), do: false

  @typedoc """
  Player action accepted by `handle_action/4`:

    * `:pass_priority` — pass priority (CR 117.3d).
    * `:concede` — concede immediately at any time (CR 104.3a, CR 800.4a).
    * `{:play_land, object_id}` / `{:play_land, object_id, opts}` — play a land
      as a special action (CR 305.1); `opts` accepts `:face` (`1 | 2` for modal
      double-faced cards) and `:with` (play-permission source object ID).
    * `{:cast_spell, object_id}` / `{:cast_spell, object_id, opts}` — cast a
      spell (CR 601.2); see `t:cast_action_opts/0`.
    * `{:activate_ability, object_id, ability_id}` — activate a non-mana
      activated ability (CR 602.2).
    * `{:activate_mana_ability, object_id, ability_id}` — activate a mana
      ability (CR 605.3a), permitted with priority or during prompts with
      `allow_mana_abilities?: true`.
    * `{:special_action, object_id, action_kind}` /
      `{:special_action, object_id, action_kind, opts}` — perform a non-land
      special action (CR 116.2).
    * `{:respond, answer}` / `{:respond, prompt_id, answer}` — answer the
      pending prompt; cancellable prompts also accept `:cancel` or
      `{:cancel, [keep: :all | [integer()]]}` for CR 734.1 rollback.
  """
  @type action ::
          :pass_priority
          | :concede
          | {:play_land, GameObject.object_id()}
          | {:play_land, GameObject.object_id(), map()}
          | {:cast_spell, GameObject.object_id()}
          | {:cast_spell, GameObject.object_id(), map()}
          | {:activate_ability, GameObject.object_id(), term()}
          | {:activate_mana_ability, GameObject.object_id(), term()}
          | {:special_action, GameObject.object_id(), SpecialActions.action_kind()}
          | {:special_action, GameObject.object_id(), SpecialActions.action_kind(), map()}
          | {:respond, term()}
          | {:respond, pos_integer(), term()}

  @typedoc """
  Options map qualifying a `{:cast_spell, object_id, opts}` action:

    * `:using` (required) — casting method (`:normal`, alternative/permission
      methods, or face-down methods such as `:morph`, `:megamorph`,
      `:disguise`).
    * `:face` — face index to cast (`1` or `2`; split, adventure, and modal
      double-faced cards).
    * `:extra` — optional extra costs requested up front (such as `[:buyback]`).
    * `:with` — object ID of the play-permission or flash-granting source.
    * `:as` — card type slot consumed when a permission restricts casting by
      type (`:artifact`, `:battle`, `:creature`, `:enchantment`, or
      `:planeswalker`).
    * `:targets_provided?` — when `true`, causes spells with no legal target
      specifications to return `{:error, :unexpected_targets}`.
  """
  @type cast_action_opts :: %{
          required(:using) =>
            :normal
            | :flashback
            | :retrace
            | :jump_start
            | :without_paying
            | :alternative
            | :bestow
            | :madness
            | :dash
            | :foretell
            | :plot
            | :morph
            | :megamorph
            | :disguise,
          optional(:face) => 1 | 2,
          optional(:extra) => [atom()],
          optional(:with) => GameObject.object_id(),
          optional(:as) => :artifact | :battle | :creature | :enchantment | :planeswalker,
          optional(:targets_provided?) => boolean()
        }

  @typedoc """
  Legal-action descriptor returned by `legal_actions/2` and
  `legal_actions_with_stats/2`.

  Mirrors `t:action/0` except that an open prompt is reported as
  `{:respond_prompt, prompt_id, prompt_kind}` (answered via `{:respond, answer}`
  or `{:respond, prompt_id, answer}`), and `:cast_spell` / `:special_action`
  entries always carry their options map.
  """
  @type legal_action ::
          :pass_priority
          | :concede
          | {:play_land, GameObject.object_id()}
          | {:play_land, GameObject.object_id(),
             %{optional(:with) => GameObject.object_id(), optional(:face) => 1 | 2}}
          | {:cast_spell, GameObject.object_id(), cast_action_opts()}
          | {:activate_ability, GameObject.object_id(), term()}
          | {:activate_mana_ability, GameObject.object_id(), term()}
          | {:special_action, GameObject.object_id(), SpecialActions.action_kind(), map()}
          | {:respond_prompt, pos_integer(), Prompt.kind()}

  @typedoc """
  Standard return value of engine state transitions (`new_game/1`,
  `begin_game/1`, `handle_action/4`).
  """
  @type result ::
          {:ok, GameState.t(), [Events.event()]}
          | {:awaiting_input, Player.id(), Prompt.t(), GameState.t(), [Events.event()]}
          | {:error, term()}

  @typedoc """
  Input map accepted by `new_game/1`:

    * `:turn_order` (required) — list of at least two unique player IDs.
    * `:decks` (required) — map from each player ID to a list of playable
      `%Preme.CardDefinition{}` structs.
    * `:seed` (required) — deterministic PRNG seed (`t:Preme.GameState.seed/0`).
    * `:chooser` — optional player ID choosing who goes first (CR 103.1); when
      omitted or `nil`, chosen uniformly at random.
    * `:player_names` — optional map of display names per player ID.
    * `:predefined_tokens` — optional map of token key atoms to
      `%Preme.CardDefinition{}` structs.
  """
  @type new_game_spec :: %{
          required(:turn_order) => [Player.id()],
          required(:decks) => %{required(Player.id()) => [CardDefinition.t()]},
          required(:seed) => GameState.seed(),
          optional(:chooser) => Player.id() | nil,
          optional(:player_names) => %{optional(Player.id()) => String.t()},
          optional(:predefined_tokens) => %{optional(atom()) => CardDefinition.t()}
        }

  @step_to_phase %{
    pregame: {:pregame, :pregame},
    upkeep: {:beginning, :upkeep},
    draw: {:beginning, :draw},
    precombat_main: {:precombat_main, nil},
    beginning_of_combat: {:combat, :beginning_of_combat},
    declare_attackers: {:combat, :declare_attackers},
    declare_blockers: {:combat, :declare_blockers},
    combat_damage: {:combat, :combat_damage},
    end_of_combat: {:combat, :end_of_combat},
    postcombat_main: {:postcombat_main, nil},
    end_step: {:ending, :end_step}
  }

  @doc """
  Pure query listing every legal action `player_id` can take in `state`
  (CR 104.3a, CR 305.1, CR 601.2, CR 602.2, CR 605.3a).

  Includes unresolved possibilities when bounded search cannot decide
  completability; use `legal_actions_with_stats/2` to inspect those actions.
  While a prompt is pending for `player_id`, the list holds
  `{:respond_prompt, prompt.id, prompt.kind}`, activatable mana abilities when
  `prompt.allow_mana_abilities?` is `true`, and `:concede`.
  """
  @spec legal_actions(GameState.t(), Player.id()) :: [legal_action()]
  def legal_actions(%GameState{} = state, player_id) do
    LegalActions.for_player(state, player_id)
  end

  @doc """
  Same legal-action list as `legal_actions/2`, paired with search statistics
  (`t:Preme.LegalActions.stats/0`: `payment_attempts`, `unsure_count`, and
  `unsure_actions`).
  """
  @spec legal_actions_with_stats(GameState.t(), Player.id()) ::
          {[legal_action()], LegalActions.stats()}
  defdelegate legal_actions_with_stats(state, player_id),
    to: LegalActions,
    as: :for_player_with_stats

  @doc """
  Starts a new game from each player's deck, turn order, seed, and optional
  CR 103.1 chooser, returning `{:awaiting_input, chooser_id, prompt, state, []}`
  paused at `:choose_starting_player` (CR 103.1–103.6, CR 103.8a/c).

  Every card must satisfy `Preme.Deck.Pool.playable_card?/1`: constructed deck
  legality is validated separately by `Preme.Deck`, while `new_game/1` requires
  only cards the engine can compile and play.

  Returned events are omniscient (unredacted); drivers must filter them through
  `Preme.Projection.filter_events/4` rather than exposing raw events directly.
  """
  @spec new_game(new_game_spec()) :: result()
  def new_game(spec), do: GameStart.start(spec)

  @doc """
  Starts Turn 1 from a `:pregame` state (CR 103), delegating to
  `Preme.Turn.begin_game/1`.

  Returned events are omniscient (unredacted) and must be filtered through
  `Preme.Projection.filter_events/4` before presenting them to players or
  spectators.
  """
  @spec begin_game(GameState.t()) :: result()
  def begin_game(%GameState{} = state), do: Turn.begin_game(state)

  @doc """
  Pure rules transition for `player_id` taking `action` on `state`.

  `:concede` and `{:respond, ...}` are accepted during both `:pregame` and
  `:in_progress` games; all other actions require `status: :in_progress`
  (`{:error, :game_not_in_progress}`), and non-mana priority actions fail with
  `{:error, :prompt_pending}` while a prompt is open. On cancellable prompts,
  answering `:cancel` or `{:cancel, [keep: :all | [integer()]]}` performs a
  CR 734.1 rollback while optionally retaining specified mana activations.

  Returns `{:error, :game_finished}`, `{:error, {:unknown_player, player_id}}`,
  `{:error, :player_lost}`, or an action-specific `{:error, reason}` when the
  action is illegal; the caller keeps the unmodified prior `state`.

  Returned events are omniscient (unredacted—for example, `%Events.MoveZone{}`
  and `%Events.DrawCard{}` carry full card characteristics, `entity_id`, and
  exact library order). Drivers must filter returned events with
  `Preme.Projection.filter_events/4` before forwarding them to players or
  spectators.

  ## Options

    * `:valid_card_names` — `MapSet.t(String.t())` of legal Oracle card names
      (CR 201.4a), or
    * `:card_store` — `%Preme.CardStore{}` whose `:valid_card_names` is used.

  Required when answering a `:choose_card_name` replacement prompt; omitting
  both returns `{:error, :missing_valid_card_names}` rather than silently
  narrowing CR 201.4a validation to cards present in `state`.
  """
  @spec handle_action(GameState.t(), Player.id(), action(), keyword()) :: result()
  def handle_action(state, player_id, action, opts \\ [])

  def handle_action(%GameState{status: :finished}, _player_id, _action, _opts) do
    {:error, :game_finished}
  end

  def handle_action(%GameState{} = state, player_id, action, opts) when is_list(opts) do
    with {:ok, player} <- GameState.fetch_player(state, player_id),
         :ok <- ensure_player_in_game(player) do
      # CR 733.5 / CR 734.1: Keep `state.mandatory_loop_tracker` intact while entering
      # `dispatch_action` so CR 734.1 full rollbacks preserve the exact pre-action state;
      # clear a carried-over tracker only after a non-pass, non-cancelled action succeeds.
      state
      |> dispatch_action(player_id, action, opts)
      |> Preme.Prompt.StackContext.carry_serial(
        Preme.Prompt.StackContext.next_activation_id(state.pending_prompt) - 1
      )
      |> maybe_clear_loop_tracker(state.mandatory_loop_tracker, action)
    end
  end

  defp maybe_clear_loop_tracker(result, _prev_tracker, :pass_priority), do: result

  defp maybe_clear_loop_tracker({:ok, out_state, events}, prev_tracker, action) do
    {:ok, clear_if_carried_over(out_state, prev_tracker, action, events), events}
  end

  defp maybe_clear_loop_tracker(
         {:awaiting_input, pid, pr, out_state, events},
         prev_tracker,
         action
       ) do
    {:awaiting_input, pid, pr, clear_if_carried_over(out_state, prev_tracker, action, events),
     events}
  end

  defp maybe_clear_loop_tracker(other, _prev_tracker, _action), do: other

  defp clear_if_carried_over(out_state, prev_tracker, action, events) do
    cancelled? =
      match?({:respond, :cancel}, action) or
        match?({:respond, _, :cancel}, action) or
        Events.cancelled?(events)

    if not cancelled? and not is_nil(prev_tracker) and
         out_state.mandatory_loop_tracker == prev_tracker do
      %{out_state | mandatory_loop_tracker: nil}
    else
      out_state
    end
  end

  defp dispatch_action(state, player_id, :concede, _opts) do
    # CR 104.3a / CR 800.4a / CR 610.3: A player may concede at any time, regardless of
    # priority or prompts. Route through the pausable pipeline so any CR 610.3 exile-link
    # returns (and their ETB choices) run cleanly before resuming continuations.
    # Capture any surviving player's prompt or priority so an intermediate CR 610.3
    # replacement pause (which overwrites `pending_prompt` and clears `priority_player_id`)
    # restores and refreshes it once the exile returns finish.
    had_priority? = state.priority_player_id == player_id

    departed_prompt =
      case state.pending_prompt do
        %Prompt{player_id: ^player_id} = prompt -> prompt
        _ -> nil
      end

    surviving_prompt =
      case state.pending_prompt do
        %Prompt{player_id: other} = prompt when other != player_id -> prompt
        _ -> nil
      end

    surviving_priority_player_id =
      case state.priority_player_id do
        other when not is_nil(other) and other != player_id -> other
        _ -> nil
      end

    k_ctx = %{
      player_id: player_id,
      had_priority?: had_priority?,
      departed_prompt: departed_prompt,
      before_prompt: if(surviving_prompt, do: state),
      surviving_priority_player_id: surviving_priority_player_id
    }

    EventPipeline.apply_all_and_continue(
      state,
      [%Events.PlayerConceded{player_id: player_id}],
      {__MODULE__, :after_concede_event, k_ctx}
    )
  end

  defp dispatch_action(state, player_id, {:respond, answer}, opts) do
    respond_to_prompt(state, player_id, nil, answer, opts)
  end

  defp dispatch_action(state, player_id, {:respond, prompt_id, answer}, opts) do
    respond_to_prompt(state, player_id, prompt_id, answer, opts)
  end

  defp dispatch_action(state, player_id, action, _opts) do
    dispatch_action(state, player_id, action)
  end

  defp dispatch_action(%GameState{status: status}, _player_id, _action)
       when status != :in_progress do
    {:error, :game_not_in_progress}
  end

  defp dispatch_action(state, player_id, {:activate_mana_ability, object_id, ability_id}) do
    Stack.activate_mana_ability(state, player_id, object_id, ability_id)
  end

  defp dispatch_action(state, player_id, {:activate_ability, object_id, ability_id}) do
    Stack.activate_ability(state, player_id, object_id, ability_id)
  end

  defp dispatch_action(%GameState{pending_prompt: %Prompt{}}, _player_id, _action) do
    {:error, :prompt_pending}
  end

  defp dispatch_action(state, player_id, :pass_priority) do
    Turn.pass_priority(state, player_id)
  end

  defp dispatch_action(state, player_id, {:play_land, object_id}) do
    play_land(state, player_id, object_id, %{})
  end

  defp dispatch_action(state, player_id, {:play_land, object_id, opts}) when is_map(opts) do
    play_land(state, player_id, object_id, opts)
  end

  defp dispatch_action(state, player_id, {:cast_spell, object_id}) do
    Stack.cast_spell(state, player_id, object_id)
  end

  defp dispatch_action(state, player_id, {:cast_spell, object_id, opts}) when is_map(opts) do
    Stack.cast_spell(state, player_id, object_id, opts)
  end

  defp dispatch_action(state, player_id, {:special_action, object_id, action}) do
    SpecialActions.perform(state, player_id, object_id, action, %{})
  end

  defp dispatch_action(state, player_id, {:special_action, object_id, action, opts})
       when is_map(opts) do
    SpecialActions.perform(state, player_id, object_id, action, opts)
  end

  defp dispatch_action(_state, _player_id, action) do
    {:error, {:unknown_action, action}}
  end

  # Continuation invoked by `Preme.EventPipeline` after `%Events.PlayerConceded{}`
  # and any CR 610.3 exile-return pauses finish.
  @doc false
  @spec after_concede_event(GameState.t(), map(), [Events.event()]) :: result()
  def after_concede_event(%GameState{} = state, %{} = k_ctx, concede_events) do
    {state, all_events} = SBA.check_game_end(state, concede_events)
    finish_concede(state, k_ctx, all_events)
  end

  # CR 800.4a / CR 800.4f–h / CR 117.5: In a multiplayer game that continues after a
  # concession, prune `suspended_prompts` for the departed player, resume any prompt
  # continuation owned by the departed player (advancing opening hands, multi-player
  # continuations, resolving spells/abilities, cleanup, or legend-rule groups), restore
  # and refresh any surviving prompt/priority displaced by a CR 610.3 exile-return pause,
  # and only fall back to `Turn.grant_priority_with_sba` when no continuation remains.
  defp finish_concede(%GameState{status: :finished} = state, _k_ctx, events),
    do: {:ok, state, events}

  defp finish_concede(
         state,
         %{
           player_id: player_id,
           had_priority?: had_priority?,
           departed_prompt: departed_prompt
         } = k_ctx,
         events
       ) do
    state = %{
      state
      | passed_priority: MapSet.delete(state.passed_priority, player_id),
        suspended_prompts: prune_suspended_prompts(state.suspended_prompts, state.players)
    }

    surviving_prompt = surviving_prompt(state, k_ctx)
    surviving_prio = state.priority_player_id || Map.get(k_ctx, :surviving_priority_player_id)

    cond do
      not is_nil(departed_prompt) ->
        cleared = %{state | pending_prompt: nil, priority_player_id: nil}
        resume_departed_prompt(cleared, departed_prompt, player_id, events)

      had_priority? ->
        next_pid = GameState.next_player(state, player_id)

        Turn.grant_priority_preserving_passes(
          %{state | priority_player_id: nil},
          next_pid,
          events
        )

      not is_nil(surviving_prompt) ->
        restore_or_resume_surviving_prompt(state, surviving_prompt, k_ctx, events)

      not is_nil(surviving_prio) ->
        Turn.grant_priority_preserving_passes(
          %{state | priority_player_id: nil},
          surviving_prio,
          events
        )

      state.suspended_prompts != [] ->
        resume_next_suspended_prompt(state, player_id, events)

      true ->
        {:ok, state, events}
    end
  end

  defp surviving_prompt(state, k_ctx) do
    before = Map.get(k_ctx, :before_prompt)
    state.pending_prompt || (before && before.pending_prompt) || Map.get(k_ctx, :surviving_prompt)
  end

  defp restore_or_resume_surviving_prompt(
         state,
         %Prompt{player_id: owner_id} = prompt,
         k_ctx,
         events
       ) do
    if Player.live?(state.players, owner_id) do
      before = Map.get(k_ctx, :before_prompt)
      prompt = PaymentResume.after_departure(state, prompt, before)
      restored = %{state | pending_prompt: prompt, priority_player_id: nil}

      if Announcement.announcement?(prompt) do
        Announcement.refresh(restored, prompt, before, events)
      else
        maybe_refresh_surviving_prompt(restored, prompt, k_ctx.player_id, events)
      end
    else
      cleared = %{state | pending_prompt: nil, priority_player_id: nil}
      resume_departed_prompt(cleared, prompt, owner_id, events)
    end
  end

  defp prune_suspended_prompts(frames, players) when is_list(frames) do
    Enum.flat_map(frames, fn
      %Preme.ContinuationFrame{owner_ids: []} = frame ->
        [frame]

      %Preme.ContinuationFrame{owner_ids: owners} = frame ->
        case Enum.filter(owners, &Player.live?(players, &1)) do
          [] -> []
          remaining -> [%{frame | owner_ids: remaining}]
        end

      other ->
        [other]
    end)
  end

  defp maybe_refresh_surviving_prompt(
         state,
         %Prompt{continuation: {mod, fun, ctx}} = prompt,
         departed_pid,
         events
       ) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :handle_other_player_departed, 5) do
      mod.handle_other_player_departed(state, prompt, fun, {departed_pid, ctx}, events)
    else
      {:awaiting_input, prompt.player_id, prompt,
       %{state | priority_player_id: nil, pending_prompt: prompt}, events}
    end
  end

  defp maybe_refresh_surviving_prompt(state, %Prompt{} = prompt, _departed_pid, events) do
    {:awaiting_input, prompt.player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  defp resume_departed_prompt(state, prompt, player_id, events) do
    case Prompt.owner_departed(state, prompt, events) do
      :fallback ->
        resume_next_suspended_prompt(state, player_id, events)

      {:fallback, next_state, next_events} ->
        resume_next_suspended_prompt(next_state, player_id, next_events)

      other ->
        other
    end
  end

  defp resume_next_suspended_prompt(
         %GameState{suspended_prompts: [%Preme.ContinuationFrame{mfa: {m, f, c}} | rest]} = state,
         _player_id,
         events
       ) do
    apply(m, f, [%{state | suspended_prompts: rest}, c, events])
  end

  defp resume_next_suspended_prompt(%GameState{status: :in_progress} = state, player_id, events) do
    next_pid = GameState.next_player(state, player_id)
    Turn.grant_priority_with_sba(state, next_pid, events)
  end

  defp resume_next_suspended_prompt(state, _player_id, events), do: {:ok, state, events}

  defp respond_to_prompt(%GameState{pending_prompt: nil}, _player_id, _prompt_id, _answer, _opts) do
    {:error, :no_pending_prompt}
  end

  defp respond_to_prompt(
         %GameState{pending_prompt: %Prompt{player_id: expected}},
         player_id,
         _prompt_id,
         _answer,
         _opts
       )
       when expected != player_id do
    {:error, :wrong_prompt_player}
  end

  defp respond_to_prompt(
         %GameState{pending_prompt: %Prompt{id: expected_id}},
         _player_id,
         prompt_id,
         _answer,
         _opts
       )
       when not is_nil(prompt_id) and prompt_id != expected_id do
    {:error, :prompt_id_mismatch}
  end

  defp respond_to_prompt(
         %GameState{pending_prompt: %Prompt{continuation: {mod, fun, ctx}} = prompt} = state,
         _player_id,
         _prompt_id,
         answer,
         opts
       ) do
    call_ctx =
      if prompt.kind == :choose_card_name and mod == EventPipeline and
           fun == :handle_replacement_choice do
        valid_names = CardStore.valid_names_from_options(opts)
        if valid_names, do: Map.put(ctx, :valid_card_names, valid_names), else: ctx
      else
        ctx
      end

    {answer, call_ctx} = normalize_cancel(prompt, answer, call_ctx)
    apply(mod, fun, [state, prompt, answer, call_ctx])
  end

  defp normalize_cancel(prompt, {:cancel, [keep: keep]} = answer, ctx) do
    if Prompt.cancellable?(prompt) and valid_keep?(keep) do
      {:cancel, with_keep(ctx, keep)}
    else
      {answer, ctx}
    end
  end

  defp normalize_cancel(_, answer, ctx), do: {answer, ctx}

  defp valid_keep?(:all), do: true

  defp valid_keep?(ids) when is_list(ids),
    do: not List.improper?(ids) and Enum.all?(ids, &is_integer/1)

  defp valid_keep?(_), do: false

  # Cost-object prompts wrap the action context that owns the rollback log.
  defp with_keep(%{cast_ctx: cast} = ctx, keep),
    do: %{ctx | cast_ctx: Map.put(cast, :keep_mana, keep)}

  defp with_keep(%{pay_ctx: pay} = ctx, keep),
    do: %{ctx | pay_ctx: Map.put(pay, :keep_mana, keep)}

  defp with_keep(ctx, keep), do: Map.put(ctx, :keep_mana, keep)

  # CR 305.1–305.2: Playing a land is a special action that does not use the stack.
  defp play_land(%GameState{priority_player_id: pid}, player_id, _oid, _opts)
       when pid != player_id do
    {:error, :not_priority_player}
  end

  defp play_land(%GameState{} = state, player_id, object_id, opts) do
    player = Map.fetch!(state.players, player_id)

    with :ok <- Turn.sorcery_timing_check(state, player_id),
         {:ok, obj} <- GameState.fetch_object(state, object_id),
         {:ok, face} <- validate_land_face(obj, Map.get(opts, :face, 1)),
         %{chars: chars_map, rules: rules} = Characteristics.snapshot(state),
         :ok <- ensure_land_play_available(player, rules),
         chars = land_face_characteristics(obj, Map.fetch!(chars_map, object_id), face),
         :ok <- ensure_is_land(chars) do
      case resolve_land_play_permission(state, rules, player_id, obj, chars, face, opts) do
        {:ok, perm_use} ->
          commit_play_land(state, player_id, object_id, perm_use, face)

        {:choose, perms} ->
          prompt_choose_play_permission(state, player_id, obj, chars, perms, face)

        {:error, _} = err ->
          err
      end
    end
  end

  defp validate_land_face(_obj, [1, 2]), do: {:error, :fuse_not_supported}
  defp validate_land_face(_obj, 1), do: {:ok, 1}

  defp validate_land_face(%GameObject{base: %CardDefinition{layout: "modal_dfc"}}, 2),
    do: {:ok, 2}

  defp validate_land_face(_obj, face), do: {:error, {:invalid_face, face}}

  defp land_face_characteristics(_obj, chars, 1), do: chars

  defp land_face_characteristics(
         %GameObject{base: %CardDefinition{layout: "modal_dfc"} = base},
         chars,
         2
       ) do
    {face_card, _} = CardDefinition.effective_base(base, :battlefield, 2)

    %{
      chars
      | name: face_card.name,
        names: [face_card.name],
        mana_cost: face_card.mana_cost,
        mana_value: face_card.mana_value,
        supertypes: face_card.supertypes,
        types: face_card.types,
        subtypes: face_card.subtypes,
        colors: face_card.colors,
        abilities: face_card.abilities
    }
  end

  defp commit_play_land(state, player_id, object_id, perm_use, active_face) do
    prior_frozen_tops = state.frozen_library_tops

    frozen_state =
      if map_size(prior_frozen_tops) > 0 do
        state
      else
        tops = Map.new(state.turn_order, fn pid -> {pid, Zones.top(state, {:library, pid})} end)
        %{state | frozen_library_tops: tops}
      end

    # CR 305.1 / CR 401.5 / CR 614.12a / CR 712.9: the land may have an "as enters" choice
    # and for Modal DFCs enters with `active_face` (1 or 2) face up.
    EventPipeline.apply_all_and_continue(
      frozen_state,
      [
        %Events.PlayLand{
          player_id: player_id,
          object_id: object_id,
          permission_use: perm_use,
          active_face: active_face
        }
      ],
      {__MODULE__, :after_play_land,
       %{player_id: player_id, prior_frozen_tops: prior_frozen_tops}}
    )
  end

  # Announcement-refresh hook called by `Preme.Prompt.Announcement.refresh/4` to rebuild
  # `:choose_play_permission` prompts after another player departs.
  @doc false
  @spec rebuild_announcement(GameState.t(), Prompt.t(), atom(), map()) :: result()
  def rebuild_announcement(state, prompt, :handle_choose_play_permission, ctx) do
    pid = prompt.player_id

    %{chars: chars_map, rules: rules} = Characteristics.snapshot(state)

    with {:ok, obj} <- GameState.fetch_object(state, ctx.object_id),
         :ok <- ensure_land_play_available(state.players[pid], rules),
         chars = land_face_characteristics(obj, chars_map[ctx.object_id], ctx.active_face),
         [_ | _] = perms <- eligible_land_play_permissions(state, rules, pid, obj, chars) do
      {:awaiting_input, _, fresh, _, _} =
        prompt_choose_play_permission(state, pid, obj, chars, perms, ctx.active_face)

      updated = %{
        fresh
        | continuation: {__MODULE__, :handle_choose_play_permission, %{ctx | permissions: perms}}
      }

      {:awaiting_input, pid, updated, state, []}
    end
  end

  defp prompt_choose_play_permission(state, player_id, obj, chars, perms, active_face) do
    player = Map.fetch!(state.players, player_id)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    entries =
      Enum.with_index(perms, fn perm, idx ->
        %{
          id: idx,
          source_object_id: perm.source_object_id,
          source_entity_id: perm.source_entity_id,
          source_name: perm.source_name,
          per_permanent_type_per_turn?: Map.get(perm, :per_permanent_type_per_turn?, false)
        }
      end)

    prompt = %Prompt{
      id: prompt_id,
      player_id: player_id,
      kind: :choose_play_permission,
      message: "#{player.name}: Choose which permission to use to play #{chars.name}.",
      allow_mana_abilities?: false,
      options: %{
        card_object_id: obj.object_id,
        source_entity_id: obj.entity_id,
        card_name: chars.name,
        permissions: entries
      },
      continuation:
        {__MODULE__, :handle_choose_play_permission,
         %{
           pre_action_state: state,
           player_id: player_id,
           object_id: obj.object_id,
           entity_id: obj.entity_id,
           permissions: perms,
           active_face: active_face
         }}
    }

    {:awaiting_input, player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, []}
  end

  # Queried by `Preme.Prompt.cancellable?/1` to advertise CR 734.1 rollback support.
  @doc false
  @spec cancellable_continuation?(atom(), map()) :: boolean()
  def cancellable_continuation?(:handle_choose_play_permission, %{pre_action_state: %GameState{}}),
      do: true

  def cancellable_continuation?(_fun, _ctx), do: false

  # Continuation for `:choose_play_permission` when multiple per-type-per-turn
  # permissions allow playing the same land.
  @doc false
  @spec handle_choose_play_permission(GameState.t(), Prompt.t(), term(), map()) :: result()
  def handle_choose_play_permission(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{pre_action_state: pre_state, entity_id: eid}
      ) do
    cancel_ev = %Events.ActionCancelled{
      player_id: player_id,
      reason: :cancelled,
      entity_id: eid,
      action: {:play_permission, eid},
      reversed_mana_abilities: []
    }

    # CR 117.5: what a departure left behind is checked before the player gets priority again.
    if GameState.departure_since?(state, pre_state) do
      live = %{state | pending_prompt: nil, priority_player_id: nil}
      Turn.grant_priority_with_sba(live, player_id, [cancel_ev])
    else
      {:ok, pre_state, [cancel_ev]}
    end
  end

  def handle_choose_play_permission(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        answer,
        %{object_id: object_id, permissions: perms} = ctx
      ) do
    chosen =
      case answer do
        idx when is_integer(idx) and idx >= 0 and idx < length(perms) ->
          Enum.at(perms, idx)

        {:with, src_oid} when is_integer(src_oid) ->
          Enum.find(perms, &(&1.source_object_id == src_oid))

        _ ->
          nil
      end

    case chosen do
      nil ->
        {:error, :invalid_play_permission}

      perm ->
        perm_use =
          if Map.get(perm, :per_permanent_type_per_turn?, false) do
            {perm.source_object_id, :land}
          else
            nil
          end

        active_face = Map.get(ctx, :active_face, 1)

        commit_play_land(
          %{state | pending_prompt: nil},
          player_id,
          object_id,
          perm_use,
          active_face
        )
    end
  end

  # Continuation invoked by `Preme.EventPipeline` after `%Events.PlayLand{}` finishes,
  # restoring `frozen_library_tops` and granting priority with SBAs.
  @doc false
  @spec after_play_land(GameState.t(), map(), [Events.event()]) :: result()
  def after_play_land(state, %{player_id: player_id} = ctx, events) do
    state = %{state | frozen_library_tops: Map.get(ctx, :prior_frozen_tops, %{})}
    Turn.grant_priority_with_sba(state, player_id, events)
  end

  defp ensure_player_in_game(%Player{lost?: true}), do: {:error, :player_lost}
  defp ensure_player_in_game(%Player{lost?: false}), do: :ok

  defp ensure_land_play_available(
         %Player{id: pid, lands_played_this_turn: played, max_lands_per_turn: max},
         rules
       ) do
    total_allowed = max + RuleEffects.extra_land_plays(rules, pid)
    if played < total_allowed, do: :ok, else: {:error, :land_play_limit_reached}
  end

  defp resolve_land_play_permission(
         _state,
         _rules,
         player_id,
         %GameObject{zone: {:hand, pid}},
         _chars,
         _face,
         opts
       )
       when pid == player_id do
    if is_nil(Map.get(opts, :with)) do
      {:ok, nil}
    else
      {:error, :invalid_play_permission_source}
    end
  end

  # CR 716.3d: Playing a Land // Adventure card's main face from exile while on an adventure.
  defp resolve_land_play_permission(
         state,
         rules,
         player_id,
         %GameObject{zone: :exile, meta: %{on_adventure_for: adv_pid}} = obj,
         chars,
         1,
         opts
       )
       when adv_pid == player_id do
    if is_nil(Map.get(opts, :with)) do
      {:ok, nil}
    else
      eligible = eligible_land_play_permissions(state, rules, player_id, obj, chars)
      pick_land_play_permission(eligible, Map.get(opts, :with))
    end
  end

  defp resolve_land_play_permission(state, rules, player_id, obj, chars, _face, opts) do
    eligible = eligible_land_play_permissions(state, rules, player_id, obj, chars)
    pick_land_play_permission(eligible, Map.get(opts, :with))
  end

  defp eligible_land_play_permissions(state, rules, player_id, obj, chars) do
    rules
    |> RuleEffects.matching_play_permissions(state, player_id, obj, chars)
    |> Enum.filter(&land_play_permission_available?(&1, state.turn_history))
  end

  defp land_play_permission_available?(perm, turn_history) do
    Map.get(perm, :allow_lands?, false) and
      (not Map.get(perm, :per_permanent_type_per_turn?, false) or
         not TurnHistory.permission_type_used?(turn_history, perm.source_object_id, :land))
  end

  defp pick_land_play_permission([], _with_oid), do: {:error, :card_not_in_hand}

  defp pick_land_play_permission(eligible, with_oid) when not is_nil(with_oid) do
    case Enum.filter(eligible, &(&1.source_object_id == with_oid)) do
      [] -> {:error, :invalid_play_permission_source}
      [chosen | _] -> {:ok, land_permission_use(chosen)}
    end
  end

  defp pick_land_play_permission([only], nil), do: {:ok, land_permission_use(only)}

  defp pick_land_play_permission(eligible, nil) do
    if Enum.all?(eligible, &(not Map.get(&1, :per_permanent_type_per_turn?, false))) do
      {:ok, nil}
    else
      {:choose, eligible}
    end
  end

  defp land_permission_use(perm) do
    if Map.get(perm, :per_permanent_type_per_turn?, false) do
      {perm.source_object_id, :land}
    else
      nil
    end
  end

  # Shared with `Preme.LegalActions` to enumerate candidate land plays from hand,
  # adventure exile, and play-permission zones.
  @doc false
  @spec candidate_land_plays(GameState.t(), Player.id(), Preme.Layers.snapshot()) :: [
          {:play_land, GameObject.object_id()}
          | {:play_land, GameObject.object_id(),
             %{optional(:with) => GameObject.object_id(), optional(:face) => 1 | 2}}
        ]
  def candidate_land_plays(%GameState{} = state, player_id, %{chars: chars_map, rules: rules}) do
    player = Map.fetch!(state.players, player_id)

    with :ok <- Turn.sorcery_timing_check(state, player_id),
         :ok <- ensure_land_play_available(player, rules) do
      hand_lands = hand_land_plays(state, player_id, chars_map)
      adv_lands = adventure_exile_land_plays(state, player_id, chars_map)
      perm_lands = maybe_permission_land_plays(state, player_id, chars_map, rules)
      Enum.uniq(hand_lands ++ adv_lands ++ perm_lands)
    else
      _ -> []
    end
  end

  defp hand_land_plays(state, player_id, chars_map) do
    Enum.flat_map(Zones.ids(state, {:hand, player_id}), fn oid ->
      obj = Map.fetch!(state.objects, oid)
      chars = Map.fetch!(chars_map, oid)
      f1 = if :land in chars.types, do: [{:play_land, oid}], else: []
      f1 ++ modal_dfc_back_land_play(oid, obj, chars)
    end)
  end

  defp modal_dfc_back_land_play(oid, %GameObject{base: %{layout: "modal_dfc"}} = obj, chars) do
    f2_chars = land_face_characteristics(obj, chars, 2)
    if :land in f2_chars.types, do: [{:play_land, oid, %{face: 2}}], else: []
  end

  defp modal_dfc_back_land_play(_oid, _obj, _chars), do: []

  defp adventure_exile_land_plays(state, player_id, chars_map) do
    for oid <- Zones.ids(state, :exile),
        %GameObject{meta: %{on_adventure_for: ^player_id}} <- [Map.fetch!(state.objects, oid)],
        :land in Map.fetch!(chars_map, oid).types do
      {:play_land, oid}
    end
  end

  defp maybe_permission_land_plays(state, player_id, chars_map, rules) do
    if Enum.any?(rules.play_permissions, &Map.get(&1, :allow_lands?, false)) do
      permission_land_plays(state, player_id, chars_map, rules)
    else
      []
    end
  end

  defp permission_land_plays(state, player_id, chars_map, rules) do
    candidate_non_hand_oids(state)
    |> Enum.flat_map(&permission_land_plays_for_oid(state, player_id, chars_map, rules, &1))
  end

  defp permission_land_plays_for_oid(state, player_id, chars_map, rules, oid) do
    obj = Map.fetch!(state.objects, oid)
    chars = Map.fetch!(chars_map, oid)
    faces = if obj.base.layout == "modal_dfc", do: [1, 2], else: [1]

    Enum.flat_map(
      faces,
      &permission_land_plays_for_face(state, player_id, rules, oid, obj, chars, &1)
    )
  end

  defp permission_land_plays_for_face(state, player_id, rules, oid, obj, chars, face) do
    f_chars = land_face_characteristics(obj, chars, face)

    if :land in f_chars.types do
      eligible_land_play_permissions(state, rules, player_id, obj, f_chars)
      |> Enum.map(&land_play_action_for_permission(oid, &1, face))
      |> Enum.uniq()
    else
      []
    end
  end

  defp candidate_non_hand_oids(state) do
    graveyards = Enum.flat_map(state.turn_order, &Zones.ids(state, {:graveyard, &1}))
    lib_tops = Enum.flat_map(state.turn_order, &List.wrap(Zones.top(state, {:library, &1})))
    graveyards ++ Zones.ids(state, :exile) ++ lib_tops
  end

  defp land_play_action_for_permission(oid, %{source_object_id: src_oid}, 1)
       when is_integer(src_oid) do
    {:play_land, oid, %{with: src_oid}}
  end

  defp land_play_action_for_permission(oid, %{source_object_id: src_oid}, 2)
       when is_integer(src_oid) do
    {:play_land, oid, %{with: src_oid, face: 2}}
  end

  defp land_play_action_for_permission(oid, _perm, 2), do: {:play_land, oid, %{face: 2}}
  defp land_play_action_for_permission(oid, _perm, 1), do: {:play_land, oid}

  defp ensure_is_land(%Characteristics{types: types}) do
    if :land in types, do: :ok, else: {:error, :not_a_land}
  end

  # --- Setup constructor (keeps %GameState{} opaque to drivers) ---

  @doc """
  Constructs a starting `%Preme.GameState{}` directly from a structured setup
  specification, returning `{:ok, state, label_to_entity_id}` or
  `{:error, reason}`.

  Intended for scenario drivers and tests so callers never construct
  `%Preme.GameState{}` structs directly.

  ## Setup specification keys

    * `:turn_order` (required) — list of player IDs in seat order.
    * `:players` (required) — map from player ID to per-player configuration:
      `:name`, `:life` (default `20`), `:counters`, `:max_hand_size` (default
      `7`), and optional zone entry lists `:battlefield`, `:hand`, `:library`,
      `:graveyard`, and `:exile`.
    * `:step` — starting step (`:pregame`, `:upkeep`, `:draw`,
      `:precombat_main`, `:beginning_of_combat`, `:declare_attackers`,
      `:declare_blockers`, `:combat_damage`, `:end_of_combat`,
      `:postcombat_main`, or `:end_step`; defaults to `:precombat_main`).
      Non-`:pregame` setups begin on `turn_number: 2` with `upkeeps_begun: 1`
      so permanents without `sick?: true` are not summoning sick.
    * `:active_player_id` — defaults to `hd(turn_order)`.
    * `:seed` — deterministic PRNG seed (defaults to `0`).
    * `:predefined_tokens` — map of token key atoms to
      `%Preme.CardDefinition{}` structs (defaults to `%{}`).

  Each zone entry is a map with `:card_def` (`%Preme.CardDefinition{}`) and
  optional `:kind` (default `:card`), `:label` (recorded in the returned
  `label_to_entity_id` map), `:tapped?`, `:sick?`, `:counters`, and
  `:attached_to_label` (battlefield only; resolved with CR 613.7e topological
  timestamp ordering).

  Returns `{:error, {:unknown_starting_step, step}}`,
  `{:error, {:invalid_setup_attachment, oid, host_label}}`,
  `{:error, :cyclic_setup_attachments}`, or
  `{:error, :attachment_outside_battlefield}` on invalid setup data.
  """
  @spec from_setup(map()) ::
          {:ok, GameState.t(), %{optional(String.t()) => pos_integer()}} | {:error, term()}
  def from_setup(spec) when is_map(spec) do
    turn_order = Map.fetch!(spec, :turn_order)
    step_name = Map.get(spec, :step, :precombat_main)

    case Map.fetch(@step_to_phase, step_name) do
      :error ->
        {:error, {:unknown_starting_step, step_name}}

      {:ok, {phase, step}} ->
        base_state = build_setup_base_state(spec, turn_order, step_name, {phase, step})
        populate_setup_zones(base_state, spec, turn_order)
    end
  end

  defp build_setup_base_state(spec, turn_order, step_name, {phase, step}) do
    active_pid = Map.get(spec, :active_player_id, hd(turn_order))
    seed = Map.get(spec, :seed, 0)
    pregame? = step_name == :pregame

    players =
      Map.new(turn_order, fn pid ->
        pspec = Map.get(spec.players, pid, %{})

        player = %Player{
          id: pid,
          name: Map.get(pspec, :name, to_string(pid)),
          life: Map.get(pspec, :life, 20),
          counters: Map.get(pspec, :counters, %{}),
          max_hand_size: Map.get(pspec, :max_hand_size, 7),
          upkeeps_begun: if(pregame?, do: 0, else: 1)
        }

        {pid, player}
      end)

    %GameState{
      seed: seed,
      rng: GameState.init_rng(seed),
      status: if(pregame?, do: :pregame, else: :in_progress),
      turn_number: if(pregame?, do: 0, else: 2),
      turn_order: turn_order,
      active_player_id: active_pid,
      priority_player_id: if(pregame?, do: nil, else: active_pid),
      phase: phase,
      step: step,
      combat: if(phase == :combat, do: CombatState.new(), else: nil),
      turn_history: %TurnHistory{
        attack_window_closed?:
          phase in [:postcombat_main, :ending] or
            (phase == :combat and step != :beginning_of_combat)
      },
      players: players,
      zones: Zones.init(turn_order),
      predefined_tokens: Map.get(spec, :predefined_tokens, %{})
    }
  end

  defp populate_setup_zones(base_state, spec, turn_order) do
    # Place objects in deterministic order:
    # 1. Battlefield in turn_order list order (timestamps match setup order,
    #    with CR 613.7e adjustment for attachments listed before their host).
    # 2. Other zones per player.
    {state, labels, pending_attachments} =
      Enum.reduce(turn_order, {base_state, %{}, []}, fn pid, acc ->
        entries = get_in(spec, [:players, pid, :battlefield]) || []
        place_zone_entries(acc, pid, :battlefield, entries)
      end)

    with {:ok, state} <-
           resolve_setup_attachments(state, labels, Enum.reverse(pending_attachments)) do
      {state, labels, non_bf_attachments} =
        place_non_battlefield_zones(state, labels, spec, turn_order)

      if non_bf_attachments != [] do
        {:error, :attachment_outside_battlefield}
      else
        {:ok, state, labels}
      end
    end
  end

  defp place_non_battlefield_zones(state, labels, spec, turn_order) do
    Enum.reduce(turn_order, {state, labels, []}, fn pid, acc ->
      acc
      |> place_zone_entries(pid, {:hand, pid}, get_in(spec, [:players, pid, :hand]) || [])
      |> place_zone_entries(pid, {:library, pid}, get_in(spec, [:players, pid, :library]) || [])
      |> place_zone_entries(
        pid,
        {:graveyard, pid},
        get_in(spec, [:players, pid, :graveyard]) || []
      )
      |> place_zone_entries(pid, :exile, get_in(spec, [:players, pid, :exile]) || [])
    end)
  end

  defp place_zone_entries(acc, pid, zone_key, entries) do
    Enum.reduce(entries, acc, &place_zone_entry(&1, &2, pid, zone_key))
  end

  defp place_zone_entry(entry, {state, labels, attachments}, pid, zone_key) do
    %CardDefinition{} = card_def = entry.card_def
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)
    bf? = zone_key == :battlefield

    obj =
      build_setup_object(state, entry, card_def, %{
        oid: oid,
        eid: eid,
        ts: ts,
        pid: pid,
        zone_key: zone_key,
        bf?: bf?
      })

    zones = Map.update!(state.zones, zone_key, &(&1 ++ [oid]))
    objects = Map.put(state.objects, oid, obj)
    next_state = %{state | zones: zones, objects: objects}
    next_labels = put_setup_label(labels, Map.get(entry, :label), eid)

    next_attachments =
      record_setup_attachment(attachments, Map.get(entry, :attached_to_label), oid, bf?)

    {next_state, next_labels, next_attachments}
  end

  defp build_setup_object(state, entry, card_def, info) do
    sick? = Map.get(entry, :sick?, false)
    counters = Map.get(entry, :counters, %{})
    counter_timestamps = Map.new(counters, fn {k, _v} -> {k, info.ts} end)

    %GameObject{
      object_id: info.oid,
      entity_id: info.eid,
      kind: Map.get(entry, :kind, :card),
      definition_id: card_def.oracle_id,
      owner_id: info.pid,
      controller_id: info.pid,
      zone: info.zone_key,
      base: card_def,
      tapped?: if(info.bf?, do: Map.get(entry, :tapped?, false), else: false),
      controlled_since_turn_start: if(info.bf? and not sick?, do: info.pid, else: nil),
      counters: counters,
      counter_timestamps: counter_timestamps,
      timestamp: info.ts,
      entered_turn: if(info.bf? and sick?, do: state.turn_number, else: 0),
      control_acquired_at_upkeep:
        if(info.bf? and sick?,
          do: %{info.pid => Map.fetch!(state.players, info.pid).upkeeps_begun},
          else: %{}
        )
    }
  end

  defp put_setup_label(labels, nil, _eid), do: labels
  defp put_setup_label(labels, label, eid), do: Map.put(labels, label, eid)

  defp record_setup_attachment(attachments, nil, _oid, _bf?), do: attachments

  defp record_setup_attachment(attachments, host_label, oid, true),
    do: [{oid, host_label} | attachments]

  defp record_setup_attachment(attachments, host_label, oid, false),
    do: [{:non_bf_attachment, oid, host_label} | attachments]

  # CR 613.7e: Battlefield permanents receive timestamps in `turn_order` list order,
  # moving an attached permanent's timestamp ONLY when listed before its host
  # (placing it immediately after its host).
  defp resolve_setup_attachments(state, _labels, []), do: {:ok, state}

  defp resolve_setup_attachments(state, labels, attachments) do
    bf_ids = Zones.ids(state, :battlefield)

    eid_to_bf_oid =
      Map.new(bf_ids, fn oid ->
        {Map.fetch!(state.objects, oid).entity_id, oid}
      end)

    resolved =
      Enum.reduce_while(attachments, {:ok, []}, fn
        {:non_bf_attachment, oid, host_label}, _acc ->
          {:halt, {:error, {:attachment_outside_battlefield, oid, host_label}}}

        {oid, host_label}, {:ok, acc} ->
          with {:ok, host_eid} <- Map.fetch(labels, host_label),
               {:ok, host_oid} <- Map.fetch(eid_to_bf_oid, host_eid),
               true <- host_oid != oid do
            {:cont, {:ok, acc ++ [{oid, host_oid}]}}
          else
            _ -> {:halt, {:error, {:invalid_setup_attachment, oid, host_label}}}
          end
      end)

    with {:ok, pairs} <- resolved,
         {:ok, ts_order} <- topo_sort_setup_timestamps(bf_ids, pairs) do
      {:ok, apply_setup_attachment_timestamps(state, pairs, ts_order)}
    end
  end

  defp apply_setup_attachment_timestamps(state, pairs, ts_order) do
    objects =
      Enum.reduce(pairs, state.objects, fn {oid, host_oid}, acc ->
        Map.update!(acc, oid, &%{&1 | attached_to: host_oid})
      end)

    {final_objects, next_ts} =
      Enum.reduce(ts_order, {objects, 1}, fn oid, {acc_objs, ts} ->
        obj = Map.fetch!(acc_objs, oid)
        c_ts = Map.new(obj.counters, fn {k, _v} -> {k, ts} end)
        {Map.put(acc_objs, oid, %{obj | timestamp: ts, counter_timestamps: c_ts}), ts + 1}
      end)

    counters = %{
      state.counters
      | next_timestamp: max(state.counters.next_timestamp, next_ts)
    }

    %{state | objects: final_objects, counters: counters}
  end

  # CR 613.7e: Deterministic Kahn topological sort over `host -> attachment`
  # edges keyed by original battlefield list index, preserving list order whenever possible
  # (including multiple attachments on the same host and attachment chains) and rejecting cycles.
  defp topo_sort_setup_timestamps(bf_ids, pairs) do
    index_of = bf_ids |> Enum.with_index() |> Map.new()

    {indegree, dependents} =
      Enum.reduce(pairs, {Map.new(bf_ids, &{&1, 0}), %{}}, fn {oid, host_oid}, {ind, deps} ->
        {Map.update!(ind, oid, &(&1 + 1)), Map.update(deps, host_oid, [oid], &[oid | &1])}
      end)

    ready =
      bf_ids
      |> Enum.filter(&(Map.fetch!(indegree, &1) == 0))
      |> Enum.sort_by(&Map.fetch!(index_of, &1))

    do_topo_sort(ready, indegree, dependents, index_of, [], length(bf_ids))
  end

  defp do_topo_sort([], _indegree, _dependents, _index_of, acc, expected_count) do
    if length(acc) == expected_count do
      {:ok, Enum.reverse(acc)}
    else
      {:error, :cyclic_setup_attachments}
    end
  end

  defp do_topo_sort([oid | rest], indegree, dependents, index_of, acc, expected_count) do
    {next_indegree, newly_ready} =
      Enum.reduce(Map.get(dependents, oid, []), {indegree, []}, fn dep, {ind, ready_acc} ->
        new_deg = Map.fetch!(ind, dep) - 1
        ind2 = Map.put(ind, dep, new_deg)
        if new_deg == 0, do: {ind2, [dep | ready_acc]}, else: {ind2, ready_acc}
      end)

    next_ready =
      (rest ++ newly_ready)
      |> Enum.sort_by(&Map.fetch!(index_of, &1))

    do_topo_sort(next_ready, next_indegree, dependents, index_of, [oid | acc], expected_count)
  end

  # Determinization hook invoked by `Preme.Determinize` for prompts owned by this module.
  @doc false
  @spec determinize_prompt(GameState.t(), Prompt.t(), map()) ::
          {:ok, Prompt.t()} | {:error, :incompatible_checkpoint}
  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_choose_play_permission, %{}}} = p,
        _m
      ),
      do: {:ok, p}

  def determinize_prompt(_state, _prompt, _moves), do: {:error, :incompatible_checkpoint}
end
