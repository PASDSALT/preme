defmodule Preme.Effects.VM do
  @moduledoc """
  Continuation-capable interpreter for canonical `Preme.IR.Op` ASTs.

  Invoked by `Preme.Stack` during spell and ability resolution (CR 608) and
  non-stack mana ability execution (CR 605). Executes effect trees via a
  frame-list step loop with lexical bindings (`Preme.Effects.Bindings`) and
  execution context (`Preme.Effects.ExecutionContext`), routing every
  state-mutating batch through `Preme.EventPipeline` so replacement choices
  (CR 616.1) and game-end halts pause cleanly.

  ## Execution model and invariants

    * **Serializable continuations:** every pause stores a plain MFA tuple
      `{Preme.Effects.VM, fun, meta}` on `%Preme.Prompt{}` or an
      `EventPipeline` batch continuation—zero closures in `%Preme.GameState{}`
      and no re-emission of pre-pause events on resume.
    * **APNAP choice gathering (CR 101.4):** multi-player interactive ops
      (`:scry`, `:may`, `:choose_and_sacrifice`, `:choose_and_move`,
      `:choose_and_untap`, `:choose_keep_per_type_and_sacrifice`,
      `:may_pay_cost`, `:unless_player_acts`, `:counter_unless_pays`, and
      `:owner_choice` library moves) collect all live players' choices in
      APNAP order before applying the resulting batch simultaneously.
    * **Hidden-information discipline:** prompts for named objects never
      reveal face-down identities (CR 708.2), and random library-bottom puts
      (e.g. cascade) emit deterministic moves followed by
      `%Preme.Events.LibraryBottomPut{random?: true}` so public events never
      disclose secret bottom order.
    * **Non-reversibility tracking (CR 734.1):** irreversible events observed
      mid-effect propagate `:effect_non_reversible?` through continuations and
      into `Preme.Stack.finish_mana_ability/3` so `:choose_mana` cancellation
      cannot undo hidden-information reveals or random actions.

  ## Supported operation families

    * **Control flow & bindings:** `:seq`, `:if`, `:let`, `:let_objects`,
      `:let_int`, `:may`, `:end_turn` (CR 725.1), `:win_game` / `:lose_game`
      (CR 104.2b, CR 104.3e), and `:add_extra_phase` (CR 500.8).
    * **Mana & lands:** `:add_mana` (including chosen color, restrictions,
      end-of-turn persistence, and tagged `on_spend_effect` units),
      `:add_mana_choice`, `:add_mana_tracked`, `:lose_unspent_mana`, and
      `:tap_mana_lands`.
    * **Life, damage & combat actions:** `:change_life`, `:deal_damage`
      (fixed or divided), `:deal_damage_batch`, `:deal_damage_from`, and
      `:fight` (via `Preme.Effects.NoncombatDamage`).
    * **Library & hand actions:** `:draw_cards`, `:scry`, `:discard_hand`,
      `:discard_cards_random`, `:reveal_hand`, `:exile_top`, and
      `:move_random_card`; `:surveil`, `:mill`, `:discard_cards`,
      `:search_library`, `:look_top_and_pick`, `:look_top_and_pile_split`,
      `:reveal_until_and_move`, `:reveal_hand_and_choose_discard`,
      `:reveal_hand_and_choose_exile`, and `:shuffle_zone_into_library`
      delegate to `Preme.Effects.LibraryActions` and resume via `resume/6`
      and `apply_and_resume/7`.
    * **Zone movement, destruction & permanence:** `:move_zone`,
      `:choose_and_move`, `:destroy`, `:regenerate`, `:sacrifice`,
      `:sacrifice_by`, `:sacrifice_by_controller`, `:choose_and_sacrifice`,
      `:choose_keep_per_type_and_sacrifice`, `:living_swap`, `:exile_until`,
      `:tap`, `:untap`, `:choose_and_untap`, `:skip_next_untap`,
      `:skip_next_untap_mass`, `:skip_next_untap_mass_player`, `:phase_out`,
      `:attach_self`, and `:attach`.
    * **Counters, tokens, emblems & face-down entry:** `:modify_counters`,
      `:modify_player_counters`, `:double_counters`, `:move_counter`,
      `:remove_counter_if_you_do`, `:proliferate`, `:create_token`
      (predefined, custom, or copy-of), `:create_emblem`, `:manifest`,
      `:cloak`, and `:manifest_dread` (via `Preme.Effects.FaceDown`).
    * **Stack, casting & continuous/delayed effects:** `:counter_stack_object`,
      `:counter_unless_pays`, `:copy_spell` (with CR 707.10c new targets),
      `:retarget`, `:cast_from_objects`, `:grant_play_permission`,
      `:choose_exile_from_hand_and_plot`, `:register_effect` (`:continuous`,
      `:replacement`, `:prevention`), `:choose_color_and_grant_protection`,
      `:double_power`, `:create_delayed_trigger`, `:queue_reflexive_trigger`,
      `:may_pay_cost`, and `:unless_player_acts`.
    * **Keyword actions & abilities:** `:investigate`, `:explore`,
      `:become_renowned`, `:cumulative_upkeep`, `:madness_trigger`,
      `:put_self_onto_bf_tapped_and_attacking` (ninjutsu),
      `:exile_and_suspend`, `:counter_and_suspend`, `:suspend_cast_trigger`,
      `:unearth_return`, `:cascade`, `:encore_create_tokens`, `:myriad`,
      `:backup_resolve`, `:mobilize`, and `:station_add_charge_counters`.

  ## Engine integration & introspection

  Exports `tap_production/5` as the constant-mana fast path for
  `Preme.PaymentPlanner`, `effective_*` option/guard accessors consumed by
  `Preme.Templates.RuntimeSemantics`, compile-time clause recording via
  `Preme.Templates.ClauseRecorder`, CR 734.1 cancellation
  (`cancellable_continuation?/2`), CR 800.4 multiplayer departure hooks
  (`handle_player_departed/5`, `handle_other_player_departed/5`), and
  `Preme.Determinize` checkpoint validation (`determinize_prompt/3`).
  """

  @card_colors Preme.ManaTypes.colors()
  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.DelayedTrigger
  alias Preme.Effects.Bindings
  alias Preme.Effects.Copy
  alias Preme.Effects.Counters
  alias Preme.Effects.CounterMove
  alias Preme.Effects.Departure
  alias Preme.Effects.ExecutionContext
  alias Preme.Effects.FaceDown
  alias Preme.Effects.LibraryActions
  alias Preme.Effects.LibraryChoice
  alias Preme.Effects.Movement
  alias Preme.Effects.Myriad
  alias Preme.Effects.NoncombatDamage
  alias Preme.Effects.ObjectChoices
  alias Preme.Effects.OptionalAction
  alias Preme.Effects.OptionalPayment
  alias Preme.Effects.Permissions
  alias Preme.Effects.PlayerBinding
  alias Preme.Effects.ZoneMove
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.IR.Op
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.PaymentPlanner
  alias Preme.PendingTrigger
  alias Preme.Player
  alias Preme.Predicate

  use Preme.Templates.ClauseRecorder,
    include: [Preme.Effects.Movement],
    functions: [
      :step,
      :eval_copy_spell_count,
      :dispatch_play_permission,
      :prompt_cast_from_exile,
      :gather_choose_and_move_choices,
      :move_objects_to_battlefield,
      :register_granted_play_permission,
      :effective_create_token_opts,
      :effective_delayed_trigger_opts,
      :effective_grant_play_permission_opts,
      :effective_cast_from_exile_opts,
      :effective_copy_spell_opts,
      :effective_add_mana_opts
    ]

  alias Preme.Projection.Descriptions
  alias Preme.Prompt
  alias Preme.Prompt.PaymentResume
  alias Preme.ReplacementEffect
  alias Preme.Stack
  alias Preme.Stack.ManaRollback
  alias Preme.Targeting
  alias Preme.Tokens
  alias Preme.Turn
  alias Preme.Zones

  # Internal helper resolving source-object choices (with LKI fallback) for VM
  # and `Preme.Effects.LibraryActions`.
  @doc false
  defdelegate effective_vm_choices(state, src_oid, ctx), to: ExecutionContext

  @keep_permanent_types [:artifact, :battle, :creature, :enchantment, :land, :planeswalker]

  @typedoc """
  Serializable completion callback `{module, function, arg}` invoked as
  `apply(mod, fun, [state, arg, events])` once all VM frames finish.

  When set to `{Preme.Stack, :finish_mana_ability, arg}`, `step/6` also
  propagates `ctx.pre_action_state` and any updated `:effect_non_reversible?`
  flag into `arg`.
  """
  @type on_complete :: {module(), atom(), term()}

  # Internal helper returning the action tag used on `:confirm_may` prompts and
  # `%Preme.Events.OptionalActionDeclined{}` events.
  @doc false
  defdelegate may_action_tag(op), to: OptionalAction

  @doc """
  Describes the CR 608.2d / CR 701.17b impossible-action guard enforced for
  `{:may, _, op}`. See `Preme.Effects.OptionalAction.effective_may_guard/1`.
  """
  defdelegate effective_may_guard(op), to: OptionalAction

  @doc """
  Describes the CR 608.2d / CR 701.17b impossible-action guard enforced for
  `{:may, subj, op}`. See `Preme.Effects.OptionalAction.effective_may_guard/2`.
  """
  defdelegate effective_may_guard(subj, op), to: OptionalAction

  @doc """
  Returns the effective runtime options for `{:move_zone, subj, dest, opts}`.
  See `Preme.Effects.Movement.effective_move_zone_opts/2`.
  """
  defdelegate effective_move_zone_opts(dest, opts), to: Movement

  @doc """
  Returns the effective runtime options for `{:choose_and_move, ...}`.
  See `Preme.Effects.Movement.effective_choose_and_move_opts/1`.
  """
  defdelegate effective_choose_and_move_opts(opts), to: Movement

  @typedoc """
  Outcome of executing or resuming a VM effect:

    * `{:ok, state, events}` — all frames completed (or the game ended).
    * `{:awaiting_input, player_id, prompt, state, events}` — paused on a
      serializable `%Preme.Prompt{}` awaiting `player_id`'s response.
    * `{:error, reason}` — invalid prompt answer or unsupported IR op.
  """
  @type result ::
          {:ok, GameState.t(), [Events.event()]}
          | {:awaiting_input, term(), Prompt.t(), GameState.t(), [Events.event()]}
          | {:error, term()}

  @doc """
  Executes `effect` (a canonical `Preme.IR.Op` tree or `nil`) under execution
  context `ctx`, returning `{:ok, state, events}` or invoking `on_complete` as
  `apply(mod, fun, [state, arg, events])` when all frames finish.

  Common `ctx` keys include `:controller_id`, `:source_object_id`,
  `:source_entity_id`, `:source_name`, `:source_lki`, `:line`, `:text`,
  `:targets`, `:divisions`, `:x_value`, `:pre_action_state`, `:env`, and
  `:prior_events`. Halts immediately without running `on_complete` if
  `state.status == :finished` or an `:end_turn` op executes (CR 725.1).
  """
  @spec run(GameState.t(), Op.t(), map(), on_complete() | nil) :: result()
  def run(%GameState{} = state, effect, ctx, on_complete \\ nil) do
    env = Map.get(ctx, :env, %{})
    prior = Map.get(ctx, :prior_events, [])
    step(state, [effect], ctx, env, prior, on_complete)
  end

  # CR 734.1 cancellation predicate queried by `Preme.Prompt`: only
  # `:handle_choose_mana` with a saved `pre_action_state` and no non-reversible
  # flag in `meta` or `ctx` may be cancelled.
  @doc false
  @spec cancellable_continuation?(atom(), map()) :: boolean()
  def cancellable_continuation?(
        :handle_choose_mana,
        %{pre_action_state: %GameState{}, ctx: %{} = ctx} = meta
      ) do
    not Map.get(meta, :non_reversible?, false) and not Map.get(ctx, :non_reversible?, false)
  end

  def cancellable_continuation?(_fun, _meta), do: false

  # Serialized `:choose_mana` continuation raised by `{:add_mana_choice, ...}`.
  # Accepts `:cancel` (CR 734.1 rollback to `pre_action_state` when reversible),
  # a list of `amount` allowed mana types when `any_combination?: true`, or a
  # single allowed mana-type atom; rejects all other answers with
  # `{:error, {:illegal_mana_choice, answer}}`.
  @doc false
  @spec handle_choose_mana(GameState.t(), Prompt.t(), term(), map()) :: result()
  def handle_choose_mana(
        %GameState{},
        %Prompt{player_id: pid},
        :cancel,
        %{pre_action_state: %GameState{} = pre_state, ctx: ctx} = meta
      ) do
    cond do
      Map.get(meta, :non_reversible?, false) or Map.get(ctx, :non_reversible?, false) ->
        {:error, :cannot_cancel_non_reversible}

      match?({Stack, :finish_mana_ability, _}, meta.on_complete) ->
        {Stack, :finish_mana_ability, fin_ctx} = meta.on_complete
        Stack.cancel_mana_choice(pid, meta, fin_ctx)

      true ->
        cancel_ev = %Events.ActionCancelled{
          player_id: pid,
          reason: :cancelled,
          entity_id: Map.get(ctx, :source_entity_id),
          action: {:choose_mana, Map.get(ctx, :source_entity_id)},
          reversed_mana_abilities: []
        }

        PaymentResume.full_rollback(pre_state, cancel_ev)
    end
  end

  def handle_choose_mana(
        %GameState{} = state,
        %Prompt{player_id: _pid},
        choices,
        %{
          allowed: allowed,
          amount: amount,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete,
          opts: %{any_combination?: true} = opts
        } = meta
      )
      when is_list(choices) do
    if not List.improper?(choices) and length(choices) == amount and
         Enum.all?(choices, &(is_atom(&1) and &1 in allowed)) do
      cleared = %{state | pending_prompt: nil}
      mana_map = Enum.frequencies(choices)

      next_ctx =
        if Map.get(meta, :effect_non_reversible?, false) do
          Map.put(ctx, :effect_non_reversible?, true)
        else
          ctx
        end

      step(cleared, [{:add_mana, mana_map, 1, opts} | rest], next_ctx, env, [], on_complete)
    else
      {:error, {:illegal_mana_choice, choices}}
    end
  end

  def handle_choose_mana(
        %GameState{} = state,
        %Prompt{player_id: _pid},
        choice,
        %{
          allowed: allowed,
          amount: amount,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        } = meta
      )
      when is_atom(choice) do
    opts = Map.get(meta, :opts, %{})

    if not Map.get(opts, :any_combination?, false) and choice in allowed do
      cleared = %{state | pending_prompt: nil}

      next_ctx =
        if Map.get(meta, :effect_non_reversible?, false) do
          Map.put(ctx, :effect_non_reversible?, true)
        else
          ctx
        end

      step(cleared, [{:add_mana, choice, amount, opts} | rest], next_ctx, env, [], on_complete)
    else
      {:error, {:illegal_mana_choice, choice}}
    end
  end

  def handle_choose_mana(_state, _prompt, answer, _meta) do
    {:error, {:illegal_mana_choice, answer}}
  end

  # Serialized `:scry` continuation (CR 701.22a–d). Expects
  # `%{top: [oid], bottom: [oid]}` forming an exact partition/permutation of
  # `prompt.options.cards` (top-to-bottom order), gathering all players' choices
  # in APNAP order before applying `%Events.ScryCompleted{}` simultaneously.
  @doc false
  @spec handle_scry(GameState.t(), Prompt.t(), term(), map()) :: result()
  def handle_scry(
        %GameState{} = state,
        %Prompt{player_id: pid, options: %{cards: expected_cards}},
        %{top: top_ids, bottom: bottom_ids},
        %{
          pending_players: rest_players,
          chosen_scries: chosen_scries,
          frames: rest_frames,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when is_list(top_ids) and is_list(bottom_ids) do
    if LibraryChoice.partition?(top_ids, bottom_ids, expected_cards) do
      cleared = %{state | pending_prompt: nil}

      entry = %{
        player_id: pid,
        top: top_ids,
        bottom: bottom_ids,
        looked_count: length(expected_cards)
      }

      gather_scry_choices(
        cleared,
        rest_players,
        chosen_scries ++ [entry],
        rest_frames,
        ctx,
        env,
        [],
        on_complete
      )
    else
      {:error, :invalid_scry_choice}
    end
  end

  def handle_scry(_state, _prompt, _answer, _meta), do: {:error, :invalid_scry_choice}

  # Multiplayer departure hook (CR 800.4) called when the prompted player leaves
  # the game. Mana-ability `:choose_mana` finishes via `Stack.finish_mana_ability/3`;
  # all other prompts delegate recovery planning to `Preme.Effects.Departure.owner/3`.
  @doc false
  def handle_player_departed(
        state,
        %Prompt{},
        :handle_choose_mana,
        %{on_complete: {Preme.Stack, :finish_mana_ability, fin_ctx}},
        events
      ),
      do: Preme.Stack.finish_mana_ability(state, fin_ctx, events)

  def handle_player_departed(state, %Prompt{} = prompt, fun, meta, events) do
    decision = Departure.owner(prompt.player_id, fun, meta)
    resume_departure(state, meta, events, decision)
  end

  # Multiplayer departure hook (CR 800.4) called when a player other than the
  # prompt owner leaves the game. Refreshes live candidates and prompt options
  # (or settles prompts with no remaining legal choices), preserving CR 508.4a
  # promised myriad copies when their defender leaves.
  @doc false
  def handle_other_player_departed(state, prompt, :handle_myriad, {_pid, meta}, events) do
    remaining = Enum.filter(meta.remaining, &Player.live?(state.players, &1))
    # CR 508.4a. A promised copy still enters when its defender leaves.
    chosen = meta.chosen

    if not Player.live?(state.players, meta.opponent_id) do
      offer_myriad(%{state | pending_prompt: nil}, remaining, chosen, events, meta)
    else
      updated = %{meta | remaining: remaining, chosen: chosen}

      await_refreshed(
        state,
        %{prompt | continuation: {__MODULE__, :handle_myriad, updated}},
        events
      )
    end
  end

  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{} = prompt,
        fun,
        {departed, meta},
        events
      ) do
    case refresh_after_departure(state, prompt, fun, departed, meta) do
      {:refresh, updated, next_meta} ->
        await_refreshed(state, %{updated | continuation: {__MODULE__, fun, next_meta}}, events)

      %Prompt{} = updated ->
        await_refreshed(state, updated, events)

      {:declined, action, next} ->
        event = %Events.OptionalActionDeclined{player_id: prompt.player_id, action: action}
        resume_departure(%{state | pending_prompt: nil}, meta, events ++ [event], next)

      next ->
        resume_departure(%{state | pending_prompt: nil}, meta, events, next)
    end
  end

  def handle_other_player_departed(state, %Prompt{} = prompt, _fun, _info, events),
    do: await_refreshed(state, prompt, events)

  defp await_refreshed(state, %Prompt{kind: :pay_optional_cost} = prompt, events),
    do: PaymentResume.refresh(state, prompt, events)

  defp await_refreshed(state, prompt, events) do
    {:awaiting_input, prompt.player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  # Reuse the ordinary effect queries when computing the remaining legal choices.
  defp refresh_after_departure(
         state,
         prompt,
         :handle_choose_opponent_for_control,
         departed,
         %{opponents: _, frames: _, ctx: _, env: _, on_complete: _} = meta
       ) do
    Departure.opponents(prompt, meta, Departure.remaining(state, meta.opponents, departed))
  end

  defp refresh_after_departure(
         state,
         prompt,
         :handle_retarget_stack_object,
         _departed,
         %{target_stack_oid: _, frames: _, ctx: _, env: _, on_complete: _} = meta
       ) do
    case Targeting.build_retarget_options(state, meta.target_stack_oid) do
      {:ok, opts} ->
        extra = %{
          source_object_id: Map.get(meta.ctx, :source_object_id),
          source_entity_id: Map.get(meta.ctx, :source_entity_id)
        }

        %{prompt | options: Map.merge(opts, extra)}

      :no_other_legal_targets ->
        :resume
    end
  end

  defp refresh_after_departure(state, prompt, :handle_new_targets, _departed, %{copy: _} = meta) do
    Departure.targets(prompt, meta, Copy.copy_target_slots(state, meta.copy, prompt.player_id))
  end

  defp refresh_after_departure(
         state,
         prompt,
         :handle_choose_cast_from_exile,
         _departed,
         %{candidates: _, frames: _, ctx: _, env: _, on_complete: _} = meta
       ) do
    ids =
      filter_eligible_cast_candidates(
        state,
        prompt.player_id,
        meta.candidates,
        Map.get(meta, :opts, %{}),
        meta.ctx
      )

    Departure.cast(prompt, meta, ids)
  end

  defp refresh_after_departure(
         state,
         prompt,
         :handle_choose_objects_to_play,
         _departed,
         %{candidates: _, opts: _, frames: _, ctx: _, env: _, on_complete: _} = meta
       ) do
    Departure.play(state, prompt, meta)
  end

  defp refresh_after_departure(
         state,
         prompt,
         :handle_sacrifice_objects,
         departed,
         %{
           pending_players: _,
           pred: _,
           count: _,
           chosen_oids: _,
           frames: _,
           ctx: _,
           env: _,
           on_complete: _
         } = meta
       ) do
    pids = Departure.remaining(state, meta.pending_players, departed)

    ids =
      ObjectChoices.controlled_battlefield_candidates(
        state,
        prompt.player_id,
        meta.pred,
        meta.ctx
      )

    Departure.sacrifice(state, prompt, meta, pids, ids)
  end

  defp refresh_after_departure(
         state,
         prompt,
         :handle_choose_keep_per_type,
         departed,
         %{remaining_players: _, sac_oids: _, frames: _, ctx: _, env: _, on_complete: _} = meta
       ) do
    meta = keep_defaults(meta)
    pids = Departure.remaining(state, meta.remaining_players, departed)
    controlled = ObjectChoices.controlled_permanents_with_chars(state, prompt.player_id)
    by_type = candidates_by_permanent_type(controlled, meta.allowed_types)
    types = Enum.filter(meta.allowed_types, &Map.has_key?(by_type, &1))
    Departure.keep_types(prompt, meta, pids, {controlled, by_type, types})
  end

  defp refresh_after_departure(
         state,
         prompt,
         :handle_choose_and_move,
         departed,
         %{
           remaining_pids: _,
           from_zone: _,
           pred: _,
           dest: _,
           opts: _,
           acc_oids: _,
           frames: _,
           ctx: _,
           env: _,
           on_complete: _
         } = meta
       ) do
    pids = Departure.remaining(state, meta.remaining_pids, departed)

    ids =
      Movement.choose_and_move_candidates(
        state,
        prompt.player_id,
        meta.from_zone,
        meta.pred,
        meta.opts,
        meta.ctx,
        meta.env
      )

    eff = effective_choose_and_move_opts(meta.opts)
    maximum = Movement.resolve_choose_max(eff.max, length(ids))
    suffix = if ids != [] and maximum != 0, do: move_reason_suffix(eff.prompt_reason, meta.dest)
    Departure.move(state, prompt, meta, pids, ids, {min(eff.min, maximum), maximum, suffix})
  end

  defp refresh_after_departure(state, prompt, fun, departed, %{branch_acc: _} = meta)
       when fun in [:handle_optional_sacrifice_cost, :handle_optional_discard_cost] do
    Departure.optional_objects(state, prompt, meta, departed)
  end

  defp refresh_after_departure(
         state,
         prompt,
         :handle_optional_named_cost,
         departed,
         %{
           kind: _,
           object_id: _,
           pred: _,
           branch_acc: _,
           frames: _,
           ctx: _,
           env: _,
           on_complete: _
         } = meta
       ) do
    branch = Departure.prune_branch(state, meta.branch_acc, departed)

    legal =
      named_cost_still_legal?(
        state,
        prompt.player_id,
        meta.kind,
        meta.object_id,
        meta.pred,
        meta.ctx
      )

    Departure.named_cost(prompt, meta, branch, legal)
  end

  defp refresh_after_departure(
         state,
         prompt,
         :handle_optional_named_move,
         departed,
         %{
           object_id: _,
           from_zone: _,
           pred: _,
           dest: _,
           opts: _,
           remaining_pids: _,
           acc_oids: _,
           frames: _,
           ctx: _,
           env: _,
           on_complete: _
         } = meta
       ) do
    pids = Departure.remaining(state, meta.remaining_pids, departed)

    legal =
      named_move_still_legal?(
        state,
        prompt.player_id,
        meta.object_id,
        {meta.from_zone, meta.pred, meta.dest, meta.opts},
        meta.ctx,
        meta.env
      )

    Departure.named_move(prompt, meta, pids, legal)
  end

  defp refresh_after_departure(
         state,
         prompt,
         :handle_choose_and_untap,
         departed,
         %{
           rest_pids: _,
           pred: _,
           orig_max: _,
           chosen_pairs: _,
           frames: _,
           ctx: _,
           env: _,
           on_complete: _
         } = meta
       ) do
    pids = Departure.remaining(state, meta.rest_pids, departed)
    ids = ObjectChoices.untap_candidates(state, prompt.player_id, meta.pred, meta.ctx)
    Departure.untap(state, prompt, meta, pids, ids)
  end

  defp refresh_after_departure(state, prompt, fun, departed, %{alternatives: alternatives} = meta)
       when fun in [:handle_unless_option, :handle_unless_objects] do
    legal = legal_unless_alternatives(state, prompt.player_id, alternatives, meta.ctx)
    pids = Departure.remaining(state, meta.pending_players, departed)
    Departure.unless_choice(prompt, meta, legal, pids)
  end

  defp refresh_after_departure(
         state,
         prompt,
         :handle_choose_attach_host,
         _departed,
         %{src_oids: _, candidates: _, frames: _, ctx: _, env: _, on_complete: _} = meta
       ) do
    Departure.attach(
      prompt,
      meta,
      Movement.filter_live_battlefield(state, meta.src_oids),
      Movement.filter_live_battlefield(state, meta.candidates)
    )
  end

  defp refresh_after_departure(
         state,
         prompt,
         :handle_choose_color_for_protection,
         _departed,
         %{target: {:slot, _}, frames: _, ctx: _, env: _, on_complete: _} = meta
       ) do
    if Eval.resolve_objects(state, meta.target, meta.ctx, meta.env) == [],
      do: :resume,
      else: prompt
  end

  defp refresh_after_departure(
         state,
         prompt,
         :handle_confirm_may,
         departed,
         %{
           inner_op: _,
           pending_players: _,
           consenting: _,
           bind_players?: _,
           frames: _,
           ctx: _,
           env: _,
           on_complete: _
         } = meta
       ) do
    pids = Departure.remaining(state, meta.pending_players, departed)

    if OptionalAction.may_option_legal?(
         state,
         prompt.player_id,
         meta.inner_op,
         meta.bind_players?,
         meta.ctx,
         meta.env
       ) do
      Departure.confirm(prompt, meta, pids)
    else
      {:declined, may_action_tag(meta.inner_op), {:may, pids}}
    end
  end

  defp refresh_after_departure(
         state,
         prompt,
         :handle_pay_optional_cost,
         _departed,
         %{stack_oids: [_ | _] = ids, gather: gather} = meta
       ) do
    case Enum.filter(ids, &match?(%{zone: :stack}, state.objects[&1])) do
      [] ->
        :resume

      live ->
        updated = %{prompt | options: %{prompt.options | stack_object_ids: live}}
        {:refresh, updated, %{meta | stack_oids: live, gather: %{gather | stack_oids: live}}}
    end
  end

  defp refresh_after_departure(state, prompt, :handle_proliferate, _, _) do
    %{prompt | options: Counters.proliferate_options(state)}
  end

  defp refresh_after_departure(
         state,
         prompt,
         fun,
         departed,
         %{more_pids: more_pids} = meta
       )
       when fun in [:handle_choose_manifest_or_cloak_from_hand, :handle_choose_manifest_dread] do
    live_more = Departure.remaining(state, more_pids, departed)
    {:refresh, prompt, %{meta | more_pids: live_more}}
  end

  defp refresh_after_departure(_, prompt, _, _, _), do: prompt

  defp resume_departure(_state, _meta, _events, :fallback), do: :fallback

  defp resume_departure(state, meta, events, :resume) do
    step(state, meta.frames, meta.ctx, meta.env, events, meta.on_complete)
  end

  defp resume_departure(state, meta, events, :skip_reflexive_payment),
    do: skip_reflexive_payment(state, meta, events)

  defp resume_departure(state, meta, events, {:apply, batch}) do
    apply_and_step(state, batch, meta.frames, meta.ctx, meta.env, events, meta.on_complete)
  end

  defp resume_departure(state, meta, events, {:counter_unless, gather}) do
    step_counter_unless_pays(
      state,
      gather,
      meta.frames,
      meta.ctx,
      meta.env,
      events,
      meta.on_complete
    )
  end

  defp resume_departure(state, meta, events, {:may, pids}) do
    prompt_next_may(
      state,
      pids,
      meta.consenting,
      meta.bind_players?,
      meta.inner_op,
      events,
      departure_context(meta)
    )
  end

  defp resume_departure(state, meta, events, {:unpaid, pid, branch}) do
    continue_may_pay_branch(
      state,
      branch,
      branch.paid_pids,
      [pid | branch.unpaid_pids],
      branch.payment_events,
      events,
      departure_context(meta)
    )
  end

  defp resume_departure(state, meta, events, {:move, pids}) do
    gather_choose_and_move_choices(
      state,
      pids,
      {meta.from_zone, meta.pred, meta.dest, meta.opts},
      meta.acc_oids,
      events,
      departure_context(meta)
    )
  end

  defp resume_departure(state, meta, events, {:scry, pids, chosen}) do
    gather_scry_choices(
      state,
      pids,
      chosen,
      meta.frames,
      meta.ctx,
      meta.env,
      events,
      meta.on_complete
    )
  end

  defp resume_departure(state, meta, events, {:sacrifice, pids}) do
    gather_sacrifice_choices(
      state,
      pids,
      meta.pred,
      meta.count,
      meta.chosen_oids,
      events,
      departure_context(meta)
    )
  end

  defp resume_departure(state, meta, events, {:position, items, chosen}) do
    gather_owner_library_position_choices(
      state,
      items,
      chosen,
      meta.frames,
      meta.ctx,
      meta.env,
      events,
      meta.on_complete
    )
  end

  defp resume_departure(state, meta, events, {:keep_types, pids, pairs}) do
    gather_keep_per_type_choices(state, pids, pairs, events, keep_defaults(meta))
  end

  defp resume_departure(state, meta, events, {:unless, pids}) do
    gather_unless_choices(
      state,
      pids,
      meta.default_action,
      meta.alternatives,
      meta.decisions,
      events,
      departure_context(meta)
    )
  end

  defp resume_departure(state, meta, events, {:untap, pids}) do
    gather_choose_and_untap_choices(
      state,
      pids,
      meta.pred,
      meta.orig_max,
      meta.chosen_pairs,
      events,
      departure_context(meta)
    )
  end

  defp resume_departure(state, meta, events, {:manifest_or_cloak_hand, kind, pids, opts}) do
    vm = %{
      frames: meta.frames,
      ctx: meta.ctx,
      env: meta.env,
      events: events,
      on_complete: meta.on_complete
    }

    FaceDown.run_manifest_or_cloak_hand_players(state, kind, pids, opts, vm)
    |> finish_face_down()
  end

  defp resume_departure(state, meta, events, {:manifest_dread, pids, opts}) do
    run_manifest_dread_players(
      state,
      pids,
      opts,
      meta.frames,
      meta.ctx,
      meta.env,
      events,
      meta.on_complete
    )
  end

  defp departure_context(meta), do: Map.take(meta, [:frames, :ctx, :env, :on_complete])

  @doc """
  Resumes the VM step loop after a delegated helper (such as
  `Preme.Effects.LibraryActions`) finishes or returns from a prompt,
  propagating `:effect_non_reversible?` if `events` contains any non-reversible
  events.
  """
  def resume(state, frames, ctx, env, events, on_complete) do
    next_ctx =
      if Map.get(ctx, :effect_non_reversible?, false) or non_reversible_vm_events?(events) do
        Map.put(ctx, :effect_non_reversible?, true)
      else
        ctx
      end

    step(state, frames, next_ctx, env, events, on_complete)
  end

  # Serialized `:confirm_may` continuation (CR 603.5 / CR 608.2d / CR 101.4).
  # Re-verifies legality on `true`, accumulates consenting players in APNAP
  # order, and returns `{:error, :illegal_may_choice | :invalid_may_choice}`
  # on illegal or malformed answers.
  @doc false
  @spec handle_confirm_may(GameState.t(), Prompt.t(), term(), map()) :: result()
  def handle_confirm_may(
        %GameState{} = state,
        %Prompt{player_id: pid},
        true,
        %{
          inner_op: inner_op,
          pending_players: more_players,
          consenting: consenting,
          bind_players?: bind_players?,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      ) do
    if OptionalAction.may_option_legal?(state, pid, inner_op, bind_players?, ctx, env) do
      cleared = %{state | pending_prompt: nil}
      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

      prompt_next_may(
        cleared,
        more_players,
        consenting ++ [pid],
        bind_players?,
        inner_op,
        [],
        cont
      )
    else
      {:error, :illegal_may_choice}
    end
  end

  def handle_confirm_may(
        %GameState{} = state,
        _prompt,
        false,
        %{
          inner_op: inner_op,
          pending_players: more_players,
          consenting: consenting,
          bind_players?: bind_players?,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      ) do
    cleared = %{state | pending_prompt: nil}
    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
    prompt_next_may(cleared, more_players, consenting, bind_players?, inner_op, [], cont)
  end

  def handle_confirm_may(_state, _prompt, _answer, _meta), do: {:error, :invalid_may_choice}

  # Serialized `:pay_optional_cost` continuation for counter-unless-pays effects
  # (e.g. ward, CR 702.21a). Accepts `false` / `:decline` (counters the stack
  # object(s)), `%{pay: allocation}` (validated against the mana pool with
  # optional CR 106.6 unit/tag preferences), or an auto-pay policy (`true`,
  # `:auto_pay`, `{:auto_pay, :auto | :lands_only}`) planned via `PaymentPlanner`.
  @doc false
  @spec handle_pay_optional_cost(GameState.t(), Prompt.t(), term(), map()) :: result()
  def handle_pay_optional_cost(
        %GameState{} = state,
        %Prompt{},
        answer,
        %{gather: gather, frames: rest, ctx: ctx, env: env, on_complete: on_complete}
      )
      when answer in [false, :decline] do
    cleared = %{state | pending_prompt: nil}
    next_gather = %{gather | any_declined?: true}
    step_counter_unless_pays(cleared, next_gather, rest, ctx, env, [], on_complete)
  end

  def handle_pay_optional_cost(
        %GameState{} = state,
        %Prompt{},
        answer,
        %{
          stack_oids: stack_oids,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when answer in [false, :decline] do
    cleared = %{state | pending_prompt: nil}

    counter_events =
      stack_oids
      |> Enum.filter(&match?(%{zone: :stack}, Map.get(cleared.objects, &1)))
      |> Enum.map(&%Events.CounterStackObject{object_id: &1})

    # CR 616.1: a countered card's move may face a replacement choice.
    apply_and_step(cleared, counter_events, rest, ctx, env, [], on_complete)
  end

  def handle_pay_optional_cost(
        %GameState{} = state,
        %Prompt{player_id: pid},
        %{pay: allocation} = answer,
        %{
          mana_cost: mana_cost,
          life_cost: life_cost,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        } = meta
      ) do
    player = Map.fetch!(state.players, pid)
    opt_costs = OptionalPayment.meta_opt_costs(meta, mana_cost, life_cost)

    # CR 106.6: the payer may name which tagged units pay, as for a spell.
    spend_ctx = %{kind: :optional_cost, chars: nil}

    with :ok <- OptionalPayment.check_optional_non_mana_costs(state, pid, opt_costs, ctx),
         {:ok, validated, prefer_units} <-
           ManaPool.validate_payment_with_units(player.mana_pool, mana_cost, allocation,
             spend_context: spend_ctx
           ),
         {:ok, prefer_tags} <- ManaPool.answer_tags(answer) do
      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

      record_or_apply_optional_payment(
        state,
        pid,
        {validated, prefer_tags, prefer_units},
        opt_costs,
        meta,
        cont
      )
    end
  end

  def handle_pay_optional_cost(
        %GameState{} = state,
        %Prompt{player_id: pid},
        answer,
        %{
          mana_cost: mana_cost,
          life_cost: life_cost,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        } = meta
      ) do
    case Preme.Stack.PaymentAnswer.auto_policy(answer, true) do
      {:ok, policy} ->
        opt_costs = OptionalPayment.meta_opt_costs(meta, mana_cost, life_cost)

        if ManaCost.zero?(mana_cost) do
          with :ok <- OptionalPayment.check_optional_non_mana_costs(state, pid, opt_costs, ctx) do
            cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
            record_or_apply_optional_payment(state, pid, %{}, opt_costs, meta, cont)
          end
        else
          execute_auto_pay_optional(state, pid, policy, [])
        end

      :error ->
        {:error, :invalid_optional_cost_response}
    end
  end

  def handle_pay_optional_cost(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_optional_cost_response}

  defp execute_auto_pay_optional(state, pid, policy, extra_opts) do
    plan_opts = Keyword.put(extra_opts, :sources, policy)

    PaymentPlanner.auto_pay(state, pid, plan_opts)
  end

  defp record_or_apply_optional_payment(
         state,
         pid,
         mana_alloc,
         opt_costs,
         %{gather: gather},
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    cleared = %{state | pending_prompt: nil}
    next_gather = %{gather | payments: gather.payments ++ [{pid, mana_alloc, opt_costs}]}
    step_counter_unless_pays(cleared, next_gather, rest, ctx, env, [], on_complete)
  end

  defp record_or_apply_optional_payment(
         state,
         pid,
         mana_alloc,
         opt_costs,
         _meta,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    apply_optional_cost_payment(state, pid, mana_alloc, opt_costs, rest, ctx, env, on_complete)
  end

  defp apply_optional_cost_payment(
         state,
         pid,
         mana_alloc,
         opt_costs,
         rest,
         ctx,
         env,
         on_complete
       ) do
    cleared = %{state | pending_prompt: nil}

    {next_state, pay_evs} =
      OptionalPayment.build_optional_payment_events(cleared, pid, mana_alloc, opt_costs, ctx)

    apply_and_step(next_state, pay_evs, rest, ctx, env, [], on_complete)
  end

  # --- Step loop ---

  defp step(%GameState{status: :finished} = state, _frames, _ctx, _env, events, _on_complete),
    do: {:ok, state, events}

  defp step(state, [], _ctx, _env, events, nil), do: {:ok, state, events}

  defp step(state, [], ctx, _env, events, {mod, fun, arg}) do
    arg =
      if is_map(arg) and Map.has_key?(arg, :effect_non_reversible?) and
           (Map.get(ctx, :effect_non_reversible?, false) or non_reversible_vm_events?(events)) do
        Map.put(arg, :effect_non_reversible?, true)
      else
        arg
      end

    if mod == Stack and fun == :finish_mana_ability do
      Stack.finish_mana_ability(
        state,
        Map.put(arg, :pre_action_state, ctx.pre_action_state),
        events
      )
    else
      apply(mod, fun, [state, arg, events])
    end
  end

  defp step(state, [nil | rest], ctx, env, events, on_complete) do
    step(state, rest, ctx, env, events, on_complete)
  end

  defp step(state, [{:restore_x, x} | rest], ctx, env, events, on_complete) do
    step(state, rest, Map.put(ctx, :x_value, x), env, events, on_complete)
  end

  defp step(state, [{:seq, ops} | rest], ctx, env, events, on_complete) when is_list(ops) do
    step(state, ops ++ rest, ctx, env, events, on_complete)
  end

  defp step(state, [{:let, var, producer_op, body_op} | rest], ctx, env, events, on_complete)
       when is_atom(var) do
    step(
      state,
      [producer_op, {:__bind_let__, var, body_op} | rest],
      ctx,
      Bindings.start_capture(env),
      events,
      on_complete
    )
  end

  defp step(state, [{:__bind_let__, var, body_op} | rest], ctx, env, events, on_complete) do
    {captured, parent} = Bindings.finish_capture(env)
    frames = Bindings.frames(parent, var, body_op, rest)
    step(state, frames, ctx, Bindings.bind(parent, var, captured), events, on_complete)
  end

  defp step(state, [{:__restore_binding__, var, saved} | rest], ctx, env, events, on_complete) do
    step(state, rest, ctx, Bindings.restore(env, var, saved), events, on_complete)
  end

  defp step(state, [{:let_objects, var, subj, body_op} | rest], ctx, env, events, on_complete)
       when is_atom(var) do
    next_env = Bindings.bind_objects(state, ctx, env, var, subj)
    step(state, Bindings.frames(env, var, body_op, rest), ctx, next_env, events, on_complete)
  end

  defp step(state, [{:let_int, var, value_expr, body_op} | rest], ctx, env, events, on_complete)
       when is_atom(var) do
    case Eval.eval_int_checked(state, value_expr, ctx, env) do
      {:ok, n} ->
        frames = Bindings.frames(env, var, body_op, rest)
        step(state, frames, ctx, Bindings.bind(env, var, n), events, on_complete)

      :no_information ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 725.1: End the turn immediately (does not return to Stack.finish_resolution).
  defp step(state, [:end_turn | _rest], _ctx, _env, events, _on_complete) do
    Turn.end_turn_now(state, events)
  end

  defp step(state, [{:if, cond_expr, then_op, else_op} | rest], ctx, env, events, on_complete) do
    case Eval.eval_bool_checked(state, cond_expr, ctx, env) do
      {:ok, true} -> step(state, [then_op | rest], ctx, env, events, on_complete)
      {:ok, false} -> step(state, [else_op | rest], ctx, env, events, on_complete)
      :no_information -> step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 603.5 / CR 608.2d / CR 101.4: Optional action decided in APNAP order on resolution.
  # CR 607.2a / CR 400.7: When a linked-exile move has no exiled card to move, skip prompting.
  # Filter-based `{:choose_and_move, ...}` collapses optionality into `min: 0` on
  # `:choose_objects` (choosing `[]` declines without a separate `:confirm_may` prompt),
  # whereas a predicate naming a single object has no object choice to make and routes to
  # `:confirm_may`.
  defp step(
         state,
         [{:may, subj, {:choose_and_move, subj, from_zone, pred, dest, opts} = inner_op} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when is_map(opts) do
    if Predicate.names_single_object?(pred) do
      # Force `min` to at least 1 so an accepted option moves the object without a second
      # prompt, while preserving any declared `min > 1` for `OptionalAction.may_option_legal?/6`.
      start_may_step(
        state,
        subj,
        OptionalAction.maybe_force_may_named_move_min(subj, inner_op),
        rest,
        ctx,
        env,
        events,
        on_complete
      )
    else
      step(
        state,
        [{:choose_and_move, subj, from_zone, pred, dest, Map.put(opts, :min, 0)} | rest],
        ctx,
        env,
        events,
        on_complete
      )
    end
  end

  defp step(state, [{:may, subj, inner_op} | rest], ctx, env, events, on_complete) do
    start_may_step(
      state,
      subj,
      OptionalAction.maybe_force_may_named_move_min(subj, inner_op),
      rest,
      ctx,
      env,
      events,
      on_complete
    )
  end

  # CR 607.2d / CR 614.12a: "Add one mana of the chosen color" reads the source's chosen color
  # (with LKI fallback); if no color was chosen, no mana is added.
  defp step(
         state,
         [{:add_mana, {:chosen, :color}, mult, opts} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when is_map(opts) do
    case resolve_chosen_color_mana_type(state, ctx) do
      nil ->
        step(state, rest, ctx, env, events, on_complete)

      mana_type ->
        step(state, [{:add_mana, mana_type, mult, opts} | rest], ctx, env, events, on_complete)
    end
  end

  defp step(state, [{:add_mana, {:chosen, :color}, mult} | rest], ctx, env, events, on_complete) do
    step(state, [{:add_mana, {:chosen, :color}, mult, %{}} | rest], ctx, env, events, on_complete)
  end

  defp step(state, [{:add_mana, mana_type, mult, opts} | rest], ctx, env, events, on_complete)
       when is_atom(mana_type) and is_map(opts) do
    pid = Map.fetch!(ctx, :controller_id)

    with true <- ExecutionContext.live_player?(state, pid),
         {:ok, amount} when amount > 0 <- Eval.eval_int_checked(state, mult, ctx, env) do
      eff = effective_add_mana_opts(opts)
      restriction = resolve_mana_restriction(eff.only_for, state, ctx)
      persist? = eff.persist_until_eot?
      on_spend_eff = stamp_mana_effect_source(eff.on_spend_effect, state, ctx)
      src = Map.get(ctx, :source_object_id)

      {state, add_events} =
        build_add_mana_events(
          state,
          pid,
          src,
          [{mana_type, amount}],
          restriction,
          on_spend_eff,
          persist?
        )

      {next_state, emitted} = EventPipeline.apply_all(state, add_events)
      step_after_emission(next_state, emitted, rest, ctx, env, events, on_complete)
    else
      _ -> step(state, rest, ctx, env, events, on_complete)
    end
  end

  defp step(state, [{:add_mana, mana_map, mult, opts} | rest], ctx, env, events, on_complete)
       when is_map(mana_map) and is_map(opts) do
    pid = Map.fetch!(ctx, :controller_id)

    with true <- ExecutionContext.live_player?(state, pid),
         {:ok, factor} when factor > 0 <- Eval.eval_int_checked(state, mult, ctx, env) do
      eff = effective_add_mana_opts(opts)
      restriction = resolve_mana_restriction(eff.only_for, state, ctx)
      persist? = eff.persist_until_eot?
      on_spend_eff = stamp_mana_effect_source(eff.on_spend_effect, state, ctx)
      src = Map.get(ctx, :source_object_id)

      pairs =
        for mt <- ManaPool.mana_types(),
            qty = Map.get(mana_map, mt, 0) * factor,
            qty > 0,
            do: {mt, qty}

      {state, add_events} =
        build_add_mana_events(state, pid, src, pairs, restriction, on_spend_eff, persist?)

      {next_state, emitted} = EventPipeline.apply_all(state, add_events)
      step_after_emission(next_state, emitted, rest, ctx, env, events, on_complete)
    else
      _ -> step(state, rest, ctx, env, events, on_complete)
    end
  end

  defp step(state, [{:add_mana, mana_type, mult} | rest], ctx, env, events, on_complete)
       when is_atom(mana_type) do
    step(state, [{:add_mana, mana_type, mult, %{}} | rest], ctx, env, events, on_complete)
  end

  defp step(state, [{:add_mana, mana_map, mult} | rest], ctx, env, events, on_complete)
       when is_map(mana_map) do
    step(state, [{:add_mana, mana_map, mult, %{}} | rest], ctx, env, events, on_complete)
  end

  defp step(state, [{:add_mana_choice, allowed, mult} | rest], ctx, env, events, on_complete)
       when is_list(allowed) do
    step(state, [{:add_mana_choice, allowed, mult, %{}} | rest], ctx, env, events, on_complete)
  end

  defp step(
         state,
         [{:add_mana_choice, allowed, mult, opts} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when is_list(allowed) and is_map(opts) do
    case Eval.eval_int_checked(state, mult, ctx, env) do
      {:ok, amount} when amount > 0 and allowed != [] ->
        dispatch_add_mana_choice(
          state,
          {allowed, amount, opts},
          rest,
          ctx,
          env,
          events,
          on_complete
        )

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  defp step(state, [{:change_life, dir, subj, amt_expr} | rest], ctx, env, events, on_complete)
       when dir in [:gain, :lose] do
    case Eval.eval_int_checked(state, amt_expr, ctx, env) do
      {:ok, amount} when amount > 0 ->
        delta = if dir == :gain, do: amount, else: -amount
        reason = if dir == :gain, do: :life_gain, else: :life_loss

        life_events =
          state
          |> Eval.resolve_live_players_apnap(subj, ctx, env)
          |> Enum.map(fn pid ->
            player = Map.fetch!(state.players, pid)

            %Events.LifeChange{
              player_id: pid,
              delta: delta,
              new_life: player.life + delta,
              reason: reason,
              source_id: Map.get(ctx, :source_object_id)
            }
          end)

        apply_and_step(state, life_events, rest, ctx, env, events, on_complete)

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 601.2d / CR 608.2b: Divided damage dealt simultaneously; illegal targets are skipped
  # and their shares are never redistributed.
  defp step(
         state,
         [{:deal_damage, subj, {:divided, slot_id}} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when is_atom(slot_id) do
    NoncombatDamage.divided(state, Map.get(ctx, :source_object_id), subj, slot_id, ctx, env)
    |> continue_effect(state, rest, ctx, env, events, on_complete)
  end

  # CR 120.3a / CR 107.1b: Noncombat damage dealt simultaneously to resolved recipients.
  defp step(state, [{:deal_damage, subj, amt_expr} | rest], ctx, env, events, on_complete) do
    NoncombatDamage.single(state, [Map.get(ctx, :source_object_id)], subj, amt_expr, ctx, env)
    |> continue_effect(state, rest, ctx, env, events, on_complete)
  end

  # CR 120.4 / CR 608.2c: Simultaneous noncombat damage from `:self` to multiple
  # `{subject, amount}` groups (e.g., 4 damage to any target and 3 to each of up to two others).
  defp step(state, [{:deal_damage_batch, pairs} | rest], ctx, env, events, on_complete)
       when is_list(pairs) do
    NoncombatDamage.groups(state, Map.get(ctx, :source_object_id), pairs, ctx, env)
    |> continue_effect(state, rest, ctx, env, events, on_complete)
  end

  # CR 120.2a / CR 120.3a / CR 608.2h: Noncombat damage dealt by an explicit source object
  # (using LKI when the source has left its zone, e.g. sacrificed as a cost).
  defp step(
         state,
         [{:deal_damage_from, src_subj, subj, amt_expr} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    src_ids =
      state
      |> Eval.resolve_refs(src_subj, ctx, env)
      |> Enum.flat_map(fn
        {:object, oid} -> [oid]
        _ -> []
      end)

    NoncombatDamage.single(state, src_ids, subj, amt_expr, ctx, env)
    |> continue_effect(state, rest, ctx, env, events, on_complete)
  end

  # CR 101.4 / CR 701.9a: All resolved live players discard their entire hand
  # simultaneously in one EventPipeline batch (no choice prompt; empty hand is a no-op).
  defp step(state, [{:discard_hand, subj} | rest], ctx, env, events, on_complete) do
    pids = Eval.resolve_live_players_apnap(state, subj, ctx, env)

    discard_events =
      Enum.flat_map(pids, fn pid ->
        state
        |> Zones.ids({:hand, pid})
        |> Enum.map(fn oid ->
          %Events.DiscardCard{
            player_id: pid,
            object_id: oid,
            reason: :effect,
            caused_by_controller_id: Map.get(ctx, :controller_id)
          }
        end)
      end)

    apply_and_step(state, discard_events, rest, ctx, env, events, on_complete)
  end

  # CR 121.1 / CR 121.2 / CR 121.2c: Draw cards one at a time in APNAP order through the
  # pausable pipeline so CR 616.1 draw replacements, game-end halts, and `:let` bindings work.
  defp step(state, [{:draw_cards, subj, count_expr} | rest], ctx, env, events, on_complete) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      {:ok, count} when count > 0 ->
        queue =
          state
          |> Eval.resolve_live_players_apnap(subj, ctx, env)
          |> Enum.flat_map(&List.duplicate(&1, count))

        step(state, [{:draw_cards_queue, queue} | rest], ctx, env, events, on_complete)

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  defp step(state, [{:draw_cards_queue, []} | rest], ctx, env, events, on_complete) do
    step(state, rest, ctx, env, events, on_complete)
  end

  defp step(state, [{:draw_cards_queue, [pid | more]} | rest], ctx, env, events, on_complete) do
    next_frames = if more == [], do: rest, else: [{:draw_cards_queue, more} | rest]

    if ExecutionContext.live_player?(state, pid) do
      apply_and_step(
        state,
        [%Events.DrawCard{player_id: pid}],
        next_frames,
        ctx,
        env,
        events,
        on_complete
      )
    else
      step(state, next_frames, ctx, env, events, on_complete)
    end
  end

  # CR 601.2d / CR 608.2b: Distributed counters added simultaneously; illegal targets are skipped
  # and their shares are never redistributed.
  defp step(
         state,
         [{:modify_counters, :add, subj, kind, {:divided, slot_id}} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when is_binary(kind) and is_atom(slot_id) do
    shares = get_in(ctx, [:divisions, slot_id]) || %{}
    ids = Eval.resolve_objects(state, subj, ctx, env)
    batch = Counters.divided(ids, kind, shares, Map.get(ctx, :controller_id))
    apply_and_step(state, batch, rest, ctx, env, events, on_complete)
  end

  defp step(state, [{:become_renowned, :self} | rest], ctx, env, events, on_complete) do
    marker = %Events.BecomeRenowned{object_id: ctx.source_object_id}
    apply_and_step(state, [marker], rest, ctx, env, events, on_complete)
  end

  defp step(state, [{:move_counter, _, _, _} = op | rest], ctx, env, events, on_complete) do
    case CounterMove.resolve(state, op, ctx, env) do
      nil -> step(state, rest, ctx, env, events, on_complete)
      move -> apply_and_step(state, [move], rest, ctx, env, events, on_complete)
    end
  end

  # CR 122.1: Add or remove counters simultaneously on resolved live objects.
  defp step(
         state,
         [{:modify_counters, dir, subj, kind, amt_expr} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when dir in [:add, :remove] and is_binary(kind) do
    Counters.change(
      state,
      {:object, dir, subj, kind, amt_expr},
      Map.get(ctx, :controller_id),
      ctx,
      env
    )
    |> continue_effect(state, rest, ctx, env, events, on_complete)
  end

  # CR 122.1f: Add or remove player counters (e.g. poison counters) in APNAP order.
  defp step(
         state,
         [{:modify_player_counters, dir, subj, kind, amt_expr} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when dir in [:add, :remove] and is_binary(kind) do
    Counters.change(
      state,
      {:player, dir, subj, kind, amt_expr},
      Map.get(ctx, :controller_id),
      ctx,
      env
    )
    |> continue_effect(state, rest, ctx, env, events, on_complete)
  end

  # CR 111.1–111.4 / CR 111.10: Create tokens (with optional `%{tapped?: boolean()}`).
  defp step(
         state,
         [{:create_token, subj, spec, count_expr} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    step(
      state,
      [{:create_token, subj, spec, count_expr, %{}} | rest],
      ctx,
      env,
      events,
      on_complete
    )
  end

  defp step(
         state,
         [{:create_token, subj, {:predefined, token_kind}, count_expr, opts} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when is_atom(token_kind) and is_map(opts) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      {:ok, amount} when amount > 0 ->
        case Map.fetch(state.predefined_tokens, token_kind) do
          {:ok, token_def} ->
            pids = Eval.resolve_live_players_apnap(state, subj, ctx, env)

            create_events =
              create_token_events(
                pids,
                token_def,
                amount,
                effective_create_token_opts(opts).tapped?
              )

            apply_and_step(state, create_events, rest, ctx, env, events, on_complete)

          :error ->
            {:error, {:missing_predefined_token, token_kind}}
        end

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 702.84a: Unearth returns the card from graveyard to battlefield with haste,
  # a one-shot delayed end-step exile trigger, and the leave-battlefield exile flag.
  defp step(state, [{:unearth_return, :self} | rest], ctx, env, events, on_complete) do
    src_oid = Map.get(ctx, :source_object_id)
    ctrl = Map.fetch!(ctx, :controller_id)

    case src_oid && Map.get(state.objects, src_oid) do
      %GameObject{zone: zone} = obj when elem(zone, 0) == :graveyard ->
        move_ev = %Events.MoveZone{
          object_id: obj.object_id,
          to: :battlefield,
          controller_id: ctrl,
          reason: :effect,
          position: :top,
          unearthed?: true
        }

        EventPipeline.apply_all_with_batch_events(
          state,
          [move_ev],
          {__MODULE__, :resume_after_unearth,
           %{
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }},
          events
        )

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 701.16a / CR 101.4: Investigate `count` times sequentially; in each pass,
  # all live resolved players simultaneously create a Clue token (through Replacements)
  # and record an `%Events.Investigate{}` event.
  defp step(
         state,
         [{:investigate, subj, count_expr} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      {:ok, amount} when amount > 0 ->
        cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
        step_investigate_once(state, subj, amount, events, cont)

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 111.1–111.4: Create custom creature tokens defined by ability text.
  defp step(
         state,
         [{:create_token, subj, {:custom, spec, keywords}, count_expr, opts} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when is_map(spec) and is_list(keywords) and is_map(opts) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      {:ok, amount} when amount > 0 ->
        token_def = Tokens.build_definition(spec, keywords)
        pids = Eval.resolve_live_players_apnap(state, subj, ctx, env)
        tapped? = effective_create_token_opts(opts).tapped?

        create_events =
          Enum.map(pids, fn pid ->
            %Events.CreateToken{
              controller_id: pid,
              token_def: token_def,
              amount: amount,
              enters_tapped?: tapped?
            }
          end)

        apply_and_step(state, create_events, rest, ctx, env, events, on_complete)

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 707.1 / CR 707.2 / CR 707.9: create tokens that are copies of an object,
  # optionally with copy exceptions (add_subtypes, add_keywords, add_abilities).
  defp step(
         state,
         [{:create_token, subj, {:copy_of, obj_subj}, count_expr, opts} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when is_map(opts) do
    step(
      state,
      [{:create_token, subj, {:copy_of, obj_subj, %{}}, count_expr, opts} | rest],
      ctx,
      env,
      events,
      on_complete
    )
  end

  defp step(
         state,
         [{:create_token, subj, {:copy_of, obj_subj, exc}, count_expr, opts} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when is_map(exc) and is_map(opts) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      {:ok, amount} when amount > 0 ->
        pids = Eval.resolve_live_players_apnap(state, subj, ctx, env)
        tapped? = effective_create_token_opts(opts).tapped?

        create_events =
          state
          |> Copy.resolve_copy_token_definitions(obj_subj, exc, ctx, env)
          |> Enum.flat_map(&create_token_events(pids, &1, amount, tapped?))

        apply_and_step(state, create_events, rest, ctx, env, events, on_complete)

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 701.10e: Double the number of each kind of counter on resolved permanents.
  defp step(state, [{:double_counters, subj, :each} | rest], ctx, env, events, on_complete) do
    ids = Eval.resolve_objects(state, subj, ctx, env)
    batch = Counters.double(state, ids, :each, Map.get(ctx, :controller_id))
    apply_and_step(state, batch, rest, ctx, env, events, on_complete)
  end

  # CR 701.10e: Double the number of a kind of counters by adding as many as already present.
  defp step(state, [{:double_counters, subj, kind} | rest], ctx, env, events, on_complete)
       when is_binary(kind) do
    ids = Eval.resolve_objects(state, subj, ctx, env)
    batch = Counters.double(state, ids, kind, Map.get(ctx, :controller_id))
    apply_and_step(state, batch, rest, ctx, env, events, on_complete)
  end

  # CR 701.21a / CR 702.12b: Sacrifice live battlefield permanents controlled by `payer_subj`.
  defp step(state, [{:sacrifice, subj} | rest], ctx, env, events, on_complete) do
    step(state, [{:sacrifice_by, :controller, subj} | rest], ctx, env, events, on_complete)
  end

  defp step(state, [{:sacrifice_by, payer_subj, subj} | rest], ctx, env, events, on_complete) do
    payers = MapSet.new(Eval.resolve_live_players_apnap(state, payer_subj, ctx, env))

    sac_events =
      state
      |> Eval.resolve_objects(subj, ctx, env)
      |> Enum.flat_map(fn oid ->
        with {:ok, %GameObject{zone: :battlefield, owner_id: owner_id}} <-
               Map.fetch(state.objects, oid),
             {:ok, chars} <- Characteristics.get(state, oid),
             true <- MapSet.member?(payers, chars.controller_id) do
          [
            %Events.MoveZone{
              object_id: oid,
              to: {:graveyard, owner_id},
              controller_id: owner_id,
              reason: :sacrifice,
              position: :top
            }
          ]
        else
          _ -> []
        end
      end)

    apply_and_step(state, sac_events, rest, ctx, env, events, on_complete)
  end

  # CR 400.3 / CR 101.4: Owner chooses top or bottom of their library for each
  # resolved live object; gather all choices in APNAP order before moving simultaneously.
  defp step(
         state,
         [{:move_zone, subj, :library, %{position: :owner_choice} = opts} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    items = ZoneMove.owner_choices(state, subj, opts, ctx, env)

    gather_owner_library_position_choices(
      state,
      items,
      [],
      rest,
      ctx,
      env,
      events,
      on_complete
    )
  end

  # CR 400.3 / CR 400.7 / CR 400.7e / CR 603.6c: Move resolved objects to destination zone
  # (always owner's hand/graveyard/library), tracking zone-change trigger destinations in public zones.
  defp step(state, [{:move_zone, subj, dest, opts} | rest], ctx, env, events, on_complete)
       when dest in [:hand, :graveyard, :exile, :library] and is_map(opts) do
    counters = Counters.entering(state, Map.get(opts, :counters, []), ctx, env)
    move_events = ZoneMove.direct(state, subj, dest, opts, counters, ctx, env)

    apply_and_step(state, move_events, rest, ctx, env, events, on_complete)
  end

  # CR 110.2a / CR 400.7e / CR 611.2e / CR 614.16: Put/return card(s) onto the battlefield
  # (under controller's or owner's control, optionally tapped, with counters and/or entering
  # characteristic effects).
  defp step(
         state,
         [{:move_zone, subj, :battlefield, opts} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when is_map(opts) do
    oids = Eval.resolve_objects_tracking_zone_change(state, subj, ctx, env)
    eff_opts = Map.put(opts, :from, Movement.effective_move_from(subj, opts))
    move_objects_to_battlefield(state, oids, eff_opts, rest, ctx, env, events, on_complete)
  end

  defp step(state, [{:surveil, subj, count_expr} | rest], ctx, env, events, on_complete) do
    LibraryActions.run_surveil(state, subj, count_expr, rest, ctx, env, events, on_complete)
  end

  defp step(state, [{:mill, subj, count_expr} | rest], ctx, env, events, on_complete) do
    LibraryActions.run_mill(state, subj, count_expr, rest, ctx, env, events, on_complete)
  end

  defp step(state, [{:discard_cards, subj, count_expr} | rest], ctx, env, events, on_complete) do
    LibraryActions.run_discard(state, subj, count_expr, rest, ctx, env, events, on_complete)
  end

  # CR 701.9a: Discard N cards at random simultaneously per live player (no prompt).
  defp step(
         state,
         [{:discard_cards_random, player_subj, count_expr} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      {:ok, n} when n > 0 ->
        pids = Eval.resolve_live_players_apnap(state, player_subj, ctx, env)
        ctrl = Map.get(ctx, :controller_id)

        {next_state, discard_events} =
          Enum.reduce(pids, {state, []}, &pick_random_discards_for_player(&1, &2, n, ctrl))

        if discard_events == [] do
          step(next_state, rest, ctx, env, events, on_complete)
        else
          next_ctx = Map.put(ctx, :effect_non_reversible?, true)
          apply_and_step(next_state, discard_events, rest, next_ctx, env, events, on_complete)
        end

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 404.1: Return N cards at random matching `pred` from your graveyard to your hand.
  defp step(
         state,
         [{:move_random_card, :your_graveyard, pred, :hand, count_expr} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    ctrl = Map.fetch!(ctx, :controller_id)

    with true <- ExecutionContext.live_player?(state, ctrl),
         {:ok, n} when n > 0 <- Eval.eval_int_checked(state, count_expr, ctx, env) do
      matches = ObjectChoices.matching_graveyard_cards(state, ctrl, pred, ctx)
      k = min(n, length(matches))

      if k > 0 do
        {picked, next_state} = GameState.pick_random(state, matches, k)
        move_evs = Enum.map(picked, &ObjectChoices.build_return_to_hand_event(next_state, &1))
        next_ctx = Map.put(ctx, :effect_non_reversible?, true)
        apply_and_step(next_state, move_evs, rest, next_ctx, env, events, on_complete)
      else
        step(state, rest, ctx, env, events, on_complete)
      end
    else
      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 702.24a–b: Cumulative upkeep — put an age counter on this permanent, then you may
  # pay `unit_costs` once for each age counter on it; if you don't, sacrifice it.
  defp step(
         state,
         [{:cumulative_upkeep, :self, unit_costs} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    src_oid = Map.get(ctx, :source_object_id)
    ctrl = Map.fetch!(ctx, :controller_id)

    case Map.get(state.objects, src_oid) do
      %GameObject{zone: :battlefield} ->
        age_ev = %Events.AddCounter{
          object_id: src_oid,
          kind: "age",
          amount: 1,
          by_player_id: ctrl,
          from_effect?: true
        }

        EventPipeline.apply_all_with_batch_events(
          state,
          [age_ev],
          {__MODULE__, :resume_after_cumulative_upkeep_age,
           %{
             source_oid: src_oid,
             unit_costs: unit_costs,
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }},
          events
        )

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 702.165a–d: Backup puts N +1/+1 counters on the target creature and, if it's another
  # creature, grants the abilities snapshotted from below backup until end of turn.
  defp step(state, [{:backup_resolve, n, target_subj} | rest], ctx, env, events, on_complete)
       when is_integer(n) and n > 0 do
    ctrl = Map.fetch!(ctx, :controller_id)
    src_oid = Map.get(ctx, :source_object_id)
    src_eid = ExecutionContext.resolve_source_entity_id(state, src_oid, ctx)
    src_name = resolve_source_name(state, src_oid, ctx)
    mods = Map.get(ctx, :backup_granted_mods, [])

    target_oids =
      state
      |> Eval.resolve_objects(target_subj, ctx, env)
      |> Enum.filter(&match?(%GameObject{zone: :battlefield}, Map.get(state.objects, &1)))

    backup_events =
      Enum.flat_map(target_oids, fn target_oid ->
        counter_ev = %Events.AddCounter{
          object_id: target_oid,
          kind: "+1/+1",
          amount: n,
          by_player_id: ctrl,
          from_effect?: true
        }

        if target_oid != src_oid and mods != [] do
          eff = %ContinuousEffect{
            id: nil,
            timestamp: nil,
            controller_id: ctrl,
            source_object_id: src_oid,
            source_entity_id: src_eid,
            source_name: src_name,
            source_line: Map.get(ctx, :line),
            duration: :until_end_of_turn,
            affected_object_ids: MapSet.new([target_oid]),
            modifications: mods
          }

          [counter_ev, %Events.RegisterContinuousEffect{effect: eff}]
        else
          [counter_ev]
        end
      end)

    apply_and_step(state, backup_events, rest, ctx, env, events, on_complete)
  end

  # CR 701.34a. The choice occurs during resolution and does not target.
  defp step(state, [{:proliferate} | rest], ctx, env, events, on_complete) do
    options = Counters.proliferate_options(state)
    pid = ctx.controller_id

    if options.max == 0 or not ExecutionContext.live_player?(state, pid) do
      step(state, rest, ctx, env, events, on_complete)
    else
      {id, state} = GameState.allocate_prompt_id(state)
      meta = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

      prompt = %Prompt{
        id: id,
        player_id: pid,
        kind: :proliferate,
        message: "Choose any number of permanents and players with counters.",
        options: options,
        allow_mana_abilities?: false,
        continuation: {__MODULE__, :handle_proliferate, meta}
      }

      await_refreshed(state, prompt, events)
    end
  end

  # CR 702.184a / CR 608.2h / CR 107.1b: Station puts charge counters equal to the tapped
  # creature's power at resolution (or LKI if it left the battlefield), clamped at >= 0.
  defp step(state, [{:station_add_charge_counters} | rest], ctx, env, events, on_complete) do
    src_oid = Map.get(ctx, :source_object_id)
    ctrl = Map.fetch!(ctx, :controller_id)
    tapped_oids = Map.get(ctx, :tapped_cost_objects, [])

    amount =
      Enum.reduce(tapped_oids, 0, fn tapped_oid, acc ->
        acc + max(resolve_object_power_or_lki(state, tapped_oid), 0)
      end)

    station_events =
      if amount > 0 and match?(%GameObject{zone: :battlefield}, Map.get(state.objects, src_oid)) do
        [
          %Events.AddCounter{
            object_id: src_oid,
            kind: "charge",
            amount: amount,
            by_player_id: ctrl,
            from_effect?: true
          }
        ]
      else
        []
      end

    apply_and_step(state, station_events, rest, ctx, env, events, on_complete)
  end

  # CR 702.181a: Mobilize creates N tapped and attacking 1/1 red Warrior tokens and
  # registers a delayed end-step trigger to sacrifice them.
  defp step(state, [{:mobilize, n} | rest], ctx, env, events, on_complete) do
    if ExecutionContext.live_player?(state, ctx.controller_id) do
      warrior = %{
        types: [:creature],
        subtypes: ["Warrior"],
        colors: [:red],
        power: 1,
        toughness: 1
      }

      token = %Events.CreateToken{
        controller_id: ctx.controller_id,
        token_def: Tokens.build_definition(warrior),
        amount: n,
        enters_tapped?: true,
        enters_attacking: :mobilize
      }

      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

      EventPipeline.apply_all_with_batch_events(
        state,
        [token],
        {__MODULE__, :resume_temporary_tokens, cont},
        events
      )
    else
      step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 702.116a: Myriad offers a tapped and attacking token copy for each other live
  # opponent, collecting decisions before creating all chosen copies simultaneously.
  defp step(state, [{:myriad} | rest], ctx, env, events, on_complete) do
    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
    offer_myriad(state, Myriad.opponents(state, ctx), [], events, cont)
  end

  # CR 702.141a: Encore creates a token copy of this card with haste for each live
  # opponent that must attack that opponent this turn if able, and sacrifices all
  # created tokens at the beginning of the next end step.
  defp step(state, [{:encore_create_tokens} | rest], ctx, env, events, on_complete) do
    ctrl = Map.fetch!(ctx, :controller_id)

    opponents =
      state
      |> GameState.apnap_order(include_lost?: false)
      |> Enum.reject(&(&1 == ctrl))

    copy_def = resolve_encore_copy_def(state, ctx)

    if ExecutionContext.live_player?(state, ctrl) and opponents != [] and copy_def != nil do
      token_events =
        Enum.map(opponents, fn opp_id ->
          %Events.CreateToken{
            controller_id: ctrl,
            token_def: copy_def,
            amount: 1,
            encore_opponent_id: opp_id
          }
        end)

      EventPipeline.apply_all_with_batch_events(
        state,
        token_events,
        {__MODULE__, :resume_after_encore_tokens,
         %{
           frames: rest,
           ctx: ctx,
           env: env,
           on_complete: on_complete
         }},
        events
      )
    else
      step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 702.49c / CR 508.4a–d: Ninjutsu resolution — put this card from hand onto the
  # battlefield tapped and attacking the same target as the returned attacker (or tapped
  # and not attacking if combat ended or that target is no longer legal).
  defp step(
         state,
         [{:put_self_onto_bf_tapped_and_attacking} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    ctrl = Map.fetch!(ctx, :controller_id)
    src_oid = Map.get(ctx, :source_object_id)

    case Map.get(state.objects, src_oid) do
      %GameObject{zone: {:hand, ^ctrl}} ->
        {atk_target, atk_defender} = resolve_ninjutsu_attack_target(state, ctrl, ctx)

        move_ev = %Events.MoveZone{
          object_id: src_oid,
          to: :battlefield,
          controller_id: ctrl,
          reason: :effect,
          enters_tapped?: true,
          enters_attacking: if(atk_target, do: {atk_target, atk_defender}, else: nil)
        }

        apply_and_step(state, [move_ev], rest, ctx, env, events, on_complete)

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 701.44a–c: Explore N times sequentially.
  defp step(state, [{:explore, target_subj, count_expr} | rest], ctx, env, events, on_complete) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      {:ok, n} when n > 0 ->
        oids = resolve_explore_targets(state, target_subj, ctx, env)
        queue = Enum.map(oids, &{&1, n})
        step(state, [{:explore_queue, queue} | rest], ctx, env, events, on_complete)

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  defp step(state, [{:explore_queue, []} | rest], ctx, env, events, on_complete) do
    step(state, rest, ctx, env, events, on_complete)
  end

  defp step(
         state,
         [{:explore_queue, [{_oid, 0} | more]} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    step(state, [{:explore_queue, more} | rest], ctx, env, events, on_complete)
  end

  defp step(
         state,
         [{:explore_queue, [{oid, remaining} | more]} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when remaining > 0 do
    ctrl = resolve_explorer_controller(state, oid, ctx)
    tail = [{:explore_queue, [{oid, remaining - 1} | more]} | rest]

    if ctrl != nil and ExecutionContext.live_player?(state, ctrl) do
      explore_ev = %Events.Explore{object_id: oid, controller_id: ctrl, count: 1}

      EventPipeline.apply_all_with_batch_events(
        state,
        [explore_ev],
        {__MODULE__, :resume_after_explore_event,
         %{
           object_id: oid,
           frames: tail,
           ctx: ctx,
           env: env,
           on_complete: on_complete
         }},
        events
      )
    else
      step(state, [{:explore_queue, more} | rest], ctx, env, events, on_complete)
    end
  end

  defp step(state, [{:explore_single, _oid, k} | rest], ctx, env, events, on_complete)
       when k <= 0 do
    step(state, rest, ctx, env, events, on_complete)
  end

  defp step(state, [{:explore_single, oid, k} | rest], ctx, env, events, on_complete)
       when k > 0 do
    ctrl = resolve_explorer_controller(state, oid, ctx)
    next_tail = [{:explore_single, oid, k - 1} | rest]

    if ctrl == nil or not ExecutionContext.live_player?(state, ctrl) do
      step(state, rest, ctx, env, events, on_complete)
    else
      run_single_explore(state, oid, ctrl, next_tail, ctx, env, events, on_complete)
    end
  end

  defp step(
         state,
         [{:explore_nonland_choice, oid, ctrl, top_oid} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    if ExecutionContext.live_player?(state, ctrl) do
      player = Map.fetch!(state.players, ctrl)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      top_eid =
        case Map.get(state.objects, top_oid) do
          %GameObject{entity_id: eid} -> eid
          _ -> nil
        end

      prompt = %Prompt{
        id: prompt_id,
        player_id: ctrl,
        kind: :confirm_may,
        message: "#{player.name}: Put the revealed card into your graveyard?",
        allow_mana_abilities?: false,
        options: %{
          reason: :explore_graveyard,
          card_object_id: top_oid,
          card_entity_id: top_eid,
          source_object_id: oid,
          source_entity_id: ExecutionContext.resolve_source_entity_id(state, oid, ctx)
        },
        continuation:
          {__MODULE__, :handle_explore_may_graveyard,
           %{
             object_id: oid,
             controller_id: ctrl,
             top_oid: top_oid,
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }}
      }

      {:awaiting_input, ctrl, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
       events}
    else
      step(state, rest, ctx, env, events, on_complete)
    end
  end

  defp step(
         state,
         [{op, chooser, victim, pred} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when op in [:reveal_hand_and_choose_discard, :reveal_hand_and_choose_exile] do
    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete, hand_action: op}
    LibraryActions.run_reveal_hand_and_choose(state, chooser, victim, pred, events, cont)
  end

  defp step(
         state,
         [{:shuffle_zone_into_library, subj, zone} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    LibraryActions.run_shuffle_zone_into_library(
      state,
      subj,
      zone,
      rest,
      ctx,
      env,
      events,
      on_complete
    )
  end

  defp step(
         state,
         [{:choose_and_untap, player_subj, pred, {:up_to, max_n}} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when is_integer(max_n) and max_n > 0 do
    pids = Eval.resolve_live_players_apnap(state, player_subj, ctx, env)
    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
    gather_choose_and_untap_choices(state, pids, pred, max_n, [], events, cont)
  end

  defp step(
         state,
         [{:search_library, subj, filter_pred, opts} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
    LibraryActions.run_search_library(state, subj, filter_pred, opts, events, cont)
  end

  defp step(
         state,
         [{:look_top_and_pick, subj, count_expr, filter_pred, opts} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
    LibraryActions.run_look_top_and_pick(state, subj, count_expr, filter_pred, opts, events, cont)
  end

  # CR 701.22a–d / CR 701.20e: Simultaneous look, APNAP choice gathering across live
  # players, then simultaneous library reordering via `Preme.EventPipeline`.
  defp step(state, [{:scry, subj, count_expr} | rest], ctx, env, events, on_complete) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      {:ok, n} when n > 0 ->
        pids = Eval.resolve_live_players_apnap(state, subj, ctx, env)

        {looked_by_player, shown_events} = LibraryChoice.look(state, :scry, pids, n)
        {after_shown, emitted_shown} = EventPipeline.apply_all(state, shown_events)

        gather_scry_choices(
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
        # CR 701.22b / CR 608.2b: Scry <= 0 or :no_information is not a scry event.
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 701.8: Destroy resolved battlefield permanents simultaneously.
  defp step(state, [{:destroy, subj} | rest], ctx, env, events, on_complete) do
    step(state, [{:destroy, subj, %{}} | rest], ctx, env, events, on_complete)
  end

  defp step(state, [{:destroy, subj, opts} | rest], ctx, env, events, on_complete)
       when is_map(opts) do
    cbr? = Map.get(opts, :cant_be_regenerated?, false)

    destroy_events =
      state
      |> Eval.resolve_objects(subj, ctx, env)
      |> Enum.filter(fn oid ->
        match?(%{zone: :battlefield}, Map.get(state.objects, oid))
      end)
      |> Enum.map(fn oid ->
        %Events.DestroyPermanent{
          object_id: oid,
          reason: :effect,
          cant_be_regenerated?: cbr?
        }
      end)

    apply_and_step(state, destroy_events, rest, ctx, env, events, on_complete)
  end

  # CR 105.4 / CR 608.2b / CR 608.2d / CR 702.16a: Choose a color on resolution and grant
  # protection from that color to `subj` for `dur`. If `subj` is a targeted slot with no
  # remaining legal targets (CR 608.2b), skip the choice; non-targeted mass effects still
  # ask for a color even when no permanents currently match.
  defp step(
         state,
         [{:choose_color_and_grant_protection, subj, dur} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    ctrl = Map.fetch!(ctx, :controller_id)

    skip? =
      case subj do
        {:slot, _} -> Eval.resolve_objects(state, subj, ctx, env) == []
        _ -> false
      end

    if skip? or not ExecutionContext.live_player?(state, ctrl) do
      step(state, rest, ctx, env, events, on_complete)
    else
      {prompt_id, state} = GameState.allocate_prompt_id(state)
      src_oid = Map.get(ctx, :source_object_id)

      prompt = %Prompt{
        id: prompt_id,
        player_id: ctrl,
        kind: :choose_color,
        message: "Choose a color.",
        allow_mana_abilities?: false,
        options: %{
          object_id: src_oid,
          source_entity_id: ExecutionContext.resolve_source_entity_id(state, src_oid, ctx)
        },
        continuation:
          {__MODULE__, :handle_choose_color_for_protection,
           %{
             duration: dur,
             target: subj,
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }}
      }

      {:awaiting_input, ctrl, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
       events}
    end
  end

  # CR 701.19a / CR 614.8: Create a one-shot regeneration shield until end of turn
  # on each resolved battlefield permanent.
  defp step(state, [{:regenerate, subj} | rest], ctx, env, events, on_complete) do
    ctrl = Map.fetch!(ctx, :controller_id)
    src_oid = Map.get(ctx, :source_object_id)
    src_eid = ExecutionContext.resolve_source_entity_id(state, src_oid, ctx)
    src_name = resolve_source_name(state, src_oid, ctx)
    line = Map.get(ctx, :line)

    shield_events =
      state
      |> Eval.resolve_objects(subj, ctx, env)
      |> Enum.filter(fn oid ->
        match?(%{zone: :battlefield}, Map.get(state.objects, oid))
      end)
      |> Enum.map(fn oid ->
        eff = %ReplacementEffect{
          id: nil,
          controller_id: ctrl,
          source_object_id: src_oid,
          source_entity_id: src_eid,
          source_name: src_name,
          line: line,
          text: "Regenerate",
          kind: :replacement,
          timestamp: nil,
          duration: :until_end_of_turn,
          affected_object_ids: MapSet.new([oid]),
          pattern: :destroy,
          modification: :regenerate,
          one_shot?: true
        }

        %Events.RegisterReplacementEffect{effect: eff}
      end)

    apply_and_step(state, shield_events, rest, ctx, env, events, on_complete)
  end

  # CR 701.6: Counter resolved objects on the stack simultaneously.
  defp step(state, [{:counter_stack_object, subj} | rest], ctx, env, events, on_complete) do
    counter_events =
      state
      |> Eval.resolve_objects(subj, ctx, env)
      |> Enum.filter(fn oid ->
        match?(%{zone: :stack}, Map.get(state.objects, oid))
      end)
      |> Enum.map(fn oid ->
        %Events.CounterStackObject{object_id: oid}
      end)

    apply_and_step(state, counter_events, rest, ctx, env, events, on_complete)
  end

  # CR 702.62a / CR 400.7j: Exile resolved object(s), then put `count` time counters on
  # each exiled object and grant suspend if it is a card that doesn't already have suspend.
  defp step(state, [{:exile_and_suspend, subj, count} | rest], ctx, env, events, on_complete)
       when is_integer(count) and count > 0 do
    move_events =
      state
      |> Eval.resolve_objects(subj, ctx, env)
      |> Enum.flat_map(fn oid ->
        case Map.get(state.objects, oid) do
          %GameObject{owner_id: owner_id} ->
            [
              %Events.MoveZone{
                object_id: oid,
                to: :exile,
                controller_id: owner_id,
                reason: :effect,
                meta: %{face_down?: false}
              }
            ]

          _ ->
            []
        end
      end)

    if move_events == [] do
      step(state, rest, ctx, env, events, on_complete)
    else
      EventPipeline.apply_all_with_batch_events(
        state,
        move_events,
        {__MODULE__, :resume_after_exile_and_suspend,
         %{count: count, frames: rest, ctx: ctx, env: env, on_complete: on_complete}},
        events
      )
    end
  end

  # CR 701.6a / CR 614.15 / CR 702.62a: Counter resolved stack spell(s) with self-replacement
  # exiling them; if countered and exiled, put `count` time counters on each and grant suspend
  # if it doesn't already have suspend.
  defp step(state, [{:counter_and_suspend, subj, count} | rest], ctx, env, events, on_complete)
       when is_integer(count) and count > 0 do
    counter_events =
      state
      |> Eval.resolve_objects(subj, ctx, env)
      |> Enum.flat_map(fn oid ->
        case Map.get(state.objects, oid) do
          %GameObject{zone: :stack, kind: :card, owner_id: owner_id} ->
            [
              %Events.CounterStackObject{
                object_id: oid,
                move: %Events.MoveZone{
                  object_id: oid,
                  to: :exile,
                  controller_id: owner_id,
                  reason: :countered,
                  position: :top,
                  meta: %{face_down?: false}
                }
              }
            ]

          %GameObject{zone: :stack} ->
            [%Events.CounterStackObject{object_id: oid}]

          _ ->
            []
        end
      end)

    if counter_events == [] do
      step(state, rest, ctx, env, events, on_complete)
    else
      EventPipeline.apply_all_with_batch_events(
        state,
        counter_events,
        {__MODULE__, :resume_after_exile_and_suspend,
         %{count: count, frames: rest, ctx: ctx, env: env, on_complete: on_complete}},
        events
      )
    end
  end

  # CR 608.2c / CR 704.3 / CR 101.4: each player swaps graveyard and battlefield:
  # Phase 1: Each player exiles all `card_type` cards from their graveyard simultaneously;
  # Phase 2: Each player sacrifices all `card_type` permanents they control simultaneously;
  # Phase 3: Each player puts all cards they exiled in Phase 1 onto the battlefield simultaneously.
  defp step(state, [{:living_swap, card_type} | rest], ctx, env, events, on_complete) do
    chars_map = Characteristics.all(state)

    phase1_evs =
      state
      |> GameState.apnap_order()
      |> Enum.flat_map(fn pid ->
        state
        |> Zones.objects({:graveyard, pid})
        |> Enum.filter(fn obj ->
          obj.kind == :card and card_type in Map.fetch!(chars_map, obj.object_id).types
        end)
        |> Enum.map(fn obj ->
          %Events.MoveZone{
            object_id: obj.object_id,
            to: :exile,
            controller_id: obj.owner_id,
            reason: :effect,
            meta: %{face_down?: false}
          }
        end)
      end)

    meta = %{card_type: card_type, frames: rest, ctx: ctx, env: env, on_complete: on_complete}

    if phase1_evs == [] do
      resume_after_living_swap_exile(state, meta, events, [])
    else
      EventPipeline.apply_all_with_batch_events(
        state,
        phase1_evs,
        {__MODULE__, :resume_after_living_swap_exile, meta},
        events
      )
    end
  end

  # CR 701.40a–e / CR 701.58a–e: Manifest or cloak from top of library (one card at a time)
  # or from hand (choosing 1 card if hand is non-empty).
  defp step(state, [{:manifest, player_subj, source, opts} | rest], ctx, env, events, on_complete) do
    vm = %{frames: rest, ctx: ctx, env: env, events: events, on_complete: on_complete}
    step_manifest_or_cloak(state, :manifest, player_subj, source, opts, vm)
  end

  defp step(state, [{:cloak, player_subj, source} | rest], ctx, env, events, on_complete) do
    vm = %{frames: rest, ctx: ctx, env: env, events: events, on_complete: on_complete}
    step_manifest_or_cloak(state, :cloak, player_subj, source, %{}, vm)
  end

  # CR 701.62a–b: Manifest dread — look at top 2 cards of library, manifest one and put the
  # rest into graveyard (1 card: look + manifest directly; 0 cards: no-op), optionally attach {SELF}.
  defp step(state, [{:manifest_dread, player_subj, opts} | rest], ctx, env, events, on_complete) do
    pids = Eval.resolve_live_players_apnap(state, player_subj, ctx, env)

    run_manifest_dread_players(
      state,
      pids,
      opts,
      rest,
      ctx,
      env,
      events,
      on_complete
    )
  end

  # CR 701.3a–c / CR 702.6a: Attach resolved permanent to resolved host permanent.
  defp step(state, [{:attach_self, subj} | rest], ctx, env, events, on_complete) do
    step(state, [{:attach, :self, subj} | rest], ctx, env, events, on_complete)
  end

  defp step(state, [{:attach, src_subj, target_subj} | rest], ctx, env, events, on_complete) do
    src_oids =
      Movement.filter_live_battlefield(state, Eval.resolve_objects(state, src_subj, ctx, env))

    host_oids =
      state
      |> Eval.resolve_objects(target_subj, ctx, env)
      |> then(&Movement.filter_live_battlefield(state, &1))
      |> Enum.uniq()

    host_oids = legal_attach_choices(state, src_oids, host_oids)

    case {src_oids, host_oids} do
      {[_ | _], [host_oid]} ->
        attach_evs =
          Enum.map(src_oids, &%Events.AttachPermanent{object_id: &1, target_id: host_oid})

        apply_and_step(state, attach_evs, rest, ctx, env, events, on_complete)

      {[_ | _], [_first, _second | _]} ->
        cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
        prompt_choose_attach_host(state, src_oids, host_oids, events, cont)

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 701.14a–d / CR 120.8: Fight — both creatures must be live battlefield creatures;
  # each deals noncombat damage equal to its power simultaneously (<= 0 deals none).
  defp step(state, [{:fight, subj_a, subj_b} | rest], ctx, env, events, on_complete) do
    NoncombatDamage.fight(state, subj_a, subj_b, ctx, env)
    |> continue_effect(state, rest, ctx, env, events, on_complete)
  end

  # CR 114.1–114.4: Create an emblem in the command zone owned and controlled by `subj`.
  defp step(state, [{:create_emblem, subj, inner_ability} | rest], ctx, env, events, on_complete) do
    pids = Eval.resolve_live_players_apnap(state, subj, ctx, env)

    if pids == [] do
      step(state, rest, ctx, env, events, on_complete)
    else
      source_name = resolve_source_name(state, Map.get(ctx, :source_object_id), ctx)

      emblem_name =
        if is_binary(source_name) and source_name != "",
          do: "#{source_name} Emblem",
          else: "Emblem"

      create_events =
        Enum.map(pids, fn pid ->
          %Events.CreateEmblem{
            controller_id: pid,
            emblem_name: emblem_name,
            ability: inner_ability
          }
        end)

      apply_and_step(state, create_events, rest, ctx, env, events, on_complete)
    end
  end

  # CR 702.21a / CR 101.4: Counter target stack object unless player(s) pay optional cost (e.g. ward).
  defp step(
         state,
         [{:counter_unless_pays, payer_subj, costs, stack_subj} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    stack_oids =
      state
      |> Eval.resolve_objects(stack_subj, ctx, env)
      |> Enum.filter(&match?(%{zone: :stack}, Map.get(state.objects, &1)))

    pids = Eval.resolve_live_players_apnap(state, payer_subj, ctx, env)

    with {:ok, opt_costs} <- OptionalPayment.extract_optional_costs(costs) do
      # CR 800.4f / CR 118.12a: If no live payer exists to pay the cost, it is not paid.
      gather = %{
        remaining_pids: pids,
        payments: [],
        any_declined?: pids == [],
        costs: costs,
        mana_cost: opt_costs.mana,
        life_cost: opt_costs.life,
        opt_costs: opt_costs,
        stack_oids: stack_oids
      }

      step_counter_unless_pays(state, gather, rest, ctx, env, events, on_complete)
    end
  end

  # CR 611.2c: Register a floating continuous effect with its affected object set locked at resolution.
  # Player-scoped floating continuous effect (e.g. "you have no
  # maximum hand size for the rest of the game").
  defp step(
         state,
         [
           {:register_effect, :continuous,
            %{duration: duration, filter: {:player, _} = player_filter, modifications: mods}}
           | rest
         ],
         ctx,
         env,
         events,
         on_complete
       ) do
    case resolve_registration_mods(state, mods, ctx, env) do
      :no_player ->
        step(state, rest, ctx, env, events, on_complete)

      {:ok, resolved_mods} ->
        src_oid = Map.get(ctx, :source_object_id)

        effect = %ContinuousEffect{
          id: nil,
          timestamp: nil,
          controller_id: Map.fetch!(ctx, :controller_id),
          source_object_id: src_oid,
          source_entity_id: ExecutionContext.resolve_source_entity_id(state, src_oid, ctx),
          source_name: resolve_source_name(state, src_oid, ctx),
          source_line: Map.get(ctx, :line),
          duration: duration,
          filter: player_filter,
          affected_object_ids: nil,
          modifications: resolved_mods
        }

        {next_state, emitted} =
          EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{effect: effect})

        step_after_emission(next_state, emitted, rest, ctx, env, events, on_complete)
    end
  end

  defp step(
         state,
         [
           {:register_effect, :continuous,
            %{duration: duration, target: {:player, _} = player_filter, modifications: mods}}
           | rest
         ],
         ctx,
         env,
         events,
         on_complete
       ) do
    step(
      state,
      [
        {:register_effect, :continuous,
         %{duration: duration, filter: player_filter, modifications: mods}}
        | rest
      ],
      ctx,
      env,
      events,
      on_complete
    )
  end

  defp step(
         state,
         [
           {:register_effect, :continuous,
            %{duration: duration, unclaimed_next_spell_filter: pred, modifications: mods}}
           | rest
         ],
         ctx,
         env,
         events,
         on_complete
       ) do
    case resolve_registration_mods(state, mods, ctx, env) do
      :no_player ->
        step(state, rest, ctx, env, events, on_complete)

      {:ok, resolved_mods} ->
        src_oid = Map.get(ctx, :source_object_id)

        effect = %ContinuousEffect{
          id: nil,
          timestamp: nil,
          controller_id: Map.fetch!(ctx, :controller_id),
          source_object_id: src_oid,
          source_entity_id: ExecutionContext.resolve_source_entity_id(state, src_oid, ctx),
          source_name: resolve_source_name(state, src_oid, ctx),
          source_line: Map.get(ctx, :line),
          duration: duration,
          filter: nil,
          unclaimed_next_spell_filter: pred,
          affected_object_ids: nil,
          modifications: resolved_mods
        }

        {next_state, emitted} =
          EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{effect: effect})

        step_after_emission(next_state, emitted, rest, ctx, env, events, on_complete)
    end
  end

  # CR 702.85a: Cascade exiles cards from the top of controller's library until a nonland card
  # with strictly lesser mana value is exiled (or the library is empty), offers a free cast of
  # that card, and puts all remaining exiled cards on the bottom of the library in random order.
  defp step(state, [{:cascade, subj} | rest], ctx, env, events, on_complete) do
    pid = Map.fetch!(ctx, :controller_id)

    if ExecutionContext.live_player?(state, pid) do
      spell_mv = cascade_spell_mana_value(state, subj, ctx, env)

      step_cascade_exile(
        state,
        pid,
        spell_mv,
        [],
        rest,
        ctx,
        env,
        events,
        on_complete
      )
    else
      step(state, rest, ctx, env, events, on_complete)
    end
  end

  defp step(
         state,
         [{:cascade_bottom_rest, pid, exiled_oids} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    still_exiled =
      Enum.filter(exiled_oids, fn oid ->
        match?(%GameObject{zone: :exile}, Map.get(state.objects, oid))
      end)

    if still_exiled == [] or not ExecutionContext.live_player?(state, pid) do
      step(state, rest, ctx, env, events, on_complete)
    else
      # CR 702.85a: Move cards to the bottom of their owner's library in deterministic
      # unshuffled order first (pausably via EventPipeline), then randomize via
      # LibraryBottomPut(random?: true) so the public MoveZone stream never discloses
      # the secret random bottom order.
      moves =
        Enum.map(still_exiled, fn oid ->
          obj = Map.fetch!(state.objects, oid)

          %Events.MoveZone{
            object_id: oid,
            to: {:library, obj.owner_id},
            controller_id: obj.owner_id,
            reason: :cascade,
            position: :bottom
          }
        end)

      EventPipeline.apply_all_with_batch_events(
        state,
        moves,
        {__MODULE__, :resume_cascade_bottom_moves,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}},
        events
      )
    end
  end

  defp step(
         state,
         [
           {:register_effect, :continuous,
            %{duration: duration, target: subj, modifications: mods}}
           | rest
         ],
         ctx,
         env,
         events,
         on_complete
       ) do
    oids = Eval.resolve_objects(state, subj, ctx, env)
    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

    if Enum.any?(mods, &match?({:layer2, {:set_controller, :chosen_opponent}}, &1)) do
      step_register_chosen_opponent_control(state, oids, duration, subj, mods, events, cont)
    else
      step_register_continuous_target(state, oids, duration, subj, mods, events, cont)
    end
  end

  # CR 614.1 / CR 615.1 / CR 611.2c: Only lock in named objects.
  # A global prevention effect also covers damage from later entrants.
  defp step(
         state,
         [
           {:register_effect, :replacement,
            %{duration: duration, affected: subj, kind: kind, pattern: pattern, modification: mod}}
           | rest
         ],
         ctx,
         env,
         events,
         on_complete
       ) do
    case replacement_scope(state, subj, ctx, env) do
      :empty ->
        step(state, rest, ctx, env, events, on_complete)

      affected ->
        src_oid = Map.get(ctx, :source_object_id)
        source_name = resolve_source_name(state, src_oid, ctx)

        effect = %ReplacementEffect{
          controller_id: Map.fetch!(ctx, :controller_id),
          source_object_id: src_oid,
          source_entity_id: ExecutionContext.resolve_source_entity_id(state, src_oid, ctx),
          source_name: source_name,
          line: Map.get(ctx, :line),
          # The normalized text of the spell or ability that created it: effects from one
          # text (two copies of a card) are interchangeable (CR 616.1). With no text the
          # effect is never treated as interchangeable.
          text: Map.get(ctx, :text),
          kind: kind,
          duration: duration,
          affected_object_ids: affected,
          pattern: pattern,
          modification: mod
        }

        {next_state, emitted} =
          EventPipeline.apply_event(state, %Events.RegisterReplacementEffect{effect: effect})

        step_after_emission(next_state, emitted, rest, ctx, env, events, on_complete)
    end
  end

  # CR 615.1 / CR 615.7 / CR 615.11: Register finite prevention shield(s) for recipients or sources.
  defp step(
         state,
         [{:register_effect, :prevention, spec} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    shield_events = build_prevention_shield_events(state, spec, ctx, env)

    {next_state, emitted} =
      Enum.reduce(shield_events, {state, []}, fn ev, {st, acc} ->
        {st2, em} = EventPipeline.apply_event(st, ev)
        {st2, acc ++ em}
      end)

    step_after_emission(next_state, emitted, rest, ctx, env, events, on_complete)
  end

  # CR 603.7g: Sacrifice each resolved permanent by its current controller (even after control changes).
  defp step(state, [{:sacrifice_by_controller, subj} | rest], ctx, env, events, on_complete) do
    chars_map = Characteristics.all(state)

    sac_events =
      state
      |> Eval.resolve_objects(subj, ctx, env)
      |> Enum.flat_map(fn oid ->
        with %GameObject{zone: :battlefield, owner_id: owner_id} <- Map.get(state.objects, oid),
             %Characteristics{controller_id: cur_ctrl} <- Map.get(chars_map, oid),
             true <- ExecutionContext.live_player?(state, cur_ctrl) do
          [
            %Events.MoveZone{
              object_id: oid,
              to: {:graveyard, owner_id},
              controller_id: owner_id,
              reason: :sacrifice,
              position: :top
            }
          ]
        else
          _ -> []
        end
      end)

    apply_and_step(state, sac_events, rest, ctx, env, events, on_complete)
  end

  # CR 603.7a / CR 603.7d–e: Create a delayed triggered ability ("When you next cast ...
  # this turn", "at the beginning of the next end step", upkeep, end of combat, cleanup, dies);
  # its source and controller are those of the resolving spell or ability.
  defp step(state, [{:create_delayed_trigger, spec} | rest], ctx, env, events, on_complete) do
    ctrl = Map.fetch!(ctx, :controller_id)
    tracked_oids = collect_delayed_trigger_tracked_oids(state, spec, ctx, env)

    requires_tracking? =
      Map.has_key?(spec, :tracked_var) or Map.get(spec, :tracked_source) != nil or
        Map.get(spec, :tracked_subject) != nil

    if not ExecutionContext.live_player?(state, ctrl) or
         (requires_tracking? and tracked_oids == []) do
      step(state, rest, ctx, env, events, on_complete)
    else
      src_oid = Map.get(ctx, :source_object_id)
      resolved_effect = Bindings.capture_integers(spec.body.effect, env)

      eff = effective_delayed_trigger_opts(spec)

      min_turn =
        case Map.get(spec, :min_turn_offset) do
          n when is_integer(n) and n > 0 -> state.turn_number + n
          _ -> nil
        end

      dt = %DelayedTrigger{
        controller_id: ctrl,
        source_object_id: src_oid,
        source_entity_id: ExecutionContext.resolve_source_entity_id(state, src_oid, ctx),
        source_name: resolve_source_name(state, src_oid, ctx),
        line: nil,
        text: Map.get(spec.body, :text),
        event: spec.event,
        filter: eff.filter,
        targets: Map.get(spec.body, :targets, []),
        effect: resolved_effect,
        tracked_object_ids: tracked_oids,
        x_value: Map.get(ctx, :x_value),
        min_turn: min_turn,
        once?: eff.once?,
        expires: eff.expires
      }

      {next_state, emitted} =
        EventPipeline.apply_event(state, %Events.CreateDelayedTrigger{delayed_trigger: dt})

      step_after_emission(next_state, emitted, rest, ctx, env, events, on_complete)
    end
  end

  # CR 106.6a / CR 605.1a: Add mana, each unit carrying its own delayed trigger "When that
  # mana is spent to cast ..." (still a mana ability: no target, adds mana).
  defp step(
         state,
         [{:add_mana_tracked, mana_map, mult_expr, spec} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when is_map(mana_map) do
    pid = Map.fetch!(ctx, :controller_id)

    case {ExecutionContext.live_player?(state, pid),
          Eval.eval_int_checked(state, mult_expr, ctx, env)} do
      {true, {:ok, factor}} when factor > 0 ->
        src_oid = Map.get(ctx, :source_object_id)

        units =
          for {mt, n} <- Enum.sort(mana_map), _ <- 1..(n * factor)//1, do: mt

        {state, batch} =
          Enum.reduce(units, {state, []}, fn mt, {acc, acc_evs} ->
            {id, acc} = GameState.allocate_effect_id(acc)

            dt = %DelayedTrigger{
              id: id,
              controller_id: pid,
              source_object_id: src_oid,
              source_entity_id: ExecutionContext.resolve_source_entity_id(acc, src_oid, ctx),
              source_name: resolve_source_name(acc, src_oid, ctx),
              line: nil,
              text: Map.get(spec.body, :text),
              event: {:mana_spent, id},
              filter: spec.filter,
              targets: Map.get(spec.body, :targets, []),
              effect: spec.body.effect,
              x_value: Map.get(ctx, :x_value)
            }

            {acc,
             acc_evs ++
               [
                 %Events.CreateDelayedTrigger{delayed_trigger: dt},
                 %Events.AddMana{
                   player_id: pid,
                   mana_type: mt,
                   amount: 1,
                   source_id: src_oid,
                   tag: id
                 }
               ]}
          end)

        {next_state, emitted} = EventPipeline.apply_all(state, batch)
        step_after_emission(next_state, emitted, rest, ctx, env, events, on_complete)

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 707.10: Copy a spell (from its last-known information if it has left the stack),
  # optionally `count` times (0 copies is a no-op). Each copy repeats the original's choices
  # and is put onto the stack without being cast; with `new_targets?`, the player may choose
  # new targets for each copy independently (CR 707.10c).
  defp step(state, [{:copy_spell, subj, opts} | rest], ctx, env, events, on_complete) do
    controller = Map.fetch!(ctx, :controller_id)
    count = eval_copy_spell_count(state, opts, ctx, env)

    case Copy.resolve_original_spell_for_copy(state, subj, count, ctx, env) do
      {orig_oid, base, sd, copy_flags} ->
        copy_template = Copy.build_spell_copy_template(orig_oid, base, sd, controller, copy_flags)
        cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

        create_spell_copies(
          state,
          copy_template,
          count,
          effective_copy_spell_opts(opts).new_targets?,
          events,
          cont
        )

      nil ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 702.26b: An effect can only phase out a permanent still on the battlefield.
  defp step(state, [{:phase_out, subj} | rest], ctx, env, events, on_complete) do
    phase_events =
      for oid <- Eval.resolve_objects(state, subj, ctx, env),
          match?(%GameObject{zone: :battlefield}, state.objects[oid]),
          do: %Events.PhaseOut{object_id: oid}

    apply_and_step(state, phase_events, rest, ctx, env, events, on_complete)
  end

  # CR 605.1a: Use the effective land types and abilities, regardless of whether
  # the player could currently activate any of those mana abilities.
  defp step(state, [{:tap_mana_lands, subj} | rest], ctx, env, events, on_complete) do
    players = Eval.resolve_live_players_apnap(state, subj, ctx, env)
    chars = Characteristics.all(state)

    taps =
      for obj <- Zones.objects(state, :battlefield),
          not obj.tapped?,
          land = Map.fetch!(chars, obj.object_id),
          land.controller_id in players,
          :land in land.types,
          Enum.any?(land.abilities, &Characteristics.mana_ability?/1),
          do: %Events.TapPermanent{object_id: obj.object_id, player_id: land.controller_id}

    apply_and_step(state, taps, rest, ctx, env, events, on_complete)
  end

  defp step(state, [{:lose_unspent_mana, subj} | rest], ctx, env, events, on_complete) do
    losses =
      for pid <- Eval.resolve_live_players_apnap(state, subj, ctx, env),
          do: %Events.EmptyManaPool{player_id: pid, reason: :effect}

    apply_and_step(state, losses, rest, ctx, env, events, on_complete)
  end

  # CR 701.21a: Tap each resolved untapped battlefield permanent.
  defp step(state, [{:tap, subj} | rest], ctx, env, events, on_complete) do
    taps =
      state
      |> Eval.resolve_objects(subj, ctx, env)
      |> Enum.filter(
        &match?(%GameObject{zone: :battlefield, tapped?: false}, Map.get(state.objects, &1))
      )
      |> Enum.map(
        &%Events.TapPermanent{object_id: &1, player_id: Map.fetch!(ctx, :controller_id)}
      )

    apply_and_step(state, taps, rest, ctx, env, events, on_complete)
  end

  # CR 701.26a: Untap each object (each untap still passes through replacement effects,
  # such as stun counters, CR 122.1d).
  defp step(state, [{:untap, subj} | rest], ctx, env, events, on_complete) do
    untaps =
      state
      |> Eval.resolve_objects(subj, ctx, env)
      |> Enum.filter(
        &match?(%GameObject{zone: :battlefield, tapped?: true}, Map.get(state.objects, &1))
      )
      |> Enum.map(
        &%Events.UntapPermanent{object_id: &1, player_id: Map.fetch!(ctx, :controller_id)}
      )

    apply_and_step(state, untaps, rest, ctx, env, events, on_complete)
  end

  # CR 502.3 / CR 611.2a: Object-specific one-shot "doesn't untap during its controller's /
  # your next untap step" continuous effect(s).
  defp step(state, [{:skip_next_untap, subj, mode} | rest], ctx, env, events, on_complete)
       when mode in [:controllers_next, :your_next] do
    bf_oids =
      state
      |> Eval.resolve_objects(subj, ctx, env)
      |> Enum.filter(&match?(%GameObject{zone: :battlefield}, Map.get(state.objects, &1)))
      |> Enum.uniq()

    reg_events =
      case {mode, bf_oids} do
        {_, []} ->
          []

        {:controllers_next, oids} ->
          base_eff =
            build_base_continuous_effect(state, {:until_next_untap_step, :any_controller}, ctx)

          Enum.map(oids, fn oid ->
            %Events.RegisterContinuousEffect{
              effect: %{
                base_eff
                | affected_object_ids: MapSet.new([oid]),
                  modifications: [{:rule, :doesnt_untap_in_untap_step}]
              }
            }
          end)

        {:your_next, oids} ->
          ctrl = Map.fetch!(ctx, :controller_id)

          base_eff =
            build_base_continuous_effect(state, {:until_next_untap_step, {:player, ctrl}}, ctx)

          [
            %Events.RegisterContinuousEffect{
              effect: %{
                base_eff
                | affected_object_ids: MapSet.new(oids),
                  modifications: [{:rule, :doesnt_untap_in_untap_step}]
              }
            }
          ]
      end

    apply_reg_events_and_step(state, reg_events, rest, ctx, env, events, on_complete)
  end

  # CR 502.3 / CR 611.2c / CR 613.11: Rule-modifying mass skip-next-untap ("Lands you control
  # don't untap during your next untap step") dynamically evaluates filter at untap time.
  defp step(
         state,
         [{:skip_next_untap_mass, {:objects_in, :battlefield, pred}, :your_next} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    ctrl = Map.fetch!(ctx, :controller_id)
    bound_filter = bind_controller_in_predicate(pred, ctrl)
    base_eff = build_base_continuous_effect(state, {:until_next_untap_step, {:player, ctrl}}, ctx)

    reg_events = [
      %Events.RegisterContinuousEffect{
        effect: %{
          base_eff
          | affected_object_ids: nil,
            filter: bound_filter,
            modifications: [{:rule, :doesnt_untap_in_untap_step}]
        }
      }
    ]

    apply_reg_events_and_step(state, reg_events, rest, ctx, env, events, on_complete)
  end

  # CR 502.3 / CR 611.2c / CR 109.5: Rule-modifying mass skip-next-untap for a targeted player
  # ("Lands target player controls don't untap during their next untap step"). Preserves
  # `controller_id: ctx.controller_id` while filtering by `{:controller, {:player, target_pid}}`.
  defp step(
         state,
         [{:skip_next_untap_mass_player, {type_pred, player_subj}} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    target_pids = Eval.resolve_live_players_apnap(state, player_subj, ctx, env)

    reg_events =
      Enum.map(target_pids, fn target_pid ->
        base_eff =
          build_base_continuous_effect(
            state,
            {:until_next_untap_step, {:player, target_pid}},
            ctx
          )

        %Events.RegisterContinuousEffect{
          effect: %{
            base_eff
            | affected_object_ids: nil,
              filter: {:and, [:permanent, type_pred, {:controller, {:player, target_pid}}]},
              modifications: [{:rule, :doesnt_untap_in_untap_step}]
          }
        }
      end)

    apply_reg_events_and_step(state, reg_events, rest, ctx, env, events, on_complete)
  end

  # CR 701.21a / CR 101.4: Gather sacrifice choices from each resolved player in APNAP
  # order before sacrificing all chosen permanents simultaneously.
  defp step(
         state,
         [{:choose_and_sacrifice, player_subj, pred, count_expr} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      {:ok, n} when n > 0 ->
        pids = Eval.resolve_live_players_apnap(state, player_subj, ctx, env)
        cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
        gather_sacrifice_choices(state, pids, pred, n, [], events, cont)

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 406.1: Exile the top N cards of each resolved player's library simultaneously.
  # No CardsShown event (exile is public); empty library exiles 0 cards without loss.
  defp step(state, [{:exile_top, subj, :all} | rest], ctx, env, events, on_complete) do
    pids = Eval.resolve_live_players_apnap(state, subj, ctx, env)
    moves = Enum.flat_map(pids, &exile_top_events_for_player(state, &1, :all))
    apply_and_step(state, moves, rest, ctx, env, events, on_complete)
  end

  defp step(state, [{:exile_top, player_subj, count_expr} | rest], ctx, env, events, on_complete) do
    case Eval.eval_int_checked(state, count_expr, ctx, env) do
      {:ok, n} when n > 0 ->
        pids = Eval.resolve_live_players_apnap(state, player_subj, ctx, env)
        exile_events = Enum.flat_map(pids, &exile_top_events_for_player(state, &1, n))
        apply_and_step(state, exile_events, rest, ctx, env, events, on_complete)

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 701.20a / CR 701.20c / CR 101.4: Reveal all cards in each resolved live player's
  # hand in APNAP order to all players.
  defp step(state, [{:reveal_hand, subj} | rest], ctx, env, events, on_complete) do
    pids = Eval.resolve_live_players_apnap(state, subj, ctx, env)

    reveal_evs =
      Enum.flat_map(pids, fn pid ->
        entity_ids = Permissions.hand_entity_ids(state, Zones.ids(state, {:hand, pid}))

        if entity_ids != [] do
          [
            %Events.CardsShown{
              entity_ids: entity_ids,
              viewers: state.turn_order,
              reason: :reveal
            }
          ]
        else
          []
        end
      end)

    apply_and_step(state, reveal_evs, rest, ctx, env, events, on_complete)
  end

  # CR 702.170a–d: Choose up to N matching cards from hand, exile them face up as plotted
  # (emitting `BecamePlotted` via `EventPipeline` Stage 2).
  defp step(
         state,
         [{:choose_exile_from_hand_and_plot, subj, filter, opts} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when is_map(opts) do
    up_to = Map.get(opts, :up_to, 1)

    case Eval.resolve_live_players_apnap(state, subj, ctx, env) do
      [pid | more_pids] when is_integer(up_to) and up_to > 0 ->
        tail =
          if more_pids == [],
            do: rest,
            else: [
              {:choose_exile_from_hand_and_plot, {:player_list, more_pids}, filter, opts} | rest
            ]

        candidates = ObjectChoices.matching_hand_candidates(state, pid, filter, ctx)

        if candidates == [] do
          step(state, tail, ctx, env, events, on_complete)
        else
          player = Map.fetch!(state.players, pid)
          {prompt_id, state} = GameState.allocate_prompt_id(state)
          max_pick = min(up_to, length(candidates))

          prompt = %Prompt{
            id: prompt_id,
            player_id: pid,
            kind: :choose_objects,
            message:
              "#{player.name}: Choose up to #{max_pick} card(s) from hand to exile and plot.",
            allow_mana_abilities?: false,
            options: %{
              candidates: candidates,
              min: 0,
              max: max_pick,
              reason: :choose_exile_plot,
              zone: {:hand, pid}
            },
            continuation:
              {__MODULE__, :handle_choose_exile_and_plot,
               %{
                 player_id: pid,
                 candidates: candidates,
                 max: max_pick,
                 frames: tail,
                 ctx: ctx,
                 env: env,
                 on_complete: on_complete
               }}
          }

          {:awaiting_input, pid, prompt,
           %{state | priority_player_id: nil, pending_prompt: prompt}, events}
        end

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 608.2g / CR 118.9: Cast spells from resolved exiled or hand cards while resolving.
  defp step(
         state,
         [{:cast_from_objects, player_subj, obj_subj, opts} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    pids = Eval.resolve_live_players_apnap(state, player_subj, ctx, env)
    candidate_oids = Eval.resolve_objects(state, obj_subj, ctx, env)

    case pids do
      [pid | more_pids] ->
        next_frames =
          if more_pids == [],
            do: rest,
            else: [{:cast_from_objects, {:player_list, more_pids}, obj_subj, opts} | rest]

        cont = %{frames: next_frames, ctx: ctx, env: env, on_complete: on_complete}
        prompt_cast_from_exile(state, pid, candidate_oids, opts, events, cont)

      [] ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 603.12 / CR 118.12: Optional cost payment during resolution with a reflexive
  # triggered ability ("you may pay {X}. When you do, ...").
  defp step(
         state,
         [{:may_pay_cost, payer_subj, costs, {:reflexive_trigger, body}} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    pids = Eval.resolve_live_players_apnap(state, payer_subj, ctx, env)

    with {:ok, opt_costs} <- OptionalPayment.extract_optional_costs(costs) do
      step(
        state,
        [{:may_pay_reflexive_players, pids, [], costs, opt_costs, body} | rest],
        ctx,
        env,
        events,
        on_complete
      )
    end
  end

  defp step(
         state,
         [{:may_pay_reflexive_players, [], paid_entries, _costs, _opt_costs, body} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    commit_may_pay_reflexive_batch(
      state,
      Enum.reverse(paid_entries),
      body,
      rest,
      ctx,
      env,
      events,
      on_complete
    )
  end

  defp step(
         state,
         [
           {:may_pay_reflexive_players, [payer_id | more_pids], paid_entries, costs, opt_costs,
            body}
           | rest
         ],
         ctx,
         env,
         events,
         on_complete
       ) do
    if ExecutionContext.live_player?(state, payer_id) do
      mana_cost = opt_costs.mana
      life_cost = opt_costs.life
      has_x? = ManaCost.has_x?(mana_cost)
      has_mana? = has_x? or not ManaCost.zero?(mana_cost)
      player = Map.fetch!(state.players, payer_id)

      non_mana_payable? =
        OptionalPayment.optional_non_mana_payable?(state, payer_id, opt_costs, ctx)

      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: payer_id,
        kind: :pay_optional_cost,
        message: "#{player.name}: Choose whether to pay optional cost.",
        allow_mana_abilities?: has_mana?,
        options: %{
          cost: costs,
          mana_cost: mana_cost,
          has_x?: has_x?,
          life_cost: life_cost,
          non_mana_payable?: non_mana_payable?,
          pool: ManaPool.non_zero_map(player.mana_pool),
          usable_pool:
            ManaPool.usable_mana(player.mana_pool, %{kind: :optional_cost, chars: nil}),
          usable_snow_pool:
            ManaPool.usable_snow_by_type(player.mana_pool, %{kind: :optional_cost, chars: nil}),
          reason: :may_pay_cost
        },
        continuation:
          {__MODULE__, :handle_may_pay_cost,
           %{
             costs: costs,
             mana_cost: mana_cost,
             has_x?: has_x?,
             life_cost: life_cost,
             opt_costs: opt_costs,
             spend_context: %{kind: :optional_cost, chars: nil},
             reflexive_body: body,
             more_pids: more_pids,
             paid_entries: paid_entries,
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }}
      }

      {:awaiting_input, payer_id, prompt,
       %{state | priority_player_id: nil, pending_prompt: prompt}, events}
    else
      step(
        state,
        [{:may_pay_reflexive_players, more_pids, paid_entries, costs, opt_costs, body} | rest],
        ctx,
        env,
        events,
        on_complete
      )
    end
  end

  # CR 118.12 / CR 118.12a / CR 101.4: Optional cost payment during resolution with direct
  # `if_paid` / `if_not_paid` branches: gather all players' choices in APNAP order before
  # applying costs and executing bound outcomes simultaneously.
  defp step(
         state,
         [
           {:may_pay_cost, payer_subj, costs,
            %{if_paid: paid_op, if_not_paid: not_paid_op} = branch_spec}
           | rest
         ],
         ctx,
         env,
         events,
         on_complete
       ) do
    all_resolved = Eval.resolve_players(state, payer_subj, ctx, env)
    pids = Eval.resolve_live_players_apnap(state, payer_subj, ctx, env)
    lost_payers = Enum.reject(all_resolved, &ExecutionContext.live_player?(state, &1))
    ctrl = Map.get(ctx, :controller_id)

    # CR 107.3: Use X announced for the spell, including zero. Its target's
    # controller only decides whether to pay that fixed amount.
    costs =
      Enum.map(costs, fn
        {:mana, :chosen_x} -> {:mana, ManaCost.substitute_x(%{X: 1}, ctx[:x_value] || 0)}
        other -> other
      end)

    bind_players? =
      case effective_may_pay_opts(branch_spec).bind_players? do
        flag when is_boolean(flag) ->
          flag

        :auto_for_non_controller_or_multi_player ->
          length(pids) > 1 or match?([only] when only != ctrl, pids)
      end

    step(
      state,
      [
        {:may_pay_branch_players, pids, costs, paid_op, not_paid_op, {bind_players?, payer_subj},
         [], lost_payers, []}
        | rest
      ],
      ctx,
      env,
      events,
      on_complete
    )
  end

  defp step(
         state,
         [
           {:may_pay_branch_players, [], _costs, paid_op, not_paid_op, bind_players?, paid_pids,
            unpaid_pids, payment_events}
           | rest
         ],
         ctx,
         env,
         events,
         on_complete
       ) do
    # CR 104.3a / CR 118.3 / CR 118.12 / CR 800.4a / CR 800.4f / CR 701.21a:
    # Filter out players who left the game while other players were answering prompts, and
    # verify via Characteristics that every deferred sacrifice/discard is still payable by its
    # payer. If any deferred payment event for a payer fails validation, drop all payment events
    # for that payer, exclude them from `paid_list`, and (if still live) move them to `unpaid_list`.
    {live_payment_events, dropped_payers} =
      OptionalPayment.filter_deferred_payment_events(state, payment_events)

    {live_paid_candidates, lost_paid_payers} =
      paid_pids |> Enum.reverse() |> Enum.split_with(&ExecutionContext.live_player?(state, &1))

    {paid_list, failed_live_payers} =
      Enum.split_with(live_paid_candidates, &(not MapSet.member?(dropped_payers, &1)))

    all_unpaid = unpaid_pids ++ failed_live_payers ++ lost_paid_payers
    unpaid_set = MapSet.new(all_unpaid)

    unpaid_list =
      state
      |> GameState.apnap_order(include_lost?: false)
      |> Enum.filter(&MapSet.member?(unpaid_set, &1))

    # CR 800.4f: If a required payer left the game, their cost is not paid; when the
    # `if_not_paid` branch does not target the lost payer (e.g. counters a spell or
    # sacrifices a permanent), it still executes.
    {bind?, orig_subj} = OptionalPayment.unpack_bind_spec(bind_players?)
    any_lost_unpaid? = Enum.any?(all_unpaid, &(not ExecutionContext.live_player?(state, &1)))

    unpaid_branch_frames =
      if unpaid_list == [] and any_lost_unpaid? and not bind? and not is_nil(not_paid_op) and
           not PlayerBinding.explicit_payer?(not_paid_op, orig_subj) do
        [not_paid_op]
      else
        OptionalPayment.build_may_pay_branch_frame(unpaid_list, not_paid_op, bind_players?)
      end

    next_frames =
      OptionalPayment.build_may_pay_branch_frame(paid_list, paid_op, bind_players?) ++
        unpaid_branch_frames ++ rest

    if live_payment_events == [] do
      step(state, next_frames, ctx, env, events, on_complete)
    else
      apply_and_step(state, live_payment_events, next_frames, ctx, env, events, on_complete)
    end
  end

  defp step(
         state,
         [
           {:may_pay_branch_players, [payer_id | more_pids], costs, paid_op, not_paid_op,
            bind_players?, paid_pids, unpaid_pids, payment_events}
           | rest
         ],
         ctx,
         env,
         events,
         on_complete
       ) do
    # CR 104.3a / CR 800.4a: Never prompt a player who has already left the game.
    if ExecutionContext.live_player?(state, payer_id) do
      branch_acc = %{
        more_pids: more_pids,
        costs: costs,
        if_paid: paid_op,
        if_not_paid: not_paid_op,
        bind_players?: bind_players?,
        paid_pids: paid_pids,
        unpaid_pids: unpaid_pids,
        payment_events: payment_events
      }

      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

      case costs do
        [{:discard, pred, count}] when is_integer(count) and count > 0 ->
          start_optional_discard_cost(state, payer_id, pred, count, branch_acc, events, cont)

        [{:sacrifice, pred, count}] when is_integer(count) and count > 0 ->
          start_optional_sacrifice_cost(state, payer_id, pred, count, branch_acc, events, cont)

        _ ->
          start_optional_mana_life_cost(state, payer_id, costs, branch_acc, events, cont)
      end
    else
      # CR 800.4f: a queued payer who has left the game has not paid — record them as
      # unpaid so `any_lost_unpaid?` still runs a non-payer-bound `if_not_paid` at settlement.
      step(
        state,
        [
          {:may_pay_branch_players, more_pids, costs, paid_op, not_paid_op, bind_players?,
           paid_pids, [payer_id | unpaid_pids], payment_events}
          | rest
        ],
        ctx,
        env,
        events,
        on_complete
      )
    end
  end

  # CR 608.2d / CR 101.4: Gather choices from each resolved player in APNAP order
  # before moving all chosen objects simultaneously.
  defp step(
         state,
         [{:choose_and_move, player_subj, from_zone, pred, dest, opts} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when from_zone in [:your_graveyard, :your_hand, :battlefield] and is_map(opts) do
    pids = Eval.resolve_live_players_apnap(state, player_subj, ctx, env)
    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

    gather_choose_and_move_choices(
      state,
      pids,
      {from_zone, pred, dest, opts},
      [],
      events,
      cont
    )
  end

  # CR 700.3: Look at top N cards, separate into face-down and face-up piles, opponent picks.
  defp step(
         state,
         [{:look_top_and_pile_split, chooser_subj, opp_subj, count_expr, opts} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

    LibraryActions.run_look_top_and_pile_split(
      state,
      chooser_subj,
      opp_subj,
      count_expr,
      opts,
      events,
      cont
    )
  end

  # CR 701.20: Reveal cards from the top of library until matching pred, then move to dest.
  defp step(
         state,
         [{:reveal_until_and_move, player_subj, pred, dest} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
    LibraryActions.run_reveal_until_and_move(state, player_subj, pred, dest, events, cont)
  end

  # CR 115.7a: Change the target of a stack object (mandatory if another legal target exists;
  # unchanged without prompting if none exists).
  defp step(state, [{:retarget, obj_subj, :change_all} | rest], ctx, env, events, on_complete) do
    pid = Map.fetch!(ctx, :controller_id)

    with true <- ExecutionContext.live_player?(state, pid),
         [target_oid | _] <- Eval.resolve_objects(state, obj_subj, ctx, env),
         {:ok, opts} <- Targeting.build_retarget_options(state, target_oid) do
      player = Map.fetch!(state.players, pid)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: pid,
        kind: :retarget_stack_object,
        message: "#{player.name}: Choose a new target.",
        allow_mana_abilities?: false,
        options:
          Map.merge(opts, %{
            source_object_id: Map.get(ctx, :source_object_id),
            source_entity_id: Map.get(ctx, :source_entity_id)
          }),
        continuation:
          {__MODULE__, :handle_retarget_stack_object,
           %{
             target_stack_oid: target_oid,
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }}
      }

      {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
       events}
    else
      _ -> step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 701.10c: Double a creature's power by adding +P/+0 (negative power adds -|P|/+0).
  defp step(state, [{:double_power, obj_subj, dur} | rest], ctx, env, events, on_complete) do
    oids =
      state
      |> Eval.resolve_objects(obj_subj, ctx, env)
      |> Enum.filter(&match?(%GameObject{zone: :battlefield}, Map.get(state.objects, &1)))

    src_oid = Map.get(ctx, :source_object_id)
    source_name = resolve_source_name(state, src_oid, ctx)
    source_eid = ExecutionContext.resolve_source_entity_id(state, src_oid, ctx)
    ctrl = Map.fetch!(ctx, :controller_id)

    reg_events =
      Enum.flat_map(oids, fn oid ->
        case Characteristics.get(state, oid) do
          {:ok, %{power: p}} when is_integer(p) and p != 0 ->
            eff = %ContinuousEffect{
              id: nil,
              timestamp: nil,
              controller_id: ctrl,
              source_object_id: src_oid,
              source_entity_id: source_eid,
              source_name: source_name,
              source_line: Map.get(ctx, :line),
              duration: dur,
              affected_object_ids: MapSet.new([oid]),
              modifications: [{:layer7c, {:modify_pt, {p, 0}}}]
            }

            [%Events.RegisterContinuousEffect{effect: eff}]

          _ ->
            []
        end
      end)

    apply_and_step(state, reg_events, rest, ctx, env, events, on_complete)
  end

  # CR 500.8: Schedule an additional combat phase immediately after the current phase.
  defp step(
         state,
         [{:add_extra_phase, :combat, :after_current} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    ev = %Events.ScheduleExtraPhase{phase: :combat, anchor_phase: state.phase}
    apply_and_step(state, [ev], rest, ctx, env, events, on_complete)
  end

  # CR 118.12 / CR 122.1: "Remove N [kind] counter(s) from [subj]. If you do, [body]."
  defp step(
         state,
         [{:remove_counter_if_you_do, subj, kind, n_expr, body_op} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when is_binary(kind) do
    with {:ok, n} when n > 0 <- Eval.eval_int_checked(state, n_expr, ctx, env),
         [oid | _] <- Eval.resolve_objects(state, subj, ctx, env),
         %GameObject{counters: counters} <- Map.get(state.objects, oid),
         true <- Map.get(counters || %{}, kind, 0) >= n do
      rem_ev = %Events.RemoveCounter{object_id: oid, kind: kind, amount: n}
      apply_and_step(state, [rem_ev], [body_op | rest], ctx, env, events, on_complete)
    else
      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 610.3a–b: "Exile [subj] until [self] leaves the battlefield."
  # If the source has already left the battlefield before resolution, the exile doesn't happen.
  defp step(
         state,
         [{:exile_until, subj, {:leaves_battlefield, :self}} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    src_oid = Map.get(ctx, :source_object_id)

    source_on_bf? =
      is_integer(src_oid) and
        match?(%GameObject{zone: :battlefield}, Map.get(state.objects, src_oid))

    if source_on_bf? do
      move_events = exile_until_move_events(state, subj, ctx, env)

      if move_events == [] do
        step(state, rest, ctx, env, events, on_complete)
      else
        EventPipeline.apply_all_with_batch_events(
          state,
          move_events,
          {__MODULE__, :after_exile_until,
           %{
             source_object_id: src_oid,
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }},
          events
        )
      end
    else
      step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 104.2b: Effect-based win (can be prevented by "can't win the game").
  defp step(state, [{:win_game, subj} | rest], ctx, env, events, on_complete) do
    win_events =
      state
      |> Eval.resolve_live_players_apnap(subj, ctx, env)
      |> Enum.map(&%Events.PlayerWon{player_id: &1, reason: :effect})

    apply_and_step(state, win_events, rest, ctx, env, events, on_complete)
  end

  # CR 104.3e: Effect-based loss (can be prevented by "can't lose the game").
  defp step(state, [{:lose_game, subj} | rest], ctx, env, events, on_complete) do
    lose_events =
      state
      |> Eval.resolve_live_players_apnap(subj, ctx, env)
      |> Enum.map(&%Events.PlayerLost{player_id: &1, reason: :effect})

    apply_and_step(state, lose_events, rest, ctx, env, events, on_complete)
  end

  # CR 601.3 / CR 611.2c: Grant a floating play/cast permission for specific resolved objects.
  defp step(
         state,
         [{:grant_play_permission, player_subj, target_subj, opts} | rest],
         ctx,
         env,
         events,
         on_complete
       )
       when is_map(opts) do
    case Eval.resolve_live_players_apnap(state, player_subj, ctx, env) do
      [pid | more_pids] ->
        next_frames =
          if more_pids == [],
            do: rest,
            else: [{:grant_play_permission, {:player_list, more_pids}, target_subj, opts} | rest]

        candidates =
          Permissions.play_permission_candidates(
            state,
            target_subj,
            Map.fetch!(opts, :from),
            pid,
            ctx,
            env
          )

        cont = %{frames: next_frames, ctx: ctx, env: env, on_complete: on_complete}
        dispatch_play_permission(state, pid, candidates, opts, events, cont)

      [] ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 101.4: Each affected player chooses a permanent of each permanent type in APNAP
  # order, then all unchosen permanents of all affected players are sacrificed simultaneously.
  defp step(
         state,
         [{:choose_keep_per_type_and_sacrifice, player_subj} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    op = {:choose_keep_per_type_and_sacrifice, player_subj, @keep_permanent_types}
    step(state, [op | rest], ctx, env, events, on_complete)
  end

  defp step(
         state,
         [{:choose_keep_per_type_and_sacrifice, player_subj, allowed_types} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    pids = Eval.resolve_live_players_apnap(state, player_subj, ctx, env)

    cont = %{
      frames: rest,
      ctx: ctx,
      env: env,
      on_complete: on_complete,
      allowed_types: allowed_types,
      previous_choices: %{}
    }

    gather_keep_per_type_choices(state, pids, [], events, cont)
  end

  # CR 702.35a: Madness trigger resolution — always offer :choose_cast_from_exile while
  # the exiled card is live in :exile; declining moves it to its owner's graveyard and
  # records the CR 400.7k madness_graveyard_links entry.
  defp step(
         state,
         [{:madness_trigger, exiled_oid, old_hand_oid, madness_cost} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    case Map.get(state.objects, exiled_oid) do
      %GameObject{zone: :exile, owner_id: owner_id} ->
        cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

        opts = %{
          without_paying?: false,
          any_number?: false,
          madness_cost: madness_cost,
          on_decline: {:madness_to_graveyard, exiled_oid, old_hand_oid, owner_id}
        }

        prompt_cast_from_exile(state, owner_id, [exiled_oid], opts, events, cont)

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 702.62a: Suspend last-time-counter cast trigger — optional cast without paying
  # mana cost while live in :exile; creature spells cast this way gain haste until control
  # changes.
  defp step(state, [{:suspend_cast_trigger, :self} | rest], ctx, env, events, on_complete) do
    exiled_oid = Map.get(ctx, :source_object_id)
    ctrl = Map.fetch!(ctx, :controller_id)

    case Map.get(state.objects, exiled_oid) do
      %GameObject{zone: :exile} ->
        cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

        opts = %{
          without_paying?: true,
          any_number?: false,
          suspend_haste?: true
        }

        prompt_cast_from_exile(state, ctrl, [exiled_oid], opts, events, cont)

      _ ->
        step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 603.12: Queue a non-cost reflexive triggered ability immediately; it will be
  # stacked the next time triggers are flushed after the current spell/ability resolves.
  defp step(state, [{:queue_reflexive_trigger, body} | rest], ctx, env, events, on_complete)
       when is_map(body) do
    ctrl = Map.fetch!(ctx, :controller_id)

    if ExecutionContext.live_player?(state, ctrl) do
      {next_state, queued_ev} =
        queue_reflexive_trigger_entry(state, body, Map.get(ctx, :x_value), ctx)

      step_after_emission(next_state, [queued_ev], rest, ctx, env, events, on_complete)
    else
      step(state, rest, ctx, env, events, on_complete)
    end
  end

  # CR 118.12a / CR 101.4: Multi-alternative "unless" choice per player.
  # Gathers every live player's option (and chosen permanents/cards) in APNAP order before
  # executing all sacrifices, discards, and default life loss simultaneously.
  defp step(
         state,
         [{:unless_player_acts, player_subj, default_action, alternatives} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    pids = Eval.resolve_live_players_apnap(state, player_subj, ctx, env)
    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
    gather_unless_choices(state, pids, default_action, alternatives, [], events, cont)
  end

  defp step(
         state,
         [{:queue_reflexive_trigger_batch, x_vals, body} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    ctrl = Map.fetch!(ctx, :controller_id)

    if ExecutionContext.live_player?(state, ctrl) do
      {after_trigs, queued_evs} =
        Enum.reduce(x_vals, {state, []}, fn x_val, {acc_s, acc_evs} ->
          {next_s, q_ev} = queue_reflexive_trigger_entry(acc_s, body, x_val, ctx)
          {next_s, acc_evs ++ [q_ev]}
        end)

      step_after_emission(after_trigs, queued_evs, rest, ctx, env, events, on_complete)
    else
      step(state, rest, ctx, env, events, on_complete)
    end
  end

  defp step(
         state,
         [{:create_spell_copies, template, remaining, new_targets?} | rest],
         ctx,
         env,
         events,
         on_complete
       ) do
    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
    create_spell_copies(state, template, remaining, new_targets?, events, cont)
  end

  defp step(_state, [unknown | _], _ctx, _env, _events, _on_complete) do
    {:error, {:unsupported_effect, unknown}}
  end

  # --- Step helpers ---

  defp step_investigate_once(
         state,
         subj,
         amount,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    case Map.fetch(state.predefined_tokens, :clue) do
      {:ok, clue_def} ->
        pids = Eval.resolve_live_players_apnap(state, subj, ctx, env)
        create_events = create_token_events(pids, clue_def, 1, false)
        next_frames = if amount > 1, do: [{:investigate, subj, amount - 1} | rest], else: rest

        EventPipeline.apply_all_with_batch_events(
          state,
          create_events,
          {__MODULE__, :resume_after_investigate,
           %{
             pids: pids,
             frames: next_frames,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }},
          events
        )

      :error ->
        {:error, {:missing_predefined_token, :clue}}
    end
  end

  defp dispatch_add_mana_choice(
         state,
         {[single], amount, opts},
         rest,
         ctx,
         env,
         events,
         on_complete
       ) do
    step(state, [{:add_mana, single, amount, opts} | rest], ctx, env, events, on_complete)
  end

  defp dispatch_add_mana_choice(
         state,
         {allowed, amount, opts},
         rest,
         ctx,
         env,
         events,
         on_complete
       ) do
    pid = Map.fetch!(ctx, :controller_id)

    if ExecutionContext.live_player?(state, pid) do
      prompt_add_mana_choice(state, pid, %{
        allowed: allowed,
        amount: amount,
        opts: opts,
        frames: rest,
        ctx: ctx,
        env: env,
        events: events,
        on_complete: on_complete
      })
    else
      step(state, rest, ctx, env, events, on_complete)
    end
  end

  defp prompt_add_mana_choice(state, pid, info) do
    player = Map.fetch!(state.players, pid)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    effect_non_rev? =
      Map.get(info.ctx, :effect_non_reversible?, false) or
        non_reversible_vm_events?(info.events)

    non_rev? =
      effect_non_rev? or
        Map.get(info.ctx, :non_reversible?, false) or
        non_reversible_vm_events?(Map.get(info.ctx, :prior_events, []))

    any_combo? = Map.get(info.opts, :any_combination?, false)

    prompt_opts =
      if any_combo? do
        %{
          allowed: info.allowed,
          amount: info.amount,
          choices: info.allowed,
          any_combination?: true,
          count: info.amount
        }
      else
        %{allowed: info.allowed, amount: info.amount, choices: info.allowed}
      end

    prompt_msg =
      if any_combo? do
        "#{player.name}: Choose #{info.amount} mana in any combination of allowed types to add."
      else
        "#{player.name}: Choose a type of mana to add."
      end

    prompt = %Prompt{
      id: prompt_id,
      player_id: pid,
      kind: :choose_mana,
      message: prompt_msg,
      options: prompt_opts,
      continuation:
        {__MODULE__, :handle_choose_mana,
         %{
           allowed: info.allowed,
           amount: info.amount,
           opts: info.opts,
           frames: info.frames,
           ctx: info.ctx,
           env: info.env,
           on_complete: info.on_complete,
           pre_action_state: Map.get(info.ctx, :pre_action_state),
           non_reversible?: non_rev?,
           effect_non_reversible?: effect_non_rev?
         }}
    }

    {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
     info.events}
  end

  # Serialized `:proliferate` continuation (CR 701.34a). Recomputes live
  # counter-bearing candidates, validates the selection, and adds one counter of
  # each existing kind to each chosen permanent or player simultaneously.
  @doc false
  def handle_proliferate(state, prompt, chosen, meta) do
    options = Counters.proliferate_options(state)

    if is_list(chosen) and Prompt.valid_selection?(chosen, options.candidates, 0, options.max) do
      events = Counters.proliferate(state, chosen, prompt.player_id)

      apply_and_step(
        %{state | pending_prompt: nil},
        events,
        meta.frames,
        meta.ctx,
        meta.env,
        [],
        meta.on_complete
      )
    else
      {:error, :invalid_proliferate_choice}
    end
  end

  defp create_token_events(pids, token_def, amount, tapped?) do
    Enum.map(pids, fn pid ->
      %Events.CreateToken{
        controller_id: pid,
        token_def: token_def,
        amount: amount,
        enters_tapped?: tapped?
      }
    end)
  end

  defp step_register_chosen_opponent_control(
         state,
         oids,
         duration,
         subj,
         mods,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    # CR 115.10a / CR 400.7: Non-targeting "An opponent gains control of ~"; skip prompting
    # if no target objects remain on the battlefield or no live opponent exists.
    ctrl = Map.fetch!(ctx, :controller_id)
    opponents = state |> GameState.apnap_order() |> Enum.reject(&(&1 == ctrl))

    cond do
      oids == [] or opponents == [] ->
        step(state, rest, ctx, env, events, on_complete)

      length(opponents) == 1 ->
        [only_opp] = opponents
        bound_mods = replace_chosen_opponent_mod(mods, only_opp)

        frame =
          {:register_effect, :continuous,
           %{duration: duration, target: subj, modifications: bound_mods}}

        step(state, [frame | rest], ctx, env, events, on_complete)

      not ExecutionContext.live_player?(state, ctrl) ->
        step(state, rest, ctx, env, events, on_complete)

      true ->
        player = Map.fetch!(state.players, ctrl)
        {prompt_id, state} = GameState.allocate_prompt_id(state)

        prompt = %Prompt{
          id: prompt_id,
          player_id: ctrl,
          kind: :choose_player,
          message: "#{player.name}: Choose an opponent to gain control.",
          allow_mana_abilities?: false,
          options: %{players: opponents, candidates: opponents, reason: :choose_opponent},
          continuation:
            {__MODULE__, :handle_choose_opponent_for_control,
             %{
               opponents: opponents,
               duration: duration,
               target: subj,
               modifications: mods,
               frames: rest,
               ctx: ctx,
               env: env,
               on_complete: on_complete
             }}
        }

        {:awaiting_input, ctrl, prompt,
         %{state | priority_player_id: nil, pending_prompt: prompt}, events}
    end
  end

  defp step_register_continuous_target(
         state,
         oids,
         duration,
         subj,
         mods,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    case resolve_registration_mods(state, mods, ctx, env) do
      # CR 608.2b: the player who would gain control is an illegal target, so the
      # control part can't be performed.
      :no_player ->
        step(state, rest, ctx, env, events, on_complete)

      {:ok, resolved_mods} ->
        base_eff = build_base_continuous_effect(state, duration, ctx)
        reg_events = build_continuous_reg_events(subj, base_eff, oids, resolved_mods)
        apply_reg_events_and_step(state, reg_events, rest, ctx, env, events, on_complete)
    end
  end

  defp build_base_continuous_effect(state, duration, ctx) do
    src_oid = Map.get(ctx, :source_object_id)

    %ContinuousEffect{
      id: nil,
      timestamp: nil,
      controller_id: Map.fetch!(ctx, :controller_id),
      source_object_id: src_oid,
      source_entity_id: ExecutionContext.resolve_source_entity_id(state, src_oid, ctx),
      source_name: resolve_source_name(state, src_oid, ctx),
      source_line: Map.get(ctx, :line),
      duration: duration,
      modifications: []
    }
  end

  # CR 611.2c: For mass resolution effects (`{:objects_in, :battlefield, pred}`),
  # characteristic-modifying parts lock their affected set at resolution while
  # rules-modifying parts (`{:rule, _}`) stay dynamic via `filter: pred`.
  defp build_continuous_reg_events(
         {:objects_in, :battlefield, pred},
         base_eff,
         oids,
         resolved_mods
       ) do
    {rule_mods, char_mods} = Enum.split_with(resolved_mods, &match?({:rule, _}, &1))

    char_ev =
      if char_mods != [] and oids != [] do
        [
          %Events.RegisterContinuousEffect{
            # CR 611.2c: the mass grant keeps the group predicate beside the set it locks,
            # so a grant it makes is a grant to a group and never to the source alone.
            effect: %{
              base_eff
              | filter: pred,
                affected_object_ids: MapSet.new(oids),
                modifications: char_mods
            }
          }
        ]
      else
        []
      end

    rule_ev =
      if rule_mods != [] do
        [
          %Events.RegisterContinuousEffect{
            effect: %{base_eff | filter: pred, affected_object_ids: nil, modifications: rule_mods}
          }
        ]
      else
        []
      end

    char_ev ++ rule_ev
  end

  # CR 611.2a / CR 604.2: an effect whose subject is its own source records `filter: :self`
  # beside the set it locks, so a Layer 6 grant can tell an effect that reaches the source
  # alone (the source's own ability) from a grant to a group the source belongs to, whatever
  # the size of that group turns out to be. CR 609.3: with no live object to affect there is
  # nothing to register, as for every other subject.
  defp build_continuous_reg_events(:self, base_eff, oids, resolved_mods) when oids != [] do
    [
      %Events.RegisterContinuousEffect{
        effect: %{
          base_eff
          | filter: :self,
            affected_object_ids: MapSet.new(oids),
            modifications: resolved_mods
        }
      }
    ]
  end

  defp build_continuous_reg_events(_subj, _base_eff, [], _resolved_mods), do: []

  defp build_continuous_reg_events(_subj, base_eff, oids, resolved_mods) do
    [
      %Events.RegisterContinuousEffect{
        effect: %{base_eff | affected_object_ids: MapSet.new(oids), modifications: resolved_mods}
      }
    ]
  end

  defp apply_reg_events_and_step(state, [], rest, ctx, env, events, on_complete) do
    step(state, rest, ctx, env, events, on_complete)
  end

  defp apply_reg_events_and_step(state, evs, rest, ctx, env, events, on_complete) do
    {next_state, emitted} = EventPipeline.apply_all(state, evs)
    step_after_emission(next_state, emitted, rest, ctx, env, events, on_complete)
  end

  defp build_prevention_shield_events(
         state,
         %{duration: duration, combat: combat, amount: {:divided, slot_id}, to: subj},
         ctx,
         env
       )
       when is_atom(slot_id) do
    div_map = get_in(ctx, [:divisions, slot_id]) || %{}

    state
    |> Eval.resolve_refs(subj, ctx, env)
    |> Enum.flat_map(fn ref ->
      amt = Map.get(div_map, ref, 0)

      if amt > 0 do
        build_recipient_shield_event(state, ref, duration, combat, amt, ctx)
      else
        []
      end
    end)
  end

  defp build_prevention_shield_events(
         state,
         %{duration: duration, combat: combat, amount: amt_expr, from: subj},
         ctx,
         env
       ) do
    amt = Eval.eval_int(state, amt_expr, ctx, env)

    if amt > 0 do
      state
      |> Eval.resolve_refs(subj, ctx, env)
      |> Enum.flat_map(fn
        {:object, oid} ->
          [
            build_shield_register_event(
              state,
              duration,
              amt,
              MapSet.new([oid]),
              {:damage, %{combat: combat, source: :affected}},
              ctx
            )
          ]

        _ ->
          []
      end)
    else
      []
    end
  end

  defp build_prevention_shield_events(
         state,
         %{duration: duration, combat: combat, amount: amt_expr, to: subj},
         ctx,
         env
       ) do
    amt = Eval.eval_int(state, amt_expr, ctx, env)

    if amt > 0 do
      state
      |> Eval.resolve_recipients(subj, ctx, env)
      |> Enum.flat_map(&build_recipient_shield_event(state, &1, duration, combat, amt, ctx))
    else
      []
    end
  end

  defp build_recipient_shield_event(state, {:player, pid}, duration, combat, amt, ctx) do
    if ExecutionContext.live_player?(state, pid) do
      [
        build_shield_register_event(
          state,
          duration,
          amt,
          nil,
          {:damage, %{combat: combat, recipient: {:player, pid}}},
          ctx
        )
      ]
    else
      []
    end
  end

  defp build_recipient_shield_event(state, {:object, oid}, duration, combat, amt, ctx) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: :battlefield} ->
        [
          build_shield_register_event(
            state,
            duration,
            amt,
            MapSet.new([oid]),
            {:damage, %{combat: combat, recipient: :affected}},
            ctx
          )
        ]

      _ ->
        []
    end
  end

  defp build_shield_register_event(state, duration, amt, affected_oids, pattern, ctx) do
    src_oid = Map.get(ctx, :source_object_id)

    %Events.RegisterReplacementEffect{
      effect: %ReplacementEffect{
        controller_id: Map.fetch!(ctx, :controller_id),
        source_object_id: src_oid,
        source_entity_id: ExecutionContext.resolve_source_entity_id(state, src_oid, ctx),
        source_name: resolve_source_name(state, src_oid, ctx),
        line: Map.get(ctx, :line),
        text: Map.get(ctx, :text),
        kind: :prevention,
        duration: duration,
        affected_object_ids: affected_oids,
        pattern: pattern,
        modification: {:prevent_up_to, amt},
        remaining: amt
      }
    }
  end

  # CR 400.7j / CR 603.7c: Only track objects that moved to a public zone (and, when
  # specified, the expected destination zone such as `:exile` or `:graveyard`).
  defp collect_delayed_trigger_tracked_oids(state, spec, ctx, env) do
    tracked_source = Map.get(spec, :tracked_source)
    tracked_subject = Map.get(spec, :tracked_subject)
    tracked_zone = Map.get(spec, :tracked_zone)

    cond do
      tracked_source == :triggering_move ->
        tracked_triggering_move_oids(state, Map.get(ctx, :triggering_event), tracked_zone)

      not is_nil(tracked_subject) ->
        Eval.resolve_objects(state, tracked_subject, ctx, env)

      Map.has_key?(spec, :tracked_var) ->
        env
        |> Preme.IR.Variables.get(spec.tracked_var, [])
        |> Enum.flat_map(&tracked_env_event_oids(&1, tracked_zone))

      true ->
        []
    end
  end

  defp tracked_triggering_move_oids(
         state,
         %Events.MoveZone{new_object_id: new_oid, to: to_zone},
         tracked_zone
       )
       when is_integer(new_oid) do
    if public_tracked_zone?(to_zone, tracked_zone) and Map.has_key?(state.objects, new_oid) do
      [new_oid]
    else
      []
    end
  end

  defp tracked_triggering_move_oids(_state, _ev, _tracked_zone), do: []

  defp tracked_env_event_oids(%Events.MoveZone{new_object_id: new_oid, to: to_zone}, tracked_zone)
       when is_integer(new_oid) do
    if public_tracked_zone?(to_zone, tracked_zone), do: [new_oid], else: []
  end

  defp tracked_env_event_oids(%Events.CreateToken{object_ids: oids}, tracked_zone)
       when is_list(oids) do
    if is_nil(tracked_zone) or tracked_zone == :battlefield, do: oids, else: []
  end

  defp tracked_env_event_oids(_ev, _tracked_zone), do: []

  defp public_tracked_zone?(to_zone, tracked_zone) do
    zk = Zones.zone_kind(to_zone)

    zk in [:battlefield, :graveyard, :exile, :stack, :command] and
      (is_nil(tracked_zone) or zk == tracked_zone)
  end

  defp eval_copy_spell_count(state, opts, ctx, env) do
    case effective_copy_spell_opts(opts).count do
      1 when not is_map_key(opts, :count) -> 1
      count_expr -> Copy.eval_positive_copy_count(state, count_expr, ctx, env)
    end
  end

  defp exile_top_events_for_player(state, pid, n) do
    cards = Zones.card_ids(state, {:library, pid})
    selected = if n == :all, do: cards, else: Enum.take(cards, n)

    Enum.map(selected, fn oid ->
      obj = Map.fetch!(state.objects, oid)

      %Events.MoveZone{
        object_id: oid,
        to: :exile,
        controller_id: obj.owner_id,
        reason: :effect,
        position: :bottom
      }
    end)
  end

  defp start_optional_mana_life_cost(
         state,
         payer_id,
         costs,
         branch_acc,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    with {:ok, opt_costs} <- OptionalPayment.extract_optional_costs(costs) do
      mana_cost = opt_costs.mana
      life_cost = opt_costs.life
      has_x? = ManaCost.has_x?(mana_cost)
      has_mana? = has_x? or not ManaCost.zero?(mana_cost)
      player = Map.fetch!(state.players, payer_id)

      non_mana_payable? =
        OptionalPayment.optional_non_mana_payable?(state, payer_id, opt_costs, ctx)

      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: payer_id,
        kind: :pay_optional_cost,
        message: "#{player.name}: Choose whether to pay optional cost.",
        allow_mana_abilities?: has_mana?,
        options: %{
          cost: costs,
          mana_cost: mana_cost,
          has_x?: has_x?,
          life_cost: life_cost,
          non_mana_payable?: non_mana_payable?,
          pool: ManaPool.non_zero_map(player.mana_pool),
          usable_pool:
            ManaPool.usable_mana(player.mana_pool, %{kind: :optional_cost, chars: nil}),
          usable_snow_pool:
            ManaPool.usable_snow_by_type(player.mana_pool, %{kind: :optional_cost, chars: nil}),
          reason: :may_pay_cost
        },
        continuation:
          {__MODULE__, :handle_may_pay_branch,
           %{
             has_x?: has_x?,
             mana_cost: mana_cost,
             life_cost: life_cost,
             opt_costs: opt_costs,
             spend_context: %{kind: :optional_cost, chars: nil},
             branch_acc: branch_acc,
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }}
      }

      {:awaiting_input, payer_id, prompt,
       %{state | priority_player_id: nil, pending_prompt: prompt}, events}
    end
  end

  defp exile_until_move_events(state, subj, ctx, env) do
    state
    |> Eval.resolve_objects(subj, ctx, env)
    |> Enum.flat_map(fn oid ->
      case Map.get(state.objects, oid) do
        %GameObject{owner_id: owner_id} ->
          [
            %Events.MoveZone{
              object_id: oid,
              to: :exile,
              controller_id: owner_id,
              reason: :effect,
              position: :bottom
            }
          ]

        _ ->
          []
      end
    end)
  end

  defp dispatch_play_permission(
         state,
         _pid,
         [],
         _opts,
         events,
         %{frames: next_frames, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    step(state, next_frames, ctx, env, events, on_complete)
  end

  defp dispatch_play_permission(
         state,
         pid,
         candidates,
         opts,
         events,
         %{frames: next_frames, ctx: ctx, env: env, on_complete: on_complete} = cont
       ) do
    choose_n = Map.get(opts, :choose)

    if is_integer(choose_n) and choose_n > 0 do
      # Always prompt :choose_objects (even for 1 candidate) so the driver/UI sees it.
      eff_n = min(choose_n, length(candidates))
      player = Map.fetch!(state.players, pid)
      {prompt_id, state} = GameState.allocate_prompt_id(state)
      src_oid = Map.get(ctx, :source_object_id)

      prompt = %Prompt{
        id: prompt_id,
        player_id: pid,
        kind: :choose_objects,
        message: "#{player.name}: Choose #{eff_n} card(s) you may play.",
        allow_mana_abilities?: false,
        options: %{
          reason: :choose_to_play,
          min: eff_n,
          max: eff_n,
          candidates: candidates,
          source_object_id: src_oid,
          source_entity_id: ExecutionContext.resolve_source_entity_id(state, src_oid, ctx)
        },
        continuation:
          {__MODULE__, :handle_choose_objects_to_play,
           %{
             player_id: pid,
             candidates: candidates,
             min: eff_n,
             max: eff_n,
             opts: opts,
             frames: next_frames,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }}
      }

      {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
       events}
    else
      register_granted_play_permission(state, pid, candidates, opts, events, cont)
    end
  end

  # CR 101.4: Gather all players' untap choices in APNAP order before untapping
  # all chosen permanents simultaneously in one batch.
  defp gather_choose_and_untap_choices(
         state,
         [],
         _pred,
         _max_n,
         chosen_pairs,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    untap_events =
      chosen_pairs
      |> Enum.filter(fn {pid, oid} ->
        ExecutionContext.live_player?(state, pid) and
          match?(%GameObject{zone: :battlefield}, Map.get(state.objects, oid))
      end)
      |> Enum.uniq_by(fn {_pid, oid} -> oid end)
      |> Enum.map(fn {pid, oid} ->
        %Events.UntapPermanent{object_id: oid, player_id: pid}
      end)

    if untap_events == [] do
      step(state, rest, ctx, env, events, on_complete)
    else
      apply_and_step(state, untap_events, rest, ctx, env, events, on_complete)
    end
  end

  defp gather_choose_and_untap_choices(
         state,
         [pid | rest_pids],
         pred,
         max_n,
         chosen_pairs,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete} = cont
       ) do
    if ExecutionContext.live_player?(state, pid) do
      candidates = ObjectChoices.untap_candidates(state, pid, pred, ctx)

      if candidates == [] do
        gather_choose_and_untap_choices(state, rest_pids, pred, max_n, chosen_pairs, events, cont)
      else
        eff_max = min(max_n, length(candidates))
        player = Map.fetch!(state.players, pid)
        {prompt_id, state} = GameState.allocate_prompt_id(state)

        prompt = %Prompt{
          id: prompt_id,
          player_id: pid,
          kind: :choose_objects,
          message: "#{player.name}: Choose up to #{eff_max} permanent(s) to untap.",
          allow_mana_abilities?: false,
          options: %{
            candidates: candidates,
            min: 0,
            max: eff_max,
            reason: :choose_to_untap
          },
          continuation:
            {__MODULE__, :handle_choose_and_untap,
             %{
               candidates: candidates,
               max: eff_max,
               rest_pids: rest_pids,
               pred: pred,
               orig_max: max_n,
               chosen_pairs: chosen_pairs,
               frames: rest,
               ctx: ctx,
               env: env,
               on_complete: on_complete
             }}
        }

        {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
         events}
      end
    else
      gather_choose_and_untap_choices(state, rest_pids, pred, max_n, chosen_pairs, events, cont)
    end
  end

  # --- Sacrifice, plot, and cast-from-exile handlers ---

  defp gather_sacrifice_choices(
         state,
         [],
         _pred,
         _count,
         chosen_pairs,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    chars_map = Characteristics.all(state)

    sac_events =
      chosen_pairs
      |> Enum.flat_map(fn {pid, oid} ->
        with true <- ExecutionContext.live_player?(state, pid),
             %GameObject{zone: :battlefield, owner_id: owner_id} <- Map.get(state.objects, oid),
             %Characteristics{controller_id: ^pid} <- Map.get(chars_map, oid) do
          [
            %Events.MoveZone{
              object_id: oid,
              to: {:graveyard, owner_id},
              controller_id: owner_id,
              reason: :sacrifice,
              position: :top
            }
          ]
        else
          _ ->
            []
        end
      end)
      |> Enum.uniq_by(& &1.object_id)

    apply_and_step(state, sac_events, rest, ctx, env, events, on_complete)
  end

  defp gather_sacrifice_choices(
         state,
         [pid | rest_pids],
         pred,
         count,
         chosen_oids,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete} = cont
       ) do
    if ExecutionContext.live_player?(state, pid) do
      candidates = ObjectChoices.controlled_battlefield_candidates(state, pid, pred, ctx)
      req = min(count, length(candidates))

      cond do
        req == 0 ->
          gather_sacrifice_choices(state, rest_pids, pred, count, chosen_oids, events, cont)

        # CR 603.5 / CR 608.2d: A single-object named sacrifice inside `:may` is already
        # decided by `:confirm_may` (`prompt_next_may/7`), so skip a redundant pick prompt.
        Predicate.names_single_object?(pred) and req == 1 and length(candidates) == 1 ->
          gather_sacrifice_choices(
            state,
            rest_pids,
            pred,
            count,
            chosen_oids ++ [{pid, hd(candidates)}],
            events,
            cont
          )

        true ->
          player = Map.fetch!(state.players, pid)
          {prompt_id, state} = GameState.allocate_prompt_id(state)

          prompt = %Prompt{
            id: prompt_id,
            player_id: pid,
            kind: :sacrifice_objects,
            message: "#{player.name}: Choose #{req} permanent(s) to sacrifice.",
            allow_mana_abilities?: false,
            options: %{
              count: req,
              min: req,
              max: req,
              filter: pred,
              candidates: candidates,
              source_entity_id: Map.get(ctx, :source_entity_id)
            },
            continuation:
              {__MODULE__, :handle_sacrifice_objects,
               %{
                 pending_players: rest_pids,
                 pred: pred,
                 count: count,
                 required: req,
                 candidates: candidates,
                 chosen_oids: chosen_oids,
                 frames: rest,
                 ctx: ctx,
                 env: env,
                 on_complete: on_complete
               }}
          }

          {:awaiting_input, pid, prompt,
           %{state | priority_player_id: nil, pending_prompt: prompt}, events}
      end
    else
      gather_sacrifice_choices(state, rest_pids, pred, count, chosen_oids, events, cont)
    end
  end

  # Serialized `:sacrifice_objects` continuation for `{:choose_and_sacrifice, ...}`.
  # Validates an exact-length distinct subset of candidates, appends `{pid, oid}`
  # pairs, and advances APNAP choice gathering.
  @doc false
  def handle_sacrifice_objects(
        %GameState{} = state,
        %Prompt{player_id: pid},
        oids,
        %{
          pending_players: rest_pids,
          pred: pred,
          count: count,
          required: req,
          candidates: candidates,
          chosen_oids: chosen_pairs,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when is_list(oids) do
    cand_set = MapSet.new(candidates)

    if not List.improper?(oids) and length(oids) == req and length(Enum.uniq(oids)) == req and
         Enum.all?(oids, &MapSet.member?(cand_set, &1)) do
      cleared = %{state | pending_prompt: nil}
      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

      gather_sacrifice_choices(
        cleared,
        rest_pids,
        pred,
        count,
        chosen_pairs ++ Enum.map(oids, &{pid, &1}),
        [],
        cont
      )
    else
      {:error, :invalid_sacrifice_choice}
    end
  end

  def handle_sacrifice_objects(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_sacrifice_choice}

  # Serialized `:choose_objects` continuation for `{:choose_exile_from_hand_and_plot, ...}`
  # (CR 702.170a–d). Validates up to `max` distinct hand cards and exiles them face up
  # with `plotted_turn` metadata.
  @doc false
  def handle_choose_exile_and_plot(
        %GameState{} = state,
        %Prompt{player_id: pid},
        oids,
        %{
          candidates: candidates,
          max: max_pick,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when is_list(oids) do
    cand_set = MapSet.new(candidates)

    if not List.improper?(oids) and length(oids) <= max_pick and
         length(Enum.uniq(oids)) == length(oids) and
         Enum.all?(oids, &MapSet.member?(cand_set, &1)) do
      cleared = %{state | pending_prompt: nil}

      moves =
        Enum.map(oids, fn oid ->
          %Events.MoveZone{
            object_id: oid,
            to: :exile,
            controller_id: pid,
            reason: :effect,
            position: :bottom,
            meta: %{face_down?: false, plotted_turn: cleared.turn_number}
          }
        end)

      apply_and_step(cleared, moves, rest, ctx, env, [], on_complete)
    else
      {:error, :invalid_object_choice}
    end
  end

  def handle_choose_exile_and_plot(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_object_choice}

  defp prompt_cast_from_exile(
         state,
         pid,
         candidate_oids,
         opts,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    live_castable = filter_eligible_cast_candidates(state, pid, candidate_oids, opts, ctx)

    if not ExecutionContext.live_player?(state, pid) or live_castable == [] do
      step(state, rest, ctx, env, events, on_complete)
    else
      player = Map.fetch!(state.players, pid)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      eff = effective_cast_from_exile_opts(opts)

      prompt_msg =
        if eff.from_zone == :hand do
          "#{player.name}: Choose a card from hand to cast or finish."
        else
          "#{player.name}: Choose an exiled card to cast or finish."
        end

      prompt = %Prompt{
        id: prompt_id,
        player_id: pid,
        kind: :choose_cast_from_exile,
        message: prompt_msg,
        allow_mana_abilities?: false,
        options: %{
          cards: live_castable,
          without_paying?: eff.without_paying?,
          any_number?: eff.any_number?,
          from_zone: eff.from_zone,
          source_entity_id: Map.get(ctx, :source_entity_id)
        },
        continuation:
          {__MODULE__, :handle_choose_cast_from_exile,
           %{
             player_id: pid,
             candidates: live_castable,
             opts: opts,
             casts_done: Map.get(opts, :casts_done, 0),
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }}
      }

      {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
       events}
    end
  end

  # Serialized `:choose_cast_from_exile` continuation (CR 608.2g). Accepts `:done`
  # (moving a declined madness card to its owner's graveyard per CR 702.35a when
  # configured), `{:cast, oid}`, or `{:cast, oid, cast_opts}`, delegating nested
  # casting to `Preme.Stack.cast_spell_during_resolution/5`.
  @doc false
  def handle_choose_cast_from_exile(
        %GameState{} = state,
        %Prompt{},
        :done,
        %{opts: %{on_decline: {:madness_to_graveyard, exiled_oid, old_hand_oid, owner_id}}} = meta
      ) do
    cleared = %{state | pending_prompt: nil}

    case Map.get(cleared.objects, exiled_oid) do
      %GameObject{zone: :exile} ->
        move = %Events.MoveZone{
          object_id: exiled_oid,
          to: {:graveyard, owner_id},
          controller_id: owner_id,
          reason: :madness_decline,
          position: :top
        }

        EventPipeline.apply_all_and_continue(
          cleared,
          [move],
          {__MODULE__, :after_madness_decline_move,
           Map.merge(meta, %{exiled_oid: exiled_oid, old_hand_oid: old_hand_oid})}
        )

      _ ->
        step(cleared, meta.frames, meta.ctx, meta.env, [], meta.on_complete)
    end
  end

  def handle_choose_cast_from_exile(
        %GameState{} = state,
        %Prompt{},
        :done,
        %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
      ) do
    step(%{state | pending_prompt: nil}, rest, ctx, env, [], on_complete)
  end

  def handle_choose_cast_from_exile(
        %GameState{} = state,
        %Prompt{} = prompt,
        {:cast, oid},
        meta
      ) do
    handle_choose_cast_from_exile(state, prompt, {:cast, oid, %{}}, meta)
  end

  def handle_choose_cast_from_exile(
        %GameState{} = state,
        %Prompt{player_id: pid},
        {:cast, oid, cast_opts},
        %{
          candidates: candidates,
          opts: opts,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when is_integer(oid) and is_map(cast_opts) do
    if oid in candidates do
      remaining = List.delete(candidates, oid)
      eff = effective_cast_from_exile_opts(opts)
      casts_done = Map.get(opts, :casts_done, 0) + 1
      resolved_max_mv = Permissions.resolve_cast_max_mv(opts, eff, ctx)

      resume_k =
        {__MODULE__, :after_nested_cast,
         %{
           player_id: pid,
           remaining: remaining,
           opts: Map.put(opts, :casts_done, casts_done),
           casts_done: casts_done,
           frames: rest,
           ctx: ctx,
           env: env,
           on_complete: on_complete
         }}

      # Keep `state.pending_prompt` intact in `pre_action_state` so CR 734.1 :cancel
      # restores this :choose_cast_from_exile prompt cleanly.
      effective_opts =
        cast_opts
        |> Map.put(:ignore_timing?, true)
        |> Map.put(:from_exile_free?, eff.without_paying?)
        |> Map.put(:from_zone, eff.from_zone)
        |> maybe_put_max_spell_mv(opts, resolved_max_mv)
        |> maybe_put_spell_filter(eff.spell_filter)
        |> maybe_put_madness_cost(opts)
        |> maybe_put_suspend_haste(opts)

      Stack.cast_spell_during_resolution(state, pid, oid, effective_opts, resume_k)
    else
      {:error, :not_a_castable_candidate}
    end
  end

  def handle_choose_cast_from_exile(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_cast_from_exile_choice}

  # Pipeline continuation after a declined madness card moves from `:exile` to a
  # public zone; records CR 400.7k `madness_graveyard_links` before resuming.
  @doc false
  def after_madness_decline_move(
        %GameState{} = state,
        %{
          exiled_oid: exiled_oid,
          old_hand_oid: old_hand_oid,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        },
        move_events
      ) do
    dest_oid =
      Enum.find_value(move_events, fn
        %Events.MoveZone{object_id: ^exiled_oid, to: dest_zone, new_object_id: noid}
        when is_integer(noid) ->
          if Zones.public?(dest_zone), do: noid, else: nil

        _ ->
          nil
      end)

    state =
      if is_integer(dest_oid) do
        links =
          state.turn_history.madness_graveyard_links
          |> Map.put(exiled_oid, dest_oid)
          |> Map.put(old_hand_oid, dest_oid)

        %{state | turn_history: %{state.turn_history | madness_graveyard_links: links}}
      else
        state
      end

    step(state, rest, ctx, env, move_events, on_complete)
  end

  # Continuation invoked by `Preme.Stack` after a nested resolution-time cast
  # finishes; re-prompts when `any_number?` and `max_casts` allow further casts.
  @doc false
  def after_nested_cast(
        %GameState{} = state,
        %{
          player_id: pid,
          remaining: remaining,
          opts: opts,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        } = meta,
        events
      ) do
    eff = effective_cast_from_exile_opts(opts)
    casts_done = Map.get(meta, :casts_done, 1)
    under_limit? = eff.max_casts == :any or casts_done < eff.max_casts

    if eff.any_number? and under_limit? and remaining != [] do
      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
      prompt_cast_from_exile(state, pid, remaining, opts, events, cont)
    else
      step(state, rest, ctx, env, events, on_complete)
    end
  end

  # Serialized `:pay_optional_cost` continuation for reflexive-trigger optional
  # costs (CR 603.12 / CR 118.12) and X-cost branch payments. Accepts decline,
  # `{:pay_x, x_val}` / `{:pay_x, x_val, allocation}`, manual `%{pay: allocation}`,
  # and `PaymentPlanner` auto-pay policies.
  @doc false
  def handle_may_pay_cost(%GameState{} = state, %Prompt{}, answer, %{reflexive_body: _} = meta)
      when answer in [false, :decline] do
    skip_reflexive_payment(state, meta, [])
  end

  def handle_may_pay_cost(
        %GameState{} = state,
        %Prompt{player_id: pid},
        {:pay_x, x_val},
        %{has_x?: true, mana_cost: mana_cost, life_cost: life_cost, ctx: ctx} = meta
      )
      when is_integer(x_val) and x_val >= 0 do
    player = Map.fetch!(state.players, pid)
    opt_costs = OptionalPayment.meta_opt_costs(meta, mana_cost, life_cost)
    resolved_mana = ManaCost.substitute_x(mana_cost, x_val)

    with :ok <- OptionalPayment.check_optional_non_mana_costs(state, pid, opt_costs, ctx),
         {:ok, mana_alloc} <- OptionalPayment.resolve_optional_mana_auto(player, resolved_mana) do
      record_may_payment(state, pid, mana_alloc, opt_costs, x_val, meta)
    end
  end

  def handle_may_pay_cost(
        %GameState{} = state,
        %Prompt{player_id: pid},
        {:pay_x, x_val, %{pay: allocation} = answer},
        %{has_x?: true, mana_cost: mana_cost, life_cost: life_cost, ctx: ctx} = meta
      )
      when is_integer(x_val) and x_val >= 0 and is_map(allocation) do
    player = Map.fetch!(state.players, pid)
    opt_costs = OptionalPayment.meta_opt_costs(meta, mana_cost, life_cost)
    resolved_mana = ManaCost.substitute_x(mana_cost, x_val)

    with :ok <- OptionalPayment.check_optional_non_mana_costs(state, pid, opt_costs, ctx),
         {:ok, validated, prefer_units} <-
           validate_optional_x_mana_payment(player.mana_pool, resolved_mana, allocation),
         {:ok, prefer_tags} <- ManaPool.answer_tags(answer) do
      record_may_payment(
        state,
        pid,
        {validated, prefer_tags, prefer_units},
        opt_costs,
        x_val,
        meta
      )
    end
  end

  def handle_may_pay_cost(
        %GameState{} = state,
        %Prompt{player_id: pid},
        {:pay_x, x_val, allocation},
        %{has_x?: true, mana_cost: mana_cost, life_cost: life_cost, ctx: ctx} = meta
      )
      when is_integer(x_val) and x_val >= 0 and is_map(allocation) do
    player = Map.fetch!(state.players, pid)
    opt_costs = OptionalPayment.meta_opt_costs(meta, mana_cost, life_cost)
    resolved_mana = ManaCost.substitute_x(mana_cost, x_val)

    with :ok <- OptionalPayment.check_optional_non_mana_costs(state, pid, opt_costs, ctx),
         {:ok, validated, prefer_units} <-
           validate_optional_x_mana_payment(player.mana_pool, resolved_mana, allocation) do
      mana_alloc = if is_map(validated), do: {validated, nil, prefer_units}, else: validated
      record_may_payment(state, pid, mana_alloc, opt_costs, x_val, meta)
    end
  end

  def handle_may_pay_cost(
        %GameState{} = state,
        %Prompt{player_id: pid},
        answer,
        %{has_x?: true, mana_cost: mana_cost, life_cost: life_cost, ctx: ctx} = meta
      ) do
    case Preme.Stack.PaymentAnswer.auto_x_policy(answer) do
      {:ok, x_val, policy} ->
        opt_costs = OptionalPayment.meta_opt_costs(meta, mana_cost, life_cost)
        resolved_mana = ManaCost.substitute_x(mana_cost, x_val)

        if ManaCost.zero?(resolved_mana) do
          with :ok <- OptionalPayment.check_optional_non_mana_costs(state, pid, opt_costs, ctx) do
            record_may_payment(state, pid, %{}, opt_costs, x_val, meta)
          end
        else
          execute_auto_pay_optional(state, pid, policy, x_value: x_val)
        end

      :error ->
        {:error, :invalid_optional_cost_response}
    end
  end

  def handle_may_pay_cost(
        %GameState{} = state,
        %Prompt{player_id: pid},
        %{pay: allocation} = answer,
        %{has_x?: false, mana_cost: mana_cost, life_cost: life_cost, ctx: ctx} = meta
      ) do
    player = Map.fetch!(state.players, pid)
    opt_costs = OptionalPayment.meta_opt_costs(meta, mana_cost, life_cost)

    spend_ctx = %{kind: :optional_cost, chars: nil}

    with :ok <- OptionalPayment.check_optional_non_mana_costs(state, pid, opt_costs, ctx),
         {:ok, validated, prefer_units} <-
           ManaPool.validate_payment_with_units(player.mana_pool, mana_cost, allocation,
             spend_context: spend_ctx
           ),
         {:ok, prefer_tags} <- ManaPool.answer_tags(answer) do
      record_may_payment(
        state,
        pid,
        {validated, prefer_tags, prefer_units},
        opt_costs,
        nil,
        meta
      )
    end
  end

  def handle_may_pay_cost(
        %GameState{} = state,
        %Prompt{player_id: pid},
        answer,
        %{has_x?: false, mana_cost: mana_cost, life_cost: life_cost, ctx: ctx} = meta
      ) do
    case Preme.Stack.PaymentAnswer.auto_policy(answer, true) do
      {:ok, policy} ->
        opt_costs = OptionalPayment.meta_opt_costs(meta, mana_cost, life_cost)

        if ManaCost.zero?(mana_cost) do
          with :ok <- OptionalPayment.check_optional_non_mana_costs(state, pid, opt_costs, ctx) do
            record_may_payment(state, pid, %{}, opt_costs, nil, meta)
          end
        else
          execute_auto_pay_optional(state, pid, policy, [])
        end

      :error ->
        {:error, :invalid_optional_cost_response}
    end
  end

  def handle_may_pay_cost(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_optional_cost_response}

  # CR 800.4f: leaving the game and declining both advance to the next payer.
  defp skip_reflexive_payment(state, meta, events) do
    opt_costs = OptionalPayment.meta_opt_costs(meta, meta.mana_cost, meta.life_cost)

    frame =
      {:may_pay_reflexive_players, meta.more_pids, meta.paid_entries, meta.costs, opt_costs,
       meta.reflexive_body}

    step(
      %{state | pending_prompt: nil},
      [frame | meta.frames],
      meta.ctx,
      meta.env,
      events,
      meta.on_complete
    )
  end

  # --- Optional cost branches and choose-and-move ---

  defp start_optional_discard_cost(
         state,
         payer_id,
         pred,
         count,
         branch_acc,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete} = cont
       ) do
    chars_map = Characteristics.all(state)
    norm_pred = Predicate.normalize(pred)
    base_ctx = ExecutionContext.predicate_base_ctx(state, payer_id, ctx)

    candidates =
      OptionalPayment.optional_discard_candidates(
        state,
        payer_id,
        norm_pred,
        MapSet.new(),
        chars_map,
        base_ctx
      )

    # CR 118.12 / CR 603.5 / CR 608.2d: A predicate naming a single object has no card
    # choice to make and routes to `:confirm_may`; a filtered discard prompts `:discard`.
    if Predicate.names_single_object?(norm_pred) do
      start_optional_named_cost(
        state,
        payer_id,
        %{kind: :discard, pred: norm_pred, count: count, candidates: candidates},
        branch_acc,
        events,
        cont
      )
    else
      # CR 118.12a: If the player cannot pay the optional discard cost, record them as unpaid.
      if length(candidates) < count do
        continue_may_pay_branch(
          state,
          branch_acc,
          branch_acc.paid_pids,
          [payer_id | branch_acc.unpaid_pids],
          branch_acc.payment_events,
          events,
          cont
        )
      else
        player = Map.fetch!(state.players, payer_id)
        {prompt_id, state} = GameState.allocate_prompt_id(state)

        prompt = %Prompt{
          id: prompt_id,
          player_id: payer_id,
          kind: :discard,
          message: "#{player.name}: You may discard #{count} card(s).",
          allow_mana_abilities?: false,
          options: %{
            hand: candidates,
            count: count,
            optional?: true,
            source_entity_id: Map.get(ctx, :source_entity_id)
          },
          continuation:
            {__MODULE__, :handle_optional_discard_cost,
             %{
               pred: norm_pred,
               candidates: candidates,
               count: count,
               branch_acc: branch_acc,
               frames: rest,
               ctx: ctx,
               env: env,
               on_complete: on_complete
             }}
        }

        {:awaiting_input, payer_id, prompt,
         %{state | priority_player_id: nil, pending_prompt: prompt}, events}
      end
    end
  end

  # Serialized `:discard` continuation for optional discard cost branches. Accepts
  # `[]` / `false` / `:decline` as unpaid or an exact-length candidate selection,
  # deferring discard events until all APNAP payers have decided.
  @doc false
  def handle_optional_discard_cost(
        %GameState{} = state,
        %Prompt{player_id: pid},
        answer,
        %{branch_acc: branch_acc, frames: rest, ctx: ctx, env: env, on_complete: on_complete}
      )
      when answer in [[], false, :decline] do
    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

    continue_may_pay_branch(
      %{state | pending_prompt: nil},
      branch_acc,
      branch_acc.paid_pids,
      [pid | branch_acc.unpaid_pids],
      branch_acc.payment_events,
      [],
      cont
    )
  end

  def handle_optional_discard_cost(
        %GameState{} = state,
        %Prompt{player_id: pid},
        chosen_ids,
        %{
          candidates: candidates,
          count: count,
          branch_acc: branch_acc,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when is_list(chosen_ids) do
    if Prompt.valid_selection?(chosen_ids, candidates, count, count) do
      cleared = %{state | pending_prompt: nil}

      discard_events =
        Enum.map(chosen_ids, fn oid ->
          {pid,
           %Events.DiscardCard{
             player_id: pid,
             object_id: oid,
             reason: :cost,
             caused_by_controller_id: Map.get(ctx, :controller_id)
           }}
        end)

      # CR 118.12 / CR 101.4 / CR 616.1: Defer payment batch until all players have decided.
      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

      continue_may_pay_branch(
        cleared,
        branch_acc,
        [pid | branch_acc.paid_pids],
        branch_acc.unpaid_pids,
        branch_acc.payment_events ++ discard_events,
        [],
        cont
      )
    else
      {:error, :invalid_discard_choice}
    end
  end

  def handle_optional_discard_cost(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_discard_choice}

  defp start_optional_sacrifice_cost(
         state,
         payer_id,
         pred,
         count,
         branch_acc,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete} = cont
       ) do
    candidates = ObjectChoices.controlled_battlefield_candidates(state, payer_id, pred, ctx)

    # CR 118.12 / CR 603.5 / CR 608.2d: An optional sacrifice on a single named object
    # has no object choice to make and routes to `:confirm_may`; a filtered sacrifice
    # prompts `:sacrifice_objects`.
    if Predicate.names_single_object?(pred) do
      start_optional_named_cost(
        state,
        payer_id,
        %{kind: :sacrifice, pred: pred, count: count, candidates: candidates},
        branch_acc,
        events,
        cont
      )
    else
      # CR 118.12a: If no legal permanent can be sacrificed, skip prompting and record as unpaid.
      if length(candidates) < count do
        continue_may_pay_branch(
          state,
          branch_acc,
          branch_acc.paid_pids,
          [payer_id | branch_acc.unpaid_pids],
          branch_acc.payment_events,
          events,
          cont
        )
      else
        player = Map.fetch!(state.players, payer_id)
        {prompt_id, state} = GameState.allocate_prompt_id(state)

        prompt = %Prompt{
          id: prompt_id,
          player_id: payer_id,
          kind: :sacrifice_objects,
          message: "#{player.name}: You may sacrifice #{count} permanent(s).",
          allow_mana_abilities?: false,
          options: %{
            candidates: candidates,
            count: count,
            optional?: true,
            source_entity_id: Map.get(ctx, :source_entity_id)
          },
          continuation:
            {__MODULE__, :handle_optional_sacrifice_cost,
             %{
               pred: pred,
               candidates: candidates,
               count: count,
               branch_acc: branch_acc,
               frames: rest,
               ctx: ctx,
               env: env,
               on_complete: on_complete
             }}
        }

        {:awaiting_input, payer_id, prompt,
         %{state | priority_player_id: nil, pending_prompt: prompt}, events}
      end
    end
  end

  # Serialized `:sacrifice_objects` continuation for optional sacrifice cost branches.
  # Accepts `[]` / `false` / `:decline` as unpaid or an exact-length candidate selection,
  # deferring sacrifice events until all APNAP payers have decided.
  @doc false
  def handle_optional_sacrifice_cost(
        %GameState{} = state,
        %Prompt{player_id: pid},
        answer,
        %{branch_acc: branch_acc, frames: rest, ctx: ctx, env: env, on_complete: on_complete}
      )
      when answer in [[], false, :decline] do
    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

    continue_may_pay_branch(
      %{state | pending_prompt: nil},
      branch_acc,
      branch_acc.paid_pids,
      [pid | branch_acc.unpaid_pids],
      branch_acc.payment_events,
      [],
      cont
    )
  end

  def handle_optional_sacrifice_cost(
        %GameState{} = state,
        %Prompt{player_id: pid},
        chosen_ids,
        %{
          candidates: candidates,
          count: count,
          branch_acc: branch_acc,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when is_list(chosen_ids) do
    if Prompt.valid_selection?(chosen_ids, candidates, count, count) do
      cleared = %{state | pending_prompt: nil}
      sac_events = OptionalPayment.build_tagged_sacrifice_events(cleared, pid, chosen_ids)
      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

      continue_may_pay_branch(
        cleared,
        branch_acc,
        [pid | branch_acc.paid_pids],
        branch_acc.unpaid_pids,
        branch_acc.payment_events ++ sac_events,
        [],
        cont
      )
    else
      {:error, :invalid_sacrifice_choice}
    end
  end

  def handle_optional_sacrifice_cost(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_sacrifice_choice}

  # CR 118.12 / CR 603.5 / CR 608.2d: An optional cost on a single named object has no
  # object pick to make, so prompt `:confirm_may` (yes/no). When the action is impossible
  # at resolution (the named object left its zone or changed controller under CR 701.21a),
  # declining is the only legal answer: record `OptionalActionDeclined` without prompting.
  defp start_optional_named_cost(state, payer_id, spec, branch_acc, events, cont) do
    %{kind: kind, pred: pred, count: count, candidates: candidates} = spec
    %{frames: rest, ctx: ctx, env: env, on_complete: on_complete} = cont

    case {count, candidates} do
      {1, [target_oid]} ->
        player = Map.fetch!(state.players, payer_id)
        {prompt_id, state} = GameState.allocate_prompt_id(state)

        prompt = %Prompt{
          id: prompt_id,
          player_id: payer_id,
          kind: :confirm_may,
          message: "#{player.name}: Choose whether to #{named_cost_verb(kind)} it.",
          allow_mana_abilities?: false,
          options: %{
            action: kind,
            object_id: target_oid,
            source_entity_id: Map.get(ctx, :source_entity_id)
          },
          continuation:
            {__MODULE__, :handle_optional_named_cost,
             %{
               kind: kind,
               object_id: target_oid,
               pred: pred,
               branch_acc: branch_acc,
               frames: rest,
               ctx: ctx,
               env: env,
               on_complete: on_complete
             }}
        }

        {:awaiting_input, payer_id, prompt,
         %{state | priority_player_id: nil, pending_prompt: prompt}, events}

      _ ->
        declined_ev = %Events.OptionalActionDeclined{player_id: payer_id, action: kind}

        continue_may_pay_branch(
          state,
          branch_acc,
          branch_acc.paid_pids,
          [payer_id | branch_acc.unpaid_pids],
          branch_acc.payment_events,
          events ++ [declined_ev],
          cont
        )
    end
  end

  # Serialized `:confirm_may` continuation for a single named-object optional cost
  # (CR 603.5 / CR 608.2c–d / CR 118.12). Accepts only `true` / `false`; re-verifies
  # legality on `true` and defers the payment event until all APNAP payers decide.
  @doc false
  @spec handle_optional_named_cost(GameState.t(), Prompt.t(), term(), map()) :: result()
  def handle_optional_named_cost(
        %GameState{} = state,
        %Prompt{player_id: pid},
        true,
        %{
          kind: kind,
          object_id: oid,
          pred: pred,
          branch_acc: branch_acc,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      ) do
    if named_cost_still_legal?(state, pid, kind, oid, pred, ctx) do
      cleared = %{state | pending_prompt: nil}
      pay_events = build_named_cost_payment_events(cleared, pid, kind, oid, ctx)
      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

      continue_may_pay_branch(
        cleared,
        branch_acc,
        [pid | branch_acc.paid_pids],
        branch_acc.unpaid_pids,
        branch_acc.payment_events ++ pay_events,
        [],
        cont
      )
    else
      {:error, :illegal_may_choice}
    end
  end

  def handle_optional_named_cost(
        %GameState{} = state,
        %Prompt{player_id: pid},
        false,
        %{branch_acc: branch_acc, frames: rest, ctx: ctx, env: env, on_complete: on_complete}
      ) do
    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

    continue_may_pay_branch(
      %{state | pending_prompt: nil},
      branch_acc,
      branch_acc.paid_pids,
      [pid | branch_acc.unpaid_pids],
      branch_acc.payment_events,
      [],
      cont
    )
  end

  def handle_optional_named_cost(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_may_choice}

  defp named_cost_verb(:sacrifice), do: "sacrifice"
  defp named_cost_verb(:discard), do: "discard"

  # CR 701.21a / CR 608.2d: re-verify at answer time that the named object is still a
  # legal target of the cost — it has not left the battlefield or hand, or changed
  # controller, between the prompt and the answer.
  defp named_cost_still_legal?(state, pid, :sacrifice, oid, pred, ctx) do
    oid in ObjectChoices.controlled_battlefield_candidates(state, pid, pred, ctx)
  end

  defp named_cost_still_legal?(state, pid, :discard, oid, pred, ctx) do
    chars_map = Characteristics.all(state)
    base_ctx = ExecutionContext.predicate_base_ctx(state, pid, ctx)

    oid in OptionalPayment.optional_discard_candidates(
      state,
      pid,
      Predicate.normalize(pred),
      MapSet.new(),
      chars_map,
      base_ctx
    )
  end

  # CR 118.12 / CR 101.4: build the deferred payment event for an accepted named cost; the
  # event is validated and applied simultaneously with every other payer's once all players
  # have decided (`{:may_pay_branch_players, [], ...}`).
  defp build_named_cost_payment_events(state, pid, :sacrifice, oid, _ctx) do
    OptionalPayment.build_tagged_sacrifice_events(state, pid, [oid])
  end

  defp build_named_cost_payment_events(_state, pid, :discard, oid, ctx) do
    [
      {pid,
       %Events.DiscardCard{
         player_id: pid,
         object_id: oid,
         reason: :cost,
         caused_by_controller_id: Map.get(ctx, :controller_id)
       }}
    ]
  end

  # Serialized `:choose_objects` continuation for `{:choose_and_untap, ...}`
  # (CR 101.4). Validates up to `max` candidates and advances APNAP gathering.
  @doc false
  def handle_choose_and_untap(
        %GameState{} = state,
        %Prompt{player_id: pid},
        chosen_ids,
        %{
          candidates: candidates,
          max: max_n,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        } = meta
      )
      when is_list(chosen_ids) do
    if Prompt.valid_selection?(chosen_ids, candidates, 0, max_n) do
      cleared = %{state | pending_prompt: nil}
      prior_pairs = Map.get(meta, :chosen_pairs, [])
      new_pairs = Enum.map(chosen_ids, &{pid, &1})
      rest_pids = Map.get(meta, :rest_pids, [])
      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

      gather_choose_and_untap_choices(
        cleared,
        rest_pids,
        meta.pred,
        meta.orig_max,
        prior_pairs ++ new_pairs,
        [],
        cont
      )
    else
      {:error, :invalid_choose_objects}
    end
  end

  def handle_choose_and_untap(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_choose_objects}

  # CR 608.2d, 701.3b. Avoid a prompt when none or only one of several
  # hosts is legal. The event pipeline validates single attachments too.
  defp legal_attach_choices(state, [source], [_, _ | _] = hosts) do
    chars = Characteristics.all(state)

    Enum.filter(
      hosts,
      &(&1 != source and EventPipeline.legal_attachment?(state, source, &1, chars))
    )
  end

  defp legal_attach_choices(_state, _sources, hosts), do: hosts

  # CR 301.5c. Control of the Equipment may have changed since the
  # trigger stacked. Its controller chooses without taking over the effect.
  defp attach_chooser(state, [oid], ctx) do
    chars = Characteristics.get!(state, oid)
    if "Equipment" in chars.subtypes, do: chars.controller_id, else: ctx.controller_id
  end

  defp attach_chooser(_state, _sources, ctx), do: ctx.controller_id

  defp prompt_choose_attach_host(
         state,
         src_oids,
         host_oids,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    pid = attach_chooser(state, src_oids, ctx)

    if ExecutionContext.live_player?(state, pid) do
      player = Map.fetch!(state.players, pid)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: pid,
        kind: :choose_objects,
        message: "#{player.name}: Choose a permanent to attach to.",
        allow_mana_abilities?: false,
        options: %{
          reason: :choose_attach_host,
          min: 1,
          max: 1,
          candidates: host_oids
        },
        continuation:
          {__MODULE__, :handle_choose_attach_host,
           %{
             src_oids: src_oids,
             candidates: host_oids,
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }}
      }

      {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
       events}
    else
      step(state, rest, ctx, env, events, on_complete)
    end
  end

  # Serialized `:choose_objects` continuation for `{:attach, ...}` when multiple
  # legal host permanents exist (CR 701.3a–c / CR 301.5c).
  @doc false
  def handle_choose_attach_host(
        %GameState{} = state,
        %Prompt{},
        [host_oid],
        %{
          src_oids: src_oids,
          candidates: candidates,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      ) do
    if host_oid in candidates and
         match?(%GameObject{zone: :battlefield}, Map.get(state.objects, host_oid)) do
      cleared = %{state | pending_prompt: nil}

      attach_evs =
        cleared
        |> Movement.filter_live_battlefield(src_oids)
        |> Enum.map(&%Events.AttachPermanent{object_id: &1, target_id: host_oid})

      apply_and_step(cleared, attach_evs, rest, ctx, env, [], on_complete)
    else
      {:error, :invalid_choose_objects}
    end
  end

  def handle_choose_attach_host(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_choose_objects}

  # Serialized `:pay_optional_cost` continuation for `{:may_pay_cost, ...}`
  # `if_paid` / `if_not_paid` branches (CR 118.12). Delegates X-cost answers to
  # `handle_may_pay_cost/4` and accumulates deferred payment events for APNAP settlement.
  @doc false
  def handle_may_pay_branch(
        %GameState{} = state,
        %Prompt{player_id: pid},
        answer,
        %{branch_acc: branch_acc, frames: rest, ctx: ctx, env: env, on_complete: on_complete}
      )
      when answer in [false, :decline] do
    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

    continue_may_pay_branch(
      %{state | pending_prompt: nil},
      branch_acc,
      branch_acc.paid_pids,
      [pid | branch_acc.unpaid_pids],
      branch_acc.payment_events,
      [],
      cont
    )
  end

  def handle_may_pay_branch(state, prompt, answer, %{has_x?: true} = meta) do
    handle_may_pay_cost(state, prompt, answer, meta)
  end

  def handle_may_pay_branch(
        %GameState{} = state,
        %Prompt{player_id: pid},
        %{pay: allocation} = answer,
        %{
          mana_cost: mana_cost,
          life_cost: life_cost,
          branch_acc: branch_acc,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        } = meta
      ) do
    player = Map.fetch!(state.players, pid)
    opt_costs = OptionalPayment.meta_opt_costs(meta, mana_cost, life_cost)
    spend_ctx = %{kind: :optional_cost, chars: nil}

    with :ok <- OptionalPayment.check_optional_non_mana_costs(state, pid, opt_costs, ctx),
         {:ok, validated, prefer_units} <-
           ManaPool.validate_payment_with_units(player.mana_pool, mana_cost, allocation,
             spend_context: spend_ctx
           ),
         {:ok, prefer_tags} <- ManaPool.answer_tags(answer) do
      {next_state, raw_evs} =
        OptionalPayment.build_optional_payment_events(
          state,
          pid,
          {validated, prefer_tags, prefer_units},
          opt_costs,
          ctx
        )

      pay_evs = Enum.map(raw_evs, &{pid, &1})
      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

      continue_may_pay_branch(
        %{next_state | pending_prompt: nil},
        branch_acc,
        [pid | branch_acc.paid_pids],
        branch_acc.unpaid_pids,
        branch_acc.payment_events ++ pay_evs,
        [],
        cont
      )
    end
  end

  def handle_may_pay_branch(
        %GameState{} = state,
        %Prompt{player_id: pid},
        answer,
        %{
          mana_cost: mana_cost,
          life_cost: life_cost,
          branch_acc: branch_acc,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        } = meta
      ) do
    case Preme.Stack.PaymentAnswer.auto_policy(answer, true) do
      {:ok, policy} ->
        opt_costs = OptionalPayment.meta_opt_costs(meta, mana_cost, life_cost)

        if ManaCost.zero?(mana_cost) do
          with :ok <- OptionalPayment.check_optional_non_mana_costs(state, pid, opt_costs, ctx) do
            {next_state, raw_evs} =
              OptionalPayment.build_optional_payment_events(state, pid, %{}, opt_costs, ctx)

            pay_evs = Enum.map(raw_evs, &{pid, &1})
            cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

            continue_may_pay_branch(
              %{next_state | pending_prompt: nil},
              branch_acc,
              [pid | branch_acc.paid_pids],
              branch_acc.unpaid_pids,
              branch_acc.payment_events ++ pay_evs,
              [],
              cont
            )
          end
        else
          execute_auto_pay_optional(state, pid, policy, [])
        end

      :error ->
        {:error, :invalid_optional_cost_response}
    end
  end

  def handle_may_pay_branch(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_optional_cost_response}

  defp continue_may_pay_branch(
         state,
         branch_acc,
         paid_pids,
         unpaid_pids,
         payment_events,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    next_frame =
      {:may_pay_branch_players, branch_acc.more_pids, branch_acc.costs, branch_acc.if_paid,
       branch_acc.if_not_paid, branch_acc.bind_players?, paid_pids, unpaid_pids, payment_events}

    step(state, [next_frame | rest], ctx, env, events, on_complete)
  end

  defp gather_choose_and_move_choices(
         state,
         [],
         {_from_zone, _pred, :battlefield, opts},
         acc_oids,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    move_objects_to_battlefield(state, acc_oids, opts, rest, ctx, env, events, on_complete)
  end

  defp gather_choose_and_move_choices(
         state,
         [],
         {_from_zone, _pred, dest, opts},
         acc_oids,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    # A top-first answer is applied from the bottom up, since each move prepends.
    ordered = if dest == :library, do: Enum.reverse(acc_oids), else: acc_oids
    move_events = ZoneMove.chosen(state, ordered, dest, opts)
    apply_and_step(state, move_events, rest, ctx, env, events, on_complete)
  end

  defp gather_choose_and_move_choices(
         state,
         [pid | more_pids],
         {from_zone, pred, dest, opts} = spec,
         acc_oids,
         events,
         %{ctx: ctx, env: env} = cont
       ) do
    if ExecutionContext.live_player?(state, pid) do
      candidates =
        Movement.choose_and_move_candidates(state, pid, from_zone, pred, opts, ctx, env)

      eff = effective_choose_and_move_opts(opts)
      declared_min = eff.min
      declared_max = eff.max
      eff_max = Movement.resolve_choose_max(declared_max, length(candidates))
      min_n = min(declared_min, eff_max)
      reason = eff.prompt_reason
      named? = Predicate.names_single_object?(pred)

      plan = %{
        spec: spec,
        from_zone: from_zone,
        pred: pred,
        dest: dest,
        opts: opts,
        reason: reason,
        more_pids: more_pids,
        acc_oids: acc_oids,
        events: events,
        cont: cont
      }

      cond do
        candidates == [] or eff_max == 0 ->
          # CR 608.2d: a named-object optional move whose object is absent or unmovable
          # offers only "no" — record the auto-decline so `may: false` can settle against it.
          settle_unavailable_move(state, pid, named?, declared_min, plan)

        named? ->
          route_named_move(state, pid, candidates, declared_min, min_n, eff_max, plan)

        true ->
          prompt_choose_and_move(state, pid, min_n, eff_max, candidates, plan)
      end
    else
      gather_choose_and_move_choices(state, more_pids, spec, acc_oids, events, cont)
    end
  end

  # CR 603.5 / CR 608.2d: A predicate naming a single object routes to `:confirm_may`
  # when optional (`declared_min == 0`) or skips prompting when mandatory (`1..1`);
  # any other shape keeps the ordinary `:choose_objects` pick prompt.
  defp route_named_move(state, pid, candidates, declared_min, min_n, eff_max, plan) do
    cond do
      declared_min == 0 ->
        # "you may move this" names the object, so the player answers `may` (a yes/no
        # question), not a redundant one-object pick.
        prompt_optional_named_move(state, pid, hd(candidates), plan)

      min_n == 1 and eff_max == 1 ->
        # A named-object move with a mandatory single object needs no pick prompt.
        %{spec: spec, more_pids: more_pids, acc_oids: acc_oids, events: events, cont: cont} = plan

        gather_choose_and_move_choices(
          state,
          more_pids,
          spec,
          [{pid, hd(candidates)} | acc_oids],
          events,
          cont
        )

      true ->
        prompt_choose_and_move(state, pid, min_n, eff_max, candidates, plan)
    end
  end

  # CR 608.2d: the only legal answer to an optional move of an absent or unmovable named
  # object is "no" — record the auto-decline; a filter-picking move simply skips the player.
  defp settle_unavailable_move(state, pid, true, 0, plan) do
    %{spec: spec, more_pids: more_pids, acc_oids: acc_oids, events: events, cont: cont} = plan
    declined_ev = %Events.OptionalActionDeclined{player_id: pid, action: :move_zone}

    gather_choose_and_move_choices(
      state,
      more_pids,
      spec,
      acc_oids,
      events ++ [declined_ev],
      cont
    )
  end

  defp settle_unavailable_move(state, _pid, _named?, _min, plan) do
    %{spec: spec, more_pids: more_pids, acc_oids: acc_oids, events: events, cont: cont} = plan
    gather_choose_and_move_choices(state, more_pids, spec, acc_oids, events, cont)
  end

  defp prompt_choose_and_move(state, pid, min_n, eff_max, candidates, plan) do
    %{
      from_zone: from_zone,
      pred: pred,
      dest: dest,
      opts: opts,
      reason: reason,
      more_pids: more_pids,
      acc_oids: acc_oids,
      cont: %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
    } = plan

    player = Map.fetch!(state.players, pid)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    suffix = move_reason_suffix(reason, dest)

    prompt = %Prompt{
      id: prompt_id,
      player_id: pid,
      kind: :choose_objects,
      message:
        "#{player.name}: Choose #{Descriptions.format_card_range(min_n, eff_max)}#{suffix}.",
      allow_mana_abilities?: false,
      options: %{
        reason: reason,
        min: min_n,
        max: eff_max,
        candidates: candidates,
        destination: dest,
        source_entity_id: Map.get(ctx, :source_entity_id)
      },
      continuation:
        {__MODULE__, :handle_choose_and_move,
         %{
           candidates: candidates,
           min: min_n,
           max: eff_max,
           remaining_pids: more_pids,
           from_zone: from_zone,
           pred: pred,
           dest: dest,
           opts: opts,
           acc_oids: acc_oids,
           frames: rest,
           ctx: ctx,
           env: env,
           on_complete: on_complete
         }}
    }

    {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
     plan[:events]}
  end

  # CR 603.5 / CR 608.2d / CR 708.2: Prompt `:confirm_may` for an optional move of a
  # single named object; keep the object ID in the continuation and refer only to "it"
  # in the prompt message so face-down card identities are never leaked.
  defp prompt_optional_named_move(state, pid, only_oid, plan) do
    %{
      from_zone: from_zone,
      pred: pred,
      dest: dest,
      opts: opts,
      reason: reason,
      more_pids: more_pids,
      acc_oids: acc_oids,
      events: events,
      cont: %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
    } = plan

    if OptionalAction.may_move_object_legal?(state, only_oid, dest, opts, ctx) do
      player = Map.fetch!(state.players, pid)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: pid,
        kind: :confirm_may,
        message: "#{player.name}: Choose whether to #{named_move_verb(reason)} it.",
        allow_mana_abilities?: false,
        options: %{
          action: :move_zone,
          object_id: only_oid,
          source_entity_id: Map.get(ctx, :source_entity_id)
        },
        continuation:
          {__MODULE__, :handle_optional_named_move,
           %{
             object_id: only_oid,
             from_zone: from_zone,
             pred: pred,
             dest: dest,
             opts: opts,
             remaining_pids: more_pids,
             acc_oids: acc_oids,
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }}
      }

      {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
       events}
    else
      declined_ev = %Events.OptionalActionDeclined{player_id: pid, action: :move_zone}

      gather_choose_and_move_choices(
        state,
        more_pids,
        {from_zone, pred, dest, opts},
        acc_oids,
        events ++ [declined_ev],
        plan[:cont]
      )
    end
  end

  defp named_move_verb(:return), do: "return"
  defp named_move_verb(_reason), do: "move"

  # CR 608.2d: re-verify at answer time that the named object is still a legal candidate of
  # the move — still in the source zone, still matching the text's predicate, still controlled
  # by the answering player (CR 701.21a / CR 800.4a can end control or attachments) — and
  # still movable to the destination. `OptionalAction.may_move_object_legal?/5` alone checks neither the
  # predicate nor controller (the Validator forbids `:from` in `:choose_and_move` opts).
  defp named_move_still_legal?(state, pid, oid, {from_zone, pred, dest, opts}, ctx, env) do
    oid in Movement.choose_and_move_candidates(state, pid, from_zone, pred, opts, ctx, env) and
      OptionalAction.may_move_object_legal?(state, oid, dest, opts, ctx)
  end

  # Serialized `:confirm_may` continuation for an optional move of a single named
  # object (CR 603.5 / CR 608.2c–d). Accepts only `true` / `false`; re-verifies
  # legality on `true` and appends to the APNAP move batch before continuing.
  @doc false
  @spec handle_optional_named_move(GameState.t(), Prompt.t(), term(), map()) :: result()
  def handle_optional_named_move(
        %GameState{} = state,
        %Prompt{player_id: pid},
        true,
        %{
          object_id: oid,
          from_zone: from_zone,
          pred: pred,
          dest: dest,
          opts: opts,
          remaining_pids: more_pids,
          acc_oids: acc_oids,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      ) do
    if named_move_still_legal?(state, pid, oid, {from_zone, pred, dest, opts}, ctx, env) do
      cleared = %{state | pending_prompt: nil}

      gather_choose_and_move_choices(
        cleared,
        more_pids,
        {from_zone, pred, dest, opts},
        [{pid, oid} | acc_oids],
        [],
        %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
      )
    else
      {:error, :illegal_may_choice}
    end
  end

  def handle_optional_named_move(
        %GameState{} = state,
        %Prompt{player_id: _pid},
        false,
        %{
          from_zone: from_zone,
          pred: pred,
          dest: dest,
          opts: opts,
          remaining_pids: more_pids,
          acc_oids: acc_oids,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      ) do
    gather_choose_and_move_choices(
      %{state | pending_prompt: nil},
      more_pids,
      {from_zone, pred, dest, opts},
      acc_oids,
      [],
      %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
    )
  end

  def handle_optional_named_move(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_may_choice}

  defp move_reason_suffix(_, :library), do: " to put on top of your library, top card first"
  defp move_reason_suffix(:return, _), do: " to return"
  defp move_reason_suffix(:choose, _), do: ""

  # Serialized `:choose_objects` continuation for `{:choose_and_move, ...}`
  # (CR 608.2d / CR 101.4). Validates selection bounds and advances APNAP gathering.
  @doc false
  def handle_choose_and_move(
        %GameState{} = state,
        %Prompt{player_id: chooser_pid},
        chosen_ids,
        %{
          candidates: candidates,
          min: min_n,
          max: max_n,
          remaining_pids: more_pids,
          from_zone: from_zone,
          pred: pred,
          dest: dest,
          opts: opts,
          acc_oids: acc_oids,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when is_list(chosen_ids) do
    if Prompt.valid_selection?(chosen_ids, candidates, min_n, max_n) do
      cleared = %{state | pending_prompt: nil}
      chosen_entries = Enum.map(chosen_ids, &{chooser_pid, &1})
      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

      gather_choose_and_move_choices(
        cleared,
        more_pids,
        {from_zone, pred, dest, opts},
        acc_oids ++ chosen_entries,
        [],
        cont
      )
    else
      {:error, :invalid_object_choice}
    end
  end

  def handle_choose_and_move(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_object_choice}

  defp validate_optional_x_mana_payment(pool, resolved_mana, allocation) do
    cond do
      ManaCost.zero?(resolved_mana) and allocation == %{} ->
        {:ok, nil, nil}

      ManaCost.zero?(resolved_mana) ->
        {:error, :invalid_mana_payment}

      true ->
        ManaPool.validate_payment_with_units(pool, resolved_mana, allocation,
          spend_context: %{kind: :optional_cost, chars: nil}
        )
    end
  end

  # A non-reflexive payment resolves its effect immediately with the chosen X.
  defp record_may_payment(state, pid, mana_alloc, costs, x, %{branch_acc: branch} = meta) do
    {state, moves} =
      OptionalPayment.build_optional_payment_events(state, pid, mana_alloc, costs, meta.ctx)

    frames = [branch.if_paid, {:restore_x, Map.get(meta.ctx, :x_value)} | meta.frames]
    ctx = Map.put(meta.ctx, :x_value, x)

    apply_and_step(
      %{state | pending_prompt: nil},
      moves,
      frames,
      ctx,
      meta.env,
      [],
      meta.on_complete
    )
  end

  defp record_may_payment(
         state,
         pid,
         mana_alloc,
         opt_costs,
         x_val,
         %{
           costs: costs,
           reflexive_body: body,
           more_pids: more_pids,
           paid_entries: paid_entries,
           frames: rest,
           ctx: ctx,
           env: env,
           on_complete: on_complete
         }
       ) do
    cleared = %{state | pending_prompt: nil}
    next_entries = [{pid, mana_alloc, opt_costs, x_val} | paid_entries]

    step(
      cleared,
      [{:may_pay_reflexive_players, more_pids, next_entries, costs, opt_costs, body} | rest],
      ctx,
      env,
      [],
      on_complete
    )
  end

  defp commit_may_pay_reflexive_batch(state, [], _body, rest, ctx, env, events, on_complete) do
    step(state, rest, ctx, env, events, on_complete)
  end

  defp commit_may_pay_reflexive_batch(
         state,
         paid_entries,
         body,
         rest,
         ctx,
         env,
         events,
         on_complete
       ) do
    live_entries =
      Enum.filter(paid_entries, fn {pid, _, _, _} -> ExecutionContext.live_player?(state, pid) end)

    if live_entries == [] do
      step(state, rest, ctx, env, events, on_complete)
    else
      {next_state, pay_req} =
        Enum.reduce(live_entries, {state, []}, fn {pid, mana_alloc, opt_costs, _x_val},
                                                  {acc_s, acc_evs} ->
          {s2, evs} =
            OptionalPayment.build_optional_payment_events(acc_s, pid, mana_alloc, opt_costs, ctx)

          {s2, acc_evs ++ evs}
        end)

      x_vals = Enum.map(live_entries, &elem(&1, 3))
      next_frames = [{:queue_reflexive_trigger_batch, x_vals, body} | rest]
      apply_and_step(next_state, pay_req, next_frames, ctx, env, events, on_complete)
    end
  end

  defp pick_random_discards_for_player(pid, {acc_s, acc_evs}, n, ctrl) do
    hand = Zones.ids(acc_s, {:hand, pid})
    k = min(n, length(hand))

    if k > 0 do
      {picked, s2} = GameState.pick_random(acc_s, hand, k)
      evs = Enum.map(picked, &build_random_discard_event(pid, &1, ctrl))
      {s2, acc_evs ++ evs}
    else
      {acc_s, acc_evs}
    end
  end

  defp build_random_discard_event(pid, oid, ctrl) do
    %Events.DiscardCard{
      player_id: pid,
      object_id: oid,
      reason: :effect,
      caused_by_controller_id: ctrl
    }
  end

  defp queue_reflexive_trigger_entry(state, body, x_val, ctx) do
    # CR 603.12: Queue reflexive triggered ability immediately; it will be stacked
    # the next time triggers are flushed (after the outer ability finishes resolving).
    {tid, after_alloc} = GameState.allocate_trigger_id(state)
    src_oid = Map.get(ctx, :source_object_id)
    src_eid = ExecutionContext.resolve_source_entity_id(after_alloc, src_oid, ctx)
    src_name = resolve_source_name(after_alloc, src_oid, ctx)

    src_zone =
      case src_oid && (Map.get(after_alloc.objects, src_oid) || Map.get(after_alloc.lki, src_oid)) do
        %{zone: z} -> z
        _ -> :battlefield
      end

    ctrl = Map.fetch!(ctx, :controller_id)
    # Preserve the originating ability's line number on reflexive triggers for
    # consistent display and trigger identification.
    line = Map.get(ctx, :line, 1)
    ab_id = {:reflexive, Map.get(ctx, :ability_id), tid}
    effective_x = if is_nil(x_val), do: Map.get(ctx, :x_value), else: x_val

    pending = %PendingTrigger{
      id: tid,
      controller_id: ctrl,
      source_object_id: src_oid,
      source_entity_id: src_eid,
      source_zone: src_zone,
      source_name: src_name,
      ability_id: ab_id,
      line: line,
      text: Map.get(body, :text) || Map.get(ctx, :text),
      event: :reflexive,
      filter: :self,
      targets: Map.get(body, :targets, []),
      effect: body.effect,
      x_value: effective_x,
      source_lki: Map.get(ctx, :source_lki) || (src_oid && Map.get(after_alloc.lki, src_oid))
    }

    queued_ev = %Events.TriggerQueued{
      trigger_id: tid,
      controller_id: ctrl,
      source_object_id: src_oid,
      source_entity_id: src_eid,
      source_zone: src_zone,
      source_name: src_name,
      ability_id: ab_id,
      line: line
    }

    {%{after_alloc | pending_triggers: after_alloc.pending_triggers ++ [pending]}, queued_ev}
  end

  # Serialized `:retarget_stack_object` continuation (CR 115.7a). Validates the
  # new target assignment via `Preme.Targeting.validate_retarget/3` and emits
  # `%Events.RetargetStackObject{}` plus `%Events.BecomesTargeted{}` for new refs.
  @doc false
  def handle_retarget_stack_object(
        %GameState{} = state,
        %Prompt{},
        answer,
        %{
          target_stack_oid: target_oid,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      ) do
    if is_list(answer) and List.improper?(answer) do
      {:error, :invalid_retarget_answer}
    else
      do_handle_retarget_stack_object(state, target_oid, answer, rest, ctx, env, on_complete)
    end
  end

  defp do_handle_retarget_stack_object(state, target_oid, answer, rest, ctx, env, on_complete) do
    cleared = %{state | pending_prompt: nil}

    case Targeting.validate_retarget(cleared, target_oid, answer) do
      {:ok, new_targets_map, newly_targeted_refs, target_ctrl} ->
        old_targets =
          case Map.get(cleared.objects, target_oid) do
            %GameObject{stack_data: %{targets: t}} -> t
            _ -> %{}
          end

        retarget_ev = %Events.RetargetStackObject{
          object_id: target_oid,
          old_targets: old_targets,
          new_targets: new_targets_map
        }

        becomes_targeted_evs =
          newly_targeted_refs
          |> Enum.filter(&(match?({:object, _}, &1) or match?({:player, _}, &1)))
          |> Enum.uniq()
          |> Enum.map(fn ref ->
            %Events.BecomesTargeted{
              target_ref: ref,
              stack_object_id: target_oid,
              controller_id: target_ctrl
            }
          end)

        apply_and_step(
          cleared,
          [retarget_ev | becomes_targeted_evs],
          rest,
          ctx,
          env,
          [],
          on_complete
        )

      {:error, _} = err ->
        err
    end
  end

  # --- Scry choice gathering (CR 701.22c) ---

  defp gather_scry_choices(state, pending, chosen, rest, ctx, env, events, on_complete) do
    resume = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

    case LibraryChoice.collect(
           state,
           :scry,
           pending,
           chosen,
           resume,
           {__MODULE__, :handle_scry},
           events
         ) do
      {:complete, batch} -> apply_and_step(state, batch, rest, ctx, env, events, on_complete)
      {:awaiting_input, _, _, _, _} = paused -> paused
    end
  end

  # --- CR 707.10: spell copies and new targets ---

  defp create_spell_copies(
         state,
         _template,
         0,
         _new_targets?,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    step(state, rest, ctx, env, events, on_complete)
  end

  defp create_spell_copies(
         state,
         template,
         count,
         new_targets?,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete} = cont
       )
       when is_integer(count) and count > 0 do
    # CR 707.10 / CR 800.4b / CR 800.4d: A spell copy that would be owned/controlled by
    # a player who has left the game is not created.
    if ExecutionContext.live_player?(state, template.controller_id) do
      slots = Copy.copy_target_slots(state, template, template.controller_id)

      if new_targets? and slots != [] do
        prompt_new_targets(state, template, slots, count - 1, new_targets?, events, cont)
      else
        put_copy_on_stack(state, template, template, count - 1, new_targets?, events, cont)
      end
    else
      step(state, rest, ctx, env, events, on_complete)
    end
  end

  defp prompt_new_targets(
         state,
         copy_template,
         slots,
         remaining_copies,
         new_targets?,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    pid = copy_template.controller_id
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    sd = copy_template.stack_data || %{}

    prompt = %Prompt{
      id: prompt_id,
      player_id: pid,
      kind: :choose_new_targets,
      message: "You may choose new targets for the copy.",
      options: %{
        copy_of: copy_template.base.name,
        copied_from_object_id: Map.get(sd, :copied_from_object_id),
        chosen_modes: Map.get(sd, :chosen_modes, []),
        mode_slots: Map.get(sd, :mode_slots),
        face_slots: Map.get(sd, :face_slots),
        slots:
          Enum.map(
            slots,
            &Map.take(&1, [:slot_id, :spec, :current, :legal_targets, :kept_division])
          )
      },
      continuation:
        {__MODULE__, :handle_new_targets,
         %{
           copy: copy_template,
           slots: slots,
           remaining_copies: remaining_copies,
           new_targets?: new_targets?,
           frames: rest,
           ctx: ctx,
           env: env,
           on_complete: on_complete
         }}
    }

    {:awaiting_input, pid, prompt, %{state | pending_prompt: prompt, priority_player_id: nil},
     events}
  end

  # Serialized `:choose_new_targets` continuation (CR 707.10c). Accepts `:keep`
  # or one target per original target in the original's order: an unchanged target
  # may be illegal, a changed target must be legal for its slot (hexproof
  # included), a slot cannot name one target twice (CR 115.3), and only the final
  # set is judged against the slot's constraint so a change cannot make an
  # unchanged target illegal (CR 115.7d–e). Remaps target divisions when present.
  @doc false
  def handle_new_targets(%GameState{} = state, %Prompt{player_id: pid}, answer, meta) do
    %{
      copy: template,
      slots: slots,
      frames: rest,
      ctx: ctx,
      env: env,
      on_complete: oc
    } = meta

    remaining = Map.get(meta, :remaining_copies, 0)
    new_targets? = Map.get(meta, :new_targets?, true)
    cleared = %{state | pending_prompt: nil}

    case Copy.new_targets_from_answer(cleared, template, slots, answer, pid) do
      {:ok, targets} ->
        sd = template.stack_data
        merged_targets = Map.merge(sd.targets, targets)

        next_sd =
          case Map.get(sd, :divisions) do
            divs when is_map(divs) and map_size(divs) > 0 ->
              %{
                sd
                | targets: merged_targets,
                  divisions: Targeting.remap_divisions(divs, sd.targets, merged_targets)
              }

            _ ->
              %{sd | targets: merged_targets}
          end

        copy = %{template | stack_data: next_sd}
        cont = %{frames: rest, ctx: ctx, env: env, on_complete: oc}
        put_copy_on_stack(cleared, copy, template, remaining, new_targets?, [], cont)

      {:error, _} = err ->
        err
    end
  end

  defp put_copy_on_stack(
         state,
         copy,
         template,
         remaining,
         new_targets?,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    next_frames = [{:create_spell_copies, template, remaining, new_targets?} | rest]

    apply_and_step(
      state,
      [%Events.CreateSpellCopy{object: copy}],
      next_frames,
      ctx,
      env,
      events,
      on_complete
    )
  end

  # CR 611.2c / CR 608.2b / CR 800.4b: Resolve dynamic registration modifications; skip individual
  # unresolvable modifications (e.g. `:no_information` on an illegal target's stat or a lost
  # player as new controller) so sibling modifications still apply, and skip registration only if
  # no modifications remain.
  defp resolve_registration_mods(state, mods, ctx, env) do
    resolved = Enum.flat_map(mods, &resolve_registration_mod(state, &1, ctx, env))

    case resolved do
      [] -> :no_player
      non_empty -> {:ok, non_empty}
    end
  end

  defp resolve_registration_mod(
         state,
         {:layer2, {:set_controller, :source_controller}} = mod,
         ctx,
         _env
       ) do
    ctrl =
      case Map.get(ctx, :source_object_id) do
        oid when is_integer(oid) ->
          case Characteristics.get(state, oid) do
            {:ok, %{controller_id: c}} -> c
            _ -> Map.get(ctx, :controller_id)
          end

        _ ->
          Map.get(ctx, :controller_id)
      end

    if ExecutionContext.live_player?(state, ctrl), do: [mod], else: []
  end

  defp resolve_registration_mod(
         state,
         {:layer2, {:set_controller, {:player, pid}}} = mod,
         _ctx,
         _env
       ) do
    if ExecutionContext.live_player?(state, pid), do: [mod], else: []
  end

  defp resolve_registration_mod(state, {:layer2, {:set_controller, :controller}}, ctx, _env) do
    pid = Map.fetch!(ctx, :controller_id)

    if ExecutionContext.live_player?(state, pid),
      do: [{:layer2, {:set_controller, {:player, pid}}}],
      else: []
  end

  defp resolve_registration_mod(state, {:layer2, {:set_controller, subj}}, ctx, env) do
    case Eval.resolve_live_players_apnap(state, subj, ctx, env) do
      [pid | _] -> [{:layer2, {:set_controller, {:player, pid}}}]
      [] -> []
    end
  end

  defp resolve_registration_mod(state, {:layer7c, {:modify_pt, {expr_p, expr_t}}}, ctx, env)
       when not is_integer(expr_p) or not is_integer(expr_t) do
    case {Eval.eval_int_checked(state, expr_p, ctx, env),
          Eval.eval_int_checked(state, expr_t, ctx, env)} do
      {{:ok, dp}, {:ok, dt}} -> [{:layer7c, {:modify_pt, {dp, dt}}}]
      _ -> []
    end
  end

  defp resolve_registration_mod(state, {:rule, {:cant_block_object, attacker_subj}}, ctx, env) do
    case attacker_subj do
      oid when is_integer(oid) ->
        [{:rule, {:cant_block_object, oid}}]

      subj ->
        state
        |> Eval.resolve_objects(subj, ctx, env)
        |> Enum.map(&{:rule, {:cant_block_object, &1}})
    end
  end

  defp resolve_registration_mod(_state, mod, _ctx, _env), do: [mod]

  defp filter_eligible_cast_candidates(state, pid, candidates, opts, ctx) do
    Permissions.filter_eligible_cast_candidates(
      state,
      pid,
      candidates,
      opts,
      ctx,
      effective_cast_from_exile_opts(opts)
    )
  end

  defp maybe_put_madness_cost(cast_opts, %{madness_cost: mc}),
    do: Map.put(cast_opts, :madness_cost, mc)

  defp maybe_put_madness_cost(cast_opts, _opts), do: cast_opts

  defp maybe_put_suspend_haste(cast_opts, %{suspend_haste?: true}),
    do: Map.put(cast_opts, :suspend_haste?, true)

  defp maybe_put_suspend_haste(cast_opts, _opts), do: cast_opts

  defp maybe_put_max_spell_mv(cast_opts, _opts, n) when is_integer(n),
    do: Map.put(cast_opts, :max_spell_mv, n)

  defp maybe_put_max_spell_mv(cast_opts, %{max_spell_mv: n}, _resolved) when is_integer(n),
    do: Map.put(cast_opts, :max_spell_mv, n)

  defp maybe_put_max_spell_mv(cast_opts, _opts, _resolved), do: cast_opts

  defp maybe_put_spell_filter(cast_opts, :any), do: cast_opts
  defp maybe_put_spell_filter(cast_opts, nil), do: cast_opts
  defp maybe_put_spell_filter(cast_opts, pred), do: Map.put(cast_opts, :spell_filter, pred)

  defp cascade_spell_mana_value(state, subj, ctx, env) do
    case Eval.resolve_objects(state, subj, ctx, env) do
      [oid | _] ->
        case Characteristics.get(state, oid) do
          {:ok, %{mana_value: mv}} when is_integer(mv) -> mv
          _ -> cascade_lki_mana_value(state, oid, ctx)
        end

      [] ->
        cascade_lki_mana_value(state, Map.get(ctx, :source_object_id), ctx)
    end
  end

  defp cascade_lki_mana_value(state, oid, ctx) do
    case Map.get(ctx, :source_lki) do
      %{characteristics: %{mana_value: mv}} when is_integer(mv) ->
        mv

      _ ->
        case oid && Map.get(state.lki, oid) do
          %{characteristics: %{mana_value: mv}} when is_integer(mv) -> mv
          _ -> 0
        end
    end
  end

  defp step_cascade_exile(state, pid, spell_mv, oids_acc, rest, ctx, env, events, on_complete) do
    lib_ids = Zones.ids(state, {:library, pid})

    case lib_ids do
      [] ->
        bottom_frame = {:cascade_bottom_rest, pid, Enum.reverse(oids_acc)}
        step(state, [bottom_frame | rest], ctx, env, events, on_complete)

      [top_oid | _] ->
        move = %Events.MoveZone{
          object_id: top_oid,
          to: :exile,
          controller_id: pid,
          reason: :cascade,
          position: :top
        }

        EventPipeline.apply_all_with_batch_events(
          state,
          [move],
          {__MODULE__, :resume_cascade_exile_step,
           %{
             pid: pid,
             spell_mv: spell_mv,
             prev_top: top_oid,
             prev_lib_len: length(lib_ids),
             exiled_oids: oids_acc,
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }},
          events
        )
    end
  end

  # Pipeline continuation after exiling one card during cascade (CR 702.85a).
  # Stops and offers a free cast on a nonland card with mana value < `spell_mv`,
  # aborts if a replacement leaves the library top unchanged, or exiles the next card.
  @doc false
  def resume_cascade_exile_step(
        next_state,
        %{
          pid: pid,
          spell_mv: spell_mv,
          exiled_oids: oids_acc,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        } = meta,
        caller_events,
        batch_events
      ) do
    {next_ctx, next_env} = ExecutionContext.after_batch(ctx, env, caller_events, batch_events)
    moved_oid = extract_cascade_exiled_oid(batch_events)
    next_oids = if is_integer(moved_oid), do: [moved_oid | oids_acc], else: oids_acc
    cur_lib = Zones.ids(next_state, {:library, pid})

    top_unchanged? =
      case meta do
        %{prev_top: top, prev_lib_len: len} ->
          match?([^top | _], cur_lib) and length(cur_lib) == len

        %{prev_lib: prev_lib} ->
          cur_lib == prev_lib

        _ ->
          false
      end

    cond do
      not ExecutionContext.live_player?(next_state, pid) ->
        step(next_state, rest, next_ctx, next_env, caller_events, on_complete)

      cascade_hit?(next_state, moved_oid, spell_mv) ->
        bottom_frame = {:cascade_bottom_rest, pid, Enum.reverse(next_oids)}

        cont = %{
          frames: [bottom_frame | rest],
          ctx: next_ctx,
          env: next_env,
          on_complete: on_complete
        }

        opts = %{
          without_paying?: true,
          any_number?: false,
          max_spell_mv: spell_mv - 1
        }

        prompt_cast_from_exile(next_state, pid, [moved_oid], opts, caller_events, cont)

      top_unchanged? ->
        # Guard against replacements that leave the top library card unchanged.
        bottom_frame = {:cascade_bottom_rest, pid, Enum.reverse(next_oids)}
        step(next_state, [bottom_frame | rest], next_ctx, next_env, caller_events, on_complete)

      true ->
        step_cascade_exile(
          next_state,
          pid,
          spell_mv,
          next_oids,
          rest,
          next_ctx,
          next_env,
          caller_events,
          on_complete
        )
    end
  end

  # Pipeline continuation after deterministic cascade bottom moves; emits
  # `%Events.LibraryBottomPut{random?: true}` per owner to randomize bottom order
  # without disclosing secret positions in public `MoveZone` events (CR 702.85a).
  @doc false
  def resume_cascade_bottom_moves(
        next_state,
        %{frames: rest, ctx: ctx, env: env, on_complete: on_complete},
        caller_events,
        batch_events
      ) do
    {next_ctx, next_env} = ExecutionContext.after_batch(ctx, env, caller_events, batch_events)

    by_owner =
      Enum.reduce(batch_events, %{}, fn
        %Events.MoveZone{to: {:library, owner_id}, new_object_id: noid}, acc
        when is_integer(noid) ->
          Map.update(acc, owner_id, [noid], &(&1 ++ [noid]))

        _, acc ->
          acc
      end)

    put_evs =
      by_owner
      |> Enum.sort()
      |> Enum.map(fn {owner_id, new_oids} ->
        %Events.LibraryBottomPut{
          player_id: owner_id,
          object_ids: new_oids,
          random?: true
        }
      end)

    if put_evs == [] do
      step(next_state, rest, next_ctx, next_env, caller_events, on_complete)
    else
      apply_and_step(next_state, put_evs, rest, next_ctx, next_env, caller_events, on_complete)
    end
  end

  defp extract_cascade_exiled_oid(evs) do
    case Enum.find(evs, &match?(%Events.MoveZone{to: :exile}, &1)) do
      %Events.MoveZone{new_object_id: new_oid} when is_integer(new_oid) -> new_oid
      _ -> nil
    end
  end

  defp cascade_hit?(state, moved_oid, spell_mv) when is_integer(moved_oid) do
    case Characteristics.get(state, moved_oid) do
      {:ok, %{types: types, mana_value: mv}} ->
        :land not in types and is_integer(mv) and mv < spell_mv

      _ ->
        false
    end
  end

  defp cascade_hit?(_state, _moved_oid, _spell_mv), do: false

  defp replacement_scope(_state, :global, _ctx, _env), do: nil

  defp replacement_scope(state, subj, ctx, env) do
    case Eval.resolve_objects(state, subj, ctx, env) do
      [] -> :empty
      oids -> MapSet.new(oids)
    end
  end

  defp resolve_source_name(state, src_oid, ctx) do
    Map.get(ctx, :source_name) || lookup_source_name(state, src_oid)
  end

  defp lookup_source_name(state, oid) when is_integer(oid) do
    case Characteristics.get(state, oid) do
      {:ok, %{name: name}} -> name
      _ -> lookup_lki_source_name(state, oid)
    end
  end

  defp lookup_source_name(_state, _oid), do: nil

  defp lookup_lki_source_name(state, oid) do
    case Map.get(state.lki, oid) do
      %{characteristics: %{name: name}} -> name
      _ -> nil
    end
  end

  defp start_may_step(state, subj, inner_op, rest, ctx, env, events, on_complete) do
    players = Eval.resolve_live_players_apnap(state, subj, ctx, env)
    ctrl = Map.get(ctx, :controller_id)
    bind_players? = length(players) > 1 or match?([only] when only != ctrl, players)

    cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
    prompt_next_may(state, players, [], {bind_players?, subj}, inner_op, events, cont)
  end

  defp prompt_next_may(
         state,
         [],
         consenting,
         bind_spec,
         inner_op,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    live_consenting = Enum.filter(consenting, &ExecutionContext.live_player?(state, &1))

    case live_consenting do
      [] ->
        step(state, rest, ctx, env, events, on_complete)

      players ->
        # CR 101.4 / CR 608.2d: consenting players act simultaneously.
        bound_op = OptionalAction.bind_consent(inner_op, players, bind_spec, ctx)
        step(state, [bound_op | rest], ctx, env, events, on_complete)
    end
  end

  defp prompt_next_may(
         state,
         [pid | more_players],
         consenting,
         bind_players?,
         inner_op,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete} = cont
       ) do
    case Map.get(state.players, pid) do
      %Player{lost?: false} = player ->
        if OptionalAction.may_option_legal?(state, pid, inner_op, bind_players?, ctx, env) do
          {prompt_id, state} = GameState.allocate_prompt_id(state)

          prompt = %Prompt{
            id: prompt_id,
            player_id: pid,
            kind: :confirm_may,
            message: "#{player.name}: Choose whether to perform optional action.",
            options: OptionalAction.prompt_options(inner_op),
            continuation:
              {__MODULE__, :handle_confirm_may,
               %{
                 inner_op: inner_op,
                 pending_players: more_players,
                 consenting: consenting,
                 bind_players?: bind_players?,
                 frames: rest,
                 ctx: ctx,
                 env: env,
                 on_complete: on_complete
               }},
            allow_mana_abilities?: false
          }

          {:awaiting_input, pid, prompt,
           %{state | priority_player_id: nil, pending_prompt: prompt}, events}
        else
          # CR 608.2d / CR 701.17b: A player can't choose an illegal or impossible optional action;
          # do not offer the choice (automatically decline, record `OptionalActionDeclined`, and continue).
          declined_ev = %Events.OptionalActionDeclined{
            player_id: pid,
            action: may_action_tag(inner_op)
          }

          prompt_next_may(
            state,
            more_players,
            consenting,
            bind_players?,
            inner_op,
            events ++ [declined_ev],
            cont
          )
        end

      _ ->
        prompt_next_may(state, more_players, consenting, bind_players?, inner_op, events, cont)
    end
  end

  defp bind_controller_in_predicate({:controller, :you}, pid), do: {:controller, {:player, pid}}

  defp bind_controller_in_predicate({:and, ps}, pid),
    do: {:and, Enum.map(ps, &bind_controller_in_predicate(&1, pid))}

  defp bind_controller_in_predicate({:or, ps}, pid),
    do: {:or, Enum.map(ps, &bind_controller_in_predicate(&1, pid))}

  defp bind_controller_in_predicate({:not, p}, pid),
    do: {:not, bind_controller_in_predicate(p, pid)}

  defp bind_controller_in_predicate(other, _pid), do: other

  defp resolve_object_power_or_lki(state, oid) do
    case Characteristics.get(state, oid) do
      {:ok, %Characteristics{power: p}} when is_integer(p) ->
        p

      _ ->
        case Map.get(state.lki, oid) do
          %{characteristics: %Characteristics{power: p}} when is_integer(p) -> p
          _ -> 0
        end
    end
  end

  defp stamp_mana_effect_source(nil, _state, _ctx), do: nil

  defp stamp_mana_effect_source(%{} = eff, state, ctx) do
    src_oid = Map.get(ctx, :source_object_id)

    eff
    |> Map.put_new(:source_object_id, src_oid)
    |> Map.put_new(:source_name, resolve_source_name(state, src_oid, ctx))
  end

  # CR 106.6 / CR 106.6a: When producing mana carrying an `on_spend_effect`, allocate a
  # distinct `{:on_spend_effect, id}` tag per unit so the payer can explicitly select or
  # avoid spending individual `on_spend_effect` units via `%{pay: ..., tags: ...}`.
  defp build_add_mana_events(state, pid, src, pairs, restriction, nil, persist?) do
    evs =
      Enum.map(pairs, fn {mt, qty} ->
        %Events.AddMana{
          player_id: pid,
          mana_type: mt,
          amount: qty,
          source_id: src,
          restriction: restriction,
          on_spend_effect: nil,
          persist_until_eot?: persist?
        }
      end)

    {state, evs}
  end

  defp build_add_mana_events(state, pid, src, pairs, restriction, on_spend_eff, persist?) do
    {next_state, rev_evs} =
      Enum.reduce(pairs, {state, []}, fn {mt, qty}, acc ->
        Enum.reduce(1..qty, acc, fn _, {s_acc, ev_acc} ->
          {id, s_next} = GameState.allocate_effect_id(s_acc)

          ev = %Events.AddMana{
            player_id: pid,
            mana_type: mt,
            amount: 1,
            source_id: src,
            tag: {:on_spend_effect, id},
            restriction: restriction,
            on_spend_effect: on_spend_eff,
            persist_until_eot?: persist?
          }

          {s_next, [ev | ev_acc]}
        end)
      end)

    {next_state, Enum.reverse(rev_evs)}
  end

  # CR 400.3 / CR 101.4: Gather each owner's top/bottom choice in APNAP order before moving.
  defp gather_owner_library_position_choices(
         state,
         [],
         chosen,
         rest,
         ctx,
         env,
         events,
         on_complete
       ) do
    move_events = ZoneMove.positioned(state, chosen)

    apply_and_step(state, move_events, rest, ctx, env, events, on_complete)
  end

  defp gather_owner_library_position_choices(
         state,
         [{owner_id, oid} | more],
         chosen,
         rest,
         ctx,
         env,
         events,
         on_complete
       ) do
    if not ZoneMove.pending?(state, owner_id, oid) do
      gather_owner_library_position_choices(
        state,
        more,
        chosen,
        rest,
        ctx,
        env,
        events,
        on_complete
      )
    else
      player = Map.fetch!(state.players, owner_id)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: owner_id,
        kind: :choose_option,
        message:
          "#{player.name}: Choose whether to put the card on the top or bottom of your library.",
        allow_mana_abilities?: false,
        options: %{
          options: [:top, :bottom],
          reason: :library_position,
          object_id: oid
        },
        continuation:
          {__MODULE__, :handle_owner_library_position,
           %{
             owner_id: owner_id,
             object_id: oid,
             remaining_items: more,
             chosen: chosen,
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }}
      }

      {:awaiting_input, owner_id, prompt,
       %{state | priority_player_id: nil, pending_prompt: prompt}, events}
    end
  end

  # Serialized `:choose_option` continuation for `:owner_choice` library moves
  # (CR 400.3 / CR 101.4). Accepts `:top` or `:bottom` and advances APNAP gathering.
  @doc false
  def handle_owner_library_position(
        %GameState{} = state,
        %Prompt{},
        choice,
        %{
          owner_id: owner_id,
          object_id: oid,
          remaining_items: more,
          chosen: chosen,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when choice in [:top, :bottom] do
    cleared = %{state | pending_prompt: nil}

    gather_owner_library_position_choices(
      cleared,
      more,
      chosen ++ [{owner_id, oid, choice}],
      rest,
      ctx,
      env,
      [],
      on_complete
    )
  end

  def handle_owner_library_position(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_option_choice}

  # Synchronous producers have already applied their events. Record the
  # new batch once, keeping earlier caller events out of lexical captures.
  defp step_after_emission(state, emitted, rest, ctx, env, events, on_complete) do
    {ctx, env} = ExecutionContext.after_batch(ctx, env, events, emitted)
    step(state, rest, ctx, env, events ++ emitted, on_complete)
  end

  defp continue_effect(:skip, state, rest, ctx, env, events, on_complete),
    do: step(state, rest, ctx, env, events, on_complete)

  defp continue_effect({:batch, batch}, state, rest, ctx, env, events, on_complete),
    do: apply_and_step(state, batch, rest, ctx, env, events, on_complete)

  # CR 616.1: Applies a batch through the pausable pipeline, isolating the batch's
  # own emitted events for any active lexical `:let` binding (even across pauses).
  defp apply_and_step(state, batch, rest, ctx, env, events, on_complete) do
    EventPipeline.apply_all_with_batch_events(
      state,
      batch,
      {__MODULE__, :resume_after_batch,
       %{
         before_players:
           if(match?({Stack, :finish_mana_ability, _}, on_complete), do: state.players),
         frames: rest,
         ctx: ctx,
         env: env,
         on_complete: on_complete
       }},
      events
    )
  end

  # Internal helper recording batch events into active `:let` captures for
  # `Preme.Effects.LibraryActions` and VM continuations.
  @doc false
  defdelegate record_batch_events(env, events), to: Preme.Effects.ExecutionContext

  # Pipeline continuation after phase 1 (exile from graveyards) of `:living_swap`
  # (CR 608.2c): sacrifices matching battlefield permanents before phase 3 return.
  @doc false
  def resume_after_living_swap_exile(
        state,
        %{card_type: card_type, frames: rest, ctx: ctx, env: env, on_complete: on_complete} = meta,
        caller_events,
        batch_events
      ) do
    {next_ctx, next_env} =
      ExecutionContext.after_batch(ctx, env, caller_events, batch_events)

    exiled_entries =
      Enum.flat_map(batch_events, fn
        %Events.MoveZone{to: :exile, new_object_id: new_oid} when is_integer(new_oid) ->
          case Map.get(state.objects, new_oid) do
            %GameObject{zone: :exile, owner_id: owner_id} -> [{owner_id, new_oid}]
            _ -> []
          end

        _ ->
          []
      end)

    chars_map = Characteristics.all(state)

    phase2_evs =
      state
      |> GameState.apnap_order()
      |> Enum.flat_map(fn pid ->
        state
        |> Zones.objects(:battlefield)
        |> Enum.filter(fn obj ->
          chars = Map.fetch!(chars_map, obj.object_id)
          chars.controller_id == pid and card_type in chars.types
        end)
        |> Enum.map(fn obj ->
          %Events.MoveZone{
            object_id: obj.object_id,
            to: {:graveyard, obj.owner_id},
            controller_id: obj.owner_id,
            reason: :sacrifice,
            position: :top
          }
        end)
      end)

    next_meta =
      %{
        meta
        | ctx: next_ctx,
          env: next_env,
          frames: rest,
          on_complete: on_complete
      }
      |> Map.put(:exiled_entries, exiled_entries)

    if phase2_evs == [] do
      resume_after_living_swap_sacrifice(state, next_meta, caller_events, [])
    else
      EventPipeline.apply_all_with_batch_events(
        state,
        phase2_evs,
        {__MODULE__, :resume_after_living_swap_sacrifice, next_meta},
        caller_events
      )
    end
  end

  # Pipeline continuation after phase 2 (battlefield sacrifice) of `:living_swap`
  # (CR 608.2c): returns cards exiled in phase 1 to the battlefield simultaneously.
  @doc false
  def resume_after_living_swap_sacrifice(
        state,
        %{
          exiled_entries: exiled_entries,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        },
        caller_events,
        batch_events
      ) do
    {next_ctx, next_env} =
      ExecutionContext.after_batch(ctx, env, caller_events, batch_events)

    phase3_evs =
      Enum.flat_map(exiled_entries, fn {pid, oid} ->
        case Map.get(state.objects, oid) do
          %GameObject{zone: :exile} ->
            [
              %Events.MoveZone{
                object_id: oid,
                to: :battlefield,
                controller_id: pid,
                reason: :effect,
                position: :bottom
              }
            ]

          _ ->
            []
        end
      end)

    if phase3_evs == [] do
      step(state, rest, next_ctx, next_env, caller_events, on_complete)
    else
      apply_and_step(state, phase3_evs, rest, next_ctx, next_env, caller_events, on_complete)
    end
  end

  # Serialized prompt and pipeline continuations for manifest, cloak, and manifest
  # dread (CR 701.40, CR 701.58, CR 701.62). Delegated to `Preme.Effects.FaceDown`
  # while keeping `Preme.Effects.VM` as the saved continuation module.
  @doc false
  def resume_after_manifest_or_cloak_top(state, meta, caller_events, batch_events),
    do:
      FaceDown.resume_after_manifest_or_cloak_top(state, meta, caller_events, batch_events)
      |> finish_face_down()

  @doc false
  def resume_after_manifest_counters(state, meta, caller_events, batch_events),
    do:
      FaceDown.resume_after_manifest_counters(state, meta, caller_events, batch_events)
      |> finish_face_down()

  @doc false
  def handle_choose_manifest_or_cloak_from_hand(state, prompt, answer, meta),
    do:
      FaceDown.handle_choose_manifest_or_cloak_from_hand(state, prompt, answer, meta)
      |> finish_face_down()

  @doc false
  def resume_after_manifest_or_cloak_hand(state, meta, caller_events, batch_events),
    do:
      FaceDown.resume_after_manifest_or_cloak_hand(state, meta, caller_events, batch_events)
      |> finish_face_down()

  @doc false
  def handle_choose_manifest_dread(state, prompt, answer, meta),
    do: FaceDown.handle_choose_manifest_dread(state, prompt, answer, meta) |> finish_face_down()

  @doc false
  def resume_after_manifest_dread_entry(state, meta, caller_events, batch_events),
    do:
      FaceDown.resume_after_manifest_dread_entry(state, meta, caller_events, batch_events)
      |> finish_face_down()

  @doc false
  def resume_after_manifest_dread_gy(state, meta, caller_events, batch_events),
    do:
      FaceDown.resume_after_manifest_dread_gy(state, meta, caller_events, batch_events)
      |> finish_face_down()

  @doc false
  def resume_after_manifest_dread_attach(state, meta, caller_events, batch_events),
    do:
      FaceDown.resume_after_manifest_dread_attach(state, meta, caller_events, batch_events)
      |> finish_face_down()

  defp step_manifest_or_cloak(state, kind, player, source, opts, vm),
    do:
      FaceDown.step_manifest_or_cloak(state, kind, player, source, opts, vm) |> finish_face_down()

  defp run_manifest_dread_players(state, players, opts, rest, ctx, env, events, on_complete),
    do:
      FaceDown.run_manifest_dread_players(
        state,
        players,
        opts,
        rest,
        ctx,
        env,
        events,
        on_complete
      )
      |> finish_face_down()

  defp finish_face_down({:continue, state, frames, ctx, env, events, on_complete}),
    do: step(state, frames, ctx, env, events, on_complete)

  defp finish_face_down(result), do: result

  # Pipeline continuation for `:exile_and_suspend` / `:counter_and_suspend`
  # (CR 702.62a): adds `count` time counters to each card that reached `:exile`
  # and grants suspend if it does not already have suspend.
  @doc false
  def resume_after_exile_and_suspend(
        state,
        %{count: count, frames: rest, ctx: ctx, env: env, on_complete: on_complete},
        caller_events,
        batch_events
      ) do
    {next_ctx, next_env} =
      ExecutionContext.after_batch(ctx, env, caller_events, batch_events)

    grant_info = suspend_grant_info(state, next_ctx, count)

    followup_events =
      Enum.flat_map(batch_events, &suspend_followup_events_for_move(state, &1, grant_info))

    if followup_events == [] do
      step(state, rest, next_ctx, next_env, caller_events, on_complete)
    else
      apply_and_step(state, followup_events, rest, next_ctx, next_env, caller_events, on_complete)
    end
  end

  defp suspend_grant_info(state, ctx, count) do
    src_oid = Map.get(ctx, :source_object_id)

    %{
      count: count,
      ctrl: Map.fetch!(ctx, :controller_id),
      src_oid: src_oid,
      src_eid: ExecutionContext.resolve_source_entity_id(state, src_oid, ctx),
      src_name: resolve_source_name(state, src_oid, ctx),
      src_line: Map.get(ctx, :line)
    }
  end

  defp suspend_followup_events_for_move(
         state,
         %Events.MoveZone{to: :exile, new_object_id: exiled_oid},
         grant_info
       )
       when is_integer(exiled_oid) do
    case Map.get(state.objects, exiled_oid) do
      %GameObject{zone: :exile} = obj ->
        build_suspend_followup_events(state, exiled_oid, obj, grant_info)

      _ ->
        []
    end
  end

  defp suspend_followup_events_for_move(_state, _event, _grant_info), do: []

  defp build_suspend_followup_events(state, exiled_oid, obj, info) do
    counter_ev = %Events.AddCounter{
      object_id: exiled_oid,
      kind: "time",
      amount: info.count,
      by_player_id: info.ctrl,
      from_effect?: true
    }

    if obj.kind == :card and not object_has_suspend?(state, exiled_oid) do
      eff = %ContinuousEffect{
        id: nil,
        timestamp: nil,
        controller_id: info.ctrl,
        source_object_id: info.src_oid,
        source_entity_id: info.src_eid,
        source_name: info.src_name,
        source_line: info.src_line,
        duration: :permanent,
        affected_object_ids: MapSet.new([exiled_oid]),
        modifications: [
          {:layer6, {:grant_ability, %{kind: :suspend, count: nil, cost: nil}}}
        ]
      }

      [counter_ev, %Events.RegisterContinuousEffect{effect: eff}]
    else
      [counter_ev]
    end
  end

  defp object_has_suspend?(state, exiled_oid) do
    case Characteristics.get(state, exiled_oid) do
      {:ok, chars} -> Enum.any?(chars.abilities, &match?(%{kind: :suspend}, &1))
      _ -> false
    end
  end

  # Pipeline continuation for `:unearth_return` (CR 702.84a): grants haste and
  # registers the one-shot delayed end-step exile trigger on the returned permanent.
  @doc false
  def resume_after_unearth(
        state,
        %{frames: rest, ctx: ctx, env: env, on_complete: on_complete},
        caller_events,
        batch_events
      ) do
    {next_ctx, next_env} =
      ExecutionContext.after_batch(ctx, env, caller_events, batch_events)

    case Enum.find(batch_events, &match?(%Events.MoveZone{to: :battlefield}, &1)) do
      %Events.MoveZone{new_object_id: new_oid, entity_id: eid} when is_integer(new_oid) ->
        ctrl = Map.fetch!(next_ctx, :controller_id)
        src_name = resolve_source_name(state, new_oid, next_ctx)

        haste_eff = %ContinuousEffect{
          id: nil,
          timestamp: nil,
          controller_id: ctrl,
          source_object_id: new_oid,
          source_entity_id: eid,
          source_name: src_name,
          source_line: Map.get(next_ctx, :line),
          duration: :permanent,
          # CR 702.84a / CR 611.2a: the returned card gains haste, so the grant is to that
          # card alone and it is the card's own ability, carrying no grant provenance.
          filter: :self,
          affected_object_ids: MapSet.new([new_oid]),
          modifications: [{:layer6, {:grant_keyword, :haste}}]
        }

        exile_dt = %DelayedTrigger{
          controller_id: ctrl,
          source_object_id: new_oid,
          source_entity_id: eid,
          source_name: src_name,
          line: nil,
          text: "Exile it at the beginning of the next end step.",
          event: {:step_begins, :end_step},
          filter: :any,
          targets: [],
          effect: {:move_zone, {:tracked, 0}, :exile, %{}},
          tracked_object_ids: [new_oid],
          once?: true,
          expires: :never
        }

        follow_events = [
          %Events.RegisterContinuousEffect{effect: haste_eff},
          %Events.CreateDelayedTrigger{delayed_trigger: exile_dt}
        ]

        apply_and_step(state, follow_events, rest, next_ctx, next_env, caller_events, on_complete)

      _ ->
        step(state, rest, next_ctx, next_env, caller_events, on_complete)
    end
  end

  # Pipeline continuation for `:investigate` (CR 701.16a): emits
  # `%Events.Investigate{}` per player recording created Clue token IDs.
  @doc false
  def resume_after_investigate(
        state,
        %{pids: pids, frames: rest, ctx: ctx, env: env, on_complete: on_complete},
        caller_events,
        batch_events
      ) do
    inv_events =
      Enum.map(pids, fn pid ->
        oids =
          for %Events.CreateToken{controller_id: ^pid, object_ids: os} <- batch_events,
              o <- os,
              do: o

        %Events.Investigate{player_id: pid, object_ids: oids}
      end)

    {next_ctx, next_env} =
      ExecutionContext.after_batch(ctx, env, caller_events, batch_events)

    apply_and_step(state, inv_events, rest, next_ctx, next_env, caller_events, on_complete)
  end

  # Pipeline continuation for `apply_and_step/7`: updates `:let` captures and
  # non-reversibility via `ExecutionContext.after_batch/4`, records mana-ability
  # rollback state when finishing a mana ability, and resumes remaining frames.
  @doc false
  def resume_after_batch(
        state,
        %{frames: rest, ctx: ctx, env: env, on_complete: on_complete} = meta,
        caller_events,
        batch_events
      ) do
    {next_ctx, next_env} =
      ExecutionContext.after_batch(ctx, env, caller_events, batch_events)

    completion =
      case on_complete do
        {Stack, :finish_mana_ability, fin} ->
          updated =
            ManaRollback.record_batch(fin, Map.get(meta, :before_players), state, batch_events)

          {Stack, :finish_mana_ability, updated}

        _ ->
          on_complete
      end

    step(state, rest, next_ctx, next_env, caller_events, completion)
  end

  @doc """
  Returns the effective runtime options for `{:create_token, ...}` (`%{tapped?: boolean()}`).
  """
  @spec effective_create_token_opts(map()) :: %{tapped?: boolean()}
  def effective_create_token_opts(opts \\ %{}) when is_map(opts) do
    %{tapped?: Map.get(opts, :tapped?, false)}
  end

  @doc """
  Returns the effective runtime options for `{:create_delayed_trigger, spec}`
  (`:filter`, `:once?`, and `:expires` defaults).
  """
  @spec effective_delayed_trigger_opts(map()) :: %{
          filter: term(),
          once?: boolean(),
          expires: term()
        }
  def effective_delayed_trigger_opts(spec) when is_map(spec) do
    %{
      filter: Map.get(spec, :filter, :any),
      once?: Map.get(spec, :once?, true),
      expires: Map.get(spec, :expires, :never)
    }
  end

  @doc """
  Returns the effective runtime options for `{:grant_play_permission, ...}`
  (`:duration` and `:allow_lands?` defaults).
  """
  @spec effective_grant_play_permission_opts(map()) :: %{
          duration: term(),
          allow_lands?: boolean()
        }
  def effective_grant_play_permission_opts(opts) when is_map(opts) do
    %{
      duration: Map.get(opts, :duration, :until_end_of_turn),
      allow_lands?: Map.get(opts, :allow_lands?, false)
    }
  end

  @doc """
  Returns the effective runtime options for `{:cast_from_objects, ...}`
  (`:without_paying?`, `:any_number?`, `:from_zone`, `:max_casts`, `:spell_filter`,
  and `:max_mana_value` defaults).
  """
  @spec effective_cast_from_exile_opts(map()) :: %{
          without_paying?: boolean(),
          any_number?: boolean(),
          from_zone: :exile | :hand,
          max_casts: pos_integer() | :any,
          spell_filter: term(),
          max_mana_value: non_neg_integer() | :x | nil
        }
  def effective_cast_from_exile_opts(opts) when is_map(opts) do
    max_casts = Map.get(opts, :max_casts, :any)
    default_any_number? = max_casts == :any

    %{
      without_paying?: Map.get(opts, :without_paying?, true),
      any_number?: Map.get(opts, :any_number?, default_any_number?),
      from_zone: Map.get(opts, :from_zone, :exile),
      max_casts: max_casts,
      spell_filter: Map.get(opts, :spell_filter, :any),
      max_mana_value: Map.get(opts, :max_mana_value, nil)
    }
  end

  @doc """
  Returns the effective runtime options for `{:copy_spell, subj, opts}`
  (`:new_targets?` and `:count` defaults).
  """
  @spec effective_copy_spell_opts(map()) :: %{new_targets?: boolean(), count: term()}
  def effective_copy_spell_opts(opts) when is_map(opts) do
    %{
      new_targets?: Map.get(opts, :new_targets?, false),
      count: Map.get(opts, :count, 1)
    }
  end

  @doc """
  Fast-path analyzer for `Preme.PaymentPlanner` describing constant tap-only mana
  production whose entire VM effect is an untracked `:add_mana` or
  `:add_mana_choice` op with a positive integer multiplier.

  Returns `{:ok, [{choice_key, ManaPool.t()}]}` (where `choice_key` is `nil` for
  fixed production or the chosen mana-type atom for choice production), preserving
  snow source status, resolved spending restrictions, and end-of-turn persistence.
  Returns `:probe` whenever the effect has an `on_spend_effect`,
  `any_combination?: true`, a dynamic count or chosen color, or any other op shape.
  """
  def tap_production(state, pid, id, chars, {op, types, n})
      when op in [:add_mana, :add_mana_choice],
      do: tap_production(state, pid, id, chars, {op, types, n, %{}})

  def tap_production(state, pid, id, chars, {op, types, n, opts})
      when op in [:add_mana, :add_mana_choice] and is_integer(n) and n > 0 do
    eff = effective_add_mana_opts(opts)
    ctx = %{controller_id: pid, source_object_id: id}

    options = [
      snow_source?: :snow in chars.supertypes,
      restriction: resolve_mana_restriction(eff.only_for, state, ctx),
      persist_until_eot?: eff.persist_until_eot?
    ]

    if eff.on_spend_effect == nil and not Map.get(opts, :any_combination?, false) do
      constant_outputs(op, types, n, options)
    else
      :probe
    end
  end

  def tap_production(_, _, _, _, _), do: :probe

  defp constant_outputs(:add_mana_choice, [one], n, opts),
    do: constant_outputs(:add_mana, one, n, opts)

  defp constant_outputs(:add_mana_choice, types, n, opts) when is_list(types) do
    if Enum.all?(types, &(&1 in ManaPool.mana_types())) do
      {:ok, Enum.map(types, &{&1, ManaPool.add_special(ManaPool.new(), &1, n, opts)})}
    else
      :probe
    end
  end

  defp constant_outputs(:add_mana, type, n, opts) when is_atom(type),
    do: constant_outputs(:add_mana, %{type => 1}, n, opts)

  defp constant_outputs(:add_mana, types, n, opts) when is_map(types) do
    pool =
      Enum.reduce(ManaPool.mana_types(), ManaPool.new(), fn type, acc ->
        amount = Map.get(types, type, 0) * n
        if amount > 0, do: ManaPool.add_special(acc, type, amount, opts), else: acc
      end)

    if ManaPool.empty?(pool), do: :probe, else: {:ok, [{nil, pool}]}
  end

  defp constant_outputs(_, _, _, _), do: :probe

  @doc """
  Returns the effective runtime options for `{:add_mana, ..., opts}`
  (`:persist_until_eot?`, `:only_for`, and `:on_spend_effect`).
  """
  @spec effective_add_mana_opts(map()) :: %{
          persist_until_eot?: boolean(),
          only_for: term(),
          on_spend_effect: term()
        }
  def effective_add_mana_opts(opts) when is_map(opts) do
    %{
      persist_until_eot?: Map.get(opts, :persist_until_eot?, false),
      only_for: Map.get(opts, :only_for),
      on_spend_effect: Map.get(opts, :on_spend_effect)
    }
  end

  @doc """
  Returns the effective runtime options for `{:may_pay_cost, payer, costs, branch_spec}`
  (`:bind_players?` default is `:auto_for_non_controller_or_multi_player`).
  """
  @spec effective_may_pay_opts(map()) :: %{
          bind_players?: boolean() | :auto_for_non_controller_or_multi_player
        }
  def effective_may_pay_opts(branch_spec) when is_map(branch_spec) do
    %{
      bind_players?:
        case Map.fetch(branch_spec, :bind_players?) do
          {:ok, flag} when is_boolean(flag) -> flag
          _ -> :auto_for_non_controller_or_multi_player
        end
    }
  end

  # Shared CR 110.2a / CR 303.4f–g battlefield entry helper for `:move_zone` and
  # `:choose_and_move` when moving cards onto `:battlefield` without casting.
  defp move_objects_to_battlefield(state, oids, opts, rest, ctx, env, events, on_complete) do
    eff = effective_move_zone_opts(:battlefield, opts)

    entry_spec = %{
      counters: Counters.entering(state, eff.counters, ctx, env),
      tapped?: eff.tapped?,
      from_req: eff.from,
      ctrl_mode: Map.get(opts, :controller),
      effect_ctrl: Map.fetch!(ctx, :controller_id),
      entering_effects: build_entering_effects(state, eff.effects, ctx, env)
    }

    moves = ZoneMove.battlefield(state, oids, entry_spec)

    # CR 303.4f–g / CR 614.12 / CR 616.1: Stage 1 Replacements handles Aura attachment
    # and all entering replacement effects uniformly (including `entering_effects`).
    apply_and_step(state, moves, rest, ctx, env, events, on_complete)
  end

  defp build_entering_effects(_state, [], _ctx, _env), do: []

  defp build_entering_effects(state, mods, ctx, env) do
    case resolve_registration_mods(state, mods, ctx, env) do
      {:ok, resolved_mods} ->
        src_oid = Map.get(ctx, :source_object_id)

        [
          %ContinuousEffect{
            id: nil,
            timestamp: nil,
            controller_id: Map.fetch!(ctx, :controller_id),
            source_object_id: src_oid,
            source_entity_id: ExecutionContext.resolve_source_entity_id(state, src_oid, ctx),
            source_name: resolve_source_name(state, src_oid, ctx),
            source_line: Map.get(ctx, :line),
            duration: :permanent,
            affected_object_ids: nil,
            modifications: resolved_mods
          }
        ]

      :no_player ->
        []
    end
  end

  # --- Linked exile, play permissions, and keep-per-type handlers ---

  # Pipeline continuation for `{:exile_until, subj, {:leaves_battlefield, :self}}`
  # (CR 610.3a–b): records `{source_object_id, exiled_object_id}` links in
  # `state.exile_links` when the source is still on the battlefield.
  @doc false
  def after_exile_until(
        state,
        %{source_object_id: src_oid, frames: rest, ctx: ctx, env: env, on_complete: on_complete},
        caller_events,
        batch_events
      ) do
    new_links = collect_exile_links(state, src_oid, batch_events)

    next_state =
      if new_links == [] do
        state
      else
        %{state | exile_links: (state.exile_links || []) ++ new_links}
      end

    next_env = record_batch_events(env, batch_events)

    next_ctx =
      if non_reversible_vm_events?(batch_events) do
        Map.put(ctx, :effect_non_reversible?, true)
      else
        ctx
      end

    step(next_state, rest, next_ctx, next_env, caller_events, on_complete)
  end

  defp collect_exile_links(state, src_oid, batch_events) do
    if match?(%GameObject{zone: :battlefield}, Map.get(state.objects, src_oid)) do
      Enum.flat_map(batch_events, &exile_link_for_event(state, src_oid, &1))
    else
      []
    end
  end

  defp exile_link_for_event(
         state,
         src_oid,
         %Events.MoveZone{to: :exile, new_object_id: exiled_oid}
       )
       when is_integer(exiled_oid) do
    if Map.has_key?(state.objects, exiled_oid) do
      [%{source_object_id: src_oid, exiled_object_id: exiled_oid}]
    else
      []
    end
  end

  defp exile_link_for_event(_state, _src_oid, _ev), do: []

  # Serialized `:choose_objects` continuation for `{:grant_play_permission, ...}`
  # when `opts.choose` selects specific cards to grant permission for (CR 601.3).
  @doc false
  def handle_choose_objects_to_play(
        %GameState{} = state,
        %Prompt{},
        answer,
        %{
          player_id: pid,
          candidates: candidates,
          min: min_n,
          max: max_n,
          opts: opts,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      ) do
    with {:ok, chosen} <- parse_chosen_object_ids(answer),
         true <- valid_chosen_subset?(chosen, candidates, min_n, max_n) do
      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

      register_granted_play_permission(
        %{state | pending_prompt: nil},
        pid,
        chosen,
        opts,
        [],
        cont
      )
    else
      _ -> {:error, :invalid_object_choice}
    end
  end

  defp parse_chosen_object_ids(answer) when is_list(answer) do
    if List.improper?(answer), do: :error, else: {:ok, answer}
  end

  defp parse_chosen_object_ids(answer) when is_integer(answer), do: {:ok, [answer]}
  defp parse_chosen_object_ids(_answer), do: :error

  defp valid_chosen_subset?(chosen, candidates, min_n, max_n) do
    cand_set = MapSet.new(candidates)

    length(chosen) >= min_n and
      length(chosen) <= max_n and
      length(Enum.uniq(chosen)) == length(chosen) and
      Enum.all?(chosen, &MapSet.member?(cand_set, &1))
  end

  defp register_granted_play_permission(
         state,
         pid,
         chosen_oids,
         opts,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    src_oid = Map.get(ctx, :source_object_id)

    eff_perm = effective_grant_play_permission_opts(opts)

    eff = %ContinuousEffect{
      id: nil,
      timestamp: nil,
      controller_id: pid,
      source_object_id: src_oid,
      source_entity_id: ExecutionContext.resolve_source_entity_id(state, src_oid, ctx),
      source_name: resolve_source_name(state, src_oid, ctx),
      source_line: Map.get(ctx, :line),
      filter: {:player, :you},
      duration: eff_perm.duration,
      affected_object_ids: MapSet.new(chosen_oids),
      modifications: [
        {:rule,
         {:play_permission,
          %{
            from: Map.fetch!(opts, :from),
            allow_lands?: eff_perm.allow_lands?,
            as_adventure?: Map.get(opts, :as_adventure?, false),
            filter: :affected,
            per_permanent_type_per_turn?: false,
            mana_of_any_type?: false
          }}}
      ]
    }

    apply_and_step(
      state,
      [%Events.RegisterContinuousEffect{effect: eff}],
      rest,
      ctx,
      env,
      events,
      on_complete
    )
  end

  # Old saves used all permanent types and did not display prior choices.
  defp keep_defaults(meta) do
    meta
    |> Map.put_new(:allowed_types, @keep_permanent_types)
    |> Map.put_new(:previous_choices, %{})
  end

  defp gather_keep_per_type_choices(state, [], sac_pairs, events, cont) do
    %{frames: rest, ctx: ctx, env: env, on_complete: on_complete} = cont
    chars_map = Characteristics.all(state)

    sac_events =
      sac_pairs
      |> Enum.flat_map(fn {pid, oid} ->
        with true <- ExecutionContext.live_player?(state, pid),
             %GameObject{zone: :battlefield, owner_id: owner_id} <- Map.get(state.objects, oid),
             %Characteristics{controller_id: ^pid} <- Map.get(chars_map, oid) do
          [
            %Events.MoveZone{
              object_id: oid,
              to: {:graveyard, owner_id},
              controller_id: owner_id,
              reason: :sacrifice,
              position: :top
            }
          ]
        else
          _ ->
            []
        end
      end)
      |> Enum.uniq_by(& &1.object_id)

    apply_and_step(state, sac_events, rest, ctx, env, events, on_complete)
  end

  defp gather_keep_per_type_choices(state, [pid | more], sac_pairs, events, cont) do
    controlled =
      if ExecutionContext.live_player?(state, pid),
        do: ObjectChoices.controlled_permanents_with_chars(state, pid),
        else: []

    all = Enum.map(controlled, &elem(&1, 0))
    by_type = candidates_by_permanent_type(controlled, cont.allowed_types)
    types = Enum.filter(cont.allowed_types, &Map.has_key?(by_type, &1))

    if types == [] do
      next_sacs = sac_pairs ++ Enum.map(all, &{pid, &1})
      gather_keep_per_type_choices(state, more, next_sacs, events, cont)
    else
      prompt_keep_per_type(state, pid, {types, by_type, all}, more, sac_pairs, events, cont)
    end
  end

  defp candidates_by_permanent_type(controlled, allowed_types) do
    Enum.reduce(allowed_types, %{}, fn ptype, acc ->
      matching = for {oid, %Characteristics{types: types}} <- controlled, ptype in types, do: oid
      if matching == [], do: acc, else: Map.put(acc, ptype, matching)
    end)
  end

  defp prompt_keep_per_type(
         state,
         pid,
         {types, candidates_by_type, all_controlled},
         more_pids,
         sac_oids,
         events,
         %{ctx: ctx} = cont
       ) do
    player = Map.fetch!(state.players, pid)
    {prompt_id, state} = GameState.allocate_prompt_id(state)
    src_oid = Map.get(ctx, :source_object_id)

    prompt = %Prompt{
      id: prompt_id,
      player_id: pid,
      kind: :choose_keep_per_type,
      message: "#{player.name}: Choose a permanent you control of each listed type to keep.",
      allow_mana_abilities?: false,
      options: %{
        types: types,
        candidates_by_type: candidates_by_type,
        all_controlled: all_controlled,
        # CR 101.4b: later players know the earlier public choices.
        previous_choices: cont.previous_choices,
        source_object_id: src_oid,
        source_entity_id: ExecutionContext.resolve_source_entity_id(state, src_oid, ctx)
      },
      continuation:
        {__MODULE__, :handle_choose_keep_per_type,
         Map.merge(cont, %{
           types: types,
           candidates_by_type: candidates_by_type,
           all_controlled: all_controlled,
           remaining_players: more_pids,
           sac_oids: sac_oids
         })}
    }

    {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
     events}
  end

  # Serialized `:choose_keep_per_type` continuation (CR 101.4 / CR 101.4b).
  # Validates one candidate per listed permanent type, records unchosen permanents
  # for simultaneous sacrifice, and exposes prior choices to subsequent players.
  @doc false
  def handle_choose_keep_per_type(
        %GameState{} = state,
        %Prompt{player_id: pid},
        answer,
        %{
          types: types,
          candidates_by_type: candidates_by_type,
          all_controlled: all_controlled,
          remaining_players: more_pids,
          sac_oids: sac_pairs
        } = meta
      )
      when is_map(answer) and not is_struct(answer) do
    meta = keep_defaults(meta)
    expected_keys = MapSet.new(types)
    actual_keys = MapSet.new(Map.keys(answer))

    valid? =
      expected_keys == actual_keys and
        Enum.all?(types, fn ptype ->
          oid = Map.get(answer, ptype)
          is_integer(oid) and oid in Map.fetch!(candidates_by_type, ptype)
        end)

    if valid? do
      kept = MapSet.new(Map.values(answer))
      to_sac = Enum.reject(all_controlled, &MapSet.member?(kept, &1))

      gather_keep_per_type_choices(
        %{state | pending_prompt: nil},
        more_pids,
        sac_pairs ++ Enum.map(to_sac, &{pid, &1}),
        [],
        %{meta | previous_choices: Map.put(meta.previous_choices, pid, answer)}
      )
    else
      {:error, :invalid_keep_per_type_choice}
    end
  end

  def handle_choose_keep_per_type(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_keep_per_type_choice}

  defp non_reversible_vm_events?(events), do: Events.non_reversible?(events)

  @doc """
  Applies `batch` through `Preme.EventPipeline`'s pausable batch pipeline and
  resumes the remaining VM `frames` once all replacements complete.

  Used by delegated effect helpers (such as `Preme.Effects.LibraryActions`) that
  need the same `:let` capture isolation and CR 616.1 pause support as internal
  VM ops.
  """
  @spec apply_and_resume(GameState.t(), [Events.event()], list(), map(), map(), list(), term()) ::
          result()
  def apply_and_resume(state, batch, rest, ctx, env, events, on_complete),
    do: apply_and_step(state, batch, rest, ctx, env, events, on_complete)

  # --- Keyword resolution helpers (cumulative upkeep, myriad, encore, ninjutsu, explore) ---

  # Pipeline continuation after placing an age counter during cumulative upkeep
  # (CR 702.24a–b): scales `unit_costs` by current age counters and runs an
  # optional-cost branch sacrificing `:self` if unpaid.
  @doc false
  def resume_after_cumulative_upkeep_age(
        state,
        %{
          source_oid: src_oid,
          unit_costs: unit_costs,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        },
        caller_events,
        batch_events
      ) do
    {next_ctx, next_env} =
      ExecutionContext.after_batch(ctx, env, caller_events, batch_events)

    case Map.get(state.objects, src_oid) do
      %GameObject{zone: :battlefield, counters: counters} ->
        age = Map.get(counters, "age", 0)

        if age > 0 do
          scaled = scale_cumulative_upkeep_costs(unit_costs, age)

          may_pay_op =
            {:may_pay_cost, :controller, scaled,
             %{if_paid: nil, if_not_paid: {:sacrifice, :self}, bind_players?: false}}

          step(state, [may_pay_op | rest], next_ctx, next_env, caller_events, on_complete)
        else
          step(state, rest, next_ctx, next_env, caller_events, on_complete)
        end

      _ ->
        step(state, rest, next_ctx, next_env, caller_events, on_complete)
    end
  end

  defp scale_cumulative_upkeep_costs(unit_costs, k) when is_integer(k) and k > 0 do
    Enum.map(unit_costs, fn
      {:mana, mc} -> {:mana, ManaCost.scale(mc, k)}
      {:pay_life, n} -> {:pay_life, n * k}
      {:pay_energy, n} -> {:pay_energy, n * k}
      {:sacrifice, pred, n} -> {:sacrifice, pred, n * k}
      {:discard, pred, n} -> {:discard, pred, n * k}
      {:discard_random, pred, n} -> {:discard_random, pred, n * k}
      {:add_counters, :self, kind, n} -> {:add_counters, :self, kind, n * k}
      other -> other
    end)
  end

  defp resolve_encore_copy_def(state, ctx) do
    src_oid = Map.get(ctx, :source_object_id)

    cond do
      match?(%{base: %CardDefinition{}}, Map.get(ctx, :source_lki)) ->
        ctx.source_lki.base

      is_integer(src_oid) and match?(%{base: %CardDefinition{}}, Map.get(state.lki, src_oid)) ->
        Map.fetch!(state.lki, src_oid).base

      is_integer(src_oid) and
          match?(%GameObject{base: %CardDefinition{}}, Map.get(state.objects, src_oid)) ->
        Map.fetch!(state.objects, src_oid).base

      true ->
        nil
    end
  end

  # Collect decisions before committing any tokens, so every opponent sees
  # the same pre-entry battlefield. The trigger controller makes all choices.
  defp offer_myriad(state, [pid | more], chosen, events, cont) do
    ctrl = cont.ctx.controller_id
    {id, state} = GameState.allocate_prompt_id(state)
    meta = Map.merge(cont, %{opponent_id: pid, remaining: more, chosen: chosen})

    prompt = %Prompt{
      id: id,
      player_id: ctrl,
      kind: :confirm_may,
      message:
        "Create a tapped copy attacking #{state.players[pid].name} or a planeswalker they control?",
      options: %{reason: :myriad, action: :myriad, opponent_id: pid},
      allow_mana_abilities?: false,
      continuation: {__MODULE__, :handle_myriad, meta}
    }

    {:awaiting_input, ctrl, prompt, %{state | pending_prompt: prompt, priority_player_id: nil},
     events}
  end

  defp offer_myriad(state, [], chosen, events, cont) do
    case Myriad.copies(state, cont.ctx, Enum.reverse(chosen)) do
      [] ->
        step(state, cont.frames, cont.ctx, cont.env, events, cont.on_complete)

      batch ->
        EventPipeline.apply_all_with_batch_events(
          state,
          batch,
          {__MODULE__, :resume_myriad, cont},
          events
        )
    end
  end

  # Serialized `:confirm_may` continuation for `{:myriad}` (CR 702.116a).
  # Records whether to create a copy attacking `meta.opponent_id` and advances.
  @doc false
  def handle_myriad(state, _prompt, answer, meta) when is_boolean(answer) do
    chosen = if answer, do: [meta.opponent_id | meta.chosen], else: meta.chosen
    offer_myriad(%{state | pending_prompt: nil}, meta.remaining, chosen, [], meta)
  end

  def handle_myriad(_, _, _, _), do: {:error, :invalid_may_choice}

  # Pipeline continuation after myriad copies enter: registers delayed end-of-combat
  # exile cleanup via `Preme.Effects.Myriad.cleanup/4`.
  @doc false
  def resume_myriad(state, cont, events, batch) do
    {ctx, env} = ExecutionContext.after_batch(cont.ctx, cont.env, events, batch)
    name = resolve_source_name(state, ctx.source_object_id, ctx)
    follow = Myriad.cleanup(state, ctx, name, batch)
    apply_and_step(state, follow, cont.frames, ctx, env, events, cont.on_complete)
  end

  # Pipeline continuation alias for `:encore_create_tokens`, delegating to
  # `resume_temporary_tokens/4` (CR 702.141a).
  @doc false
  def resume_after_encore_tokens(state, cont, caller_events, batch_events),
    do: resume_temporary_tokens(state, cont, caller_events, batch_events)

  # Pipeline continuation for temporary combat tokens (encore CR 702.141a,
  # mobilize CR 702.181a): tracks actual post-replacement token IDs for delayed
  # end-step sacrifice, and grants haste plus must-attack effects for encore tokens.
  @doc false
  def resume_temporary_tokens(
        state,
        %{frames: rest, ctx: ctx, env: env, on_complete: on_complete},
        caller_events,
        batch_events
      ) do
    {next_ctx, next_env} =
      ExecutionContext.after_batch(ctx, env, caller_events, batch_events)

    ctrl = Map.fetch!(next_ctx, :controller_id)
    src_oid = Map.get(next_ctx, :source_object_id)
    src_eid = ExecutionContext.resolve_source_entity_id(state, src_oid, next_ctx)
    src_name = resolve_source_name(state, src_oid, next_ctx)
    line = Map.get(next_ctx, :line)

    token_evs = Enum.filter(batch_events, &match?(%Events.CreateToken{}, &1))

    {eff_evs, all_oids} =
      Enum.reduce(token_evs, {[], []}, fn ev, acc ->
        accumulate_encore_token_effects(ev, acc, ctrl, src_eid, src_name, line)
      end)

    dt_evs =
      if all_oids != [] do
        dt = %DelayedTrigger{
          controller_id: ctrl,
          source_object_id: src_oid,
          source_entity_id: src_eid,
          source_name: src_name,
          line: nil,
          text: "Sacrifice them at the beginning of the next end step.",
          event: {:step_begins, :end_step},
          filter: :any,
          targets: [],
          effect: {:sacrifice, {:tracked, :all}},
          tracked_object_ids: all_oids,
          once?: true,
          expires: :never
        }

        [%Events.CreateDelayedTrigger{delayed_trigger: dt}]
      else
        []
      end

    follow = eff_evs ++ dt_evs

    if follow == [] do
      step(state, rest, next_ctx, next_env, caller_events, on_complete)
    else
      apply_and_step(state, follow, rest, next_ctx, next_env, caller_events, on_complete)
    end
  end

  defp accumulate_encore_token_effects(
         %Events.CreateToken{object_ids: oids, encore_opponent_id: nil},
         {acc_effs, acc_oids},
         _ctrl,
         _src_eid,
         _src_name,
         _line
       ) do
    {acc_effs, acc_oids ++ oids}
  end

  defp accumulate_encore_token_effects(
         %Events.CreateToken{object_ids: oids, encore_opponent_id: opp_id},
         {acc_effs, acc_oids},
         ctrl,
         src_eid,
         src_name,
         line
       ) do
    new_effs =
      Enum.flat_map(oids, &build_encore_token_effects(&1, opp_id, ctrl, src_eid, src_name, line))

    {acc_effs ++ new_effs, acc_oids ++ oids}
  end

  defp build_encore_token_effects(oid, opp_id, ctrl, src_eid, src_name, line) do
    haste_eff = %ContinuousEffect{
      id: nil,
      timestamp: nil,
      controller_id: ctrl,
      source_object_id: oid,
      source_entity_id: src_eid,
      source_name: src_name,
      source_line: line,
      duration: :permanent,
      # CR 611.2a: the haste is granted to the token alone, so it is the token's own
      # ability and carries no grant provenance.
      filter: :self,
      affected_object_ids: MapSet.new([oid]),
      modifications: [{:layer6, {:grant_keyword, :haste}}]
    }

    attack_eff = %ContinuousEffect{
      id: nil,
      timestamp: nil,
      controller_id: ctrl,
      source_object_id: oid,
      source_entity_id: src_eid,
      source_name: src_name,
      source_line: line,
      duration: :until_end_of_turn,
      filter: nil,
      affected_object_ids: MapSet.new([oid]),
      modifications: [{:rule, {:must_attack_player, opp_id}}]
    }

    [
      %Events.RegisterContinuousEffect{effect: haste_eff},
      %Events.RegisterContinuousEffect{effect: attack_eff}
    ]
  end

  defp resolve_ninjutsu_attack_target(%GameState{combat: nil}, _ctrl, _ctx), do: {nil, nil}

  defp resolve_ninjutsu_attack_target(state, ctrl, ctx) do
    case Map.get(ctx, :ninjutsu_attack_target) do
      {:player, pid} when pid != ctrl ->
        if ExecutionContext.live_player?(state, pid), do: {{:player, pid}, pid}, else: {nil, nil}

      {:object, pw_oid} ->
        with %GameObject{zone: :battlefield} <- Map.get(state.objects, pw_oid),
             {:ok, %Characteristics{types: types, controller_id: pw_ctrl}}
             when pw_ctrl != ctrl <- Characteristics.get(state, pw_oid),
             true <- :planeswalker in types and ExecutionContext.live_player?(state, pw_ctrl) do
          {{:object, pw_oid}, pw_ctrl}
        else
          _ -> {nil, nil}
        end

      _ ->
        {nil, nil}
    end
  end

  defp resolve_explore_targets(state, target_subj, ctx, env) do
    case Eval.resolve_objects(state, target_subj, ctx, env) do
      [_ | _] = oids ->
        oids

      [] when target_subj in [:self, :triggering_object] ->
        for {:object, oid} <- Eval.resolve_refs(state, target_subj, ctx, env),
            Map.has_key?(state.lki, oid) or
              (target_subj == :self and Map.get(ctx, :source_lki) != nil),
            do: oid

      [] ->
        []
    end
  end

  defp resolve_explorer_controller(state, oid, ctx) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: :battlefield} ->
        case Characteristics.get(state, oid) do
          {:ok, %Characteristics{controller_id: ctrl}} -> ctrl
          _ -> nil
        end

      _ ->
        case Map.get(state.lki, oid) ||
               (oid == Map.get(ctx, :source_object_id) && Map.get(ctx, :source_lki)) do
          %{characteristics: %Characteristics{controller_id: ctrl}} -> ctrl
          _ -> nil
        end
    end
  end

  # Pipeline continuation after `%Events.Explore{}` passes replacements
  # (CR 701.44a): expands into `eff_count` sequential `:explore_single` frames.
  @doc false
  def resume_after_explore_event(
        state,
        %{object_id: oid, frames: rest, ctx: ctx, env: env, on_complete: on_complete},
        caller_events,
        batch_events
      ) do
    next_env = record_batch_events(env, batch_events)

    eff_count =
      case Enum.find(batch_events, &match?(%Events.Explore{}, &1)) do
        %Events.Explore{count: c} when is_integer(c) and c > 0 -> c
        _ -> 0
      end

    step(
      state,
      [{:explore_single, oid, eff_count} | rest],
      ctx,
      next_env,
      caller_events,
      on_complete
    )
  end

  defp run_single_explore(state, oid, ctrl, next_tail, ctx, env, events, on_complete) do
    on_bf? = match?(%GameObject{zone: :battlefield}, Map.get(state.objects, oid))

    counter_evs =
      if on_bf? do
        [
          %Events.AddCounter{
            object_id: oid,
            kind: "+1/+1",
            amount: 1,
            by_player_id: ctrl,
            from_effect?: true
          }
        ]
      else
        []
      end

    case Zones.ids(state, {:library, ctrl}) do
      [] ->
        done_ev = %Events.ExploreCompleted{object_id: oid, controller_id: ctrl, was_land?: false}
        apply_and_step(state, counter_evs ++ [done_ev], next_tail, ctx, env, events, on_complete)

      [top_oid | _] ->
        top_obj = Map.fetch!(state.objects, top_oid)
        top_chars = Characteristics.get!(state, top_oid)

        show_ev = %Events.CardsShown{
          entity_ids: [top_obj.entity_id],
          viewers: state.turn_order,
          reason: :explore,
          from_library?: true
        }

        next_ctx = Map.put(ctx, :effect_non_reversible?, true)

        if :land in top_chars.types do
          move_ev = %Events.MoveZone{
            object_id: top_oid,
            to: {:hand, top_obj.owner_id},
            controller_id: top_obj.owner_id,
            reason: :explore,
            position: :top
          }

          done_ev = %Events.ExploreCompleted{
            object_id: oid,
            controller_id: ctrl,
            was_land?: true
          }

          apply_and_step(
            state,
            [show_ev, move_ev, done_ev],
            next_tail,
            next_ctx,
            env,
            events,
            on_complete
          )
        else
          apply_and_step(
            state,
            [show_ev | counter_evs],
            [{:explore_nonland_choice, oid, ctrl, top_oid} | next_tail],
            next_ctx,
            env,
            events,
            on_complete
          )
        end
    end
  end

  # Serialized `:confirm_may` continuation for a nonland explore reveal
  # (CR 701.44a): optionally moves the revealed card to graveyard and emits
  # `%Events.ExploreCompleted{}`.
  @doc false
  def handle_explore_may_graveyard(
        %GameState{} = state,
        %Prompt{},
        answer,
        %{
          object_id: oid,
          controller_id: ctrl,
          top_oid: top_oid,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when is_boolean(answer) do
    cleared = %{state | pending_prompt: nil}

    move_evs =
      if answer do
        case Map.get(cleared.objects, top_oid) do
          %GameObject{zone: {:library, ^ctrl}, owner_id: owner_id} ->
            [
              %Events.MoveZone{
                object_id: top_oid,
                to: {:graveyard, owner_id},
                controller_id: owner_id,
                reason: :explore,
                position: :top
              }
            ]

          _ ->
            []
        end
      else
        []
      end

    done_ev = %Events.ExploreCompleted{object_id: oid, controller_id: ctrl, was_land?: false}
    apply_and_step(cleared, move_evs ++ [done_ev], rest, ctx, env, [], on_complete)
  end

  def handle_explore_may_graveyard(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_may_choice}

  # --- Control, protection, mana restrictions, and unless-action handlers ---

  # Serialized `:choose_player` continuation for non-targeting opponent control
  # changes (CR 115.10a): binds the chosen live opponent into Layer 2 modifications.
  @doc false
  def handle_choose_opponent_for_control(
        %GameState{} = state,
        %Prompt{},
        chosen_pid,
        %{
          opponents: opponents,
          duration: duration,
          target: subj,
          modifications: mods,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      ) do
    if chosen_pid in opponents and ExecutionContext.live_player?(state, chosen_pid) do
      cleared = %{state | pending_prompt: nil}
      bound_mods = replace_chosen_opponent_mod(mods, chosen_pid)

      step(
        cleared,
        [
          {:register_effect, :continuous,
           %{duration: duration, target: subj, modifications: bound_mods}}
          | rest
        ],
        ctx,
        env,
        [],
        on_complete
      )
    else
      {:error, :invalid_player_choice}
    end
  end

  def handle_choose_opponent_for_control(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_player_choice}

  # Serialized `:choose_color` continuation for `{:choose_color_and_grant_protection, ...}`
  # (CR 105.4 / CR 702.16a): registers Layer 6 protection from the chosen color.
  @doc false
  def handle_choose_color_for_protection(
        %GameState{} = state,
        %Prompt{},
        color,
        %{
          duration: dur,
          target: subj,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when color in @card_colors do
    cleared = %{state | pending_prompt: nil}

    frame =
      {:register_effect, :continuous,
       %{
         duration: dur,
         target: subj,
         modifications: [{:layer6, {:grant_keyword, {:protection, {:color, color}}}}]
       }}

    step(cleared, [frame | rest], ctx, env, [], on_complete)
  end

  def handle_choose_color_for_protection(_state, _prompt, answer, _meta),
    do: {:error, {:invalid_color, answer}}

  defp replace_chosen_opponent_mod(mods, opp_pid) do
    Enum.map(mods, fn
      {:layer2, {:set_controller, :chosen_opponent}} ->
        {:layer2, {:set_controller, {:player, opp_pid}}}

      other ->
        other
    end)
  end

  defp lookup_source_choices_for_mana(state, ctx) do
    effective_vm_choices(state, Map.get(ctx, :source_object_id), ctx)
  end

  defp resolve_chosen_color_mana_type(state, ctx) do
    case Map.get(lookup_source_choices_for_mana(state, ctx), :color) do
      :white -> :W
      :blue -> :U
      :black -> :B
      :red -> :R
      :green -> :G
      _ -> nil
    end
  end

  defp resolve_mana_restriction(nil, _state, _ctx), do: nil

  defp resolve_mana_restriction({:forbid_spell, pred}, state, ctx) do
    choices = lookup_source_choices_for_mana(state, ctx)
    {:forbid_spell, resolve_chosen_in_pred(pred, choices)}
  end

  defp resolve_mana_restriction(%{} = spec, state, ctx) when not is_struct(spec) do
    choices = lookup_source_choices_for_mana(state, ctx)
    Map.new(spec, fn {k, pred} -> {k, resolve_chosen_in_pred(pred, choices)} end)
  end

  defp resolve_mana_restriction(pred, state, ctx) do
    choices = lookup_source_choices_for_mana(state, ctx)
    resolve_chosen_in_pred(pred, choices)
  end

  defp resolve_chosen_in_pred({:subtype, {:chosen, :creature_type}}, choices) do
    case Map.get(choices, :creature_type) do
      ct when is_binary(ct) and ct != "" -> {:subtype, ct}
      _ -> {:unchosen, :creature_type}
    end
  end

  defp resolve_chosen_in_pred({:color, {:chosen, :color}}, choices) do
    case Map.get(choices, :color) do
      c when c in @card_colors -> {:color, c}
      _ -> {:unchosen, :color}
    end
  end

  defp resolve_chosen_in_pred({comb, list}, choices) when comb in [:and, :or] and is_list(list) do
    {comb, Enum.map(list, &resolve_chosen_in_pred(&1, choices))}
  end

  defp resolve_chosen_in_pred({:not, inner}, choices) do
    {:not, resolve_chosen_in_pred(inner, choices)}
  end

  defp resolve_chosen_in_pred(other, _choices), do: other

  defp gather_unless_choices(
         state,
         [],
         default_action,
         _alternatives,
         decisions,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}
       ) do
    chars_map = Characteristics.all(state)

    batch_events =
      Enum.flat_map(
        decisions,
        &unless_decision_events(state, chars_map, default_action, &1, ctx, env)
      )

    apply_and_step(state, batch_events, rest, ctx, env, events, on_complete)
  end

  defp gather_unless_choices(
         state,
         [pid | rest_pids],
         default_action,
         alternatives,
         decisions,
         events,
         %{frames: rest, ctx: ctx, env: env, on_complete: on_complete} = cont
       ) do
    if ExecutionContext.live_player?(state, pid) do
      legal_alts = legal_unless_alternatives(state, pid, alternatives, ctx)

      legal_options = Departure.unless_options(legal_alts, default_action)

      player = Map.fetch!(state.players, pid)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: pid,
        kind: :choose_option,
        message: "#{player.name}: Choose an option.",
        allow_mana_abilities?: false,
        options: %{
          options: legal_options,
          reason: :unless_action,
          source_entity_id: Map.get(ctx, :source_entity_id)
        },
        continuation:
          {__MODULE__, :handle_unless_option,
           %{
             pending_players: rest_pids,
             default_action: default_action,
             alternatives: alternatives,
             legal_alts: legal_alts,
             legal_options: legal_options,
             decisions: decisions,
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }}
      }

      {:awaiting_input, pid, prompt, %{state | priority_player_id: nil, pending_prompt: prompt},
       events}
    else
      gather_unless_choices(
        state,
        rest_pids,
        default_action,
        alternatives,
        decisions,
        events,
        cont
      )
    end
  end

  defp legal_unless_alternatives(state, pid, alternatives, ctx) do
    chars_map = Characteristics.all(state)

    Enum.flat_map(alternatives, fn alt ->
      cands = ObjectChoices.matching_unless_candidates(state, chars_map, pid, alt, ctx)
      if length(cands) >= alt.count, do: [{alt, cands}], else: []
    end)
  end

  defp unless_decision_events(
         state,
         chars_map,
         _default_action,
         {:sacrifice, pid, oids},
         _ctx,
         _env
       ) do
    if ExecutionContext.live_player?(state, pid) do
      Enum.flat_map(oids, &unless_sacrifice_event(state, chars_map, pid, &1))
    else
      []
    end
  end

  defp unless_decision_events(
         state,
         _chars_map,
         _default_action,
         {:discard, pid, oids},
         ctx,
         _env
       ) do
    if ExecutionContext.live_player?(state, pid) do
      cause_ctrl = Map.get(ctx, :controller_id)
      Enum.flat_map(oids, &unless_discard_event(state, pid, &1, cause_ctrl))
    else
      []
    end
  end

  defp unless_decision_events(state, _chars_map, default_action, {:default, pid}, ctx, env) do
    with true <- ExecutionContext.live_player?(state, pid),
         {:ok, amt} when amt > 0 <- Eval.eval_int_checked(state, default_action.amount, ctx, env),
         %Player{life: life} <- Map.get(state.players, pid) do
      [
        %Events.LifeChange{
          player_id: pid,
          delta: -amt,
          new_life: life - amt,
          reason: :effect,
          source_id: Map.get(ctx, :source_object_id)
        }
      ]
    else
      _ -> []
    end
  end

  defp unless_sacrifice_event(state, chars_map, pid, oid) do
    with %GameObject{zone: :battlefield, owner_id: owner_id} <- Map.get(state.objects, oid),
         %Characteristics{controller_id: ^pid} <- Map.get(chars_map, oid) do
      [
        %Events.MoveZone{
          object_id: oid,
          from: :battlefield,
          to: {:graveyard, owner_id},
          controller_id: owner_id,
          reason: :sacrifice,
          position: :top
        }
      ]
    else
      _ -> []
    end
  end

  defp unless_discard_event(state, pid, oid, cause_ctrl) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: {:hand, ^pid}} ->
        [
          %Events.DiscardCard{
            player_id: pid,
            object_id: oid,
            reason: :effect,
            caused_by_controller_id: cause_ctrl
          }
        ]

      _ ->
        []
    end
  end

  # Serialized `:choose_option` continuation for `{:unless_player_acts, ...}`
  # (CR 118.12a / CR 101.4). Accepts either the default option or a legal
  # sacrifice/discard alternative (prompting for object selection when chosen).
  @doc false
  def handle_unless_option(
        %GameState{} = state,
        %Prompt{player_id: pid},
        choice,
        %{
          pending_players: rest_pids,
          default_action: default_action,
          alternatives: alternatives,
          legal_alts: legal_alts,
          legal_options: legal_options,
          decisions: decisions,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when is_atom(choice) do
    cond do
      choice not in legal_options ->
        {:error, :invalid_option_choice}

      choice == default_action.option ->
        cleared = %{state | pending_prompt: nil}
        cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

        gather_unless_choices(
          cleared,
          rest_pids,
          default_action,
          alternatives,
          decisions ++ [{:default, pid}],
          [],
          cont
        )

      true ->
        {alt, candidates} = Enum.find(legal_alts, fn {a, _} -> a.option == choice end)
        cleared = %{state | pending_prompt: nil}
        player = Map.fetch!(cleared.players, pid)
        {prompt_id, cleared} = GameState.allocate_prompt_id(cleared)

        {kind, msg, opts} =
          case alt.kind do
            :sacrifice ->
              {
                :sacrifice_objects,
                "#{player.name}: Choose #{alt.count} permanent(s) to sacrifice.",
                %{
                  count: alt.count,
                  min: alt.count,
                  max: alt.count,
                  filter: alt.filter,
                  candidates: candidates,
                  source_entity_id: Map.get(ctx, :source_entity_id)
                }
              }

            :discard ->
              {
                :discard,
                "#{player.name}: Discard #{alt.count} card(s).",
                %{
                  hand: candidates,
                  count: alt.count,
                  source_entity_id: Map.get(ctx, :source_entity_id)
                }
              }
          end

        prompt = %Prompt{
          id: prompt_id,
          player_id: pid,
          kind: kind,
          message: msg,
          allow_mana_abilities?: false,
          options: opts,
          continuation:
            {__MODULE__, :handle_unless_objects,
             %{
               pending_players: rest_pids,
               default_action: default_action,
               alternatives: alternatives,
               alternative: alt,
               action_kind: alt.kind,
               count: alt.count,
               candidates: candidates,
               decisions: decisions,
               frames: rest,
               ctx: ctx,
               env: env,
               on_complete: on_complete
             }}
        }

        {:awaiting_input, pid, prompt,
         %{cleared | priority_player_id: nil, pending_prompt: prompt}, []}
    end
  end

  def handle_unless_option(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_option_choice}

  # Serialized `:sacrifice_objects` / `:discard` continuation for a chosen
  # alternative in `{:unless_player_acts, ...}`; records the decision and advances
  # APNAP gathering.
  @doc false
  def handle_unless_objects(
        %GameState{} = state,
        %Prompt{player_id: pid},
        chosen_ids,
        %{
          pending_players: rest_pids,
          default_action: default_action,
          alternatives: alternatives,
          action_kind: action_kind,
          count: count,
          candidates: candidates,
          decisions: decisions,
          frames: rest,
          ctx: ctx,
          env: env,
          on_complete: on_complete
        }
      )
      when is_list(chosen_ids) do
    if Prompt.valid_selection?(chosen_ids, candidates, count, count) do
      cleared = %{state | pending_prompt: nil}
      cont = %{frames: rest, ctx: ctx, env: env, on_complete: on_complete}

      gather_unless_choices(
        cleared,
        rest_pids,
        default_action,
        alternatives,
        decisions ++ [{action_kind, pid, chosen_ids}],
        [],
        cont
      )
    else
      case action_kind do
        :sacrifice -> {:error, :invalid_sacrifice_choice}
        :discard -> {:error, :invalid_discard_choice}
      end
    end
  end

  def handle_unless_objects(_state, _prompt, _answer, %{action_kind: :discard}),
    do: {:error, :invalid_discard_choice}

  def handle_unless_objects(_state, _prompt, _answer, _meta),
    do: {:error, :invalid_sacrifice_choice}

  defp step_counter_unless_pays(
         state,
         %{
           remaining_pids: [],
           payments: payments,
           any_declined?: declined?,
           stack_oids: stack_oids
         },
         rest,
         ctx,
         env,
         events,
         on_complete
       ) do
    {live_payments, lost_payments} =
      Enum.split_with(payments, fn {pid, _, _} -> ExecutionContext.live_player?(state, pid) end)

    {next_state, pay_evs} =
      Enum.reduce(live_payments, {state, []}, fn {pid, mana_alloc, opt_costs}, {acc_s, acc_evs} ->
        {s2, evs} =
          OptionalPayment.build_optional_payment_events(acc_s, pid, mana_alloc, opt_costs, ctx)

        {s2, acc_evs ++ evs}
      end)

    # CR 800.4f: If a required payer left the game before paying, that cost is not paid.
    counter_evs =
      if declined? or lost_payments != [] do
        stack_oids
        |> Enum.filter(&match?(%{zone: :stack}, Map.get(next_state.objects, &1)))
        |> Enum.map(&%Events.CounterStackObject{object_id: &1})
      else
        []
      end

    apply_and_step(next_state, pay_evs ++ counter_evs, rest, ctx, env, events, on_complete)
  end

  defp step_counter_unless_pays(
         state,
         %{remaining_pids: [payer_id | more_pids]} = gather,
         rest,
         ctx,
         env,
         events,
         on_complete
       ) do
    next_gather = %{gather | remaining_pids: more_pids}

    if ExecutionContext.live_player?(state, payer_id) do
      opt_costs = OptionalPayment.meta_opt_costs(gather, gather.mana_cost, gather.life_cost)
      has_mana? = not ManaCost.zero?(gather.mana_cost)
      player = Map.fetch!(state.players, payer_id)

      non_mana_payable? =
        OptionalPayment.optional_non_mana_payable?(state, payer_id, opt_costs, ctx)

      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: payer_id,
        kind: :pay_optional_cost,
        message: "#{player.name}: Pay optional cost or have spell/ability countered.",
        allow_mana_abilities?: has_mana?,
        options: %{
          cost: gather.costs,
          mana_cost: gather.mana_cost,
          life_cost: gather.life_cost,
          non_mana_payable?: non_mana_payable?,
          pool: ManaPool.non_zero_map(player.mana_pool),
          usable_pool:
            ManaPool.usable_mana(player.mana_pool, %{kind: :optional_cost, chars: nil}),
          usable_snow_pool:
            ManaPool.usable_snow_by_type(player.mana_pool, %{kind: :optional_cost, chars: nil}),
          reason: :ward,
          stack_object_ids: gather.stack_oids
        },
        continuation:
          {__MODULE__, :handle_pay_optional_cost,
           %{
             costs: gather.costs,
             mana_cost: gather.mana_cost,
             life_cost: gather.life_cost,
             opt_costs: opt_costs,
             spend_context: %{kind: :optional_cost, chars: nil},
             stack_oids: gather.stack_oids,
             gather: next_gather,
             frames: rest,
             ctx: ctx,
             env: env,
             on_complete: on_complete
           }}
      }

      {:awaiting_input, payer_id, prompt,
       %{state | priority_player_id: nil, pending_prompt: prompt}, events}
    else
      # CR 800.4f: A player who has left the game does not pay the cost.
      step_counter_unless_pays(
        state,
        %{next_gather | any_declined?: true},
        rest,
        ctx,
        env,
        events,
        on_complete
      )
    end
  end

  @single_seat_prompt_handlers [
    :handle_choose_manifest_or_cloak_from_hand,
    :handle_choose_manifest_dread,
    :handle_proliferate,
    :handle_explore_may_graveyard,
    :handle_choose_color_for_protection,
    :handle_choose_exile_and_plot,
    :handle_retarget_stack_object,
    :handle_choose_mana,
    :handle_choose_opponent_for_control,
    :handle_choose_objects_to_play,
    :handle_choose_cast_from_exile,
    :handle_choose_attach_host,
    :handle_new_targets,
    :handle_myriad
  ]

  @branch_acc_prompt_handlers [
    :handle_may_pay_branch,
    :handle_optional_discard_cost,
    :handle_optional_sacrifice_cost,
    :handle_optional_named_cost
  ]

  # `Preme.Determinize` checkpoint validation hook for VM-owned prompts.
  # Resamples `:handle_scry` hidden library cards via `LibraryChoice.resample/3`,
  # accepts single-seat prompts unchanged, rejects mid-batch multi-player prompts
  # with `{:error, :batched_private_choices}`, and rejects unknown shapes with
  # `{:error, :incompatible_checkpoint}`.
  @doc false
  @spec determinize_prompt(GameState.t(), Prompt.t(), map()) ::
          {:ok, Prompt.t()} | {:error, :batched_private_choices | :incompatible_checkpoint}
  def determinize_prompt(state, %Prompt{continuation: {__MODULE__, :handle_scry, _}} = p, m) do
    LibraryChoice.resample(state, p, m)
  end

  def determinize_prompt(
        _state,
        %Prompt{
          continuation:
            {__MODULE__, :handle_sacrifice_objects, %{pending_players: [], chosen_oids: []}}
        } = p,
        _m
      ),
      do: {:ok, p}

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_sacrifice_objects, %{}}},
        _m
      ),
      do: {:error, :batched_private_choices}

  def determinize_prompt(
        _state,
        %Prompt{
          continuation: {__MODULE__, fun, %{remaining_pids: [], acc_oids: []}}
        } = p,
        _m
      )
      when fun in [:handle_choose_and_move, :handle_optional_named_move],
      do: {:ok, p}

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, fun, %{}}},
        _m
      )
      when fun in [:handle_choose_and_move, :handle_optional_named_move],
      do: {:error, :batched_private_choices}

  def determinize_prompt(
        _state,
        %Prompt{
          continuation: {__MODULE__, :handle_choose_and_untap, %{rest_pids: [], chosen_pairs: []}}
        } = p,
        _m
      ),
      do: {:ok, p}

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_choose_and_untap, %{}}},
        _m
      ),
      do: {:error, :batched_private_choices}

  def determinize_prompt(
        _state,
        %Prompt{
          continuation: {__MODULE__, fun, %{pending_players: [], decisions: []}}
        } = p,
        _m
      )
      when fun in [:handle_unless_option, :handle_unless_objects],
      do: {:ok, p}

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, fun, %{}}},
        _m
      )
      when fun in [:handle_unless_option, :handle_unless_objects],
      do: {:error, :batched_private_choices}

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_confirm_may, ctx}} = p,
        _m
      )
      when is_map(ctx) do
    if Map.get(ctx, :pending_players, []) == [] and Map.get(ctx, :consenting, []) == [],
      do: {:ok, p},
      else: {:error, :batched_private_choices}
  end

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_may_pay_cost, ctx}} = p,
        _m
      )
      when is_map(ctx) do
    if Map.get(ctx, :more_pids, []) == [] and Map.get(ctx, :paid_entries, []) == [],
      do: {:ok, p},
      else: {:error, :batched_private_choices}
  end

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, fun, ctx}} = p,
        _m
      )
      when fun in @branch_acc_prompt_handlers and is_map(ctx) do
    if single_seat_branch_acc?(Map.get(ctx, :branch_acc)),
      do: {:ok, p},
      else: {:error, :batched_private_choices}
  end

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_pay_optional_cost, ctx}} = p,
        _m
      )
      when is_map(ctx) do
    if single_seat_optional_gather?(Map.get(ctx, :gather)),
      do: {:ok, p},
      else: {:error, :batched_private_choices}
  end

  def determinize_prompt(
        _state,
        %Prompt{
          continuation:
            {__MODULE__, :handle_owner_library_position, %{remaining_items: [], chosen: []}}
        } = p,
        _m
      ),
      do: {:ok, p}

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_owner_library_position, %{}}},
        _m
      ),
      do: {:error, :batched_private_choices}

  def determinize_prompt(
        _state,
        %Prompt{
          continuation:
            {__MODULE__, :handle_choose_keep_per_type, %{remaining_players: [], sac_oids: []}}
        } = p,
        _m
      ),
      do: {:ok, p}

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_choose_keep_per_type, %{}}},
        _m
      ),
      do: {:error, :batched_private_choices}

  def determinize_prompt(_state, %Prompt{continuation: {__MODULE__, fun, %{}}} = p, _m)
      when fun in @single_seat_prompt_handlers,
      do: {:ok, p}

  def determinize_prompt(_state, _prompt, _moves), do: {:error, :incompatible_checkpoint}

  defp single_seat_branch_acc?(%{
         more_pids: [],
         paid_pids: [],
         unpaid_pids: [],
         payment_events: []
       }),
       do: true

  defp single_seat_branch_acc?(_), do: false

  defp single_seat_optional_gather?(nil), do: true

  defp single_seat_optional_gather?(%{remaining_pids: [], payments: [], any_declined?: false}),
    do: true

  defp single_seat_optional_gather?(_), do: false
end
