defmodule Preme.Stack do
  @moduledoc """
  CR 601 Casting Spells (including CR 601.2b kicker and CR 601.2c targeting),
  CR 602 Activated Abilities, CR 605 Activated Mana Abilities, CR 608 Resolution
  (including CR 608.2b target revalidation and CR 608.3c Aura attachment), and
  CR 734.1 Engine-Side Rollback.
  """

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.DelayedTrigger
  alias Preme.Effects.VM
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.Layers
  alias Preme.LegalActions
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.ModeSpec
  alias Preme.PaymentConstraints
  alias Preme.PaymentPlanner
  alias Preme.Player
  alias Preme.Predicate
  alias Preme.Prompt
  alias Preme.Prompt.ActionFacts
  alias Preme.Prompt.PaymentResume
  alias Preme.RuleEffects
  alias Preme.Stack.ActivationCost
  alias Preme.Stack.CastCost
  alias Preme.Stack.CastPlans
  alias Preme.Stack.CostAssignment
  alias Preme.Stack.CostCandidates
  alias Preme.Stack.CostEvents
  alias Preme.Stack.CostFeasibility
  alias Preme.Stack.CounterRemoval
  alias Preme.Stack.ManaRollback
  alias Preme.Stack.ObjectCostPrompt
  alias Preme.Stack.PaymentResources
  alias Preme.Stack.SpellPayment
  alias Preme.Stack.UndoDiff
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Triggers
  alias Preme.Turn
  alias Preme.TurnHistory
  alias Preme.Zones

  @permanent_types [:artifact, :battle, :creature, :enchantment, :land, :planeswalker]

  @doc false
  def handle_player_departed(
        %GameState{} = state,
        %Prompt{player_id: departed_pid},
        _fun,
        ctx,
        events
      ) do
    state = restore_frozen_tops_on_departure(state, ctx)

    case extract_departed_stack_continuation(ctx) do
      {:on_complete, {mod, fun, arg}} ->
        apply(mod, fun, [state, arg, events])

      {:outer_prompt, outer} ->
        delegate_departed_mana_outer_prompt(state, outer, departed_pid, events)

      :none ->
        {:fallback, state, events}
    end
  end

  @doc false
  def rebuild_announcement(state, prompt, fun, %{pay_ctx: pay, remaining_costs: rest}) do
    pid = prompt.player_id
    mode = if fun == :handle_activate_pay_cost_objects, do: :ordinary, else: :mana
    costs = ObjectCostPrompt.interactive(pay.ability.cost, mode)
    remaining = Enum.take(costs, -(length(rest) + 1))

    with {:ok, _, _} <- fetch_post_mana_source(state, pid, pay.source_oid, pay.ability),
         :ok <- CostFeasibility.remaining_activation(state, pid, pay, remaining) do
      ObjectCostPrompt.request(state, pid, remaining, pay, mode, {__MODULE__, fun}, [])
    end
  end

  def rebuild_announcement(state, prompt, _, %{cast_ctx: cast, remaining_non_mana: rest}) do
    pid = prompt.player_id
    costs = Enum.take(cast.non_mana_costs, -(length(rest) + 1))

    with :ok <- CostFeasibility.spell(state, pid, cast, costs) do
      continue_cast_non_mana_costs(state, pid, costs, cast, [])
    end
  end

  def rebuild_announcement(state, prompt, :handle_cast_choose_targets, ctx) do
    continue_cast_targets(
      state,
      prompt.player_id,
      [ctx.spec | ctx.remaining_specs],
      ctx.cast_ctx,
      []
    )
  end

  def rebuild_announcement(state, prompt, :handle_activate_choose_targets, ctx) do
    continue_activate_targets(
      state,
      prompt.player_id,
      [ctx.spec | ctx.remaining_specs],
      ctx.act_ctx,
      []
    )
  end

  def rebuild_announcement(state, prompt, :handle_cast_choose_modes, %{cast_ctx: cast}) do
    with {:ok, updated} <- refresh_cast_plans(state, prompt.player_id, cast) do
      start_spell_mode_or_target_check(state, prompt.player_id, updated, updated, [])
    end
  end

  def rebuild_announcement(state, prompt, :handle_activate_choose_modes, %{act_ctx: act}) do
    start_activate_choose_modes(state, prompt.player_id, act, act.ability, act.ability.modes, [])
  end

  def rebuild_announcement(state, prompt, :handle_choose_additional_cost, %{
        choice: choice,
        cast_ctx: cast
      }) do
    pending = %{
      cast
      | remaining_choice_additional_costs: [choice | cast.remaining_choice_additional_costs]
    }

    continue_cast_additional_costs(state, prompt.player_id, pending, [])
  end

  def rebuild_announcement(state, prompt, :handle_choose_cast_plan, cast) do
    with {:ok, updated} <- refresh_cast_plans(state, prompt.player_id, cast) do
      prompt_cast_plan(state, prompt.player_id, updated, [])
    end
  end

  def rebuild_announcement(state, prompt, _, _),
    do: {:awaiting_input, prompt.player_id, prompt, state, []}

  # Evaluate permissions in the original zone on the current board. The
  # spell can itself grant permission to cast it from that zone (CR 601.3).
  defp refresh_cast_plans(state, pid, cast) do
    before = cast.pre_action_state
    origin = UndoDiff.restore_spell(state, before, cast.spell_id, cast.origin_object_id)

    origin = %{
      origin
      | priority_player_id: before.priority_player_id,
        pending_prompt: nil,
        frozen_library_tops: before.frozen_library_tops
    }

    opts = Map.get(cast, :plan_options, %{})
    oid = cast.origin_object_id

    with {:ok, obj} <- GameState.fetch_object(origin, oid),
         {:ok, raw} <- Characteristics.get(origin, oid),
         {:ok, chars, _} <-
           resolve_cast_characteristics(obj, raw, Map.get(opts, :face, 1), opts[:using]),
         {:ok, plans} <- CastPlans.available(origin, pid, obj, chars, opts),
         {:ok, [_ | _] = filtered} <- CastPlans.filter_by_permission(plans, opts[:with]) do
      {:ok, %{cast | plans: filtered}}
    else
      _ -> {:error, :no_cast_plan}
    end
  end

  @cancellable_direct_funs [
    :handle_choose_cast_plan,
    :handle_choose_kicker,
    :handle_choose_buyback,
    :handle_activate_pay_mana,
    :handle_mana_ability_pay_mana
  ]

  @cancellable_cast_ctx_funs [
    :handle_cast_choose_modes,
    :handle_choose_additional_cost,
    :handle_choose_squad,
    :handle_cast_choose_x,
    :handle_cast_choose_hybrid,
    :handle_cast_choose_targets,
    :handle_cast_divide_among_targets,
    :handle_pay_mana,
    :handle_pay_remove_counters,
    :handle_pay_cost_objects
  ]

  @cancellable_act_ctx_funs [
    :handle_activate_choose_modes,
    :handle_activate_choose_x,
    :handle_activate_choose_hybrid,
    :handle_activate_choose_targets,
    :handle_activate_divide_among_targets
  ]

  @cancellable_mana_ctx_funs [
    :handle_mana_ability_choose_x,
    :handle_mana_ability_choose_hybrid
  ]

  @cancellable_pay_ctx_funs [
    :handle_activate_pay_cost_objects,
    :handle_mana_ability_pay_cost_objects
  ]

  @doc false
  @spec cancellable_continuation?(atom(), map()) :: boolean()
  def cancellable_continuation?(fun, %{pre_action_state: %GameState{}})
      when fun in @cancellable_direct_funs,
      do: true

  def cancellable_continuation?(fun, %{cast_ctx: %{pre_action_state: %GameState{}}})
      when fun in @cancellable_cast_ctx_funs,
      do: true

  def cancellable_continuation?(fun, %{act_ctx: %{pre_action_state: %GameState{}}})
      when fun in @cancellable_act_ctx_funs,
      do: true

  def cancellable_continuation?(fun, %{mana_ctx: %{pre_action_state: %GameState{}}})
      when fun in @cancellable_mana_ctx_funs,
      do: true

  def cancellable_continuation?(fun, %{pay_ctx: %{pre_action_state: %GameState{}}})
      when fun in @cancellable_pay_ctx_funs,
      do: true

  def cancellable_continuation?(_fun, _ctx), do: false

  defp restore_frozen_tops_on_departure(state, %{pre_action_state: %GameState{} = pre}) do
    %{state | frozen_library_tops: pre.frozen_library_tops}
  end

  defp restore_frozen_tops_on_departure(state, %{
         cast_ctx: %{pre_action_state: %GameState{} = pre}
       }) do
    %{state | frozen_library_tops: pre.frozen_library_tops}
  end

  defp restore_frozen_tops_on_departure(state, %{act_ctx: %{pre_action_state: %GameState{} = pre}}) do
    %{state | frozen_library_tops: pre.frozen_library_tops}
  end

  defp restore_frozen_tops_on_departure(state, %{
         mana_ctx: %{pre_action_state: %GameState{} = pre}
       }) do
    %{state | frozen_library_tops: pre.frozen_library_tops}
  end

  defp restore_frozen_tops_on_departure(state, %{pay_ctx: %{pre_action_state: %GameState{} = pre}}) do
    %{state | frozen_library_tops: pre.frozen_library_tops}
  end

  defp restore_frozen_tops_on_departure(state, %{pre_cast_state: %GameState{} = pre}) do
    %{state | frozen_library_tops: pre.frozen_library_tops}
  end

  defp restore_frozen_tops_on_departure(state, %{cast_ctx: %{pre_cast_state: %GameState{} = pre}}) do
    %{state | frozen_library_tops: pre.frozen_library_tops}
  end

  defp restore_frozen_tops_on_departure(state, _ctx) do
    %{state | frozen_library_tops: %{}}
  end

  # CR 800.4f, 608.2n: an announcement ends with the player who was making it, but what it
  # interrupted goes on: the effect a spell was cast for, or the prompt a mana ability was
  # activated in. That prompt was the same player's, so its owner decides what follows. The
  # choices of an announcement keep its context under one of these keys.
  defp extract_departed_stack_continuation(%{mode: {:prompt, %Prompt{} = outer}}),
    do: {:outer_prompt, outer}

  defp extract_departed_stack_continuation(%{on_complete: {m, f, a}}),
    do: {:on_complete, {m, f, a}}

  defp extract_departed_stack_continuation(%{cast_ctx: %{} = ctx}),
    do: extract_departed_stack_continuation(ctx)

  defp extract_departed_stack_continuation(%{mana_ctx: %{} = ctx}),
    do: extract_departed_stack_continuation(ctx)

  defp extract_departed_stack_continuation(%{pay_ctx: %{} = ctx}),
    do: extract_departed_stack_continuation(ctx)

  defp extract_departed_stack_continuation(_ctx), do: :none

  # --- CR 601: Casting Spells ---

  @doc """
  CR 601.2: Begins casting a spell from hand (or another castable zone such as
  graveyard via Flashback, CR 702.34).

  `opts` supports:
    * `using: :normal | :retrace | :jump_start | :flashback | :without_paying | :alternative` — when set,
      restricts casting to that exact cast plan.

  Follows CR 601.2a–i in exact order:
    1. Move card from its origin zone to `:stack` (CR 601.2a).
    2. Choose modes (`:choose_modes`), cast plan (`:choose_cast_plan`), mandatory
       additional-cost choice (`:choose_additional_cost`), kicker (`:choose_kicker`),
       and variable `X` (`:choose_x`) (CR 601.2b).
    3. Choose targets (`:choose_targets`) and snapshot become-targeted triggers (CR 601.2c).
    4. Lock total cost via `CostModifiers.compute_total_cost/4` (CR 601.2f).
    5. Pay mana cost (`:pay_mana`, `allow_mana_abilities?: true`, CR 601.2g) and
       non-mana costs (`:pay_cost_objects`, CR 601.2h), then commit (CR 601.2i).
  """
  @spec cast_spell(GameState.t(), term(), GameObject.object_id(), map()) :: term()
  def cast_spell(state, player_id, object_id, opts \\ %{})

  def cast_spell(%GameState{priority_player_id: pid}, player_id, _oid, _opts)
      when pid != player_id do
    {:error, :not_priority_player}
  end

  def cast_spell(%GameState{} = state, player_id, object_id, opts) when is_map(opts) do
    do_cast_spell(state, player_id, object_id, opts, nil)
  end

  @doc """
  CR 608.2g: Casts a spell from a resolution-time permission (e.g., from exile
  without paying its mana cost while an ability resolves). Does not require
  priority or sorcery timing, and invokes `on_complete` instead of running SBAs
  or granting priority when the spell finishes being cast.
  """
  @spec cast_spell_during_resolution(
          GameState.t(),
          term(),
          GameObject.object_id(),
          map(),
          {module(), atom(), map()}
        ) :: term()
  def cast_spell_during_resolution(%GameState{} = state, player_id, object_id, opts, on_complete)
      when is_map(opts) do
    merged_opts =
      opts
      |> Map.put_new(:ignore_timing?, true)
      |> Map.put_new(:from_exile_free?, true)
      |> Map.put(:from_exile_resolution?, true)

    do_cast_spell(state, player_id, object_id, merged_opts, on_complete)
  end

  defp do_cast_spell(state, player_id, object_id, opts, on_complete) do
    with :ok <- ensure_no_split_second(state),
         {:ok, obj} <- GameState.fetch_object(state, object_id),
         {:ok, raw_chars} <- Characteristics.get(state, object_id),
         {:ok, face} <- validate_cast_face(player_id, obj, raw_chars, Map.get(opts, :face, 1)),
         {:ok, requested_extra} <- validate_cast_extra(Map.get(opts, :extra)),
         {:ok, chars, face_down_kind} <-
           resolve_cast_characteristics(obj, raw_chars, face, Map.get(opts, :using)),
         :ok <- ensure_castable_card(chars),
         :ok <- ensure_legendary_spell_restriction(state, player_id, chars, nil),
         :ok <- ensure_max_spell_mv(chars, opts),
         :ok <- ensure_spell_filter(obj, chars, player_id, opts),
         cast_opts =
           opts
           |> Map.put(:face, face)
           |> Map.put(:face_down_cast_kind, face_down_kind),
         {:ok, plans} <- CastPlans.available(state, player_id, obj, chars, cast_opts),
         {:ok, plans} <- CastPlans.filter_by_permission(plans, Map.get(opts, :with)),
         {:ok, spell_plan} <- build_spell_plan(chars, obj, face),
         :ok <- validate_requested_extra_against_plan(requested_extra, spell_plan) do
      pre_cast_state = state
      state = freeze_library_tops(state)

      {state, stack_oid, move_events} =
        move_spell_to_stack(state, player_id, obj, spell_plan, %{
          active_face: face,
          face_down?: not is_nil(face_down_kind),
          face_down_kind: face_down_kind
        })

      cast_ctx =
        build_cast_ctx(%{
          pre_cast_state: pre_cast_state,
          plan_options:
            Map.take(cast_opts, [
              :face,
              :face_down_cast_kind,
              :using,
              :as,
              :with,
              :from_zone,
              :from_exile_free?,
              :from_exile_resolution?,
              :madness_cost,
              :ignore_timing?
            ]),
          obj: obj,
          chars: chars,
          plans: plans,
          spell_plan: spell_plan,
          stack_oid: stack_oid,
          on_complete: on_complete,
          targets_provided?: Map.get(opts, :targets_provided?, false),
          requested_helpers: Map.get(opts, :requested_helpers, []),
          requested_extra: requested_extra,
          suspend_haste_controller:
            if(Map.get(opts, :suspend_haste?, false), do: player_id, else: nil)
        })

      start_spell_mode_or_target_check(state, player_id, cast_ctx, spell_plan, move_events)
    end
  end

  defp move_spell_to_stack(state, player_id, obj, spell_plan, face_opts) do
    origin_zone_kind = Zones.zone_kind(obj.zone)
    was_foretold? = obj.zone == :exile and not is_nil(obj.meta.foretold_turn)

    move = %Events.MoveZone{
      object_id: obj.object_id,
      to: :stack,
      controller_id: player_id,
      reason: :cast_spell,
      position: :top,
      meta: %{
        active_face: Map.get(face_opts, :active_face, 1),
        face_down?: Map.get(face_opts, :face_down?, false),
        face_down_kind: Map.get(face_opts, :face_down_kind)
      },
      stack_data: %{
        kind: :spell,
        caster_id: player_id,
        origin_zone: origin_zone_kind,
        cast_from_zone: origin_zone_kind,
        was_foretold?: was_foretold?,
        cast_from_own_hand?: obj.zone == {:hand, player_id},
        total_cost: nil,
        kicked?: false,
        buyback_paid?: false,
        dashed?: false,
        convoked_by: [],
        x_value: nil,
        cast_method: nil,
        additional_cost_choices: [],
        hybrid_choice: nil,
        leave_stack_replacement: nil,
        cast_with_self_flash_sac?: false,
        chosen_modes: [],
        mode_labels: %{},
        mode_slots: nil,
        face_slots: Map.get(spell_plan, :face_slots),
        target_specs: spell_plan.target_specs,
        targets: %{},
        divisions: %{},
        effect: spell_plan.effect
      }
    }

    {state, [moved | _] = move_events} = EventPipeline.apply_event(state, move)
    {state, moved.new_object_id, move_events}
  end

  defp build_cast_ctx(%{
         pre_cast_state: pre_cast_state,
         plan_options: plan_options,
         obj: obj,
         chars: chars,
         plans: plans,
         spell_plan: spell_plan,
         stack_oid: stack_oid,
         on_complete: on_complete,
         targets_provided?: targets_provided?,
         requested_helpers: requested_helpers,
         requested_extra: requested_extra,
         suspend_haste_controller: suspend_haste_controller
       }) do
    %{
      pre_action_state: pre_cast_state,
      plan_options: plan_options,
      origin_zone: obj.zone,
      origin_object_id: obj.object_id,
      on_complete: on_complete,
      targets_provided?: targets_provided?,
      requested_helpers: requested_helpers,
      spell_id: stack_oid,
      entity_id: obj.entity_id,
      spell_name: chars.name,
      printed_mana_cost: chars.mana_cost,
      plans: plans,
      chosen_plan: nil,
      base_cost: %{},
      base_cost_reduction: %{},
      plan_additional_mana: %{},
      plan_non_mana: [],
      mana_of_any_type?: false,
      spend_context: nil,
      permission_use: nil,
      mandatory_additional_costs: spell_plan.mandatory_additional_costs,
      remaining_choice_additional_costs: spell_plan.choice_additional_costs,
      chosen_additional_costs: [],
      self_reductions: spell_plan.self_reductions,
      kicker_cost: spell_plan.kicker_cost,
      kicked?: false,
      buyback_cost: spell_plan.buyback_cost,
      buyback_paid?: false,
      buyback_mana: %{},
      buyback_non_mana: [],
      requested_extra: requested_extra,
      convoked_by: [],
      suspend_haste_controller: suspend_haste_controller,
      x_value: nil,
      total_cost: %{},
      non_mana_costs: [],
      mana_payment: nil,
      selected_cost_events: [],
      selected_cost_oids: MapSet.new(),
      modes: spell_plan.modes,
      mode_count: spell_plan.mode_count,
      allow_repeat_modes?: spell_plan.allow_repeat_modes?,
      aura_specs: spell_plan.aura_specs,
      prefix_abilities: spell_plan.prefix_abilities,
      suffix_abilities: spell_plan.suffix_abilities,
      chosen_modes: [],
      face_slots: Map.get(spell_plan, :face_slots),
      target_specs: spell_plan.target_specs,
      chosen_targets: %{},
      divisions: %{},
      deferred_target_triggers: [],
      effect: spell_plan.effect,
      # CR 605.3c / CR 608.2g: a spell cast while a mana ability resolves doesn't unlock it.
      locked_abilities: ActionFacts.locked_abilities(pre_cast_state.pending_prompt),
      mana_abilities_activated: [],
      non_reversible?: false
    }
  end

  # CR 601.2c / CR 115.5: Reject immediately if required targets cannot be chosen
  # (unless a target's count depends on kicker or its filter depends on announced X).
  defp start_spell_mode_or_target_check(
         state,
         player_id,
         cast_ctx,
         %{modes: [], target_specs: target_specs},
         move_events
       ) do
    target_ctx = spell_base_target_ctx(player_id, cast_ctx.spell_id)

    if spell_targets_satisfiable?(state, target_specs, target_ctx, nil) do
      continue_after_modes(state, player_id, cast_ctx, move_events)
    else
      {:error, :no_legal_targets}
    end
  end

  # CR 601.2b / CR 700.2a: Choose mode(s) before targets; only modes with legal
  # targets may be chosen, and at least min_modes must be legally choosable.
  defp start_spell_mode_or_target_check(state, player_id, cast_ctx, spell_plan, move_events) do
    target_ctx = spell_base_target_ctx(player_id, cast_ctx.spell_id)
    chars_map = Characteristics.all(state)

    non_modal_ok? =
      spell_targets_satisfiable?(state, spell_plan.target_specs, target_ctx, chars_map)

    legal_modes =
      Enum.filter(spell_plan.modes, fn %ModeSpec{targets: specs} ->
        mode_targets_satisfiable?(state, specs, target_ctx, chars_map)
      end)

    {min_m, max_m} =
      ModeSpec.count_bounds(
        spell_plan.mode_count,
        spell_plan.modes,
        spell_plan.allow_repeat_modes?
      )

    enough_legal? =
      legal_modes != [] and
        (spell_plan.allow_repeat_modes? or length(legal_modes) >= min_m)

    cond do
      not non_modal_ok? ->
        {:error, :no_legal_targets}

      not enough_legal? ->
        {:error, :no_legal_modes}

      true ->
        prompt_choose_modes(state, player_id, cast_ctx, legal_modes, min_m, max_m, move_events)
    end
  end

  defp spell_base_target_ctx(player_id, stack_oid) do
    %{
      controller_id: player_id,
      source_object_id: stack_oid,
      stack_object_id: stack_oid
    }
  end

  defp spell_targets_satisfiable?(_state, [], _target_ctx, _chars_map), do: true

  defp spell_targets_satisfiable?(state, specs, target_ctx, chars_map) do
    mode_targets_satisfiable?(state, specs, target_ctx, chars_map)
  end

  defp mode_targets_satisfiable?(state, specs, target_ctx, chars_map) do
    unconditional = reject_deferred_target_specs(specs)

    unconditional == [] or
      satisfiable_with_optional_chars?(state, unconditional, target_ctx, chars_map)
  end

  defp reject_deferred_target_specs(specs) do
    {initial_deferred, remaining} =
      Enum.split_with(specs, fn spec ->
        kicker_conditional_target?(spec) or x_dependent_target?(spec)
      end)

    deferred_ids = MapSet.new(initial_deferred, & &1.id)
    prune_slot_dependent_specs(remaining, deferred_ids)
  end

  defp prune_slot_dependent_specs(specs, deferred_ids) do
    case MapSet.size(deferred_ids) do
      0 -> specs
      _ -> do_prune_slot_dependent_specs(specs, deferred_ids)
    end
  end

  defp do_prune_slot_dependent_specs(specs, deferred_ids) do
    {newly_deferred, kept} =
      Enum.split_with(specs, fn %TargetSpec{filter: filter} ->
        filter_references_any_slot?(filter, deferred_ids)
      end)

    case newly_deferred do
      [] ->
        kept

      _ ->
        next_ids = MapSet.union(deferred_ids, MapSet.new(newly_deferred, & &1.id))
        do_prune_slot_dependent_specs(kept, next_ids)
    end
  end

  defp filter_references_any_slot?({:attached_to_slot, sid}, ids), do: MapSet.member?(ids, sid)
  defp filter_references_any_slot?({:not_in_slot, sid}, ids), do: MapSet.member?(ids, sid)
  defp filter_references_any_slot?({:controller, {:slot, sid}}, ids), do: MapSet.member?(ids, sid)

  defp filter_references_any_slot?({op, preds}, ids)
       when op in [:and, :or] and is_list(preds),
       do: Enum.any?(preds, &filter_references_any_slot?(&1, ids))

  defp filter_references_any_slot?({:not, inner}, ids),
    do: filter_references_any_slot?(inner, ids)

  defp filter_references_any_slot?(_, _ids), do: false

  defp satisfiable_with_optional_chars?(state, specs, target_ctx, nil) do
    Targeting.satisfiable?(state, specs, target_ctx)
  end

  defp satisfiable_with_optional_chars?(state, specs, target_ctx, chars_map) do
    Targeting.satisfiable?(state, specs, target_ctx, chars_map)
  end

  defp kicker_conditional_target?(%TargetSpec{count: count}) do
    match?({:if_kicked, _, _}, count)
  end

  @doc false
  @spec x_dependent_target?(TargetSpec.t()) :: boolean()
  def x_dependent_target?(%TargetSpec{filter: filter, divide: divide}) do
    divide == :x or filter_references_x?(filter)
  end

  defp filter_references_x?({:mana_value_eq, :x}), do: true
  defp filter_references_x?({:mana_value_cmp, _op, :x}), do: true

  defp filter_references_x?({op, preds}) when op in [:and, :or] and is_list(preds),
    do: Enum.any?(preds, &filter_references_x?/1)

  defp filter_references_x?({:not, inner}), do: filter_references_x?(inner)
  defp filter_references_x?(_), do: false

  # --- CR 601.2b / CR 700.2: Spell Mode Selection ---

  defp prompt_choose_modes(state, player_id, cast_ctx, legal_modes, min_m, max_m, events) do
    player = Map.fetch!(state.players, player_id)
    {prompt_id, state} = GameState.allocate_prompt_id(state)
    legal_mode_ids = Enum.map(legal_modes, & &1.id)

    prompt = %Prompt{
      id: prompt_id,
      player_id: player_id,
      kind: :choose_modes,
      message: "#{player.name}: Choose mode(s) for #{cast_ctx.spell_name}.",
      allow_mana_abilities?: false,
      options: %{
        source_kind: :spell,
        spell_id: cast_ctx.spell_id,
        source_object_id: cast_ctx.spell_id,
        source_entity_id: cast_ctx.entity_id,
        source_name: cast_ctx.spell_name,
        modes: cast_ctx.modes,
        legal_modes: legal_mode_ids,
        min: min_m,
        max: max_m,
        allow_repeat?: cast_ctx.allow_repeat_modes?
      },
      continuation:
        {__MODULE__, :handle_cast_choose_modes,
         %{
           cast_ctx: cast_ctx,
           legal_mode_ids: legal_mode_ids
         }}
    }

    {:awaiting_input, player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  @doc """
  Continuation callback for spell `:choose_modes` prompts (CR 601.2b / CR 700.2 / CR 734.1).
  """
  @spec handle_cast_choose_modes(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_cast_choose_modes(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{cast_ctx: cast_ctx}
      ) do
    cancel_cast(state, player_id, cast_ctx)
  end

  def handle_cast_choose_modes(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        answer,
        %{cast_ctx: cast_ctx, legal_mode_ids: legal_mode_ids}
      ) do
    with {:ok, chosen_mode_ids} <-
           ModeSpec.validate_selection(
             cast_ctx.modes,
             legal_mode_ids,
             answer,
             cast_ctx.mode_count,
             cast_ctx.allow_repeat_modes?
           ) do
      %{targets: mode_specs, effect: mode_effect, mode_slots: mode_slots} =
        ModeSpec.compile_chosen(cast_ctx.modes, chosen_mode_ids)

      combined_abilities =
        cast_ctx.prefix_abilities ++
          [%{targets: mode_specs, effect: mode_effect}] ++
          cast_ctx.suffix_abilities

      {spell_specs, effects} = compose_spell_abilities(combined_abilities)
      compiled_specs = cast_ctx.aura_specs ++ spell_specs

      prefix_slot_count =
        Enum.sum(Enum.map(cast_ctx.prefix_abilities, &length(Map.get(&1, :targets, []))))

      remapped_mode_slots = shift_mode_slots(mode_slots, prefix_slot_count)

      compiled_effect =
        case Enum.reject(effects, &is_nil/1) do
          [] -> nil
          [single] -> single
          many -> {:seq, many}
        end

      updated_ctx = %{
        cast_ctx
        | chosen_modes: chosen_mode_ids,
          target_specs: compiled_specs,
          effect: compiled_effect
      }

      mode_labels =
        cast_ctx.modes
        |> Enum.filter(&(&1.id in chosen_mode_ids))
        |> Map.new(fn %ModeSpec{id: id, label: label} -> {id, label} end)

      state =
        state
        |> Map.put(:pending_prompt, nil)
        |> update_stack_data(cast_ctx.spell_id, fn sd ->
          %{
            sd
            | chosen_modes: chosen_mode_ids,
              mode_labels: mode_labels,
              mode_slots: remapped_mode_slots,
              target_specs: compiled_specs,
              effect: compiled_effect
          }
        end)

      continue_after_modes(state, player_id, updated_ctx, [])
    end
  end

  # --- CR 601.2b / CR 118.9: Cast Plan (Normal / Alternative / Flashback / Without Paying) ---

  defp continue_after_modes(state, player_id, %{plans: [single_plan]} = cast_ctx, events) do
    apply_cast_plan(state, player_id, single_plan, cast_ctx, events)
  end

  defp continue_after_modes(state, player_id, cast_ctx, events),
    do: prompt_cast_plan(state, player_id, cast_ctx, events)

  defp prompt_cast_plan(state, player_id, %{plans: plans} = cast_ctx, events) do
    player = Map.fetch!(state.players, player_id)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    plan_entries =
      Enum.with_index(plans, fn plan, idx ->
        %{
          id: idx,
          using: plan.using,
          base_mana: CastPlans.display_base_mana(plan),
          additional_mana: Map.get(plan, :additional_mana, %{}),
          non_mana: plan.non_mana,
          mana_of_any_type?: Map.get(plan, :mana_of_any_type?, false),
          permission_source: Map.get(plan, :permission_source),
          flash_source: Map.get(plan, :flash_source),
          cast_with_self_flash_sac?: Map.get(plan, :cast_with_self_flash_sac?, false)
        }
      end)

    prompt = %Prompt{
      id: prompt_id,
      player_id: player_id,
      kind: :choose_cast_plan,
      message: "#{player.name}: Choose how to cast #{cast_ctx.spell_name}.",
      allow_mana_abilities?: false,
      options: %{
        spell_id: cast_ctx.spell_id,
        source_entity_id: cast_ctx.entity_id,
        spell_name: cast_ctx.spell_name,
        plans: plan_entries
      },
      continuation: {__MODULE__, :handle_choose_cast_plan, cast_ctx}
    }

    {:awaiting_input, player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  @doc """
  Continuation callback for `:choose_cast_plan` prompts (CR 601.2b / CR 118.9).

  Accepts a 0-based plan index `idx`, `{using, idx}`, or an unambiguous `using` atom.
  """
  @spec handle_choose_cast_plan(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_choose_cast_plan(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        cast_ctx
      ) do
    cancel_cast(state, player_id, cast_ctx)
  end

  def handle_choose_cast_plan(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        idx,
        cast_ctx
      )
      when is_integer(idx) and idx >= 0 do
    case Enum.at(cast_ctx.plans, idx) do
      nil -> {:error, :invalid_cast_plan}
      plan -> apply_cast_plan(%{state | pending_prompt: nil}, player_id, plan, cast_ctx, [])
    end
  end

  def handle_choose_cast_plan(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        {using, idx},
        cast_ctx
      )
      when is_atom(using) and is_integer(idx) and idx >= 0 do
    case Enum.at(cast_ctx.plans, idx) do
      %{using: ^using} = plan ->
        apply_cast_plan(%{state | pending_prompt: nil}, player_id, plan, cast_ctx, [])

      _ ->
        {:error, :invalid_cast_plan}
    end
  end

  def handle_choose_cast_plan(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        answer,
        cast_ctx
      )
      when is_atom(answer) do
    case Enum.filter(cast_ctx.plans, &(&1.using == answer)) do
      [plan] ->
        apply_cast_plan(%{state | pending_prompt: nil}, player_id, plan, cast_ctx, [])

      [_ | _] ->
        {:error, :ambiguous_cast_plan}

      [] ->
        {:error, :invalid_cast_plan}
    end
  end

  def handle_choose_cast_plan(_state, _prompt, _answer, _cast_ctx) do
    {:error, :invalid_cast_plan}
  end

  defp apply_cast_plan(state, player_id, plan, cast_ctx, events) do
    updated_ctx = %{
      cast_ctx
      | chosen_plan: plan,
        base_cost: plan.base_mana,
        base_cost_reduction: Map.get(plan, :base_mana_reduction, %{}),
        plan_additional_mana: Map.get(plan, :additional_mana, %{}),
        plan_non_mana: plan.non_mana,
        mana_of_any_type?: Map.get(plan, :mana_of_any_type?, false),
        permission_use: Map.get(plan, :permission_use)
    }

    {state, updated_ctx} = maybe_apply_bestow_plan(state, plan, updated_ctx)

    # CR 601.2a–b / CR 702.51a: Bind matching unclaimed "next spell you cast this turn"
    # continuous effects (e.g., a grant of convoke) onto the stack spell
    # before CR 601.2f–h cost determination and payment; CR 734.1 rollback unclaims cleanly.
    state =
      EventPipeline.claim_next_spell_effects_for_stack_object(state, cast_ctx.spell_id, player_id)

    state =
      update_stack_data(state, cast_ctx.spell_id, fn sd ->
        %{
          sd
          | cast_method: plan.using,
            leave_stack_replacement: plan.leave_stack_replacement,
            target_specs: updated_ctx.target_specs,
            cast_with_self_flash_sac?: Map.get(plan, :cast_with_self_flash_sac?, false),
            dashed?: Map.get(plan, :dashed?, false)
        }
      end)

    if Map.get(plan, :bestowed?, false) and
         not spell_targets_satisfiable?(
           state,
           updated_ctx.target_specs,
           spell_base_target_ctx(player_id, cast_ctx.spell_id),
           nil
         ) do
      {:error, :no_legal_targets}
    else
      continue_cast_additional_costs(state, player_id, add_copy_costs(state, updated_ctx), events)
    end
  end

  defp maybe_apply_bestow_plan(state, %{bestowed?: true}, cast_ctx) do
    bestow_spec = %TargetSpec{
      id: :enchant,
      filter: {:and, [:permanent, {:type, :creature}]},
      count: 1
    }

    spell_obj = Map.fetch!(state.objects, cast_ctx.spell_id)
    next_objects = Map.put(state.objects, cast_ctx.spell_id, %{spell_obj | bestowed?: true})
    next_state = %{state | objects: next_objects}

    has_enchant? = Enum.any?(cast_ctx.target_specs, &(&1.id == :enchant))

    next_ctx =
      if has_enchant? do
        cast_ctx
      else
        %{
          cast_ctx
          | target_specs: cast_ctx.target_specs ++ [bestow_spec],
            aura_specs: cast_ctx.aura_specs ++ [bestow_spec]
        }
      end

    {next_state, next_ctx}
  end

  defp maybe_apply_bestow_plan(state, _plan, cast_ctx), do: {state, cast_ctx}

  # CR 601.2b. Use the spell on the stack, including the chosen face
  # and its actual colors. A colorless spell shares no color.
  defp add_copy_costs(state, ctx) do
    spell = Characteristics.get!(state, ctx.spell_id)

    choices =
      for %{copy_cost: keyword, id: id} <- spell.abilities do
        {name, cost} = copy_cost(keyword, spell.colors)
        %{choice: [%{id: name, cost: [cost], trigger_id: id}, %{id: :decline, cost: []}]}
      end

    entry_choices =
      for %{entry_copy_cost: keyword, id: id} <- spell.abilities do
        entry_cost_choice(keyword, id)
      end

    %{
      ctx
      | remaining_choice_additional_costs:
          ctx.remaining_choice_additional_costs ++ choices ++ entry_choices
    }
  end

  defp entry_cost_choice({:squad, cost}, id), do: %{squad_cost: cost, trigger_id: id}

  defp entry_cost_choice({:offspring, cost}, id) do
    %{
      choice: [
        %{id: :offspring, cost: [{:mana, cost}], trigger_id: id},
        %{id: :decline, cost: []}
      ]
    }
  end

  defp copy_cost(:conspire, colors) do
    shares_color = {:or, Enum.map(colors, &{:color, &1})}
    {:conspire, {:tap_objects, {:and, [{:type, :creature}, shares_color]}, 2}}
  end

  defp copy_cost({:casualty, n}, _colors) do
    {:casualty, {:sacrifice, {:and, [{:type, :creature}, {:stat_cmp, :power, :gte, n}]}, 1}}
  end

  # --- CR 601.2b / CR 118.8: Additional cost choices ---

  defp continue_cast_additional_costs(
         state,
         player_id,
         %{remaining_choice_additional_costs: []} = cast_ctx,
         events
       ) do
    # Only the locked total determines whether CR 601.2g applies. Increases
    # can require mana even for an alternative cost of zero (CR 118.9d).
    continue_cast_kicker(state, player_id, cast_ctx, events)
  end

  # CR 702.157a. Announce a count before targets and cost reductions.
  # Affordability is checked against the locked total, as for X.
  defp continue_cast_additional_costs(
         state,
         player_id,
         %{remaining_choice_additional_costs: [%{squad_cost: cost} = choice | rest]} = cast,
         events
       ) do
    {prompt_id, state} = GameState.allocate_prompt_id(state)
    next = %{cast | remaining_choice_additional_costs: rest}

    prompt = %Prompt{
      id: prompt_id,
      player_id: player_id,
      kind: :choose_squad,
      message:
        "How many times will you pay squad #{ManaCost.format(cost)} for #{cast.spell_name}?",
      allow_mana_abilities?: false,
      options: %{
        min: 0,
        max: nil,
        spell_id: cast.spell_id,
        spell_name: cast.spell_name,
        squad_cost: cost,
        base_mana_value: announced_mana_value(cast)
      },
      continuation: {__MODULE__, :handle_choose_squad, %{cast_ctx: next, choice: choice}}
    }

    {:awaiting_input, player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  defp continue_cast_additional_costs(
         state,
         player_id,
         %{remaining_choice_additional_costs: [choice_ab | rest]} = cast_ctx,
         events
       ) do
    player = Map.fetch!(state.players, player_id)

    options_list =
      choice_ab.choice
      |> Enum.with_index()
      |> Enum.map(fn {opt, idx} ->
        %{
          index: idx,
          id: Map.get(opt, :id, additional_cost_option_id(opt.cost)),
          cost: opt.cost,
          trigger_id: Map.get(opt, :trigger_id)
        }
      end)

    next_ctx = %{cast_ctx | remaining_choice_additional_costs: rest}

    # CR 601.2b, g–h: A shortfall now doesn't prove a choice impossible.
    # Try its actual continuation, including targets and the mana window.
    payable_options =
      Enum.filter(options_list, fn opt ->
        costs = CastCost.non_mana(cast_ctx.chosen_additional_costs ++ opt.cost)

        opt.id == :decline or CostFeasibility.spell(state, player_id, cast_ctx, costs) == :ok or
          LegalActions.can_reach?(
            choose_additional_cost(state, player_id, next_ctx, opt),
            player_id,
            :commit
          )
      end)

    case payable_options do
      [] ->
        {:error, :unpayable_cost}

      [%{id: :decline}] ->
        continue_cast_additional_costs(state, player_id, next_ctx, events)

      _ ->
        {prompt_id, state} = GameState.allocate_prompt_id(state)

        prompt = %Prompt{
          id: prompt_id,
          player_id: player_id,
          kind: :choose_additional_cost,
          message: "#{player.name}: Choose an additional cost for #{cast_ctx.spell_name}.",
          allow_mana_abilities?: false,
          options: %{
            spell_id: cast_ctx.spell_id,
            source_entity_id: cast_ctx.entity_id,
            spell_name: cast_ctx.spell_name,
            choices: payable_options,
            base_mana_value: announced_mana_value(cast_ctx)
          },
          continuation:
            {__MODULE__, :handle_choose_additional_cost,
             %{
               cast_ctx: next_ctx,
               choice: choice_ab,
               choices: payable_options
             }}
        }

        {:awaiting_input, player_id, prompt,
         %{state | priority_player_id: nil, pending_prompt: prompt}, events}
    end
  end

  defp announced_mana_value(cast) do
    ManaCost.mana_value(cast.base_cost) + ManaCost.mana_value(CastCost.raw_additional_mana(cast))
  end

  @doc false
  def handle_choose_squad(state, %{player_id: pid}, :cancel, %{cast_ctx: cast}),
    do: cancel_cast(state, pid, cast)

  def handle_choose_squad(state, %{player_id: pid}, count, %{cast_ctx: cast, choice: choice})
      when is_integer(count) and count >= 0 do
    state = %{state | pending_prompt: nil}

    if count == 0 do
      continue_cast_additional_costs(state, pid, cast, [])
    else
      cost = ManaCost.scale(choice.squad_cost, count)
      opt = %{id: :squad, cost: [{:mana, cost}], trigger_id: choice.trigger_id, count: count}
      choose_additional_cost(state, pid, cast, opt)
    end
  end

  def handle_choose_squad(_, _, _, _), do: {:error, :invalid_squad_count}

  @doc """
  Continuation callback for `:choose_additional_cost` prompts (CR 601.2b / CR 118.8).
  """
  @spec handle_choose_additional_cost(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_choose_additional_cost(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{cast_ctx: cast_ctx}
      ) do
    cancel_cast(state, player_id, cast_ctx)
  end

  def handle_choose_additional_cost(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        answer,
        %{cast_ctx: cast_ctx, choices: choices}
      ) do
    chosen =
      cond do
        is_integer(answer) ->
          Enum.find(choices, &(&1.index == answer))

        is_atom(answer) ->
          Enum.find(choices, &(&1.id == answer))

        true ->
          nil
      end

    case chosen do
      nil ->
        {:error, :invalid_additional_cost_choice}

      option ->
        choose_additional_cost(state, player_id, cast_ctx, option)
    end
  end

  defp choose_additional_cost(state, player_id, cast_ctx, %{id: :decline}) do
    continue_cast_additional_costs(%{state | pending_prompt: nil}, player_id, cast_ctx, [])
  end

  defp choose_additional_cost(
         state,
         player_id,
         cast_ctx,
         %{id: choice_id, cost: cost_elems} = opt
       ) do
    updated_ctx = %{
      cast_ctx
      | chosen_additional_costs: cast_ctx.chosen_additional_costs ++ cost_elems
    }

    state =
      state
      |> Map.put(:pending_prompt, nil)
      |> update_stack_data(cast_ctx.spell_id, fn sd ->
        prev = Map.get(sd, :additional_cost_choices, [])
        sd = Map.put(sd, :additional_cost_choices, prev ++ [choice_id])

        record_copy_payment(sd, opt)
      end)

    continue_cast_additional_costs(state, player_id, updated_ctx, [])
  end

  defp record_copy_payment(sd, %{id: name, trigger_id: id} = opt)
       when name in [:squad, :offspring] do
    count = Map.get(opt, :count, 1)
    paid = Map.get(sd, :entry_copy_payments, %{})
    Map.put(sd, :entry_copy_payments, Map.put(paid, id, count))
  end

  defp record_copy_payment(sd, %{trigger_id: id}) when not is_nil(id),
    do: Map.update(sd, :paid_copy_triggers, [id], &[id | &1])

  defp record_copy_payment(sd, _), do: sd

  # --- CR 601.2b / CR 702.33: Kicker Choice ---

  defp continue_cast_kicker(state, player_id, %{kicker_cost: nil} = cast_ctx, events) do
    resolved_specs = Enum.map(cast_ctx.target_specs, &TargetSpec.resolve_for_kicker(&1, false))
    continue_cast_buyback(state, player_id, %{cast_ctx | target_specs: resolved_specs}, events)
  end

  defp continue_cast_kicker(state, player_id, cast_ctx, events) do
    player = Map.fetch!(state.players, player_id)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: player_id,
      kind: :choose_kicker,
      message: "#{player.name}: Choose whether to pay kicker cost for #{cast_ctx.spell_name}.",
      allow_mana_abilities?: false,
      options: %{
        kicker_cost: cast_ctx.kicker_cost,
        spell_id: cast_ctx.spell_id,
        source_entity_id: cast_ctx.entity_id,
        spell_name: cast_ctx.spell_name
      },
      continuation: {__MODULE__, :handle_choose_kicker, cast_ctx}
    }

    {:awaiting_input, player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  @doc """
  Continuation callback for `:choose_kicker` prompts (CR 601.2b / CR 702.33).

  Accepts `false | 0` (unkicked), `true | 1` (kicked once), or `:cancel` (CR 734.1 rollback).
  """
  @spec handle_choose_kicker(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_choose_kicker(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        cast_ctx
      ) do
    cancel_cast(state, player_id, cast_ctx)
  end

  def handle_choose_kicker(%GameState{} = state, %Prompt{player_id: player_id}, answer, cast_ctx)
      when answer in [false, 0, true, 1] do
    kicked? = answer in [true, 1]
    resolved_specs = Enum.map(cast_ctx.target_specs, &TargetSpec.resolve_for_kicker(&1, kicked?))

    updated_ctx = %{cast_ctx | kicked?: kicked?, target_specs: resolved_specs}

    state =
      state
      |> Map.put(:pending_prompt, nil)
      |> update_stack_data(cast_ctx.spell_id, fn sd ->
        %{sd | kicked?: kicked?, target_specs: resolved_specs}
      end)

    continue_cast_buyback(state, player_id, updated_ctx, [])
  end

  def handle_choose_kicker(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_kicker_choice}
  end

  # --- CR 601.2b / CR 702.27: Buyback Choice ---

  defp continue_cast_buyback(state, player_id, %{buyback_cost: nil} = cast_ctx, events) do
    continue_cast_x(state, player_id, cast_ctx, events)
  end

  defp continue_cast_buyback(state, player_id, %{requested_extra: extra} = cast_ctx, events)
       when is_list(extra) do
    apply_buyback_choice(state, player_id, cast_ctx, :buyback in extra, events)
  end

  defp continue_cast_buyback(state, player_id, cast_ctx, events) do
    player = Map.fetch!(state.players, player_id)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: player_id,
      kind: :choose_buyback,
      message: "#{player.name}: Choose whether to pay buyback cost for #{cast_ctx.spell_name}.",
      allow_mana_abilities?: false,
      options: %{
        buyback_cost: cast_ctx.buyback_cost,
        spell_id: cast_ctx.spell_id,
        source_entity_id: cast_ctx.entity_id,
        spell_name: cast_ctx.spell_name
      },
      continuation: {__MODULE__, :handle_choose_buyback, cast_ctx}
    }

    {:awaiting_input, player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  @doc """
  Continuation callback for `:choose_buyback` prompts (CR 601.2b / CR 702.27a).
  """
  @spec handle_choose_buyback(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_choose_buyback(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        cast_ctx
      ) do
    cancel_cast(state, player_id, cast_ctx)
  end

  def handle_choose_buyback(%GameState{} = state, %Prompt{player_id: player_id}, answer, cast_ctx)
      when answer in [false, 0, true, 1] do
    apply_buyback_choice(
      %{state | pending_prompt: nil},
      player_id,
      cast_ctx,
      answer in [true, 1],
      []
    )
  end

  def handle_choose_buyback(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_buyback_choice}
  end

  defp apply_buyback_choice(state, player_id, cast_ctx, false, events) do
    continue_cast_x(state, player_id, %{cast_ctx | buyback_paid?: false}, events)
  end

  defp apply_buyback_choice(state, player_id, cast_ctx, true, events) do
    rules = Characteristics.rule_effects(state)
    raw_bb_mana = CastCost.first_mana(cast_ctx.buyback_cost) || %{}
    reduced_bb_mana = RuleEffects.apply_buyback_cost_reductions(rules, raw_bb_mana)
    bb_non_mana = CastCost.non_mana(cast_ctx.buyback_cost)

    updated_ctx = %{
      cast_ctx
      | buyback_paid?: true,
        buyback_mana: reduced_bb_mana,
        buyback_non_mana: bb_non_mana
    }

    state =
      update_stack_data(state, cast_ctx.spell_id, fn sd ->
        %{sd | buyback_paid?: true}
      end)

    continue_cast_x(state, player_id, updated_ctx, events)
  end

  # --- CR 601.2b / CR 107.3: Variable X Selection ---

  defp continue_cast_x(state, player_id, cast_ctx, events) do
    raw_add_mana = raw_additional_mana(cast_ctx)
    chosen_has_x? = ManaCost.has_x?(cast_ctx.base_cost) or ManaCost.has_x?(raw_add_mana)
    printed_has_x? = ManaCost.has_x?(cast_ctx.printed_mana_cost)

    cond do
      chosen_has_x? ->
        prompt_cast_choose_x(state, player_id, cast_ctx, nil, events)

      printed_has_x? ->
        # CR 107.3b: Casting a spell with {X} in its mana cost via an alternative
        # cost without {X} forces X to be 0.
        prompt_cast_choose_x(state, player_id, cast_ctx, 0, events)

      true ->
        continue_cast_hybrid(state, player_id, cast_ctx, events)
    end
  end

  defp prompt_cast_choose_x(state, player_id, cast_ctx, max_x, events) do
    player = Map.fetch!(state.players, player_id)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: player_id,
      kind: :choose_x,
      message: "#{player.name}: Choose value for X for #{cast_ctx.spell_name}.",
      allow_mana_abilities?: false,
      options: %{
        source_kind: :spell,
        spell_id: cast_ctx.spell_id,
        source_object_id: cast_ctx.spell_id,
        source_entity_id: cast_ctx.entity_id,
        source_name: cast_ctx.spell_name,
        min: 0,
        max: max_x
      },
      continuation: {__MODULE__, :handle_cast_choose_x, %{cast_ctx: cast_ctx, max: max_x}}
    }

    {:awaiting_input, player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  @doc """
  Continuation callback for spell `:choose_x` prompts (CR 601.2b / CR 107.3).
  """
  @spec handle_cast_choose_x(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_cast_choose_x(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{cast_ctx: cast_ctx}
      ) do
    cancel_cast(state, player_id, cast_ctx)
  end

  def handle_cast_choose_x(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        x_val,
        %{cast_ctx: cast_ctx, max: max_x}
      )
      when is_integer(x_val) and x_val >= 0 do
    cond do
      max_x == 0 and x_val > 0 ->
        {:error, :x_must_be_zero}

      is_integer(max_x) and x_val > max_x ->
        {:error, :invalid_x_value}

      true ->
        updated_ctx = %{cast_ctx | x_value: x_val}

        state =
          state
          |> Map.put(:pending_prompt, nil)
          |> update_stack_data(cast_ctx.spell_id, fn sd ->
            %{sd | x_value: x_val}
          end)

        continue_cast_hybrid(state, player_id, updated_ctx, [])
    end
  end

  def handle_cast_choose_x(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_x_value}
  end

  # --- CR 601.2b / CR 107.4e: Nonhybrid Equivalent Cost Selection ---

  defp continue_cast_hybrid(state, player_id, cast_ctx, events) do
    combined_pre_hybrid =
      cast_ctx.base_cost
      |> ManaCost.merge(raw_additional_mana(cast_ctx))
      |> ManaCost.substitute_x(cast_ctx.x_value || 0)

    if ManaCost.has_hybrid?(combined_pre_hybrid) do
      alternatives = ManaCost.expand_hybrid_costs(combined_pre_hybrid)
      player = Map.fetch!(state.players, player_id)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: player_id,
        kind: :choose_hybrid,
        message: "#{player.name}: Choose nonhybrid mana cost for #{cast_ctx.spell_name}.",
        allow_mana_abilities?: false,
        options: %{
          source_kind: :spell,
          spell_id: cast_ctx.spell_id,
          source_object_id: cast_ctx.spell_id,
          source_entity_id: cast_ctx.entity_id,
          source_name: cast_ctx.spell_name,
          base_cost: combined_pre_hybrid,
          alternatives: alternatives
        },
        continuation:
          {__MODULE__, :handle_cast_choose_hybrid,
           %{cast_ctx: cast_ctx, alternatives: alternatives}}
      }

      {:awaiting_input, player_id, prompt,
       %{state | priority_player_id: nil, pending_prompt: prompt}, events}
    else
      start_cast_targets(state, player_id, cast_ctx, events)
    end
  end

  @doc """
  Continuation callback for spell `:choose_hybrid` prompts (CR 601.2b / CR 107.4e).
  """
  @spec handle_cast_choose_hybrid(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_cast_choose_hybrid(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{cast_ctx: cast_ctx}
      ) do
    cancel_cast(state, player_id, cast_ctx)
  end

  def handle_cast_choose_hybrid(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        answer,
        %{cast_ctx: cast_ctx, alternatives: alternatives}
      )
      when is_map(answer) and not is_struct(answer) do
    with {:ok, norm} <- ManaCost.normalize(answer),
         true <- norm in alternatives do
      updated_ctx =
        cast_ctx
        |> Map.put(:base_cost, norm)
        |> Map.put(:hybrid_includes_additional?, true)

      state =
        state
        |> Map.put(:pending_prompt, nil)
        |> update_stack_data(cast_ctx.spell_id, fn sd ->
          Map.put(sd, :hybrid_choice, norm)
        end)

      start_cast_targets(state, player_id, updated_ctx, [])
    else
      _ -> {:error, :invalid_hybrid_choice}
    end
  end

  def handle_cast_choose_hybrid(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_hybrid_choice}
  end

  # --- CR 601.2c: Spell Target Selection ---

  defp start_cast_targets(state, player_id, cast_ctx, events) do
    target_ctx = %{
      controller_id: player_id,
      source_object_id: cast_ctx.spell_id,
      stack_object_id: cast_ctx.spell_id,
      chosen_targets: cast_ctx.chosen_targets,
      x_value: cast_ctx.x_value
    }

    # CR 702.33g / CR 601.2d: Slots resolved to {0, 0} (e.g. unkicked {:if_kicked, _, 0}
    # or optional divide: :x with X=0) are omitted as if the spell did not have those targets.
    active_specs =
      Enum.reject(cast_ctx.target_specs, fn spec ->
        Targeting.effective_count_bounds(spec, target_ctx) == {0, 0}
      end)

    {cast_ctx, state} =
      if length(active_specs) == length(cast_ctx.target_specs) do
        {cast_ctx, state}
      else
        updated_ctx = %{cast_ctx | target_specs: active_specs}

        updated_state =
          update_stack_data(state, cast_ctx.spell_id, fn sd ->
            %{sd | target_specs: active_specs}
          end)

        {updated_ctx, updated_state}
      end

    cond do
      active_specs == [] and Map.get(cast_ctx, :targets_provided?, false) ->
        {:error, :unexpected_targets}

      active_specs == [] ->
        continue_cast_targets(state, player_id, [], cast_ctx, events)

      Targeting.satisfiable?(state, active_specs, target_ctx) ->
        result = continue_cast_targets(state, player_id, active_specs, cast_ctx, events)
        check_target_payment(result, state, player_id, cast_ctx)

      true ->
        {:error, :no_legal_targets}
    end
  end

  # A target prompt must admit a selection. For missing resources, try the
  # real target branches through cost locking. Reaching a mana window is
  # enough here, since the player can still supply the cost (CR 601.2f–h).
  defp check_target_payment(result, state, pid, cast_ctx) do
    costs = CastCost.non_mana_costs(cast_ctx)

    if CostFeasibility.spell(state, pid, cast_ctx, costs) == :ok or
         LegalActions.can_reach?(result, pid, :payment),
       do: result,
       else: {:error, :unpayable_cost}
  end

  defp continue_cast_targets(state, player_id, [], cast_ctx, events) do
    # CR 601.2d: Divide damage/counters among chosen targets for any spec with `divide != nil`.
    divide_specs =
      Enum.filter(cast_ctx.target_specs, fn %TargetSpec{divide: d, id: slot_id} ->
        d != nil and Map.get(cast_ctx.chosen_targets, slot_id, []) != []
      end)

    continue_cast_divisions(state, player_id, divide_specs, cast_ctx, events)
  end

  defp continue_cast_targets(
         state,
         player_id,
         [%TargetSpec{} = spec | rest_specs],
         cast_ctx,
         events
       ) do
    target_ctx = %{
      controller_id: player_id,
      source_object_id: cast_ctx.spell_id,
      stack_object_id: cast_ctx.spell_id,
      chosen_targets: cast_ctx.chosen_targets,
      x_value: cast_ctx.x_value
    }

    chars_map = Characteristics.all(state)
    legal = Targeting.legal_targets(state, spec, target_ctx, chars_map)

    {min_targets, max_targets} =
      Targeting.prompt_count_bounds(state, spec, legal, target_ctx, rest_specs, chars_map)

    player = Map.fetch!(state.players, player_id)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: player_id,
      kind: :choose_targets,
      message: "#{player.name}: Choose target for #{cast_ctx.spell_name}.",
      allow_mana_abilities?: false,
      options: %{
        source_kind: :spell,
        spell_id: cast_ctx.spell_id,
        source_object_id: cast_ctx.spell_id,
        source_entity_id: cast_ctx.entity_id,
        source_name: cast_ctx.spell_name,
        slot_id: spec.id,
        spec: spec,
        min_targets: min_targets,
        max_targets: max_targets,
        slot_index: length(cast_ctx.target_specs) - length(rest_specs),
        total_slots: length(cast_ctx.target_specs),
        remaining_slot_bounds: remaining_slot_bounds(rest_specs),
        face_slots: Map.get(cast_ctx, :face_slots),
        legal_targets: legal
      },
      continuation:
        {__MODULE__, :handle_cast_choose_targets,
         %{
           cast_ctx: cast_ctx,
           spec: spec,
           remaining_specs: rest_specs
         }}
    }

    {:awaiting_input, player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  defp continue_cast_divisions(state, player_id, [], cast_ctx, events) do
    # CR 601.2c / CR 603.2c (PIE finding #13): Snapshot become-targeted triggers now,
    # before CR 601.2g–h payment, to be enqueued at CR 601.2i (or discarded on :cancel).
    distinct_refs =
      cast_ctx.chosen_targets
      |> Map.values()
      |> List.flatten()
      |> Enum.uniq()

    deferred_triggers =
      Triggers.collect_becomes_targeted(state, distinct_refs, cast_ctx.spell_id, player_id)

    lock_and_pay_cast_costs(
      state,
      player_id,
      %{cast_ctx | deferred_target_triggers: deferred_triggers},
      events
    )
  end

  defp continue_cast_divisions(
         state,
         player_id,
         [%TargetSpec{} = spec | rest_specs],
         cast_ctx,
         events
       ) do
    target_ctx = %{
      controller_id: player_id,
      source_object_id: cast_ctx.spell_id,
      stack_object_id: cast_ctx.spell_id,
      chosen_targets: cast_ctx.chosen_targets,
      x_value: cast_ctx.x_value
    }

    chosen_refs = Map.get(cast_ctx.chosen_targets, spec.id, [])
    total = Targeting.divide_total(spec, target_ctx)

    if chosen_refs == [] or not is_integer(total) or total <= 0 do
      continue_cast_divisions(state, player_id, rest_specs, cast_ctx, events)
    else
      player = Map.fetch!(state.players, player_id)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: player_id,
        kind: :divide_among_targets,
        message: "#{player.name}: Divide #{total} among targets for #{cast_ctx.spell_name}.",
        allow_mana_abilities?: false,
        options: %{
          source_kind: :spell,
          spell_id: cast_ctx.spell_id,
          source_object_id: cast_ctx.spell_id,
          source_entity_id: cast_ctx.entity_id,
          source_name: cast_ctx.spell_name,
          slot_id: spec.id,
          total: total,
          targets: chosen_refs
        },
        continuation:
          {__MODULE__, :handle_cast_divide_among_targets,
           %{
             cast_ctx: cast_ctx,
             spec: spec,
             total: total,
             targets: chosen_refs,
             remaining_specs: rest_specs
           }}
      }

      {:awaiting_input, player_id, prompt,
       %{state | priority_player_id: nil, pending_prompt: prompt}, events}
    end
  end

  @doc """
  Continuation callback for spell `:divide_among_targets` prompts (CR 601.2d / CR 734.1).
  """
  @spec handle_cast_divide_among_targets(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_cast_divide_among_targets(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{cast_ctx: cast_ctx}
      ) do
    cancel_cast(state, player_id, cast_ctx)
  end

  def handle_cast_divide_among_targets(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        answer,
        %{
          cast_ctx: cast_ctx,
          spec: spec,
          total: total,
          targets: chosen_refs,
          remaining_specs: rest_specs
        }
      ) do
    with {:ok, validated} <- Targeting.validate_division(chosen_refs, total, answer) do
      divisions = Map.put(cast_ctx.divisions, spec.id, validated)
      updated_ctx = %{cast_ctx | divisions: divisions}

      state =
        state
        |> Map.put(:pending_prompt, nil)
        |> update_stack_data(cast_ctx.spell_id, fn sd ->
          Map.put(sd, :divisions, divisions)
        end)

      continue_cast_divisions(state, player_id, rest_specs, updated_ctx, [])
    end
  end

  @doc """
  Continuation callback for spell `:choose_targets` prompts (CR 601.2c / CR 734.1).
  """
  @spec handle_cast_choose_targets(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_cast_choose_targets(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{cast_ctx: cast_ctx}
      ) do
    cancel_cast(state, player_id, cast_ctx)
  end

  def handle_cast_choose_targets(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        answer,
        %{cast_ctx: cast_ctx, spec: spec, remaining_specs: rest_specs}
      ) do
    target_ctx = %{
      controller_id: player_id,
      source_object_id: cast_ctx.spell_id,
      stack_object_id: cast_ctx.spell_id,
      chosen_targets: cast_ctx.chosen_targets,
      x_value: cast_ctx.x_value
    }

    with {:ok, chosen_refs} <- Targeting.validate_slot_selection(state, spec, answer, target_ctx),
         chosen_targets = Map.put(cast_ctx.chosen_targets, spec.id, chosen_refs),
         # CR 601.2c: Reject choices that leave a remaining cross-slot target unsatisfiable.
         :ok <-
           ensure_remaining_targets_satisfiable(state, rest_specs, target_ctx, chosen_targets) do
      updated_ctx = %{cast_ctx | chosen_targets: chosen_targets}

      state =
        state
        |> Map.put(:pending_prompt, nil)
        |> update_stack_data(cast_ctx.spell_id, fn sd ->
          %{sd | targets: chosen_targets}
        end)

      continue_cast_targets(state, player_id, rest_specs, updated_ctx, [])
    end
  end

  defp ensure_remaining_targets_satisfiable(_state, [], _target_ctx, _chosen_targets), do: :ok

  defp ensure_remaining_targets_satisfiable(state, rest_specs, target_ctx, chosen_targets) do
    if Targeting.satisfiable?(
         state,
         rest_specs,
         Map.put(target_ctx, :chosen_targets, chosen_targets)
       ) do
      :ok
    else
      {:error, :no_legal_targets}
    end
  end

  # --- CR 601.2f–h: Lock Total Cost & Pay Mana + Non-Mana Costs ---

  defp lock_and_pay_cast_costs(state, player_id, cast_ctx, events) do
    {updated_ctx, snapshot} = CastCost.lock(state, player_id, cast_ctx)
    total_mana = updated_ctx.total_cost
    spell_chars = updated_ctx.spend_context.chars

    state =
      update_stack_data(state, cast_ctx.spell_id, fn sd ->
        %{sd | total_cost: total_mana}
      end)

    if ManaCost.zero?(total_mana) do
      with :ok <-
             SpellPayment.validate_zero_cost(
               spell_chars,
               Map.get(updated_ctx, :requested_helpers, [])
             ),
           :ok <-
             CostFeasibility.spell(
               state,
               player_id,
               updated_ctx,
               updated_ctx.non_mana_costs,
               snapshot.chars
             ) do
        continue_cast_non_mana_costs(
          state,
          player_id,
          updated_ctx.non_mana_costs,
          updated_ctx,
          events
        )
      end
    else
      CastCost.prompt(
        state,
        player_id,
        updated_ctx,
        Map.get(cast_ctx, :mana_of_any_type?, false),
        {__MODULE__, :handle_pay_mana},
        events,
        snapshot.chars
      )
    end
  end

  @doc """
  Continuation callback for spell `:pay_mana` (CR 601.2g–h / CR 734.1).

  `:cancel` uniformly executes CR 734.1 rollback (D16).
  """
  @spec handle_pay_mana(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_pay_mana(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{cast_ctx: cast_ctx} = ctx
      ) do
    cancel_cast(state, player_id, cast_ctx,
      non_reversible?: Map.get(ctx, :non_reversible?, false),
      mana_abilities_activated: Map.get(ctx, :mana_abilities_activated, [])
    )
  end

  def handle_pay_mana(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        answer,
        %{cost: _cost}
      )
      when answer in [:auto_pay, {:auto_pay, :auto}, {:auto_pay, :lands_only}] do
    execute_auto_pay_mana(state, player_id, answer)
  end

  def handle_pay_mana(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        %{pay: _} = answer,
        %{cost: _} = ctx
      ) do
    player = Map.fetch!(state.players, player_id)

    any_type? =
      live_spell_mana_of_any_type?(
        state,
        player_id,
        Map.get(ctx, :spell_id),
        Map.get(ctx, :plan_mana_of_any_type?, false)
      )

    mana_opts = [
      any_type?: any_type?,
      spend_context:
        spell_spend_context(
          state,
          player_id,
          Map.get(ctx, :spell_id),
          Map.get(ctx, :spend_context)
        )
    ]

    with {:ok, payment} <-
           SpellPayment.validate(state, player_id, player.mana_pool, ctx, answer, mana_opts) do
      state =
        case payment.convoked_by do
          [] -> state
          ids -> update_stack_data(state, ctx.spell_id, &Map.put(&1, :convoked_by, ids))
        end

      after_spell_mana_selected(
        state,
        player_id,
        payment.allocation,
        payment.tags,
        payment.units,
        payment.context
      )
    end
  end

  def handle_pay_mana(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_mana_payment_response}
  end

  defp execute_auto_pay_mana(state, player_id, answer) do
    policy = if answer == {:auto_pay, :lands_only}, do: :lands_only, else: :auto

    PaymentPlanner.auto_pay(state, player_id, sources: policy)
  end

  # CR 601.2h: Static "spend mana as though it were mana of any type" effects are checked
  # against live board state at payment time, not locked prior to CR 601.2g mana abilities.
  @doc false
  @spec live_spell_mana_of_any_type?(
          GameState.t(),
          Player.id(),
          GameObject.object_id() | nil,
          boolean(),
          Layers.snapshot() | nil
        ) :: boolean()
  defdelegate live_spell_mana_of_any_type?(
                state,
                player_id,
                spell_id,
                plan_any_type?,
                snapshot \\ nil
              ),
              to: PaymentConstraints

  defp after_spell_mana_selected(state, player_id, allocation, prefer_tags, prefer_units, ctx) do
    cast_ctx = %{
      ctx.cast_ctx
      | mana_payment: {allocation, prefer_tags, prefer_units},
        mana_abilities_activated: Map.get(ctx, :mana_abilities_activated, []),
        non_reversible?: Map.get(ctx, :non_reversible?, false)
    }

    with :ok <-
           CostFeasibility.spell(state, player_id, cast_ctx, cast_ctx.non_mana_costs) do
      continue_cast_non_mana_costs(
        %{state | pending_prompt: nil},
        player_id,
        cast_ctx.non_mana_costs,
        cast_ctx,
        []
      )
    end
  end

  # --- CR 601.2h: Spell Non-Mana Costs (Sacrifice / Discard) ---

  defp spell_prompt_kind(:return_to_hand), do: :return
  defp spell_prompt_kind(:tap_objects), do: :tap
  defp spell_prompt_kind(kind), do: kind

  defp continue_cast_non_mana_costs(state, player_id, [], cast_ctx, events) do
    commit_cast_costs(state, player_id, cast_ctx, events)
  end

  defp continue_cast_non_mana_costs(
         state,
         player_id,
         [{:pay_life, amount} | rest],
         cast_ctx,
         events
       )
       when is_integer(amount) and amount > 0 do
    player = Map.fetch!(state.players, player_id)
    already_paid = CostFeasibility.paid_life(cast_ctx.selected_cost_events, player_id)

    if player.life - already_paid < amount do
      {:error, :unpayable_cost}
    else
      life_ev = %Events.LifeChange{
        player_id: player_id,
        delta: -amount,
        new_life: player.life - already_paid - amount,
        reason: :cost
      }

      updated_ctx = %{
        cast_ctx
        | selected_cost_events: cast_ctx.selected_cost_events ++ [life_ev]
      }

      continue_cast_non_mana_costs(state, player_id, rest, updated_ctx, events)
    end
  end

  defp continue_cast_non_mana_costs(
         state,
         player_id,
         [{:add_counters_other, pred, counter_kind, count} | rest],
         cast_ctx,
         events
       )
       when is_binary(counter_kind) and is_integer(count) and count > 0 do
    candidates = CostCandidates.spell(state, player_id, :add_counters_other, pred, cast_ctx)

    if length(candidates) < count do
      {:error, :unpayable_cost}
    else
      player = Map.fetch!(state.players, player_id)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: player_id,
        kind: :pay_cost_objects,
        message:
          "#{player.name}: Choose #{count} object(s) to put a #{counter_kind} counter on for #{cast_ctx.spell_name}.",
        allow_mana_abilities?: false,
        options: %{
          source_kind: :spell,
          spell_id: cast_ctx.spell_id,
          source_entity_id: cast_ctx.entity_id,
          spell_name: cast_ctx.spell_name,
          cost_kind: :add_counters_other,
          counter_kind: counter_kind,
          filter: pred,
          count: count,
          min: count,
          max: count,
          candidates: candidates
        },
        continuation:
          {__MODULE__, :handle_pay_cost_objects,
           %{
             cast_ctx: cast_ctx,
             cost_kind: :add_counters_other,
             counter_kind: counter_kind,
             count: count,
             candidates: candidates,
             remaining_non_mana: rest
           }}
      }

      {:awaiting_input, player_id, prompt,
       %{state | priority_player_id: nil, pending_prompt: prompt}, events}
    end
  end

  defp continue_cast_non_mana_costs(
         state,
         player_id,
         [{cost_kind, pred, count} | rest],
         cast_ctx,
         events
       )
       when cost_kind in [
              :tap_objects,
              :sacrifice,
              :discard,
              :return_to_hand,
              :exile_from_graveyard,
              :exile_permanent,
              :reveal_from_hand
            ] and is_integer(count) and count >= 0 do
    if count == 0 do
      continue_cast_non_mana_costs(state, player_id, rest, cast_ctx, events)
    else
      # CR 601.2h / PIE #12: Re-evaluate candidates against live post-601.2g state.
      prompt_cost_kind = spell_prompt_kind(cost_kind)

      candidates = CostCandidates.spell(state, player_id, prompt_cost_kind, pred, cast_ctx)

      candidates =
        if cost_kind == :sacrifice and count == 1 and rest != [] do
          CostFeasibility.viable_sacrifices(state, player_id, cast_ctx, candidates, rest)
        else
          candidates
        end

      if length(candidates) < count do
        {:error, :unpayable_cost}
      else
        player = Map.fetch!(state.players, player_id)
        {prompt_id, state} = GameState.allocate_prompt_id(state)

        cost_action = ObjectCostPrompt.verb(prompt_cost_kind)

        prompt = %Prompt{
          id: prompt_id,
          player_id: player_id,
          kind: :pay_cost_objects,
          message:
            "#{player.name}: Choose #{count} object(s) to #{cost_action} for #{cast_ctx.spell_name}.",
          allow_mana_abilities?: false,
          options: %{
            source_kind: :spell,
            spell_id: cast_ctx.spell_id,
            source_entity_id: cast_ctx.entity_id,
            spell_name: cast_ctx.spell_name,
            cost_kind: prompt_cost_kind,
            filter: pred,
            count: count,
            min: count,
            max: count,
            candidates: candidates
          },
          continuation:
            {__MODULE__, :handle_pay_cost_objects,
             %{
               cast_ctx: cast_ctx,
               cost_kind: prompt_cost_kind,
               filtered_cost?:
                 prompt_cost_kind == :discard and CostEvents.filtered_discard?(pred),
               count: count,
               candidates: candidates,
               remaining_non_mana: rest
             }}
        }

        {:awaiting_input, player_id, prompt,
         %{state | priority_player_id: nil, pending_prompt: prompt}, events}
      end
    end
  end

  defp continue_cast_non_mana_costs(
         state,
         player_id,
         [{:discard_random, pred, count} | rest],
         cast_ctx,
         events
       )
       when is_integer(count) and count >= 0 do
    if count == 0 do
      continue_cast_non_mana_costs(state, player_id, rest, cast_ctx, events)
    else
      candidates = CostCandidates.spell(state, player_id, :discard, pred, cast_ctx)

      if length(candidates) < count do
        {:error, :unpayable_cost}
      else
        {picked, next_state} = GameState.pick_random(state, candidates, count)
        filtered? = CostEvents.filtered_discard?(pred)
        new_events = CostEvents.discards(picked, player_id, filtered?)

        updated_ctx = %{
          cast_ctx
          | selected_cost_events: cast_ctx.selected_cost_events ++ new_events,
            selected_cost_oids:
              Enum.reduce(picked, cast_ctx.selected_cost_oids, &MapSet.put(&2, &1)),
            non_reversible?: true
        }

        continue_cast_non_mana_costs(next_state, player_id, rest, updated_ctx, events)
      end
    end
  end

  defp continue_cast_non_mana_costs(
         state,
         player_id,
         [{:remove_counters_among, pred, counter_kind, count} | rest],
         cast_ctx,
         events
       )
       when (counter_kind == :any or is_binary(counter_kind)) and is_integer(count) and count > 0 do
    # CR 601.2h: Re-evaluate available counters against live post-601.2g state.
    candidates = CounterRemoval.candidates(state, player_id, pred, counter_kind, cast_ctx)
    total_avail = Enum.reduce(candidates, 0, fn c, acc -> acc + c.available end)

    if total_avail < count do
      {:error, :unpayable_cost}
    else
      player = Map.fetch!(state.players, player_id)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      kind_label = if counter_kind == :any, do: "", else: "#{counter_kind} "

      prompt = %Prompt{
        id: prompt_id,
        player_id: player_id,
        kind: :remove_counters,
        message:
          "#{player.name}: Remove #{count} #{kind_label}counter(s) for #{cast_ctx.spell_name}.",
        allow_mana_abilities?: false,
        options: %{
          source_kind: :spell,
          spell_id: cast_ctx.spell_id,
          source_entity_id: cast_ctx.entity_id,
          spell_name: cast_ctx.spell_name,
          counter_kind: counter_kind,
          total: count,
          candidates: candidates
        },
        continuation:
          {__MODULE__, :handle_pay_remove_counters,
           %{
             cast_ctx: cast_ctx,
             counter_kind: counter_kind,
             total: count,
             candidates: candidates,
             remaining_non_mana: rest
           }}
      }

      {:awaiting_input, player_id, prompt,
       %{state | priority_player_id: nil, pending_prompt: prompt}, events}
    end
  end

  defp continue_cast_non_mana_costs(_state, _player_id, [other | _], _cast_ctx, _events) do
    {:error, {:unsupported_cost_element, other}}
  end

  @doc """
  Continuation callback for `:remove_counters` prompts (CR 601.2h / CR 734.1).

  Accepts `%{object_id => %{counter_kind => amount}}` (or `%{object_id => amount}`
  when a specific counter kind is required or the object carries only one kind).
  """
  @spec handle_pay_remove_counters(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_pay_remove_counters(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{cast_ctx: cast_ctx}
      ) do
    cancel_cast(state, player_id, cast_ctx)
  end

  def handle_pay_remove_counters(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        allocation,
        %{
          cast_ctx: cast_ctx,
          counter_kind: counter_kind,
          total: total,
          candidates: candidates,
          remaining_non_mana: rest
        }
      )
      when is_map(allocation) and not is_struct(allocation) do
    case CounterRemoval.validate(allocation, candidates, counter_kind) do
      {:ok, ^total, triples} ->
        new_events =
          triples
          |> Enum.sort_by(fn {oid, k, _a} -> {oid, k} end)
          |> Enum.map(fn {oid, k, amt} ->
            %Events.RemoveCounter{object_id: oid, kind: k, amount: amt}
          end)

        updated_ctx = %{
          cast_ctx
          | selected_cost_events: cast_ctx.selected_cost_events ++ new_events
        }

        case CostFeasibility.spell(state, player_id, updated_ctx, rest) do
          :ok ->
            continue_cast_non_mana_costs(
              %{state | pending_prompt: nil},
              player_id,
              rest,
              updated_ctx,
              []
            )

          {:error, _} ->
            {:error, :invalid_counter_removal}
        end

      _ ->
        {:error, :invalid_counter_removal}
    end
  end

  def handle_pay_remove_counters(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_counter_removal}
  end

  @doc """
  Continuation callback for `:pay_cost_objects` prompts (CR 601.2h / CR 118.10).
  """
  @spec handle_pay_cost_objects(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_pay_cost_objects(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{cast_ctx: cast_ctx}
      ) do
    cancel_cast(state, player_id, cast_ctx)
  end

  def handle_pay_cost_objects(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        oids,
        %{
          cast_ctx: cast_ctx,
          cost_kind: cost_kind,
          count: count,
          candidates: candidates,
          remaining_non_mana: rest
        } = meta
      )
      when is_list(oids) do
    # CR 118.10: Each cost object must be distinct and match the cost predicate.
    if Prompt.valid_selection?(oids, candidates, count, count) do
      updated_ctx = apply_selected_cost_objects(state, player_id, cast_ctx, cost_kind, oids, meta)

      case CostFeasibility.spell(state, player_id, updated_ctx, rest) do
        :ok ->
          continue_cast_non_mana_costs(
            %{state | pending_prompt: nil},
            player_id,
            rest,
            updated_ctx,
            []
          )

        {:error, _} ->
          {:error, :invalid_cost_objects}
      end
    else
      {:error, :invalid_cost_objects}
    end
  end

  def handle_pay_cost_objects(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_cost_objects}
  end

  defp apply_selected_cost_objects(state, player_id, cast_ctx, cost_kind, oids, meta) do
    new_events = CostEvents.selected(state, player_id, cost_kind, oids, meta)

    updated_selected_oids =
      if cost_kind in [:add_counters_other, :tap] do
        cast_ctx.selected_cost_oids
      else
        Enum.reduce(oids, cast_ctx.selected_cost_oids, &MapSet.put(&2, &1))
      end

    updated_ctx = %{
      cast_ctx
      | selected_cost_events: cast_ctx.selected_cost_events ++ new_events,
        selected_cost_oids: updated_selected_oids
    }

    if cost_kind == :tap do
      update_selected_cost_oids(updated_ctx, :tap, oids)
    else
      maybe_record_revealed_cost_objects(updated_ctx, cost_kind, oids)
    end
  end

  # CR 734.1: Revealing a card from hand is reversible (only cards revealed from a library
  # are non-reversible), so do not mark `:non_reversible?`.
  defp maybe_record_revealed_cost_objects(ctx, :reveal_from_hand, oids) do
    prev = Map.get(ctx, :revealed_cost_object_ids, [])
    Map.put(ctx, :revealed_cost_object_ids, prev ++ oids)
  end

  defp maybe_record_revealed_cost_objects(ctx, _cost_kind, _oids), do: ctx

  defp commit_cast_costs(state, player_id, cast_ctx, prior_events) do
    # CR 608.2h: Record sacrificed cost objects on stack_data (kept as LKI GC roots)
    # so resolving spell effects can read pre-sacrifice last known information.
    sac_cost_oids =
      for %Events.MoveZone{object_id: oid, reason: :sacrifice} <- cast_ctx.selected_cost_events,
          do: oid

    rev_cost_oids = Map.get(cast_ctx, :revealed_cost_object_ids, [])

    state =
      state
      |> Map.put(:pending_prompt, nil)
      |> record_sacrificed_cost_objects(cast_ctx.spell_id, sac_cost_oids)
      |> record_revealed_cost_objects(cast_ctx.spell_id, rev_cost_oids)

    mana_events =
      case cast_ctx.mana_payment do
        {alloc, prefer_tags, prefer_units} when is_map(alloc) and map_size(alloc) > 0 ->
          # CR 601.2h: Refresh spend_context characteristics right before spending mana so
          # any layer/characteristic changes during 601.2g mana abilities are reflected.
          fresh_spend_ctx =
            spell_spend_context(
              state,
              player_id,
              cast_ctx.spell_id,
              Map.get(cast_ctx, :spend_context)
            )

          [
            %Events.SpendMana{
              player_id: player_id,
              allocation: alloc,
              spent_on: cast_ctx.spell_id,
              prefer_tags: prefer_tags,
              prefer_units: prefer_units,
              spend_context: fresh_spend_ctx
            }
          ]

        _ ->
          []
      end

    state = maybe_register_suspend_haste(state, cast_ctx)

    cast_ev = %Events.CastSpell{
      player_id: player_id,
      object_id: cast_ctx.spell_id,
      entity_id: cast_ctx.entity_id,
      permission_use: Map.get(cast_ctx, :permission_use)
    }

    all_events = mana_events ++ CostEvents.order(cast_ctx.selected_cost_events) ++ [cast_ev]

    # CR 616.1 / CR 701.9c: Sacrificed or discarded cost objects may face replacement choices;
    # a filtered discard redirected into a hidden zone without reveal triggers CR 734.1 rollback.
    EventPipeline.apply_all_and_continue(
      state,
      all_events,
      {__MODULE__, :after_cast_costs,
       %{
         player_id: player_id,
         deferred_target_triggers: cast_ctx.deferred_target_triggers,
         on_complete: cast_ctx.on_complete,
         prior_frozen_tops: cast_ctx.pre_action_state.frozen_library_tops
       }},
      prior_events,
      on_illegal_filtered_discard:
        {__MODULE__, :rollback_illegal_cast_discard, %{player_id: player_id, cast_ctx: cast_ctx}}
    )
  end

  @doc false
  def rollback_illegal_cast_discard(state, %{player_id: player_id, cast_ctx: cast_ctx}) do
    cancel_cast(state, player_id, cast_ctx)
  end

  @doc false
  def after_cast_costs(
        %GameState{} = state,
        %{
          player_id: player_id,
          deferred_target_triggers: deferred,
          on_complete: on_complete
        } = ctx,
        events
      ) do
    # CR 401.5 / CR 601.2i: Unfreeze top-of-library reveals once the spell becomes cast.
    state = %{state | frozen_library_tops: Map.get(ctx, :prior_frozen_tops, %{})}
    {state, deferred_evs} = Triggers.enqueue_deferred(state, deferred)
    all_events = events ++ deferred_evs

    case on_complete do
      {mod, fun, cb_ctx} ->
        # CR 608.2g: Resolution-time cast returns directly to the resolving effect
        # without running SBAs or granting priority.
        apply(mod, fun, [state, cb_ctx, all_events])

      nil ->
        Turn.grant_priority_with_sba(state, player_id, all_events)
    end
  end

  defp cancel_cast(state, player_id, cast_ctx, opts \\ []) do
    cancel_ctx = %{
      keep_mana: Map.get(cast_ctx, :keep_mana, []),
      non_reversible?:
        Keyword.get(opts, :non_reversible?, Map.get(cast_ctx, :non_reversible?, false)),
      mana_abilities_activated:
        Keyword.get(
          opts,
          :mana_abilities_activated,
          Map.get(cast_ctx, :mana_abilities_activated, [])
        )
    }

    pre_state = cast_ctx.pre_action_state
    eid = cast_ctx.entity_id

    case reverse_mana_activations(state, pre_state, cancel_ctx) do
      {:full_rollback, rolled_back, reversed_public, _kept} ->
        cancel_ev = build_cancel_event(player_id, eid, reversed_public)
        PaymentResume.full_rollback(rolled_back, cancel_ev)

      {:partial_rollback, restored_state, reversed_public, _kept} ->
        cancel_ev = build_cancel_event(player_id, eid, reversed_public)

        # CR 734.1: Undo spell move directly to its origin zone without replacements or triggers,
        # restoring the exact pre-cast object under its original object_id and zone position.
        restored_state =
          restored_state
          |> UndoDiff.restore_spell(
            pre_state,
            cast_ctx.spell_id,
            Map.get(cast_ctx, :origin_object_id)
          )
          |> restore_claimed_next_spell_effects(pre_state, cast_ctx.spell_id)

        finish_partial_cast_cancel(restored_state, pre_state, player_id, cancel_ev)
    end
  end

  defp restore_claimed_next_spell_effects(restored_state, pre_state, spell_id) do
    unclaimed_pre =
      for eff <- pre_state.continuous_effects,
          not is_nil(eff.unclaimed_next_spell_filter),
          into: %{} do
        {eff.id, eff}
      end

    if map_size(unclaimed_pre) == 0 do
      restored_state
    else
      target_set = MapSet.new([spell_id])

      updated =
        Enum.map(
          restored_state.continuous_effects,
          &maybe_unclaim_next_spell_effect(&1, unclaimed_pre, target_set)
        )

      %{restored_state | continuous_effects: updated}
    end
  end

  defp maybe_unclaim_next_spell_effect(eff, unclaimed_pre, target_set) do
    case Map.get(unclaimed_pre, eff.id) do
      %{unclaimed_next_spell_filter: f, affected_object_ids: a}
      when is_nil(eff.unclaimed_next_spell_filter) ->
        if eff.affected_object_ids == target_set do
          %{eff | unclaimed_next_spell_filter: f, affected_object_ids: a}
        else
          eff
        end

      _ ->
        eff
    end
  end

  defp finish_partial_cast_cancel(restored_state, pre_state, player_id, cancel_ev) do
    case pre_state.pending_prompt do
      %Prompt{} = outer ->
        PaymentResume.resume_after_action(restored_state, outer, pre_state, [cancel_ev])

      nil ->
        # CR 117.5 / CR 117.3c / CR 734.1: Run SBAs, flush triggers, and clear passed_priority.
        next_state = %{restored_state | pending_prompt: nil, priority_player_id: nil}
        Turn.grant_priority_with_sba(next_state, player_id, [cancel_ev])
    end
  end

  defp build_cancel_event(player_id, entity_id, reversed_mana_abilities) do
    %Events.ActionCancelled{
      player_id: player_id,
      reason: :cancelled,
      entity_id: entity_id,
      reversed_mana_abilities: reversed_mana_abilities
    }
  end

  @doc false
  @spec spell_spend_context(
          GameState.t(),
          Player.id(),
          GameObject.object_id() | nil,
          map() | nil,
          Layers.snapshot() | nil
        ) :: map() | nil
  defdelegate spell_spend_context(state, player_id, spell_id, fallback \\ nil, snapshot \\ nil),
    to: PaymentConstraints

  @doc false
  @spec raw_additional_mana(map()) :: ManaCost.normalized()
  defdelegate raw_additional_mana(cast_ctx), to: CastCost

  defp record_revealed_cost_objects(state, _stack_oid, []), do: state

  defp record_revealed_cost_objects(state, stack_oid, rev_cost_oids) do
    update_stack_data(state, stack_oid, &Map.put(&1, :revealed_cost_object_ids, rev_cost_oids))
  end

  defp additional_cost_option_id(cost_elems) when is_list(cost_elems) do
    Enum.find_value(cost_elems, :option, &cost_element_option_id/1)
  end

  defp cost_element_option_id({:sacrifice, _, _}), do: :sacrifice
  defp cost_element_option_id({:discard, _, _}), do: :discard
  defp cost_element_option_id({:discard_random, _, _}), do: :discard
  defp cost_element_option_id({:pay_life, _}), do: :pay_life
  defp cost_element_option_id({:exile_from_graveyard, _, _}), do: :exile
  defp cost_element_option_id({:exile_permanent, _, _}), do: :exile
  defp cost_element_option_id({:reveal_from_hand, _, _}), do: :reveal
  defp cost_element_option_id({:return_to_hand, _, _}), do: :return
  defp cost_element_option_id({:add_counters_other, _, _, _}), do: :put_counter
  defp cost_element_option_id({:mana, _}), do: :pay
  defp cost_element_option_id(_), do: nil

  # --- CR 602 & CR 605: Activating Abilities ---

  @doc """
  Activates an ability on `object_id` identified by `ability_id`.

  Routes CR 605.1a mana abilities through the non-stack mana-ability path and
  non-mana activated abilities (CR 602.2) onto `:stack`.
  """
  @spec activate_ability(GameState.t(), term(), GameObject.object_id(), term()) :: term()
  def activate_ability(%GameState{} = state, player_id, object_id, ability_id) do
    with {:ok, obj} <- GameState.fetch_object(state, object_id),
         {:ok, chars} <- Characteristics.get(state, object_id),
         {:ok, ability} <- find_activated_ability(chars, ability_id) do
      if Characteristics.mana_ability?(ability) do
        activate_mana_ability(state, player_id, object_id, ability_id)
      else
        activate_non_mana_ability(state, player_id, obj, chars, ability)
      end
    end
  end

  defp activate_non_mana_ability(
         %GameState{pending_prompt: %Prompt{}},
         _player_id,
         _obj,
         _chars,
         _ability
       ) do
    {:error, :prompt_pending}
  end

  defp activate_non_mana_ability(
         %GameState{status: status},
         _player_id,
         _obj,
         _chars,
         _ability
       )
       when status != :in_progress do
    {:error, :game_not_in_progress}
  end

  defp activate_non_mana_ability(
         %GameState{priority_player_id: pid},
         player_id,
         _obj,
         _chars,
         _ability
       )
       when pid != player_id do
    {:error, :not_priority_player}
  end

  defp activate_non_mana_ability(state, player_id, obj, chars, ability) do
    target_specs = Map.get(ability, :targets, [])

    with :ok <- ensure_no_split_second(state),
         :ok <- ensure_ability_in_zone(obj, ability),
         :ok <- ensure_controller(chars, player_id),
         :ok <- ensure_not_blocked_by_name(state, chars),
         :ok <- ensure_not_unpayable_cost(ability.cost),
         {:ok, mana_cost} <- resolve_ability_mana_cost(ability.cost, chars),
         has_mana_cost? = not is_nil(mana_cost) and not ManaCost.zero?(mana_cost),
         :ok <- ensure_can_cycle(state, player_id, ability),
         :ok <- ensure_can_activate_ninjutsu(state, player_id, obj, ability),
         :ok <- check_activation_timing(state, player_id, ability),
         :ok <- check_activation_condition(state, player_id, obj, ability),
         :ok <- check_loyalty_limit(state, obj, ability),
         :ok <- check_max_per_turn(state, obj, ability),
         :ok <- check_activation_tap_legality(obj, chars, ability.cost),
         :ok <-
           if(has_mana_cost?,
             do: :ok,
             else: ActivationCost.validate(state, player_id, obj, chars, ability)
           ) do
      pre_action_state = state
      state = freeze_library_tops(state)

      # CR 602.2a: Place the activated ability on the stack via EventPipeline.
      {stack_oid, state, put_events} = put_ability_on_stack(state, player_id, obj, chars, ability)
      reveal_non_rev? = non_reversible_events?(put_events)

      act_ctx = %{
        pre_action_state: pre_action_state,
        source_oid: obj.object_id,
        source_entity_id: obj.entity_id,
        source_name: chars.name,
        ability: ability,
        stack_oid: stack_oid,
        mana_cost: mana_cost,
        x_value: nil,
        chosen_targets: %{},
        divisions: %{},
        deferred_target_triggers: [],
        non_reversible?: reveal_non_rev?
      }

      modes = Map.get(ability, :modes, [])

      if modes != [] do
        start_activate_choose_modes(state, player_id, act_ctx, ability, modes, put_events)
      else
        continue_activate_after_modes(state, player_id, act_ctx, target_specs, put_events)
      end
    end
  end

  defp start_activate_choose_modes(state, player_id, act_ctx, ability, modes, put_events) do
    mode_count = Map.get(ability, :mode_count, 1)
    allow_repeat? = Map.get(ability, :allow_repeat_modes?, false)

    target_ctx = %{
      controller_id: player_id,
      source_object_id: act_ctx.source_oid,
      stack_object_id: act_ctx.stack_oid
    }

    chars_map = Characteristics.all(state)

    legal_modes =
      Enum.filter(modes, fn %ModeSpec{targets: specs} ->
        mode_targets_satisfiable?(state, specs, target_ctx, chars_map)
      end)

    {min_m, max_m} = ModeSpec.count_bounds(mode_count, modes, allow_repeat?)
    enough_legal? = legal_modes != [] and (allow_repeat? or length(legal_modes) >= min_m)

    if enough_legal? do
      mode_info = %{
        modes: modes,
        legal_modes: legal_modes,
        min: min_m,
        max: max_m,
        allow_repeat?: allow_repeat?
      }

      prompt_activate_choose_modes(state, player_id, act_ctx, mode_info, put_events)
    else
      {:error, :no_legal_modes}
    end
  end

  defp prompt_activate_choose_modes(state, player_id, act_ctx, mode_info, events) do
    player = Map.fetch!(state.players, player_id)
    {prompt_id, state} = GameState.allocate_prompt_id(state)
    legal_mode_ids = Enum.map(mode_info.legal_modes, & &1.id)

    prompt = %Prompt{
      id: prompt_id,
      player_id: player_id,
      kind: :choose_modes,
      message: "#{player.name}: Choose mode(s) for #{act_ctx.source_name}'s ability.",
      allow_mana_abilities?: false,
      options: %{
        source_kind: :activated_ability,
        ability_stack_id: act_ctx.stack_oid,
        source_object_id: act_ctx.source_oid,
        source_entity_id: act_ctx.source_entity_id,
        source_name: act_ctx.source_name,
        line: Map.get(act_ctx.ability, :line, 1),
        modes: mode_info.modes,
        legal_modes: legal_mode_ids,
        min: mode_info.min,
        max: mode_info.max,
        allow_repeat?: mode_info.allow_repeat?
      },
      continuation:
        {__MODULE__, :handle_activate_choose_modes,
         %{act_ctx: act_ctx, legal_mode_ids: legal_mode_ids}}
    }

    {:awaiting_input, player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  @doc false
  def handle_activate_choose_modes(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{act_ctx: act_ctx}
      ) do
    cancel_ability_activation(state, player_id, act_ctx)
  end

  def handle_activate_choose_modes(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        answer,
        %{act_ctx: act_ctx, legal_mode_ids: legal_mode_ids}
      ) do
    ability = act_ctx.ability
    modes = Map.get(ability, :modes, [])
    mode_count = Map.get(ability, :mode_count, 1)
    allow_repeat? = Map.get(ability, :allow_repeat_modes?, false)

    with {:ok, chosen_mode_ids} <-
           ModeSpec.validate_selection(modes, legal_mode_ids, answer, mode_count, allow_repeat?) do
      %{targets: compiled_specs, effect: compiled_effect, mode_slots: mode_slots} =
        ModeSpec.compile_chosen(modes, chosen_mode_ids)

      mode_labels =
        modes
        |> Enum.filter(&(&1.id in chosen_mode_ids))
        |> Map.new(fn %ModeSpec{id: id, label: label} -> {id, label} end)

      state =
        state
        |> Map.put(:pending_prompt, nil)
        |> update_stack_data(act_ctx.stack_oid, fn sd ->
          %{
            sd
            | chosen_modes: chosen_mode_ids,
              mode_labels: mode_labels,
              mode_slots: mode_slots,
              target_specs: compiled_specs,
              effect: compiled_effect
          }
        end)

      updated_ctx = %{
        act_ctx
        | ability: %{ability | targets: compiled_specs, effect: compiled_effect}
      }

      continue_activate_after_modes(state, player_id, updated_ctx, compiled_specs, [])
    end
  end

  defp continue_activate_after_modes(state, player_id, act_ctx, target_specs, events) do
    if ManaCost.has_x?(act_ctx.mana_cost) do
      # CR 602.2b / CR 107.3k: Choose X before targets and mana payment.
      prompt_activate_choose_x(state, player_id, act_ctx, target_specs, events)
    else
      continue_activate_hybrid(state, player_id, act_ctx, target_specs, events)
    end
  end

  defp activation_choice_prompt(state, player_id, ctx, kind, callback, saved, events) do
    {stack_id, label} =
      case saved do
        %{act_ctx: _} -> {ctx.stack_oid, "ability"}
        %{mana_ctx: _} -> {nil, "mana ability"}
      end

    {action, choices, continuation} =
      case kind do
        :choose_x ->
          {"Choose value for X", %{min: 0, max: nil}, saved}

        :choose_hybrid ->
          alternatives = ManaCost.expand_hybrid_costs(ctx.mana_cost)

          {"Choose nonhybrid mana cost", %{base_cost: ctx.mana_cost, alternatives: alternatives},
           Map.put(saved, :alternatives, alternatives)}
      end

    player = Map.fetch!(state.players, player_id)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    source = %{
      source_kind: :activated_ability,
      ability_stack_id: stack_id,
      source_object_id: ctx.source_oid,
      source_entity_id: ctx.source_entity_id,
      source_name: ctx.source_name,
      line: Map.get(ctx.ability, :line, 1)
    }

    prompt = %Prompt{
      id: prompt_id,
      player_id: player_id,
      kind: kind,
      message: "#{player.name}: #{action} for #{ctx.source_name}'s #{label}.",
      allow_mana_abilities?: false,
      options: Map.merge(source, choices),
      continuation: {__MODULE__, callback, continuation}
    }

    {:awaiting_input, player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  defp prompt_activate_choose_x(state, player_id, act_ctx, target_specs, events) do
    activation_choice_prompt(
      state,
      player_id,
      act_ctx,
      :choose_x,
      :handle_activate_choose_x,
      %{act_ctx: act_ctx, target_specs: target_specs},
      events
    )
  end

  @doc false
  def handle_activate_choose_x(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{act_ctx: act_ctx}
      ) do
    cancel_ability_activation(state, player_id, act_ctx)
  end

  def handle_activate_choose_x(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        x_val,
        %{act_ctx: act_ctx, target_specs: target_specs}
      )
      when is_integer(x_val) and x_val >= 0 do
    resolved_mana = ManaCost.substitute_x(act_ctx.mana_cost, x_val)

    updated_ctx = %{act_ctx | x_value: x_val, mana_cost: resolved_mana}

    state =
      state
      |> Map.put(:pending_prompt, nil)
      |> update_stack_data(act_ctx.stack_oid, fn sd ->
        %{sd | x_value: x_val}
      end)

    continue_activate_hybrid(state, player_id, updated_ctx, target_specs, [])
  end

  def handle_activate_choose_x(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_x_value}
  end

  defp continue_activate_hybrid(state, player_id, act_ctx, target_specs, events) do
    if ManaCost.has_hybrid?(act_ctx.mana_cost) do
      activation_choice_prompt(
        state,
        player_id,
        act_ctx,
        :choose_hybrid,
        :handle_activate_choose_hybrid,
        %{act_ctx: act_ctx, target_specs: target_specs},
        events
      )
    else
      start_activate_targets(state, player_id, act_ctx, target_specs, events)
    end
  end

  @doc false
  def handle_activate_choose_hybrid(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{act_ctx: act_ctx}
      ) do
    cancel_ability_activation(state, player_id, act_ctx)
  end

  def handle_activate_choose_hybrid(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        answer,
        %{act_ctx: act_ctx, target_specs: target_specs, alternatives: alternatives}
      )
      when is_map(answer) and not is_struct(answer) do
    with {:ok, norm} <- ManaCost.normalize(answer),
         true <- norm in alternatives do
      updated_ctx = %{act_ctx | mana_cost: norm}

      state =
        state
        |> Map.put(:pending_prompt, nil)
        |> update_stack_data(act_ctx.stack_oid, fn sd ->
          Map.put(sd, :hybrid_choice, norm)
        end)

      start_activate_targets(
        state,
        player_id,
        updated_ctx,
        target_specs,
        []
      )
    else
      _ -> {:error, :invalid_hybrid_choice}
    end
  end

  def handle_activate_choose_hybrid(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_hybrid_choice}
  end

  defp start_activate_targets(state, player_id, act_ctx, target_specs, events) do
    target_ctx = %{
      controller_id: player_id,
      source_object_id: act_ctx.source_oid,
      stack_object_id: act_ctx.stack_oid,
      chosen_targets: act_ctx.chosen_targets,
      x_value: act_ctx.x_value
    }

    # CR 601.2d / CR 602.2b: Slots resolved to {0, 0} (e.g. optional division with X=0)
    # are omitted as if the ability did not have those targets.
    active_specs =
      Enum.reject(target_specs, fn spec ->
        Targeting.effective_count_bounds(spec, target_ctx) == {0, 0}
      end)

    {act_ctx, state} =
      if length(active_specs) == length(target_specs) do
        {act_ctx, state}
      else
        updated_ctx = %{act_ctx | ability: Map.put(act_ctx.ability, :targets, active_specs)}

        updated_state =
          update_stack_data(state, act_ctx.stack_oid, fn sd ->
            %{sd | target_specs: active_specs}
          end)

        {updated_ctx, updated_state}
      end

    if active_specs != [] and not Targeting.satisfiable?(state, active_specs, target_ctx) do
      {:error, :no_legal_targets}
    else
      continue_activate_targets(state, player_id, active_specs, act_ctx, events)
    end
  end

  defp continue_activate_targets(state, player_id, [], act_ctx, events) do
    # CR 601.2d / CR 602.2b: Divide damage/counters among chosen targets for any spec with `divide != nil`.
    divide_specs =
      act_ctx.ability
      |> Map.get(:targets, [])
      |> Enum.filter(fn %TargetSpec{divide: d, id: slot_id} ->
        d != nil and Map.get(act_ctx.chosen_targets, slot_id, []) != []
      end)

    continue_activate_divisions(state, player_id, divide_specs, act_ctx, events)
  end

  defp continue_activate_targets(
         state,
         player_id,
         [%TargetSpec{} = spec | rest_specs],
         act_ctx,
         events
       ) do
    target_ctx = %{
      controller_id: player_id,
      source_object_id: act_ctx.source_oid,
      stack_object_id: act_ctx.stack_oid,
      chosen_targets: act_ctx.chosen_targets,
      x_value: act_ctx.x_value
    }

    chars_map = Characteristics.all(state)
    legal = Targeting.legal_targets(state, spec, target_ctx, chars_map)

    {min_targets, max_targets} =
      Targeting.prompt_count_bounds(state, spec, legal, target_ctx, rest_specs, chars_map)

    player = Map.fetch!(state.players, player_id)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: player_id,
      kind: :choose_targets,
      message: "#{player.name}: Choose target for #{act_ctx.source_name}'s ability.",
      allow_mana_abilities?: false,
      options: %{
        source_kind: :activated_ability,
        ability_stack_id: act_ctx.stack_oid,
        source_object_id: act_ctx.source_oid,
        source_entity_id: act_ctx.source_entity_id,
        source_name: act_ctx.source_name,
        line: Map.get(act_ctx.ability, :line, 1),
        slot_id: spec.id,
        spec: spec,
        min_targets: min_targets,
        max_targets: max_targets,
        slot_index: length(Map.get(act_ctx.ability, :targets, [])) - length(rest_specs),
        total_slots: length(Map.get(act_ctx.ability, :targets, [])),
        remaining_slot_bounds: remaining_slot_bounds(rest_specs),
        legal_targets: legal
      },
      continuation:
        {__MODULE__, :handle_activate_choose_targets,
         %{
           act_ctx: act_ctx,
           spec: spec,
           remaining_specs: rest_specs
         }}
    }

    {:awaiting_input, player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  defp continue_activate_divisions(state, player_id, [], act_ctx, events) do
    mana_cost =
      apply_cycling_cost_reductions_to_cost(state, player_id, act_ctx.ability, act_ctx.mana_cost)

    # CR 601.2c / CR 602.2b (PIE finding #13): Snapshot become-targeted triggers now.
    distinct_refs =
      act_ctx.chosen_targets
      |> Map.values()
      |> List.flatten()
      |> Enum.uniq()

    deferred_triggers =
      Triggers.collect_becomes_targeted(state, distinct_refs, act_ctx.stack_oid, player_id)

    if is_nil(mana_cost) or ManaCost.zero?(mana_cost) do
      start_zero_mana_activation_costs(state, player_id, act_ctx, deferred_triggers, events)
    else
      prompt_activation_payment(
        state,
        player_id,
        act_ctx,
        mana_cost,
        {:ordinary, deferred_triggers},
        events
      )
    end
  end

  defp continue_activate_divisions(
         state,
         player_id,
         [%TargetSpec{} = spec | rest_specs],
         act_ctx,
         events
       ) do
    target_ctx = %{
      controller_id: player_id,
      source_object_id: act_ctx.source_oid,
      stack_object_id: act_ctx.stack_oid,
      chosen_targets: act_ctx.chosen_targets,
      x_value: act_ctx.x_value
    }

    chosen_refs = Map.get(act_ctx.chosen_targets, spec.id, [])
    total = Targeting.divide_total(spec, target_ctx)

    if chosen_refs == [] or not is_integer(total) or total <= 0 do
      continue_activate_divisions(state, player_id, rest_specs, act_ctx, events)
    else
      player = Map.fetch!(state.players, player_id)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: player_id,
        kind: :divide_among_targets,
        message:
          "#{player.name}: Divide #{total} among targets for #{act_ctx.source_name}'s ability.",
        allow_mana_abilities?: false,
        options: %{
          source_kind: :activated_ability,
          ability_stack_id: act_ctx.stack_oid,
          source_object_id: act_ctx.source_oid,
          source_entity_id: act_ctx.source_entity_id,
          source_name: act_ctx.source_name,
          line: Map.get(act_ctx.ability, :line, 1),
          slot_id: spec.id,
          total: total,
          targets: chosen_refs
        },
        continuation:
          {__MODULE__, :handle_activate_divide_among_targets,
           %{
             act_ctx: act_ctx,
             spec: spec,
             total: total,
             targets: chosen_refs,
             remaining_specs: rest_specs
           }}
      }

      {:awaiting_input, player_id, prompt,
       %{state | priority_player_id: nil, pending_prompt: prompt}, events}
    end
  end

  @doc false
  def handle_activate_divide_among_targets(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{act_ctx: act_ctx}
      ) do
    cancel_ability_activation(state, player_id, act_ctx)
  end

  def handle_activate_divide_among_targets(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        answer,
        %{
          act_ctx: act_ctx,
          spec: spec,
          total: total,
          targets: chosen_refs,
          remaining_specs: rest_specs
        }
      ) do
    with {:ok, validated} <- Targeting.validate_division(chosen_refs, total, answer) do
      divisions = Map.put(act_ctx.divisions, spec.id, validated)
      updated_ctx = %{act_ctx | divisions: divisions}

      state =
        state
        |> Map.put(:pending_prompt, nil)
        |> update_stack_data(act_ctx.stack_oid, fn sd ->
          Map.put(sd, :divisions, divisions)
        end)

      continue_activate_divisions(state, player_id, rest_specs, updated_ctx, [])
    end
  end

  @doc false
  def handle_activate_choose_targets(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{act_ctx: act_ctx}
      ) do
    cancel_ability_activation(state, player_id, act_ctx)
  end

  def handle_activate_choose_targets(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        answer,
        %{act_ctx: act_ctx, spec: spec, remaining_specs: rest_specs}
      ) do
    target_ctx = %{
      controller_id: player_id,
      source_object_id: act_ctx.source_oid,
      stack_object_id: act_ctx.stack_oid,
      chosen_targets: act_ctx.chosen_targets,
      x_value: act_ctx.x_value
    }

    with {:ok, chosen_refs} <- Targeting.validate_slot_selection(state, spec, answer, target_ctx),
         chosen_targets = Map.put(act_ctx.chosen_targets, spec.id, chosen_refs),
         # CR 602.2b / CR 601.2c: Reject choices that leave a remaining cross-slot target unsatisfiable.
         :ok <-
           ensure_remaining_targets_satisfiable(state, rest_specs, target_ctx, chosen_targets) do
      updated_ctx = %{act_ctx | chosen_targets: chosen_targets}

      state =
        state
        |> Map.put(:pending_prompt, nil)
        |> update_stack_data(act_ctx.stack_oid, fn sd ->
          %{sd | targets: chosen_targets}
        end)

      continue_activate_targets(state, player_id, rest_specs, updated_ctx, [])
    end
  end

  @doc false
  def handle_activate_pay_mana(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{pre_action_state: _pre_state} = ctx
      ) do
    cancel_ability_activation(state, player_id, ctx)
  end

  def handle_activate_pay_mana(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        answer,
        %{cost: _cost}
      )
      when answer in [:auto_pay, {:auto_pay, :auto}, {:auto_pay, :lands_only}] do
    execute_auto_pay_mana(state, player_id, answer)
  end

  def handle_activate_pay_mana(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        %{pay: _} = answer,
        %{cost: _} = ctx
      ) do
    with {:ok, validated, updated} <- validate_activation_payment(state, player_id, answer, ctx) do
      pay_non_mana_activation_costs(state, player_id, validated, updated)
    end
  end

  def handle_activate_pay_mana(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_mana_payment_response}
  end

  # CR 106.6 / CR 118.3a: Validate named tagged or restricted units before other costs.
  defp validate_activation_payment(state, player_id, %{pay: allocation} = answer, ctx) do
    player = Map.fetch!(state.players, player_id)
    spend_ctx = ability_spend_context(state, player_id, Map.get(ctx, :source_oid))

    with {:ok, validated, units} <-
           ManaPool.validate_payment_with_units(player.mana_pool, ctx.cost, allocation,
             spend_context: spend_ctx
           ),
         {:ok, tags} <- ManaPool.answer_tags(answer) do
      {:ok, validated, ctx |> Map.put(:prefer_tags, tags) |> Map.put(:prefer_units, units)}
    end
  end

  defp pay_non_mana_activation_costs(
         state,
         player_id,
         allocation,
         %{
           source_oid: src_oid,
           ability: ability,
           stack_oid: stack_oid
         } = ctx
       ) do
    # CR 601.2h / CR 601.6 / PIE finding #12: Re-validate non-mana costs against the
    # post-601.2g board. Only require the source to remain live on battlefield/zone if
    # the cost itself references `:self`; otherwise fall back to LKI (CR 601.6 / CR 113.7a).
    with {:ok, obj, chars} <- fetch_post_mana_source(state, player_id, src_oid, ability),
         :ok <- check_loyalty_limit(state, obj, ability),
         :ok <- check_max_per_turn(state, obj, ability),
         :ok <- ActivationCost.validate(state, player_id, obj, chars, ability) do
      start_activate_object_costs(
        %{state | pending_prompt: nil},
        player_id,
        %{
          pre_action_state: ctx.pre_action_state,
          source_oid: src_oid,
          source_entity_id: ctx.source_entity_id,
          source_name: Map.get(ctx, :source_name, chars.name),
          ability: ability,
          stack_oid: stack_oid,
          mana_alloc: {allocation, Map.get(ctx, :prefer_tags), Map.get(ctx, :prefer_units)},
          deferred_target_triggers: Map.get(ctx, :deferred_target_triggers, []),
          mana_abilities_activated: Map.get(ctx, :mana_abilities_activated, []),
          non_reversible?: Map.get(ctx, :non_reversible?, false),
          selected_cost_events: []
        },
        []
      )
    end
  end

  defp start_activate_object_costs(state, player_id, pay_ctx, events) do
    interactive = ObjectCostPrompt.interactive(pay_ctx.ability.cost, :ordinary)

    excluded_sac =
      CostFeasibility.excluded_leavers(pay_ctx.source_oid, pay_ctx.ability.cost)

    excluded_tap =
      CostFeasibility.excluded_taps(pay_ctx.source_oid, pay_ctx.ability)

    continue_activate_object_costs(
      state,
      player_id,
      interactive,
      pay_ctx
      |> Map.put(:selected_cost_oids, excluded_sac)
      |> Map.put(:selected_tap_oids, excluded_tap),
      events
    )
  end

  defp continue_activate_object_costs(state, player_id, [], pay_ctx, events) do
    finish_non_mana_activation(state, player_id, pay_ctx, events)
  end

  defp continue_activate_object_costs(state, player_id, costs, pay_ctx, events) do
    ObjectCostPrompt.request(
      state,
      player_id,
      costs,
      pay_ctx,
      :ordinary,
      {__MODULE__, :handle_activate_pay_cost_objects},
      events
    )
  end

  defp cancel_ability_activation(
         state,
         player_id,
         %{pre_action_state: pre_state, source_entity_id: eid} = ctx
       ) do
    case reverse_mana_activations(state, pre_state, ctx) do
      {:full_rollback, rolled_back, reversed_public, _kept} ->
        cancel_ev = build_cancel_event(player_id, eid, reversed_public)
        {:ok, rolled_back, [cancel_ev]}

      {:partial_rollback, restored_state, reversed_public, _kept} ->
        # CR 734.1 / CR 117.5: Remove undone stack ability directly without running
        # replacements/triggers, then run SBAs, flush triggers, and clear passed_priority.
        next_state =
          restored_state
          |> Map.put(:pending_prompt, nil)
          |> Map.put(:priority_player_id, nil)
          |> undo_remove_stack_ability(ctx.stack_oid)

        cancel_ev = build_cancel_event(player_id, eid, reversed_public)
        Turn.grant_priority_with_sba(next_state, player_id, [cancel_ev])
    end
  end

  @doc false
  def handle_activate_pay_cost_objects(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{pay_ctx: pay_ctx}
      ) do
    cancel_ability_activation(state, player_id, pay_ctx)
  end

  def handle_activate_pay_cost_objects(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        oids,
        %{
          pay_ctx: _,
          cost_kind: :tap,
          mode: :min_total_power,
          min_power: min_power,
          candidates: candidates,
          candidate_powers: cand_powers,
          remaining_costs: _
        } = meta
      )
      when is_list(oids) do
    distinct_and_legal? = valid_distinct_candidates?(oids, candidates)

    total_power =
      if distinct_and_legal? do
        Enum.reduce(oids, 0, fn oid, acc -> acc + Map.fetch!(cand_powers, oid) end)
      else
        -1
      end

    if distinct_and_legal? and total_power >= min_power and (min_power == 0 or oids != []) do
      accept_activation_objects(state, player_id, oids, meta, :ordinary)
    else
      {:error, :invalid_cost_objects}
    end
  end

  def handle_activate_pay_cost_objects(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        oids,
        %{pay_ctx: _, cost_kind: _, count: _, candidates: _, remaining_costs: _} = meta
      )
      when is_list(oids) do
    check_activation_objects(state, player_id, oids, meta, :ordinary)
  end

  def handle_activate_pay_cost_objects(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_cost_objects}
  end

  defp valid_distinct_candidates?(oids, candidates) do
    cand_set = MapSet.new(candidates)

    not List.improper?(oids) and
      length(Enum.uniq(oids)) == length(oids) and
      Enum.all?(oids, &MapSet.member?(cand_set, &1))
  end

  defp check_activation_objects(state, player_id, oids, meta, mode) do
    if Prompt.valid_selection?(oids, meta.candidates, meta.count, meta.count) do
      accept_activation_objects(state, player_id, oids, meta, mode)
    else
      {:error, :invalid_cost_objects}
    end
  end

  defp accept_activation_objects(state, player_id, oids, meta, mode) do
    %{pay_ctx: pay_ctx, cost_kind: kind, remaining_costs: rest} = meta
    events = CostEvents.selected(state, player_id, kind, oids, meta)

    updated =
      pay_ctx
      |> Map.put(:selected_cost_events, pay_ctx.selected_cost_events ++ events)
      |> update_selected_cost_oids(kind, oids)
      |> maybe_record_revealed_cost_objects(kind, oids)

    case CostFeasibility.remaining_activation(state, player_id, updated, rest) do
      :ok ->
        state = %{state | pending_prompt: nil}

        case mode do
          :ordinary -> continue_activate_object_costs(state, player_id, rest, updated, [])
          :mana -> continue_mana_ability_object_costs(state, player_id, rest, updated)
        end

      {:error, _} ->
        {:error, :invalid_cost_objects}
    end
  end

  defp update_selected_cost_oids(pay_ctx, kind, _oids)
       when kind in [:add_counters_other, :reveal_from_hand],
       do: pay_ctx

  defp update_selected_cost_oids(pay_ctx, :tap, oids) do
    Map.put(
      pay_ctx,
      :selected_tap_oids,
      Enum.reduce(oids, Map.get(pay_ctx, :selected_tap_oids, MapSet.new()), &MapSet.put(&2, &1))
    )
  end

  defp update_selected_cost_oids(pay_ctx, _cost_kind, oids) do
    Map.put(
      pay_ctx,
      :selected_cost_oids,
      Enum.reduce(oids, pay_ctx.selected_cost_oids, &MapSet.put(&2, &1))
    )
  end

  defp finish_non_mana_activation(
         state,
         player_id,
         %{
           source_oid: src_oid,
           ability: ability,
           stack_oid: stack_oid,
           mana_alloc: mana_alloc,
           deferred_target_triggers: deferred_triggers,
           selected_cost_events: selected_cost_events,
           pre_action_state: %{frozen_library_tops: prior_frozen_tops}
         } = pay_ctx,
         prior_events
       ) do
    obj = Map.get(state.objects, src_oid) || Map.fetch!(state.lki, src_oid)
    spend_context = ability_spend_context(state, player_id, src_oid)

    # CR 608.2h: Record sacrificed cost objects on stack_data (kept as LKI GC roots)
    # so resolving effects like "gain life equal to the sacrificed creature's toughness"
    # can read pre-sacrifice last known information.
    sac_cost_oids =
      for %Events.MoveZone{object_id: oid, reason: :sacrifice} <- selected_cost_events, do: oid

    tap_cost_oids =
      for %Events.TapPermanent{object_id: oid} <- selected_cost_events, do: oid

    rev_cost_oids = Map.get(pay_ctx, :revealed_cost_object_ids, [])

    state =
      state
      |> record_sacrificed_cost_objects(stack_oid, sac_cost_oids)
      |> record_tapped_cost_objects(stack_oid, tap_cost_oids)
      |> record_revealed_cost_objects(stack_oid, rev_cost_oids)
      |> maybe_record_ninjutsu_attack_target(stack_oid, ability, selected_cost_events)

    # CR 106.6: `prefer_tags` names the tagged units the payer chose to spend.
    mana_events = mana_spend_events(player_id, mana_alloc, spend_context)

    # CR 606.3 / CR 602.5b: the ActivateAbility event records loyalty, per-turn and
    # per-object activation limits on commitment.
    act_ev = %Events.ActivateAbility{
      player_id: player_id,
      source_object_id: src_oid,
      source_entity_id: obj.entity_id,
      ability_id: ability.id,
      line: Map.get(ability, :line, 1),
      stack_object_id: stack_oid,
      limits: activation_limits(ability)
    }

    # CR 601.2h: Pay tap costs before zone-leaving costs (e.g. sacrificing self) so a permanent
    # tapped and sacrificed for the same ability taps first, firing becomes-tapped triggers and
    # recording tapped?: true in its departure LKI snapshot.
    {state, tap_events, other_cost_events} =
      CostEvents.activation(
        state,
        player_id,
        obj,
        ability,
        selected_cost_events,
        &non_mana_cost_element_events/5
      )

    {state, tap_emitted} =
      if tap_events == [], do: {state, []}, else: EventPipeline.apply_all(state, tap_events)

    cost_events = mana_events ++ other_cost_events ++ [act_ev]

    # CR 616.1 / CR 701.9c: a sacrificed or discarded cost object may face a replacement choice.
    EventPipeline.apply_all_and_continue(
      state,
      cost_events,
      {__MODULE__, :after_activation_costs,
       %{
         player_id: player_id,
         deferred_triggers: deferred_triggers,
         prior_frozen_tops: prior_frozen_tops
       }},
      prior_events ++ tap_emitted,
      on_illegal_filtered_discard:
        {__MODULE__, :rollback_illegal_activation_discard,
         %{player_id: player_id, pay_ctx: pay_ctx}}
    )
  end

  @doc false
  def rollback_illegal_activation_discard(state, %{player_id: player_id, pay_ctx: pay_ctx}) do
    cancel_ability_activation(state, player_id, pay_ctx)
  end

  defp record_sacrificed_cost_objects(state, _stack_oid, []), do: state

  defp record_sacrificed_cost_objects(state, stack_oid, sac_cost_oids) do
    update_stack_data(state, stack_oid, &Map.put(&1, :sacrificed_cost_objects, sac_cost_oids))
  end

  defp record_tapped_cost_objects(state, _stack_oid, []), do: state

  defp record_tapped_cost_objects(state, stack_oid, tap_cost_oids) do
    update_stack_data(state, stack_oid, &Map.put(&1, :tapped_cost_objects, tap_cost_oids))
  end

  defp mana_spend_events(player_id, {alloc, prefer_tags, prefer_units}, spend_context)
       when is_map(alloc) do
    [
      %Events.SpendMana{
        player_id: player_id,
        allocation: alloc,
        prefer_tags: prefer_tags,
        prefer_units: prefer_units,
        spend_context: spend_context
      }
    ]
  end

  defp mana_spend_events(player_id, {alloc, prefer_tags}, spend_context) when is_map(alloc) do
    mana_spend_events(player_id, {alloc, prefer_tags, nil}, spend_context)
  end

  defp mana_spend_events(_player_id, nil, _spend_context), do: []

  @doc false
  def after_activation_costs(
        state,
        %{player_id: player_id, deferred_triggers: deferred} = ctx,
        events
      ) do
    # CR 401.5: Unfreeze top-of-library reveals once the ability becomes activated.
    state = %{state | frozen_library_tops: Map.get(ctx, :prior_frozen_tops, %{})}
    {next_state, deferred_evs} = Triggers.enqueue_deferred(state, deferred)

    # CR 117.3c / CR 117.5: Run SBAs (e.g. a sacrificed token ceases to exist per CR 704.5d,
    # or a 0-loyalty planeswalker dies per CR 704.5i) while the ability remains on :stack,
    # and retain priority for activating player.
    Turn.grant_priority_with_sba(next_state, player_id, events ++ deferred_evs)
  end

  defp activation_limits(ability) do
    positive? = fn key -> match?(n when is_integer(n) and n > 0, Map.get(ability, key)) end

    [
      {Characteristics.loyalty_ability?(ability), :loyalty},
      {positive?.(:max_per_turn), :per_turn},
      {positive?.(:max_per_object), :per_object}
    ]
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  # --- CR 605: Activated Mana Abilities ---

  @doc """
  CR 605.3: Activates a mana ability without using the stack, either while
  holding priority (CR 117.3c + SBAs) or during a prompt with
  `allow_mana_abilities?: true` (CR 605.3a, no SBAs, recorded for CR 734.1).
  """
  @spec activate_mana_ability(GameState.t(), term(), GameObject.object_id(), term()) :: term()
  def activate_mana_ability(%GameState{} = state, player_id, object_id, ability_id) do
    with {:ok, mode} <- check_mana_ability_window(state, player_id),
         :ok <- check_not_locked_mana_ability(state, object_id, ability_id),
         {:ok, obj} <- GameState.fetch_object(state, object_id),
         {:ok, chars} <- Characteristics.get(state, object_id),
         {:ok, ability} <- find_mana_ability(chars, ability_id),
         :ok <- ensure_ability_in_zone(obj, ability),
         :ok <- ensure_controller(chars, player_id),
         :ok <- check_mana_ability_timing(state, player_id, ability, mode),
         :ok <- check_activation_condition(state, player_id, obj, ability),
         :ok <- check_max_per_turn(state, obj, ability),
         :ok <- check_activation_tap_legality(obj, chars, ability.cost),
         {:ok, mana_cost} <- resolve_ability_mana_cost(ability.cost, chars),
         has_mana_cost? = not is_nil(mana_cost) and not ManaCost.zero?(mana_cost),
         :ok <-
           if(has_mana_cost?,
             do: :ok,
             else: ActivationCost.validate(state, player_id, obj, chars, ability)
           ) do
      pre_action_state = state
      locks = locks_until_resolved(pre_action_state, object_id, ability_id)
      state = freeze_library_tops(state)
      {state, reveal_events} = maybe_reveal_hidden_activation_source(state, obj)
      reveal_non_rev? = non_reversible_events?(reveal_events)

      mana_ctx = %{
        pre_action_state: pre_action_state,
        source_oid: object_id,
        source_entity_id: obj.entity_id,
        source_name: chars.name,
        source_revealed?: not Zones.public?(obj.zone),
        ability: ability,
        mode: mode,
        mana_cost: mana_cost,
        x_value: nil,
        locked_abilities: locks,
        non_mana_checked?: not has_mana_cost?,
        reveal_non_reversible?: reveal_non_rev?,
        non_reversible?: reveal_non_rev?
      }

      result =
        if ManaCost.has_x?(mana_cost) do
          # CR 605.3 / CR 602.2b / CR 601.2b: Choose X before hybrid choice and mana payment.
          prompt_mana_ability_choose_x(state, player_id, mana_ctx)
        else
          continue_mana_ability_hybrid(state, player_id, mana_ctx)
        end

      prepend_step_events(result, reveal_events)
    end
  end

  defp prompt_mana_ability_choose_x(state, player_id, mana_ctx) do
    activation_choice_prompt(
      state,
      player_id,
      mana_ctx,
      :choose_x,
      :handle_mana_ability_choose_x,
      %{mana_ctx: mana_ctx},
      []
    )
  end

  @doc false
  def handle_mana_ability_choose_x(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{mana_ctx: mana_ctx}
      ) do
    cancel_mana_ability(state, player_id, mana_ctx)
  end

  def handle_mana_ability_choose_x(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        x_val,
        %{mana_ctx: mana_ctx}
      )
      when is_integer(x_val) and x_val >= 0 do
    resolved_mana = ManaCost.substitute_x(mana_ctx.mana_cost, x_val)
    updated_ctx = %{mana_ctx | x_value: x_val, mana_cost: resolved_mana}
    continue_mana_ability_hybrid(%{state | pending_prompt: nil}, player_id, updated_ctx)
  end

  def handle_mana_ability_choose_x(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_x_value}
  end

  defp continue_mana_ability_hybrid(state, player_id, mana_ctx) do
    if ManaCost.has_hybrid?(mana_ctx.mana_cost) do
      activation_choice_prompt(
        state,
        player_id,
        mana_ctx,
        :choose_hybrid,
        :handle_mana_ability_choose_hybrid,
        %{mana_ctx: mana_ctx},
        []
      )
    else
      continue_mana_ability_payment(state, player_id, mana_ctx)
    end
  end

  @doc false
  def handle_mana_ability_choose_hybrid(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{mana_ctx: mana_ctx}
      ) do
    cancel_mana_ability(state, player_id, mana_ctx)
  end

  def handle_mana_ability_choose_hybrid(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        answer,
        %{mana_ctx: mana_ctx, alternatives: alternatives}
      )
      when is_map(answer) and not is_struct(answer) do
    with {:ok, norm} <- ManaCost.normalize(answer),
         true <- norm in alternatives do
      updated_ctx = %{mana_ctx | mana_cost: norm}
      continue_mana_ability_payment(%{state | pending_prompt: nil}, player_id, updated_ctx)
    else
      _ -> {:error, :invalid_hybrid_choice}
    end
  end

  def handle_mana_ability_choose_hybrid(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_hybrid_choice}
  end

  defp continue_mana_ability_payment(state, player_id, mana_ctx) do
    mana_cost = mana_ctx.mana_cost

    if is_nil(mana_cost) or ManaCost.zero?(mana_cost) do
      start_zero_mana_ability_costs(state, player_id, mana_ctx)
    else
      prompt_activation_payment(state, player_id, mana_ctx, mana_cost, :mana, [])
    end
  end

  defp prompt_activation_payment(state, player_id, ctx, mana_cost, mode, events) do
    player = Map.fetch!(state.players, player_id)
    {prompt_id, state} = GameState.allocate_prompt_id(state)
    spend_context = ability_spend_context(state, player_id, ctx.source_oid)
    {label, callback, source, extra} = activation_payment_fields(ctx, mode)

    options = %{
      cost: mana_cost,
      source_object_id: ctx.source_oid,
      source_requires_untapped?: CostFeasibility.taps_self?(ctx.ability.cost),
      pool: ManaPool.non_zero_map(player.mana_pool),
      usable_pool: ManaPool.usable_mana(player.mana_pool, spend_context),
      usable_snow_pool: ManaPool.usable_snow_by_type(player.mana_pool, spend_context)
    }

    saved = %{
      pre_action_state: ctx.pre_action_state,
      source_oid: ctx.source_oid,
      source_entity_id: ctx.source_entity_id,
      source_name: ctx.source_name,
      ability: ctx.ability,
      cost: mana_cost,
      spend_context: spend_context,
      mana_abilities_activated: [],
      non_reversible?: Map.get(ctx, :non_reversible?, false)
    }

    prompt = %Prompt{
      id: prompt_id,
      player_id: player_id,
      kind: :pay_mana,
      message: "#{player.name}: Pay mana cost for #{ctx.source_name}'s #{label}.",
      allow_mana_abilities?: true,
      options: Map.merge(options, source),
      continuation: {__MODULE__, callback, Map.merge(saved, extra)}
    }

    {:awaiting_input, player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  defp activation_payment_fields(ctx, {:ordinary, deferred}) do
    {"ability", :handle_activate_pay_mana, %{ability_stack_id: ctx.stack_oid},
     %{
       stack_oid: ctx.stack_oid,
       deferred_target_triggers: deferred,
       locked_abilities: MapSet.new()
     }}
  end

  defp activation_payment_fields(ctx, :mana) do
    {"mana ability", :handle_mana_ability_pay_mana,
     %{source_kind: :activated_ability, source_id: ctx.source_oid, source_name: ctx.source_name},
     %{
       source_revealed?: Map.get(ctx, :source_revealed?, false),
       mode: ctx.mode,
       x_value: ctx.x_value,
       locked_abilities: ctx.locked_abilities,
       reveal_non_reversible?: Map.get(ctx, :reveal_non_reversible?, false)
     }}
  end

  defp start_zero_mana_ability_costs(state, player_id, %{non_mana_checked?: true} = mana_ctx) do
    start_mana_ability_object_costs(state, player_id, build_zero_mana_ability_pay_ctx(mana_ctx))
  end

  defp start_zero_mana_ability_costs(state, player_id, mana_ctx) do
    with {:ok, obj, chars} <-
           fetch_post_mana_source(state, player_id, mana_ctx.source_oid, mana_ctx.ability),
         :ok <- check_max_per_turn(state, obj, mana_ctx.ability),
         :ok <-
           ActivationCost.validate(state, player_id, obj, chars, mana_ctx.ability) do
      start_mana_ability_object_costs(state, player_id, build_zero_mana_ability_pay_ctx(mana_ctx))
    end
  end

  defp build_zero_mana_ability_pay_ctx(mana_ctx) do
    %{
      pre_action_state: mana_ctx.pre_action_state,
      source_oid: mana_ctx.source_oid,
      source_entity_id: mana_ctx.source_entity_id,
      source_name: mana_ctx.source_name,
      source_revealed?: Map.get(mana_ctx, :source_revealed?, false),
      ability: mana_ctx.ability,
      mode: mana_ctx.mode,
      x_value: mana_ctx.x_value,
      mana_alloc: nil,
      locked_abilities: mana_ctx.locked_abilities,
      mana_abilities_activated: [],
      reveal_non_reversible?: Map.get(mana_ctx, :reveal_non_reversible?, false),
      non_reversible?: Map.get(mana_ctx, :non_reversible?, false),
      selected_cost_oids:
        CostFeasibility.excluded_leavers(mana_ctx.source_oid, mana_ctx.ability.cost),
      selected_cost_events: []
    }
  end

  @doc false
  def handle_mana_ability_pay_mana(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{pre_action_state: _pre_state} = ctx
      ) do
    cancel_mana_ability(state, player_id, ctx)
  end

  def handle_mana_ability_pay_mana(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        answer,
        %{cost: _cost}
      )
      when answer in [:auto_pay, {:auto_pay, :auto}, {:auto_pay, :lands_only}] do
    execute_auto_pay_mana(state, player_id, answer)
  end

  def handle_mana_ability_pay_mana(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        %{pay: _} = answer,
        %{cost: _} = ctx
      ) do
    with {:ok, validated, updated} <- validate_activation_payment(state, player_id, answer, ctx) do
      finish_mana_ability_payment(state, player_id, validated, updated)
    end
  end

  def handle_mana_ability_pay_mana(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_mana_payment_response}
  end

  defp finish_mana_ability_payment(
         state,
         player_id,
         allocation,
         %{
           pre_action_state: pre_action_state,
           source_oid: src_oid,
           ability: ability,
           mode: mode
         } = ctx
       ) do
    with {:ok, obj, chars} <- fetch_post_mana_source(state, player_id, src_oid, ability),
         :ok <- check_max_per_turn(state, obj, ability),
         :ok <- ActivationCost.validate(state, player_id, obj, chars, ability) do
      start_mana_ability_object_costs(%{state | pending_prompt: nil}, player_id, %{
        pre_action_state: pre_action_state,
        source_oid: src_oid,
        source_entity_id: obj.entity_id,
        source_name: Map.get(ctx, :source_name, chars.name),
        source_revealed?: Map.get(ctx, :source_revealed?, false),
        ability: ability,
        mode: mode,
        x_value: Map.get(ctx, :x_value),
        mana_alloc: {allocation, Map.get(ctx, :prefer_tags), Map.get(ctx, :prefer_units)},
        locked_abilities: ctx.locked_abilities,
        mana_abilities_activated: Map.get(ctx, :mana_abilities_activated, []),
        reveal_non_reversible?: Map.get(ctx, :reveal_non_reversible?, false),
        non_reversible?: Map.get(ctx, :non_reversible?, false),
        selected_cost_oids: CostFeasibility.excluded_leavers(obj.object_id, ability.cost),
        selected_cost_events: []
      })
    end
  end

  defp start_mana_ability_object_costs(state, player_id, pay_ctx) do
    interactive = ObjectCostPrompt.interactive(pay_ctx.ability.cost, :mana)

    excluded_tap =
      MapSet.union(
        Map.get(pay_ctx, :selected_tap_oids, MapSet.new()),
        CostFeasibility.excluded_taps(pay_ctx.source_oid, pay_ctx.ability)
      )

    continue_mana_ability_object_costs(
      state,
      player_id,
      interactive,
      Map.put(pay_ctx, :selected_tap_oids, excluded_tap)
    )
  end

  defp continue_mana_ability_object_costs(state, player_id, [], pay_ctx) do
    case Map.get(state.objects, pay_ctx.source_oid) || Map.get(state.lki, pay_ctx.source_oid) do
      nil ->
        {:error, {:unknown_object, pay_ctx.source_oid}}

      obj ->
        execute_mana_ability(state, player_id, obj, pay_ctx)
    end
  end

  defp continue_mana_ability_object_costs(state, player_id, costs, pay_ctx) do
    ObjectCostPrompt.request(
      state,
      player_id,
      costs,
      pay_ctx,
      :mana,
      {__MODULE__, :handle_mana_ability_pay_cost_objects},
      []
    )
  end

  @doc false
  def cancel_mana_choice(player_id, meta, fin_ctx) do
    # CR 734.1: the interrupted ability's own costs must always be undone.
    # The optional reversals concern only the completed activations inside it.
    {before_costs, nested} = ManaRollback.before_choice(fin_ctx)

    cancel_mana_ability(before_costs || meta.pre_action_state, player_id, %{
      pre_action_state: meta.pre_action_state,
      source_entity_id: fin_ctx.entity_id,
      mode: fin_ctx.mode,
      keep_mana: Map.get(meta, :keep_mana, []),
      mana_abilities_activated: nested
    })
  end

  defp cancel_mana_ability(
         state,
         player_id,
         %{pre_action_state: pre_state, source_entity_id: eid} = ctx
       ) do
    case reverse_mana_activations(state, pre_state, ctx) do
      {:full_rollback, rolled_back, reversed_public, _kept} ->
        cancel_ev = build_cancel_event(player_id, eid, reversed_public)
        PaymentResume.full_rollback(rolled_back, cancel_ev)

      {:partial_rollback, restored_state, reversed_public, kept_newest_first} ->
        cancel_ev = build_cancel_event(player_id, eid, reversed_public)

        finish_partial_mana_cancel(
          restored_state,
          player_id,
          ctx,
          kept_newest_first,
          cancel_ev
        )
    end
  end

  defp finish_partial_mana_cancel(
         restored_state,
         player_id,
         %{mode: :priority},
         _kept,
         cancel_ev
       ) do
    # CR 117.5 / CR 117.3c / CR 734.1: Run SBAs, flush triggers, and clear passed_priority.
    next_state = %{restored_state | pending_prompt: nil, priority_player_id: nil}
    Turn.grant_priority_with_sba(next_state, player_id, [cancel_ev])
  end

  defp finish_partial_mana_cancel(
         restored_state,
         _player_id,
         %{mode: {:prompt, %Prompt{} = outer_prompt}} = ctx,
         kept_newest_first,
         cancel_ev
       ) do
    PaymentResume.partial_rollback(
      restored_state,
      outer_prompt,
      kept_newest_first,
      cancel_ev,
      ctx
    )
  end

  @doc false
  def handle_mana_ability_pay_cost_objects(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        :cancel,
        %{pay_ctx: pay_ctx}
      ) do
    cancel_mana_ability(state, player_id, pay_ctx)
  end

  def handle_mana_ability_pay_cost_objects(
        %GameState{} = state,
        %Prompt{player_id: player_id},
        oids,
        %{pay_ctx: _, cost_kind: _, count: _, candidates: _, remaining_costs: _} = meta
      )
      when is_list(oids) do
    check_activation_objects(state, player_id, oids, meta, :mana)
  end

  def handle_mana_ability_pay_cost_objects(_state, _prompt, _answer, _ctx) do
    {:error, :invalid_cost_objects}
  end

  defp execute_mana_ability(
         state,
         player_id,
         obj,
         %{
           pre_action_state: pre_action_state,
           ability: ability,
           mode: mode,
           mana_alloc: mana_alloc,
           selected_cost_events: selected_cost_events
         } = pay_ctx
       ) do
    nested_non_reversible? = Map.get(pay_ctx, :non_reversible?, false)
    mana_abilities_activated = Map.get(pay_ctx, :mana_abilities_activated, [])
    before_self_state = state

    # CR 605.3b / CR 608.2d: Pay costs before executing the effect (and any resolution
    # choices). CR 106.6: `prefer_tags` names the tagged units the payer chose to spend.
    spend_context = ability_spend_context(state, player_id, obj.object_id)
    mana_events = mana_spend_events(player_id, mana_alloc, spend_context)

    # CR 601.2h: Pay tap costs before zone-leaving costs so a permanent tapped and sacrificed
    # for the same mana ability taps first and records tapped?: true in its departure LKI.
    {state, tap_events, other_cost_events} =
      CostEvents.activation(
        state,
        player_id,
        obj,
        ability,
        selected_cost_events,
        &non_mana_cost_element_events/5
      )

    random_discard_non_rev? =
      Enum.any?(ability.cost, &match?({:discard_random, _, _}, &1))

    {state, tap_emitted} =
      if tap_events == [], do: {state, []}, else: EventPipeline.apply_all(state, tap_events)

    tap_mana_gains = ManaRollback.tap_gains(before_self_state, state)
    cost_events = mana_events ++ other_cost_events

    sac_cost_oids =
      for %Events.MoveZone{object_id: oid, reason: :sacrifice} <- selected_cost_events, do: oid

    # CR 616.1 / CR 701.9c: a sacrificed or discarded cost object may face a replacement choice.
    EventPipeline.apply_all_and_continue(
      state,
      cost_events,
      {__MODULE__, :after_mana_ability_costs,
       %{
         pre_action_state: pre_action_state,
         before_self_state: before_self_state,
         tap_mana_gains: tap_mana_gains,
         cost_taps: ManaRollback.cost_markers(tap_emitted),
         player_id: player_id,
         object_id: obj.object_id,
         entity_id: obj.entity_id,
         source_name: Map.get(pay_ctx, :source_name),
         source_revealed?: Map.get(pay_ctx, :source_revealed?, false),
         ability: ability,
         mode: mode,
         x_value: Map.get(pay_ctx, :x_value),
         sacrificed_cost_objects: sac_cost_oids,
         reveal_non_reversible?:
           Map.get(pay_ctx, :reveal_non_reversible?, false) or random_discard_non_rev?,
         non_reversible?: nested_non_reversible?,
         mana_abilities_activated: mana_abilities_activated
       }},
      tap_emitted,
      # CR 404.3: a cost that puts two or more cards into a graveyard (for example, discarding
      # or sacrificing them) pauses for the owner's arrangement, and that pause hands the batch's
      # events to the driver itself, so `after_mana_ability_costs/4` reads them back out of
      # `batch_events` rather than out of `caller_events`.
      with_batch?: true,
      on_illegal_filtered_discard:
        {__MODULE__, :rollback_illegal_mana_ability_discard,
         %{player_id: player_id, pay_ctx: pay_ctx}}
    )
  end

  @doc false
  def rollback_illegal_mana_ability_discard(state, %{player_id: player_id, pay_ctx: pay_ctx}) do
    cancel_mana_ability(state, player_id, pay_ctx)
  end

  @doc false
  def after_mana_ability_costs(after_costs, k, caller_events, batch_events) do
    # The taps and the cost are both in `caller_events`; a CR 404.3 pause takes the batch out of
    # it, so the analysis reads `batch_events` and `vm_ctx.prior_events` keeps the whole list.
    run_after_mana_ability_costs(after_costs, k, batch_events, caller_events)
  end

  defp run_after_mana_ability_costs(after_costs, k, emitted_costs, prior_events) do
    self_cost_non_rev? =
      non_reversible_events?(emitted_costs) or Map.get(k, :reveal_non_reversible?, false)

    nested_non_rev? = Map.get(k, :non_reversible?, false)
    mana_spend = Enum.find(emitted_costs, &match?(%Events.SpendMana{}, &1))

    after_cost_pools =
      if k.before_self_state do
        Map.new(after_costs.players, fn {pid, p} -> {pid, p.mana_pool} end)
      else
        nil
      end

    vm_ctx = %{
      controller_id: k.player_id,
      source_object_id: k.object_id,
      source_entity_id: k.entity_id,
      source_name: Map.get(k, :source_name),
      source_revealed?: Map.get(k, :source_revealed?, false),
      line: Map.get(k.ability, :line, 1),
      text: Map.get(k.ability, :text),
      from_object_id: Map.get(k.ability, :from_object_id),
      from_entity_id: Map.get(k.ability, :from_entity_id),
      from_line: Map.get(k.ability, :from_line),
      x_value: Map.get(k, :x_value),
      sacrificed_cost_objects: Map.get(k, :sacrificed_cost_objects, []),
      pre_action_state: k.pre_action_state,
      locked_abilities: locks_until_resolved(k.pre_action_state, k.object_id, k.ability.id),
      prior_events: prior_events,
      # CR 734.1: Only this activation's own costs can bar cancellation
      # here. Irreversible children remain in the rollback log.
      non_reversible?: self_cost_non_rev?
    }

    VM.run(
      after_costs,
      k.ability.effect,
      vm_ctx,
      {__MODULE__, :finish_mana_ability,
       %{
         player_id: k.player_id,
         mode: k.mode,
         object_id: k.object_id,
         entity_id: k.entity_id,
         source_revealed?: Map.get(k, :source_revealed?, false),
         ability_id: k.ability.id,
         line: Map.get(k.ability, :line, 1),
         limits: activation_limits(k.ability),
         prior_frozen_tops: k.pre_action_state.frozen_library_tops,
         before_self_state: k.before_self_state,
         tap_mana_gains: Map.get(k, :tap_mana_gains, []),
         mana_spend: mana_spend,
         after_cost_pools: after_cost_pools,
         cost_markers: ManaRollback.cost_markers(emitted_costs, Map.get(k, :cost_taps)),
         deathtouch_hits: ManaRollback.deathtouch_hits(emitted_costs),
         resource_requirements:
           PaymentResources.record(%{}, k.before_self_state, after_costs, emitted_costs),
         self_cost_non_reversible?: self_cost_non_rev?,
         effect_non_reversible?: false,
         nested_non_reversible?: nested_non_rev?,
         mana_abilities_activated: Map.get(k, :mana_abilities_activated, [])
       }
       |> ManaRollback.record_damage(emitted_costs)}
    )
  end

  @doc false
  def finish_mana_ability(
        %GameState{} = state,
        %{player_id: player_id, mode: :priority} = ctx,
        events
      ) do
    state = %{state | frozen_library_tops: Map.get(ctx, :prior_frozen_tops, %{})}

    if match?(%Preme.Player{lost?: false}, Map.get(state.players, player_id)) do
      {state, limit_events} = record_mana_ability_limit(state, ctx)
      # CR 117.3c / CR 117.5: Clear passed_priority, check SBAs, retain priority.
      Turn.grant_priority_with_sba(state, player_id, events ++ limit_events)
    else
      next_pid = GameState.next_player(state, player_id)
      Turn.grant_priority_with_sba(state, next_pid, events)
    end
  end

  def finish_mana_ability(
        %GameState{} = state,
        %{
          player_id: player_id,
          mode: {:prompt, %Prompt{continuation: {_, _, _}} = outer_prompt},
          object_id: object_id,
          ability_id: ability_id
        } = fin_ctx,
        events
      ) do
    state = %{
      state
      | frozen_library_tops: Map.get(fin_ctx, :prior_frozen_tops, state.frozen_library_tops)
    }

    if match?(%Preme.Player{lost?: false}, Map.get(state.players, player_id)) do
      {state, limit_events} = record_mana_ability_limit(state, fin_ctx)
      # CR 605.3a / CR 734.1: No SBAs during payment; restore enclosing :pay_mana prompt with
      # updated pool/usable_pool and per-activation CR 734.1 reversal metadata.
      entry = ManaRollback.entry(state, object_id, ability_id, fin_ctx, events)
      PaymentResume.completed(state, outer_prompt, entry, fin_ctx, events ++ limit_events)
    else
      delegate_departed_mana_outer_prompt(state, outer_prompt, player_id, events)
    end
  end

  defp delegate_departed_mana_outer_prompt(
         state,
         %Prompt{player_id: outer_pid, continuation: {mod, fun, ctx}} = outer_prompt,
         outer_pid,
         events
       ) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :handle_player_departed, 5) do
      case mod.handle_player_departed(state, outer_prompt, fun, ctx, events) do
        :fallback -> {:fallback, state, events}
        other -> other
      end
    else
      {:fallback, state, events}
    end
  end

  defp delegate_departed_mana_outer_prompt(
         state,
         %Prompt{} = outer_prompt,
         _departed_pid,
         events
       ) do
    PaymentResume.refresh(state, outer_prompt, events)
  end

  # CR 734.1: Actions that move cards to a library, move cards from a library to any
  # zone other than the stack, shuffle a library, or reveal cards from a library cannot be reversed.
  defp non_reversible_events?(events), do: Events.non_reversible?(events)

  @doc false
  defdelegate reverse_mana_activations(state, pre_state, ctx), to: ManaRollback, as: :reverse

  # --- CR 608: Resolution ---

  @doc """
  CR 608.2 / CR 608.3: Resolves the top object (spell or ability) on `:stack`.
  """
  @spec resolve_top(GameState.t(), [Events.event()]) :: term()
  def resolve_top(%GameState{} = state, prior_events) do
    case Zones.top(state, :stack) do
      nil ->
        Turn.grant_priority_with_sba(state, state.active_player_id, prior_events)

      top_oid ->
        obj = Map.fetch!(state.objects, top_oid)

        case obj.kind do
          :ability ->
            resolve_ability(state, obj, prior_events)

          _ ->
            resolve_spell(state, obj, prior_events)
        end
    end
  end

  defp resolve_ability(
         %GameState{} = state,
         %GameObject{object_id: top_oid, stack_data: sd} = obj,
         prior_events
       ) do
    base_ctx = %{
      controller_id: sd.controller_id,
      stack_object_id: top_oid,
      source_object_id: sd.source_object_id,
      source_entity_id: sd.source_entity_id,
      source_name: Map.get(sd, :source_name),
      source_lki: Map.get(sd, :source_lki),
      from_object_id: Map.get(sd, :from_object_id),
      from_entity_id: Map.get(sd, :from_entity_id),
      from_line: Map.get(sd, :from_line),
      ability_id: Map.get(sd, :ability_id),
      x_value: Map.get(sd, :x_value),
      divisions: Map.get(sd, :divisions, %{}),
      line: Map.get(sd, :line, 1),
      # The ability's normalized text: an effect it creates carries it (CR 616.1 order).
      text: Map.get(sd, :text),
      triggering_event: Map.get(sd, :triggering_event),
      triggering_subject: Map.get(sd, :triggering_subject),
      triggering_player_id: Map.get(sd, :triggering_player_id),
      tracked_object_ids: Map.get(sd, :tracked_object_ids, []),
      sacrificed_cost_objects: Map.get(sd, :sacrificed_cost_objects, []),
      tapped_cost_objects: Map.get(sd, :tapped_cost_objects, []),
      backup_granted_mods: Map.get(sd, :backup_granted_mods, []),
      ninjutsu_attack_target: Map.get(sd, :ninjutsu_attack_target),
      ninjutsu_attack_defender: Map.get(sd, :ninjutsu_attack_defender),
      prior_events: prior_events
    }

    condition = Map.get(sd, :condition)

    # CR 603.4 / CR 608.2a: Recheck any intervening-if condition on resolution.
    if sd.kind == :triggered_ability and
         not Triggers.evaluate_condition(state, condition, base_ctx) do
      finish_resolve_ability(state, ability_finish_ctx(top_oid, sd, true, false), prior_events)
    else
      # CR 608.2b: Revalidate targets at resolution; fizzle if all targets became illegal.
      case Targeting.revalidate_targets(state, obj) do
        :fizzled ->
          finish_resolve_ability(
            state,
            ability_finish_ctx(top_oid, sd, true, false),
            prior_events
          )

        reval ->
          {valid_targets, illegal_targets} = unpack_revalidation(reval)

          # Record that this ability is actually resolving (after CR 603.4 & CR 608.2b pass).
          {state, res_evs} = maybe_record_ability_resolution(state, sd)

          vm_ctx =
            base_ctx
            |> Map.put(:targets, valid_targets)
            |> Map.put(:illegal_targets, illegal_targets)
            |> Map.put(:prior_events, prior_events ++ res_evs)

          mandatory_trigger? =
            sd.kind == :triggered_ability and map_size(Map.get(sd, :targets, %{})) == 0

          VM.run(
            state,
            sd.effect,
            vm_ctx,
            {__MODULE__, :finish_resolve_ability,
             ability_finish_ctx(top_oid, sd, false, mandatory_trigger?)}
          )
      end
    end
  end

  defp ability_finish_ctx(stack_oid, sd, fizzled?, mandatory_trigger?) do
    %{
      stack_oid: stack_oid,
      controller_id: sd.controller_id,
      ability_id: Map.get(sd, :ability_id),
      line: Map.get(sd, :line, 1),
      fizzled?: fizzled?,
      mandatory_trigger?: mandatory_trigger?
    }
  end

  defp maybe_record_ability_resolution(state, %{source_object_id: src_oid, ability_id: ab_id})
       when not is_nil(src_oid) and not is_nil(ab_id) do
    EventPipeline.apply_event(state, %Events.RecordAbilityResolution{
      source_object_id: src_oid,
      ability_id: ab_id
    })
  end

  defp maybe_record_ability_resolution(state, _sd), do: {state, []}

  @doc false
  def finish_resolve_ability(%GameState{} = state, %{stack_oid: stack_oid} = ctx, events) do
    # CR 608.2n: An ability leaves the stack and ceases to exist once it finishes resolving.
    {next_state, cease_events} =
      EventPipeline.apply_event(state, %Events.CeaseToExist{object_id: stack_oid})

    lki_snap =
      Enum.find_value(cease_events, fn
        %Events.CeaseToExist{object_id: ^stack_oid, lki_snapshot: snap} -> snap
        _ -> nil
      end) || Map.get(next_state.lki, stack_oid)

    controller_id = Map.get(ctx, :controller_id) || (lki_snap && lki_snap.controller_id)

    {next_state, res_events} =
      EventPipeline.apply_event(next_state, %Events.ResolveAbility{
        player_id: controller_id,
        object_id: stack_oid,
        ability_id: Map.get(ctx, :ability_id),
        line: Map.get(ctx, :line),
        lki_snapshot: lki_snap,
        fizzled?: Map.get(ctx, :fizzled?, false)
      })

    all_events = events ++ cease_events ++ res_events

    if Map.get(ctx, :mandatory_trigger?, false) do
      Preme.SBA.check_and_continue(
        next_state,
        all_events,
        {__MODULE__, :after_mandatory_trigger_sba, %{}}
      )
    else
      Turn.grant_priority_with_sba(next_state, next_state.active_player_id, all_events)
    end
  end

  @doc false
  def after_mandatory_trigger_sba(%GameState{status: :finished} = state, _ctx, events, _any_sba?),
    do: {:ok, state, events}

  def after_mandatory_trigger_sba(%GameState{} = state, _ctx, events, _any_sba?) do
    case check_mandatory_loop(state) do
      {:draw, next_state} ->
        {end_state, end_evs} =
          EventPipeline.apply_event(next_state, %Events.GameEnded{outcome: :draw})

        {:ok, end_state, events ++ end_evs}

      {:continue, next_state} ->
        priority_pid =
          if Map.fetch!(next_state.players, next_state.active_player_id).lost? do
            GameState.next_player(next_state, next_state.active_player_id)
          else
            next_state.active_player_id
          end

        granted = %{
          next_state
          | priority_player_id: priority_pid,
            passed_priority: MapSet.new()
        }

        {:ok, granted, events}
    end
  end

  # CR 104.4b / CR 733.4–733.5: Detect unstoppable mandatory trigger loops after SBAs and
  # trigger stacking. Never gates on whether players hold legal non-pass actions (CR 733.5),
  # and only draws monotonic life-drift cycles when every losing player has `cant_lose` and
  # no active life-threshold static condition on the board can still flip.
  defp check_mandatory_loop(%GameState{} = state) do
    if Zones.ids(state, :stack) == [] do
      {:continue, %{state | mandatory_loop_tracker: nil}}
    else
      sig = mandatory_loop_signature(state)
      lives = Map.new(state.players, fn {pid, p} -> {pid, p.life} end)
      tracker = state.mandatory_loop_tracker || %{}
      advance_mandatory_loop_tracker(state, tracker, sig, lives, Map.get(tracker, sig))
    end
  end

  defp advance_mandatory_loop_tracker(state, tracker, sig, lives, nil) do
    next_tracker = Map.put(tracker, sig, %{count: 1, prev_lives: lives, last_deltas: nil})
    {:continue, %{state | mandatory_loop_tracker: next_tracker}}
  end

  defp advance_mandatory_loop_tracker(
         state,
         tracker,
         sig,
         lives,
         %{count: count, prev_lives: prev_lives, last_deltas: last_deltas}
       ) do
    deltas = Map.new(lives, fn {pid, l} -> {pid, l - Map.get(prev_lives, pid, l)} end)
    new_count = if last_deltas == nil or deltas == last_deltas, do: count + 1, else: 1

    next_tracker =
      Map.put(tracker, sig, %{count: new_count, prev_lives: lives, last_deltas: deltas})

    next_state = %{state | mandatory_loop_tracker: next_tracker}

    if new_count >= 3 and unstoppable_life_drift?(next_state, lives, deltas) do
      {:draw, next_state}
    else
      {:continue, next_state}
    end
  end

  defp mandatory_loop_signature(%GameState{} = state) do
    chars_map = Characteristics.all(state)

    bf =
      state
      |> Zones.ids(:battlefield)
      |> Enum.map(fn oid ->
        obj = Map.fetch!(state.objects, oid)
        ctrl = Map.fetch!(chars_map, oid).controller_id

        {obj.entity_id, ctrl, obj.tapped?, obj.counters, obj.damage_marked, obj.attached_to}
      end)
      |> Enum.sort()

    stack =
      state
      |> Zones.ids(:stack)
      |> Enum.map(fn oid ->
        obj = Map.fetch!(state.objects, oid)
        ctrl = Map.fetch!(chars_map, oid).controller_id
        sd = obj.stack_data || %{}

        {obj.kind, Map.get(sd, :kind), Map.get(sd, :source_entity_id), Map.get(sd, :ability_id),
         ctrl, Map.get(sd, :targets, %{})}
      end)

    player_states =
      Enum.map(state.turn_order, fn pid ->
        player = Map.fetch!(state.players, pid)

        {pid, length(Zones.ids(state, {:hand, pid})), length(Zones.ids(state, {:graveyard, pid})),
         length(Zones.ids(state, {:library, pid})), player.lost?, player.counters,
         ManaPool.to_map(player.mana_pool)}
      end)

    effects =
      Enum.map(state.continuous_effects, fn eff ->
        {eff.source_object_id, eff.controller_id, eff.duration, eff.filter,
         eff.affected_object_ids, eff.modifications}
      end)

    delayed =
      Enum.map(state.delayed_triggers, fn dt ->
        {dt.controller_id, dt.event, dt.expires, dt.tracked_object_ids}
      end)

    exile_count = length(Zones.ids(state, :exile))

    {state.active_player_id, state.phase, state.step, bf, stack, player_states, exile_count,
     effects, delayed}
  end

  defp unstoppable_life_drift?(state, lives, deltas) do
    %{chars: chars_map, rules: rules} = Layers.evaluate_snapshot(state)

    negative_protected? =
      Enum.all?(deltas, fn {pid, d} ->
        d >= 0 or RuleEffects.cant_lose?(rules, pid)
      end)

    negative_protected? and not any_life_threshold_can_flip?(state, chars_map, lives, deltas)
  end

  defp any_life_threshold_can_flip?(state, chars_map, lives, deltas) do
    state
    |> Zones.ids(:battlefield)
    |> Enum.any?(fn oid ->
      chars = Map.fetch!(chars_map, oid)
      ctrl = chars.controller_id
      life = Map.get(lives, ctrl, 0)
      delta = Map.get(deltas, ctrl, 0)
      starting = Map.fetch!(state.players, ctrl).starting_life

      delta != 0 and
        Enum.any?(chars.abilities, fn
          %{kind: :static, condition: cond_expr} when not is_nil(cond_expr) ->
            cond_life_threshold_can_flip?(cond_expr, life, delta, starting)

          %{kind: :static_group, statics: subs} when is_list(subs) ->
            Enum.any?(
              subs,
              &cond_life_threshold_can_flip?(Map.get(&1, :condition), life, delta, starting)
            )

          _ ->
            false
        end)
    end)
  end

  defp cond_life_threshold_can_flip?(
         {:cmp, _op, {:life_total, :controller}, rhs},
         life,
         delta,
         starting
       ) do
    case resolve_life_threshold_value(rhs, starting) do
      {:ok, n} -> (delta > 0 and life <= n) or (delta < 0 and life >= n)
      :error -> true
    end
  end

  defp cond_life_threshold_can_flip?(
         {:cmp, _op, lhs, {:life_total, :controller}},
         life,
         delta,
         starting
       ) do
    case resolve_life_threshold_value(lhs, starting) do
      {:ok, n} -> (delta > 0 and life <= n) or (delta < 0 and life >= n)
      :error -> true
    end
  end

  defp cond_life_threshold_can_flip?({op, list}, life, delta, starting)
       when op in [:and, :or] and is_list(list) do
    Enum.any?(list, &cond_life_threshold_can_flip?(&1, life, delta, starting))
  end

  defp cond_life_threshold_can_flip?({:not, inner}, life, delta, starting),
    do: cond_life_threshold_can_flip?(inner, life, delta, starting)

  defp cond_life_threshold_can_flip?(_, _life, _delta, _starting), do: false

  defp resolve_life_threshold_value(n, _starting) when is_integer(n), do: {:ok, n}
  defp resolve_life_threshold_value({:starting_life, :controller}, starting), do: {:ok, starting}

  defp resolve_life_threshold_value({:add, a, b}, starting) do
    with {:ok, va} <- resolve_life_threshold_value(a, starting),
         {:ok, vb} <- resolve_life_threshold_value(b, starting),
         do: {:ok, va + vb}
  end

  defp resolve_life_threshold_value({:sub, a, b}, starting) do
    with {:ok, va} <- resolve_life_threshold_value(a, starting),
         {:ok, vb} <- resolve_life_threshold_value(b, starting),
         do: {:ok, va - vb}
  end

  defp resolve_life_threshold_value(_, _starting), do: :error

  defp resolve_spell(
         %GameState{} = state,
         %GameObject{object_id: top_oid, stack_data: sd} = obj,
         prior_events
       ) do
    chars = Characteristics.get!(state, top_oid)
    controller_id = chars.controller_id

    # CR 608.2b: Revalidate all targets; if all are illegal, spell doesn't resolve
    # and goes directly to owner's graveyard (never entering battlefield for Auras).
    case Targeting.revalidate_targets(state, obj) do
      :fizzled when obj.bestowed? ->
        # CR 702.103e / CR 608.3b: A bestowed spell whose target became illegal ceases to be
        # bestowed and resolves onto `:battlefield` as an Enchantment Creature instead of fizzling.
        updated_obj = %{obj | bestowed?: false, stack_data: Map.put(sd || %{}, :targets, %{})}
        updated_state = %{state | objects: Map.put(state.objects, top_oid, updated_obj)}
        recomputed_chars = Characteristics.get!(updated_state, top_oid)

        resolve_permanent_spell(
          updated_state,
          updated_obj,
          recomputed_chars,
          controller_id,
          %{},
          prior_events
        )

      :fizzled ->
        move = %Events.MoveZone{
          object_id: top_oid,
          to: {:graveyard, obj.owner_id},
          controller_id: obj.owner_id,
          reason: :fizzled,
          position: :top
        }

        # CR 616.1: the card's move may face a replacement choice.
        EventPipeline.apply_all_and_continue(
          state,
          [move],
          {__MODULE__, :after_spell_moved, %{}},
          prior_events
        )

      reval ->
        {valid_targets, illegal_targets} = unpack_revalidation(reval)

        if Enum.any?(chars.types, &(&1 in @permanent_types)) do
          resolve_permanent_spell(state, obj, chars, controller_id, valid_targets, prior_events)
        else
          # CR 608.2c / CR 608.2m: Execute instant/sorcery spell instructions, then
          # move the spell card from :stack to owner's graveyard.
          sd_map = sd || %{}

          vm_ctx = %{
            controller_id: controller_id,
            stack_object_id: top_oid,
            source_object_id: top_oid,
            source_entity_id: obj.entity_id,
            source_name: chars.name,
            line: 1,
            # The spell's normalized text: an effect it creates carries it (CR 616.1).
            text: spell_text(chars),
            targets: valid_targets,
            illegal_targets: illegal_targets,
            divisions: Map.get(sd_map, :divisions, %{}),
            kicked?: Map.get(sd_map, :kicked?, false),
            was_foretold?: Map.get(sd_map, :was_foretold?, false),
            cast_from_zone: Map.get(sd_map, :cast_from_zone),
            convoked_by: Map.get(sd_map, :convoked_by, []),
            snow_mana_spent: Map.get(sd_map, :snow_mana_spent, 0),
            x_value: Map.get(sd_map, :x_value),
            sacrificed_cost_objects: Map.get(sd_map, :sacrificed_cost_objects, []),
            prior_events: prior_events
          }

          VM.run(
            state,
            Map.get(sd_map, :effect),
            vm_ctx,
            {__MODULE__, :finish_resolve_spell,
             %{
               stack_oid: top_oid,
               owner_id: obj.owner_id,
               controller_id: controller_id,
               entity_id: obj.entity_id
             }}
          )
        end
    end
  end

  @doc false
  def after_permanent_spell_enters(
        %GameState{} = state,
        %{controller_id: controller_id, stack_oid: stack_oid, entity_id: entity_id} = ctx,
        events
      ) do
    # CR 303.4g / CR 608.3b: If a permanent spell (e.g. a copy effect that became an Aura)
    # could not enter the battlefield because no legal host existed, it remains on `:stack`
    # and must now be put into its owner's graveyard instead of entering the battlefield.
    case Map.get(state.objects, stack_oid) do
      %GameObject{zone: :stack, owner_id: owner_id} ->
        move = %Events.MoveZone{
          object_id: stack_oid,
          to: {:graveyard, owner_id},
          controller_id: owner_id,
          reason: :resolve_spell,
          position: :top
        }

        EventPipeline.apply_all_and_continue(
          state,
          [move],
          {__MODULE__, :after_spell_moved,
           %{
             resolved: %{stack_oid: stack_oid, controller_id: controller_id, entity_id: entity_id}
           }},
          events
        )

      _ ->
        do_after_permanent_spell_enters(state, ctx, events)
    end
  end

  defp do_after_permanent_spell_enters(
         %GameState{} = state,
         %{controller_id: controller_id, stack_oid: stack_oid, entity_id: entity_id} = ctx,
         events
       ) do
    new_oid =
      Enum.find_value(events, fn
        %Events.MoveZone{object_id: ^stack_oid, new_object_id: noid} -> noid
        _ -> nil
      end)

    entered_bf_oid =
      Enum.find_value(events, fn
        %Events.MoveZone{object_id: ^stack_oid, to: :battlefield, new_object_id: noid} -> noid
        _ -> nil
      end)

    {state, dt_events} =
      if Map.get(ctx, :cast_with_self_flash_sac?, false) and is_integer(entered_bf_oid) do
        spell_name = Map.get(ctx, :spell_name)

        dt = %DelayedTrigger{
          controller_id: Map.get(ctx, :caster_id, controller_id),
          source_object_id: entered_bf_oid,
          source_entity_id: entity_id,
          source_name: spell_name,
          line: nil,
          text:
            "Sacrifice #{spell_name || "this permanent"} at the beginning of the next cleanup step.",
          event: {:step_begins, :cleanup},
          filter: :any,
          tracked_object_ids: [entered_bf_oid],
          effect: {:sacrifice_by_controller, {:tracked, 0}},
          once?: true,
          expires: :never
        }

        EventPipeline.apply_event(state, %Events.CreateDelayedTrigger{delayed_trigger: dt})
      else
        {state, []}
      end

    {state, dash_dt_events} =
      if Map.get(ctx, :dashed?, false) and is_integer(entered_bf_oid) do
        spell_name = Map.get(ctx, :spell_name)

        dt = %DelayedTrigger{
          controller_id: Map.get(ctx, :caster_id, controller_id),
          source_object_id: entered_bf_oid,
          source_entity_id: entity_id,
          source_name: spell_name,
          line: nil,
          text:
            "Return #{spell_name || "this permanent"} to its owner's hand at the beginning of the next end step.",
          event: {:step_begins, :end_step},
          filter: :any,
          tracked_object_ids: [entered_bf_oid],
          effect: {:move_zone, {:tracked, 0}, :hand, %{from: :battlefield, reason: :dash}},
          once?: true,
          expires: :never
        }

        EventPipeline.apply_event(state, %Events.CreateDelayedTrigger{delayed_trigger: dt})
      else
        {state, []}
      end

    {state, res_events} =
      EventPipeline.apply_event(state, %Events.ResolveSpell{
        player_id: controller_id,
        object_id: stack_oid,
        new_object_id: new_oid,
        entity_id: entity_id
      })

    Turn.grant_priority_with_sba(
      state,
      state.active_player_id,
      events ++ dt_events ++ dash_dt_events ++ res_events
    )
  end

  @doc false
  def finish_resolve_spell(
        %GameState{} = state,
        %{
          stack_oid: stack_oid,
          owner_id: owner_id,
          controller_id: controller_id,
          entity_id: entity_id
        },
        events
      ) do
    # CR 608.2m: Put the resolving instant/sorcery into its owner's graveyard as the final
    # step of resolution (if it is still on the stack). CR 616.1: the move may face a
    # replacement choice, so it goes through the pausable pipeline.
    case Map.get(state.objects, stack_oid) do
      %GameObject{zone: :stack} ->
        move = %Events.MoveZone{
          object_id: stack_oid,
          to: {:graveyard, owner_id},
          controller_id: owner_id,
          reason: :resolve_spell,
          position: :top
        }

        EventPipeline.apply_all_and_continue(
          state,
          [move],
          {__MODULE__, :after_spell_moved,
           %{
             resolved: %{stack_oid: stack_oid, controller_id: controller_id, entity_id: entity_id}
           }},
          events
        )

      _ ->
        {state, res_evs} =
          EventPipeline.apply_event(state, %Events.ResolveSpell{
            player_id: controller_id,
            object_id: stack_oid,
            new_object_id: nil,
            entity_id: entity_id
          })

        Turn.grant_priority_with_sba(state, state.active_player_id, events ++ res_evs)
    end
  end

  @doc false
  def after_spell_moved(%GameState{} = state, %{resolved: resolved}, events) do
    new_oid =
      Enum.find_value(events, fn
        %Events.MoveZone{object_id: oid, new_object_id: noid} when oid == resolved.stack_oid ->
          noid

        _ ->
          nil
      end)

    {state, res_evs} =
      EventPipeline.apply_event(state, %Events.ResolveSpell{
        player_id: resolved.controller_id,
        object_id: resolved.stack_oid,
        new_object_id: new_oid,
        entity_id: resolved.entity_id
      })

    Turn.grant_priority_with_sba(state, state.active_player_id, events ++ res_evs)
  end

  def after_spell_moved(%GameState{} = state, _ctx, events) do
    Turn.grant_priority_with_sba(state, state.active_player_id, events)
  end

  # --- Helpers ---

  defp spell_text(%Characteristics{abilities: abilities}) do
    case for(
           %{kind: :spell} = ab <- Enum.sort_by(abilities, &Map.get(&1, :line, 1)),
           do: Map.get(ab, :text)
         ) do
      [] -> nil
      texts -> if Enum.any?(texts, &is_nil/1), do: nil, else: Enum.join(texts, "\n")
    end
  end

  defp build_spell_plan(
         %Characteristics{subtypes: subtypes, abilities: abilities},
         %GameObject{base: %CardDefinition{layout: "split", faces: [f1, f2]}},
         :both
       ) do
    with {:ok, aura_specs} <- aura_target_specs(subtypes, abilities) do
      base_plan = extract_spell_cost_plan(abilities)

      left_abs =
        f1.abilities
        |> Enum.filter(&(&1.kind == :spell))
        |> Enum.sort_by(&Map.get(&1, :line, 1))

      right_abs =
        f2.abilities
        |> Enum.filter(&(&1.kind == :spell))
        |> Enum.sort_by(&Map.get(&1, :line, 1))

      left_slot_count = Enum.reduce(left_abs, 0, &(length(Map.get(&1, :targets, [])) + &2))
      plan = attach_spell_abilities(base_plan, aura_specs, left_abs ++ right_abs)

      all_sids =
        plan.target_specs
        |> Enum.reject(&(&1.id == :enchant))
        |> Enum.map(& &1.id)

      {left_sids, right_sids} = Enum.split(all_sids, left_slot_count)

      face_slots = [
        %{face: 1, slot_ids: left_sids},
        %{face: 2, slot_ids: right_sids}
      ]

      {:ok, Map.put(plan, :face_slots, face_slots)}
    end
  end

  defp build_spell_plan(%Characteristics{subtypes: subtypes, abilities: abilities}, _obj, _face) do
    with {:ok, aura_specs} <- aura_target_specs(subtypes, abilities) do
      base_plan = extract_spell_cost_plan(abilities)

      spell_abilities =
        abilities
        |> Enum.filter(&(&1.kind == :spell))
        |> Enum.sort_by(&Map.get(&1, :line, 1))

      {:ok, attach_spell_abilities(base_plan, aura_specs, spell_abilities)}
    end
  end

  defp extract_spell_cost_plan(abilities) do
    kicker_cost =
      Enum.find_value(abilities, fn
        %{kind: :kicker, cost: cost} -> cost
        _ -> nil
      end)

    buyback_cost =
      Enum.find_value(abilities, fn
        %{kind: :buyback, cost: cost} -> cost
        _ -> nil
      end)

    additional_abs =
      abilities
      |> Enum.filter(&(&1.kind == :additional_cost))
      |> Enum.sort_by(&Map.get(&1, :line, 1))

    mandatory_additional_costs =
      Enum.flat_map(additional_abs, fn
        %{cost: cost} when is_list(cost) -> cost
        _ -> []
      end)

    choice_additional_costs =
      Enum.filter(additional_abs, fn
        %{choice: choices} when is_list(choices) and choices != [] -> true
        _ -> false
      end)

    self_reductions =
      abilities
      |> Enum.filter(&(&1.kind == :cost_reduction))
      |> Enum.sort_by(&Map.get(&1, :line, 1))

    %{
      kicker_cost: kicker_cost,
      buyback_cost: buyback_cost,
      mandatory_additional_costs: mandatory_additional_costs,
      choice_additional_costs: choice_additional_costs,
      self_reductions: self_reductions
    }
  end

  defp aura_target_specs(subtypes, abilities) do
    if "Aura" in subtypes do
      build_aura_target_specs(abilities)
    else
      {:ok, []}
    end
  end

  # CR 702.5c: If an Aura has multiple enchant abilities, its target must match all of them.
  defp build_aura_target_specs(abilities) do
    case for(%{kind: :enchant, filter: filter} <- abilities, do: filter) do
      [] -> {:error, :missing_enchant_ability}
      [single] -> {:ok, [%TargetSpec{id: :enchant, filter: single, count: 1}]}
      many -> {:ok, [%TargetSpec{id: :enchant, filter: {:and, many}, count: 1}]}
    end
  end

  defp attach_spell_abilities(base_plan, aura_specs, spell_abilities) do
    case Enum.find_index(spell_abilities, &(Map.get(&1, :modes, []) != [])) do
      idx when is_integer(idx) ->
        {prefix_abilities, [modal_ab | suffix_abilities]} = Enum.split(spell_abilities, idx)
        {non_modal_specs, _} = compose_spell_abilities(prefix_abilities ++ suffix_abilities)

        Map.merge(base_plan, %{
          modes: modal_ab.modes,
          mode_count: Map.get(modal_ab, :mode_count, 1),
          allow_repeat_modes?: Map.get(modal_ab, :allow_repeat_modes?, false),
          aura_specs: aura_specs,
          prefix_abilities: prefix_abilities,
          suffix_abilities: suffix_abilities,
          target_specs: aura_specs ++ non_modal_specs,
          effect: nil
        })

      nil ->
        {spell_specs, effects} = compose_spell_abilities(spell_abilities)

        Map.merge(base_plan, %{
          modes: [],
          mode_count: nil,
          allow_repeat_modes?: false,
          aura_specs: aura_specs,
          prefix_abilities: [],
          suffix_abilities: [],
          target_specs: aura_specs ++ spell_specs,
          effect: combine_spell_effects(effects)
        })
    end
  end

  defp combine_spell_effects([]), do: nil
  defp combine_spell_effects([single]), do: single
  defp combine_spell_effects(many), do: {:seq, many}

  defp compose_spell_abilities(spell_abilities) do
    {rev_specs, rev_effects, _next_idx} =
      Enum.reduce(spell_abilities, {[], [], 0}, fn ab, {acc_specs, acc_effs, idx} ->
        {line_specs, slot_remap, next_idx} =
          remap_ability_target_slots(Map.get(ab, :targets, []), idx)

        remapped_specs =
          Enum.map(line_specs, fn %TargetSpec{filter: filter} = spec ->
            %{spec | filter: TargetSpec.remap_slots(filter, slot_remap)}
          end)

        remapped_eff = TargetSpec.remap_slots(ab.effect, slot_remap)
        {Enum.reverse(remapped_specs, acc_specs), [remapped_eff | acc_effs], next_idx}
      end)

    {Enum.reverse(rev_specs), Enum.reverse(rev_effects)}
  end

  defp remap_ability_target_slots(specs, start_idx) do
    Enum.reduce(specs, {[], %{}, start_idx}, fn %TargetSpec{id: old_id} = spec,
                                                {s_acc, r_acc, cur_idx} ->
      new_id = spell_slot_id!(cur_idx)
      {s_acc ++ [%{spec | id: new_id}], Map.put(r_acc, old_id, new_id), cur_idx + 1}
    end)
  end

  defp shift_mode_slots(mode_slots, 0), do: mode_slots

  defp shift_mode_slots(mode_slots, offset) when is_integer(offset) and offset > 0 do
    slot_pool = TargetSpec.slot_ids()

    Enum.map(mode_slots, fn %{slot_ids: sids} = entry ->
      shifted =
        Enum.map(sids, fn sid ->
          idx = Enum.find_index(slot_pool, &(&1 == sid))
          spell_slot_id!(idx + offset)
        end)

      %{entry | slot_ids: shifted}
    end)
  end

  defp spell_slot_id!(idx) do
    slot_ids = TargetSpec.slot_ids()

    case Enum.at(slot_ids, idx) do
      nil ->
        raise ArgumentError, "spell has more than #{length(slot_ids)} target slots"

      slot_id ->
        slot_id
    end
  end

  defp unpack_revalidation(:no_targets), do: {%{}, %{}}
  defp unpack_revalidation({:ok, valid, illegal}), do: {valid, illegal}

  defp update_stack_data(%GameState{} = state, stack_oid, fun) do
    case Map.fetch(state.objects, stack_oid) do
      {:ok, %GameObject{stack_data: sd} = obj} when is_map(sd) ->
        %{state | objects: Map.put(state.objects, stack_oid, %{obj | stack_data: fun.(sd)})}

      _ ->
        state
    end
  end

  defp undo_remove_stack_ability(%GameState{} = state, stack_oid) do
    case Map.fetch(state.objects, stack_oid) do
      {:ok, %GameObject{zone: :stack}} ->
        zones = Map.update!(state.zones, :stack, &List.delete(&1, stack_oid))
        objects = Map.delete(state.objects, stack_oid)
        %{state | zones: zones, objects: objects}

      _ ->
        state
    end
  end

  defp put_ability_on_stack(state, player_id, source_obj, source_chars, ability) do
    line = Map.get(ability, :line, 1)
    hidden_zone? = not Zones.public?(source_obj.zone)
    {state, reveal_events} = maybe_reveal_hidden_activation_source(state, source_obj)

    stack_data = %{
      kind: :ability,
      source_object_id: source_obj.object_id,
      source_entity_id: source_obj.entity_id,
      source_zone: source_obj.zone,
      source_name: source_chars.name,
      source_revealed?: hidden_zone?,
      ability_id: ability.id,
      line: line,
      from_object_id: Map.get(ability, :from_object_id),
      from_entity_id: Map.get(ability, :from_entity_id),
      from_line: Map.get(ability, :from_line),
      text: Map.get(ability, :text),
      x_value: nil,
      hybrid_choice: nil,
      chosen_modes: [],
      mode_labels: %{},
      mode_slots: nil,
      target_specs: Map.get(ability, :targets, []),
      targets: %{},
      divisions: %{},
      effect: ability.effect,
      controller_id: player_id
    }

    ev = %Events.PutAbilityOnStack{
      player_id: player_id,
      source_object_id: source_obj.object_id,
      source_entity_id: source_obj.entity_id,
      definition_id: source_obj.definition_id,
      ability_id: ability.id,
      line: line,
      stack_data: stack_data
    }

    {next_state, [done_ev | _] = put_events} = EventPipeline.apply_event(state, ev)
    {done_ev.stack_object_id, next_state, reveal_events ++ put_events}
  end

  # CR 602.2a / CR 605.3b / CR 701.20a: Activating an ability from a hidden zone reveals
  # the card to all players from the time the ability is announced until it leaves the stack.
  defp maybe_reveal_hidden_activation_source(
         state,
         %GameObject{zone: zone, entity_id: eid}
       )
       when is_integer(eid) do
    if Zones.public?(zone) do
      {state, []}
    else
      reveal_ev = %Events.CardsShown{
        entity_ids: [eid],
        viewers: state.turn_order,
        reason: :reveal,
        from_library?: match?({:library, _}, zone)
      }

      EventPipeline.apply_event(state, reveal_ev)
    end
  end

  defp maybe_reveal_hidden_activation_source(state, _source_obj), do: {state, []}

  defp prepend_step_events(result, []), do: result
  defp prepend_step_events({:ok, st, evs}, prefix), do: {:ok, st, prefix ++ evs}

  defp prepend_step_events({:awaiting_input, pid, pr, st, evs}, prefix),
    do: {:awaiting_input, pid, pr, st, prefix ++ evs}

  defp prepend_step_events(other, _prefix), do: other

  defp ensure_castable_card(%Characteristics{types: types}) do
    if :land in types, do: {:error, :cannot_cast_land}, else: :ok
  end

  # CR 205.4e: A player can't cast a legendary instant or sorcery spell unless they
  # control a legendary creature or a legendary planeswalker on the battlefield.
  @doc false
  def ensure_legendary_spell_restriction(state, player_id, %Characteristics{} = chars, chars_map) do
    legendary_spell? =
      :legendary in chars.supertypes and
        (:instant in chars.types or :sorcery in chars.types)

    if not legendary_spell? or controls_legendary_creature_or_pw?(state, player_id, chars_map) do
      :ok
    else
      {:error, :legendary_spell_requires_legendary_creature_or_planeswalker}
    end
  end

  defp controls_legendary_creature_or_pw?(state, player_id, chars_map) do
    cm = chars_map || Characteristics.all(state)

    state
    |> Zones.ids(:battlefield)
    |> Enum.any?(fn oid ->
      case Map.get(cm, oid) do
        %Characteristics{controller_id: ^player_id, supertypes: sus, types: types} ->
          :legendary in sus and (:creature in types or :planeswalker in types)

        _ ->
          false
      end
    end)
  end

  defp ensure_max_spell_mv(%Characteristics{mana_value: mv}, %{max_spell_mv: max_mv})
       when is_integer(max_mv) do
    if mv <= max_mv, do: :ok, else: {:error, :mana_value_too_high}
  end

  defp ensure_max_spell_mv(_chars, _opts), do: :ok

  defp ensure_spell_filter(obj, chars, player_id, %{spell_filter: filter})
       when not is_nil(filter) and filter != :any do
    pred_ctx = Predicate.context_for_object(obj, %{controller_id: player_id})

    if Predicate.matches_object?(chars, Predicate.normalize(filter), pred_ctx) do
      :ok
    else
      {:error, :spell_filter_mismatch}
    end
  end

  defp ensure_spell_filter(_obj, _chars, _player_id, _opts), do: :ok

  @doc false
  @spec candidate_cast_actions(
          GameState.t(),
          term(),
          GameObject.t(),
          Characteristics.t(),
          Layers.snapshot()
        ) :: [{:cast_spell, GameObject.object_id(), map()}]
  def candidate_cast_actions(%GameState{} = state, player_id, %GameObject{} = obj, chars, snap) do
    faces =
      cond do
        obj.base.layout == "split" and obj.zone == {:hand, player_id} and
            MapSet.member?(chars.keywords, :fuse) ->
          [1, 2, :both]

        obj.base.layout in ["adventure", "modal_dfc", "split"] ->
          [1, 2]

        true ->
          [1]
      end

    face_up_actions =
      Enum.flat_map(faces, fn face ->
        f_chars = stack_face_characteristics(obj, chars, face)
        opts = %{snapshot: snap, face: face}

        with :ok <- ensure_castable_card(f_chars),
             :ok <- ensure_legendary_spell_restriction(state, player_id, f_chars, snap.chars),
             {:ok, plans} <- CastPlans.available(state, player_id, obj, f_chars, opts) do
          Enum.map(plans, &cast_action_for_plan(obj.object_id, &1, face))
        else
          _ -> []
        end
      end)

    face_down_actions =
      face_down_cast_kinds_for_chars(chars)
      |> Enum.flat_map(fn kind ->
        fd_chars = face_down_cast_characteristics(chars, kind)
        opts = %{snapshot: snap, face: 1, using: kind, face_down_cast_kind: kind}

        case CastPlans.available(state, player_id, obj, fd_chars, opts) do
          {:ok, plans} -> Enum.map(plans, &cast_action_for_plan(obj.object_id, &1, 1))
          _ -> []
        end
      end)

    Enum.uniq(face_up_actions ++ face_down_actions)
  end

  defp cast_action_for_plan(oid, plan, face) do
    opts =
      %{using: plan.using}
      |> maybe_put_face_opt(face)
      |> put_plan_source_opts(plan)

    {:cast_spell, oid, opts}
  end

  defp maybe_put_face_opt(opts, 2), do: Map.put(opts, :face, 2)
  defp maybe_put_face_opt(opts, :both), do: Map.put(opts, :face, [1, 2])
  defp maybe_put_face_opt(opts, _face), do: opts

  defp put_plan_source_opts(opts, plan) do
    case Map.get(plan, :permission_source) do
      %{object_id: perm_oid} = ps when is_integer(perm_oid) ->
        opts |> Map.put(:with, perm_oid) |> maybe_put_as_opt(ps[:as_type])

      %{as_type: as_type} ->
        maybe_put_as_opt(opts, as_type)

      _ ->
        put_flash_source_opt(opts, Map.get(plan, :flash_source))
    end
  end

  defp maybe_put_as_opt(opts, as_type) when is_atom(as_type) and not is_nil(as_type),
    do: Map.put(opts, :as, as_type)

  defp maybe_put_as_opt(opts, _), do: opts

  defp put_flash_source_opt(opts, %{object_id: flash_oid}) when is_integer(flash_oid),
    do: Map.put(opts, :with, flash_oid)

  defp put_flash_source_opt(opts, _), do: opts

  @doc """
  CR 702.61a: True iff any spell currently on the stack has split second.
  """
  @spec split_second_on_stack?(GameState.t(), map() | nil) :: boolean()
  def split_second_on_stack?(%GameState{} = state, chars_map \\ nil) do
    state
    |> Zones.ids(:stack)
    |> Enum.any?(&stack_spell_has_split_second?(state, &1, chars_map))
  end

  defp stack_spell_has_split_second?(state, oid, chars_map) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: :stack, kind: kind} when kind in [:card, :copy] ->
        chars = lookup_stack_chars(state, oid, chars_map)
        not is_nil(chars) and MapSet.member?(chars.keywords, :split_second)

      _ ->
        false
    end
  end

  @doc """
  CR 702.61a: Returns `{:error, :split_second}` when a spell with split second is on the stack.
  """
  @spec ensure_no_split_second(GameState.t(), map() | nil) :: :ok | {:error, :split_second}
  def ensure_no_split_second(%GameState{} = state, chars_map \\ nil) do
    if split_second_on_stack?(state, chars_map), do: {:error, :split_second}, else: :ok
  end

  defp lookup_stack_chars(_state, oid, chars_map) when is_map(chars_map),
    do: Map.get(chars_map, oid)

  defp lookup_stack_chars(state, oid, nil) do
    case Characteristics.get(state, oid) do
      {:ok, chars} -> chars
      _ -> nil
    end
  end

  @doc false
  @spec quick_non_mana_ability_eligible?(
          GameState.t(),
          term(),
          GameObject.t(),
          Characteristics.t(),
          map(),
          Layers.snapshot()
        ) :: boolean()
  def quick_non_mana_ability_eligible?(state, player_id, obj, chars, ability, snapshot) do
    with :ok <- ensure_no_split_second(state, snapshot.chars),
         :ok <- ensure_ability_in_zone(obj, ability),
         :ok <- ensure_controller(chars, player_id),
         false <- RuleEffects.non_mana_name_blocked?(snapshot.rules, chars.names || [chars.name]),
         :ok <- ensure_not_unpayable_cost(ability.cost),
         :ok <- ensure_can_activate_ninjutsu(state, player_id, obj, ability, snapshot.chars),
         :ok <- check_activation_timing(state, player_id, ability),
         :ok <- check_activation_condition(state, player_id, obj, ability),
         :ok <- check_loyalty_limit(state, obj, ability),
         :ok <- check_max_per_turn(state, obj, ability),
         :ok <- check_activation_tap_legality(obj, chars, ability.cost),
         false <- :tap in ability.cost and obj.tapped? do
      true
    else
      _ -> false
    end
  end

  @doc false
  @spec quick_mana_ability_eligible?(
          GameState.t(),
          term(),
          GameObject.t(),
          Characteristics.t(),
          map(),
          term(),
          Layers.snapshot()
        ) :: boolean()
  def quick_mana_ability_eligible?(state, player_id, obj, chars, ability, mode, _snapshot) do
    with :ok <- check_not_locked_mana_ability(state, obj.object_id, ability.id),
         :ok <- ensure_ability_in_zone(obj, ability),
         :ok <- ensure_controller(chars, player_id),
         :ok <- check_mana_ability_timing(state, player_id, ability, mode),
         :ok <- check_activation_condition(state, player_id, obj, ability),
         :ok <- check_max_per_turn(state, obj, ability),
         :ok <- check_activation_tap_legality(obj, chars, ability.cost),
         false <- :tap in ability.cost and obj.tapped? do
      true
    else
      _ -> false
    end
  end

  defp ensure_not_blocked_by_name(state, %Characteristics{name: name, names: names}) do
    if RuleEffects.non_mana_name_blocked?(Characteristics.rule_effects(state), names || [name]) do
      {:error, :ability_blocked_by_name}
    else
      :ok
    end
  end

  defp check_mana_ability_window(
         %GameState{
           pending_prompt: %Prompt{player_id: pid, allow_mana_abilities?: true} = prompt
         } = state,
         pid
       ) do
    {:ok, {:prompt, PaymentResume.interrupt(state, prompt)}}
  end

  defp check_mana_ability_window(
         %GameState{status: :in_progress, pending_prompt: nil, priority_player_id: pid},
         pid
       ) do
    {:ok, :priority}
  end

  defp check_mana_ability_window(%GameState{pending_prompt: %Prompt{}}, _pid),
    do: {:error, :mana_abilities_not_allowed}

  defp check_mana_ability_window(_, _), do: {:error, :not_priority_player}

  defp check_not_locked_mana_ability(state, oid, ability_id) do
    if MapSet.member?(ActionFacts.locked_abilities(state.pending_prompt), {oid, ability_id}) do
      {:error, :cannot_activate_mana_ability_for_own_cost}
    else
      :ok
    end
  end

  # CR 605.3c: From the moment its activation begins until it has resolved, a mana ability
  # can't be activated again, whether to pay its own cost or a payment its effect asks for.
  # Activations it is nested in are unresolved too, so their locks carry over.
  defp locks_until_resolved(pre_action_state, oid, ability_id) do
    pre_action_state.pending_prompt
    |> ActionFacts.locked_abilities()
    |> MapSet.put({oid, ability_id})
  end

  defp ensure_ability_in_zone(%GameObject{zone: zone}, ability) do
    if Characteristics.functions_in_zone?(ability, Zones.zone_kind(zone)),
      do: :ok,
      else: {:error, :not_in_source_zone}
  end

  defp ensure_controller(%Characteristics{controller_id: pid}, pid), do: :ok
  defp ensure_controller(_, _), do: {:error, :not_controller}

  defp find_activated_ability(%Characteristics{abilities: abilities}, ability_id) do
    case Enum.find(abilities, &(&1.id == ability_id and &1.kind == :activated)) do
      nil -> {:error, {:unknown_ability, ability_id}}
      ability -> {:ok, ability}
    end
  end

  defp find_mana_ability(%Characteristics{abilities: abilities}, ability_id) do
    case Enum.find(abilities, &(&1.id == ability_id)) do
      nil ->
        {:error, {:unknown_ability, ability_id}}

      ability ->
        if Characteristics.mana_ability?(ability) do
          {:ok, ability}
        else
          {:error, :not_a_mana_ability}
        end
    end
  end

  defp remaining_slot_bounds(rest_specs) when is_list(rest_specs) do
    Enum.map(rest_specs, fn %TargetSpec{} = s ->
      {mn, mx} = TargetSpec.count_bounds(s)
      %{min: mn, max: mx}
    end)
  end

  @doc false
  def resolve_ability_mana_cost(cost, chars) when is_list(cost) do
    case CastCost.first_mana(cost) do
      :card_mana_cost ->
        case Map.get(chars, :mana_cost) do
          mc when is_map(mc) -> {:ok, mc}
          _ -> {:error, :unpayable_cost}
        end

      mc ->
        {:ok, mc}
    end
  end

  defp apply_cycling_cost_reductions_to_cost(state, player_id, ability, resolved_mc) do
    cond do
      Map.get(ability, :cycling?, false) and is_map(resolved_mc) and
          not ManaCost.zero?(resolved_mc) ->
        rules = Characteristics.rule_effects(state)
        RuleEffects.apply_cycling_cost_reductions(rules, player_id, resolved_mc)

      Map.get(ability, :ninjutsu?, false) and is_map(resolved_mc) and
          not ManaCost.zero?(resolved_mc) ->
        rules = Characteristics.rule_effects(state)
        RuleEffects.apply_ninjutsu_cost_reductions(rules, player_id, resolved_mc)

      true ->
        resolved_mc
    end
  end

  defp ensure_not_unpayable_cost(cost) when is_list(cost) do
    if :unpayable in cost, do: {:error, :unpayable_cost}, else: :ok
  end

  defp ensure_not_unpayable_cost(_), do: :ok

  defp ensure_can_activate_ninjutsu(state, player_id, _obj, ability, chars_map \\ nil) do
    if Map.get(ability, :ninjutsu?, false) do
      case CostCandidates.unblocked_attackers(state, player_id, MapSet.new(), chars_map) do
        [_ | _] -> :ok
        [] -> {:error, :no_unblocked_attacker}
      end
    else
      :ok
    end
  end

  defp maybe_record_ninjutsu_attack_target(state, stack_oid, ability, selected_cost_events) do
    with true <- Map.get(ability, :ninjutsu?, false) and state.combat != nil,
         oid when is_integer(oid) <- find_returned_cost_oid(selected_cost_events) do
      target = Map.get(state.combat.attackers, oid)
      defender = Map.get(state.combat.attacker_defenders, oid)

      update_stack_data(state, stack_oid, fn sd ->
        sd
        |> Map.put(:ninjutsu_attack_target, target)
        |> Map.put(:ninjutsu_attack_defender, defender)
      end)
    else
      _ -> state
    end
  end

  defp find_returned_cost_oid(selected_cost_events) do
    Enum.find_value(selected_cost_events, fn
      %Events.MoveZone{object_id: oid, reason: :cost, to: {:hand, _}} -> oid
      _ -> nil
    end)
  end

  defp ensure_can_cycle(state, player_id, ability) do
    if Map.get(ability, :cycling?, false) and
         not RuleEffects.can_cycle?(Characteristics.rule_effects(state), player_id) do
      {:error, :cant_cycle}
    else
      :ok
    end
  end

  @doc """
  CR 602.5 / CR 605.3a / CR 606.3: Returns the effective activation timing of an
  activated ability:
    * `:sorcery` — loyalty abilities (even when `:timing` is omitted) and
      abilities with `timing: :sorcery` (requires priority and sorcery timing);
    * `:instant` — untimed non-mana activated abilities and mana abilities with
      explicit `timing: :instant` (requires priority);
    * `:mana_window` — untimed mana abilities (playable with priority or during
      cost-payment windows).
  """
  @spec effective_activation_timing(map()) :: :sorcery | :instant | :mana_window
  def effective_activation_timing(ability) when is_map(ability) do
    cond do
      Characteristics.loyalty_ability?(ability) -> :sorcery
      Map.get(ability, :timing) == :sorcery -> :sorcery
      Map.get(ability, :timing) == :instant -> :instant
      Characteristics.mana_ability?(ability) -> :mana_window
      true -> :instant
    end
  end

  @doc """
  CR 606.3: Returns `:once_per_turn_per_permanent` for loyalty abilities (shared
  across all loyalty abilities of the same permanent) or `nil` otherwise.
  """
  @spec loyalty_ability_limit(map()) :: :once_per_turn_per_permanent | nil
  def loyalty_ability_limit(ability) when is_map(ability) do
    if Characteristics.loyalty_ability?(ability), do: :once_per_turn_per_permanent, else: nil
  end

  defp check_activation_timing(state, player_id, ability) do
    case effective_activation_timing(ability) do
      :sorcery -> Turn.sorcery_timing_check(state, player_id)
      _ -> :ok
    end
  end

  # CR 602.5d–e / CR 605.3a: Mana abilities with timing restrictions ("Activate only as a
  # sorcery" / "as an instant") require priority and, for sorcery timing, sorcery timing rules;
  # they cannot be activated during mid-cost / payment windows where the player lacks priority.
  defp check_mana_ability_timing(state, player_id, ability, mode) do
    case effective_activation_timing(ability) do
      :sorcery ->
        if mode != :priority do
          {:error, :sorcery_timing_requires_priority}
        else
          Turn.sorcery_timing_check(state, player_id)
        end

      :instant ->
        if mode != :priority do
          {:error, :instant_timing_requires_priority}
        else
          :ok
        end

      :mana_window ->
        :ok
    end
  end

  # CR 602.5 / CR 601.2e: "Activate only if ..." and "Activate only during your turn"
  # are checked strictly when activating the ability, never re-checked on resolution.
  defp check_activation_condition(state, player_id, obj, ability) do
    case Map.get(ability, :activation_condition) do
      nil ->
        :ok

      cond_expr ->
        if Eval.eval_bool(
             state,
             cond_expr,
             %{
               controller_id: player_id,
               source_object_id: obj.object_id,
               from_object_id: Map.get(ability, :from_object_id)
             },
             %{}
           ) do
          :ok
        else
          {:error, :activation_condition_not_met}
        end
    end
  end

  # CR 106.6 / CR 109.2c: Build spend_context for an activated ability from its source
  # object in any zone (falling back to LKI if the source left during 601.2g).
  @doc false
  @spec ability_spend_context(
          GameState.t(),
          Player.id(),
          GameObject.object_id() | nil,
          Layers.snapshot() | nil
        ) :: map()
  defdelegate ability_spend_context(state, player_id, src_oid, snapshot \\ nil),
    to: PaymentConstraints

  defp check_loyalty_limit(state, obj, ability) do
    if loyalty_ability_limit(ability) == :once_per_turn_per_permanent and
         TurnHistory.loyalty_activated?(state.turn_history, obj.object_id) do
      {:error, :loyalty_ability_already_activated}
    else
      :ok
    end
  end

  defp check_activation_tap_legality(obj, chars, cost) when is_list(cost) do
    if :tap in cost and Characteristics.summoning_sick_for?(obj, chars) do
      {:error, :summoning_sick}
    else
      :ok
    end
  end

  defp fetch_post_mana_source(state, player_id, src_oid, ability) do
    cost = Map.get(ability, :cost, [])

    case {GameState.fetch_object(state, src_oid), Characteristics.get(state, src_oid)} do
      {{:ok, obj}, {:ok, chars}} ->
        ensure_post_mana_controller(obj, chars, player_id, cost)

      _ ->
        fetch_post_mana_lki(state, src_oid, cost)
    end
  end

  defp cost_requires_controlled_live_source?(cost) when is_list(cost) do
    cost
    |> Enum.reject(
      &(&1 in [{:exile_from_graveyard, :self}, {:discard, :self}, :reveal_self_from_hand])
    )
    |> PaymentConstraints.requires_live_source?()
  end

  defp ensure_post_mana_controller(obj, chars, player_id, cost) do
    if cost_requires_controlled_live_source?(cost) do
      with :ok <- ensure_controller(chars, player_id), do: {:ok, obj, chars}
    else
      {:ok, obj, chars}
    end
  end

  defp fetch_post_mana_lki(state, src_oid, cost) do
    if PaymentConstraints.requires_live_source?(cost) do
      {:error, {:unknown_object, src_oid}}
    else
      case Map.get(state.lki, src_oid) do
        %Preme.LKI{characteristics: chars} = lki -> {:ok, lki, chars}
        _ -> {:error, {:unknown_object, src_oid}}
      end
    end
  end

  defp check_max_per_turn(state, obj, ability) do
    # CR 602.5b: "Activate only once" counts over the object's whole existence (it
    # follows the object across control changes; a new object, CR 400.7, starts afresh).
    case Map.get(ability, :max_per_object) do
      limit when is_integer(limit) and limit > 0 ->
        activations =
          case obj do
            %GameObject{activations: acts} -> acts
            _ -> %{}
          end

        if Map.get(activations, ability.id, 0) < limit,
          do: check_max_per_turn_only(state, obj, ability),
          else: {:error, :activation_limit_reached}

      _ ->
        check_max_per_turn_only(state, obj, ability)
    end
  end

  defp check_max_per_turn_only(state, obj, ability) do
    case Map.get(ability, :max_per_turn) do
      limit when is_integer(limit) and limit > 0 ->
        if TurnHistory.ability_activation_count(state.turn_history, obj.object_id, ability.id) <
             limit do
          :ok
        else
          {:error, :activation_limit_reached}
        end

      _ ->
        :ok
    end
  end

  defp record_mana_ability_limit(state, %{limits: [_ | _] = limits} = ctx) do
    ev = %Events.ActivateAbility{
      player_id: ctx.player_id,
      source_object_id: ctx.object_id,
      source_entity_id: ctx.entity_id,
      ability_id: ctx.ability_id,
      line: ctx.line,
      stack_object_id: nil,
      source_revealed?: Map.get(ctx, :source_revealed?, false),
      limits: limits
    }

    EventPipeline.apply_event(state, ev)
  end

  defp record_mana_ability_limit(state, _ctx), do: {state, []}

  @doc false
  @spec check_pre_mana_battlefield_costs(
          GameState.t(),
          Player.id(),
          Prompt.t() | nil,
          Layers.snapshot() | nil
        ) :: :ok | {:error, term()}
  def check_pre_mana_battlefield_costs(state, player_id, prompt, snapshot \\ nil),
    do: CostFeasibility.before_mana(state, player_id, prompt, snapshot)

  @doc false
  @spec solve_pending_cost_prompt(GameState.t(), Prompt.t(), keyword()) :: {:ok, term()} | :error
  def solve_pending_cost_prompt(state, prompt, opts \\ []),
    do: CostAssignment.solve(state, prompt, opts)

  defp non_mana_cost_element_events(:tap, _state, player_id, obj, _ability) do
    [%Events.TapPermanent{object_id: obj.object_id, player_id: player_id}]
  end

  defp non_mana_cost_element_events({:tap_object, :grantor}, _state, player_id, _obj, ability) do
    case Map.get(ability, :from_object_id) do
      oid when is_integer(oid) ->
        [%Events.TapPermanent{object_id: oid, player_id: player_id}]

      _ ->
        []
    end
  end

  defp non_mana_cost_element_events({:tap_objects, _pred, _count}, _state, _pid, _obj, _ability),
    do: []

  defp non_mana_cost_element_events({:tap_creatures_total_power, _n}, _state, _pid, _obj, _ab),
    do: []

  defp non_mana_cost_element_events({:return_to_hand, :self}, _state, _pid, obj, _ability) do
    [CostEvents.move(obj, :return)]
  end

  defp non_mana_cost_element_events({:exile, :self}, _state, _pid, obj, _ability) do
    [CostEvents.move(obj, :exile_permanent)]
  end

  defp non_mana_cost_element_events({:sacrifice, :self}, _state, _pid, obj, _ability) do
    [CostEvents.move(obj, :sacrifice)]
  end

  defp non_mana_cost_element_events({kind, _pred, _count}, _state, _pid, _obj, _ability)
       when kind in [
              :sacrifice,
              :return_to_hand,
              :exile_permanent,
              :exile_from_graveyard,
              :reveal_from_hand
            ],
       do: []

  defp non_mana_cost_element_events(
         {:add_counters_other, _pred, _kind, _count},
         _state,
         _pid,
         _obj,
         _ability
       ),
       do: []

  defp non_mana_cost_element_events({:exile_from_graveyard, :self}, _state, _pid, obj, _ability) do
    [CostEvents.move(obj, :exile_from_graveyard)]
  end

  # CR 118.3 / CR 614.16: Counter put on as a cost (`from_effect?: false`, so a
  # counter-doubling replacement does not apply to it).
  defp non_mana_cost_element_events(
         {:add_counters, :self, kind, n},
         _state,
         player_id,
         obj,
         _ability
       )
       when is_binary(kind) and is_integer(n) and n > 0 do
    [CostEvents.add_counter(obj.object_id, player_id, kind, n)]
  end

  defp non_mana_cost_element_events(
         {:remove_counters, :self, kind, n},
         _state,
         _player_id,
         obj,
         _ability
       )
       when is_binary(kind) and is_integer(n) and n > 0 do
    [%Events.RemoveCounter{object_id: obj.object_id, kind: kind, amount: n}]
  end

  defp non_mana_cost_element_events({:loyalty, delta}, _state, player_id, obj, _ability)
       when is_integer(delta) and delta > 0 do
    [CostEvents.add_counter(obj.object_id, player_id, "loyalty", delta)]
  end

  defp non_mana_cost_element_events({:loyalty, 0}, _state, _player_id, _obj, _ability), do: []

  defp non_mana_cost_element_events({:loyalty, delta}, _state, _player_id, obj, _ability)
       when is_integer(delta) and delta < 0 do
    [%Events.RemoveCounter{object_id: obj.object_id, kind: "loyalty", amount: -delta}]
  end

  defp non_mana_cost_element_events({:pay_life, n}, state, player_id, obj, _ability)
       when is_integer(n) and n > 0 do
    player = Map.fetch!(state.players, player_id)

    [
      %Events.LifeChange{
        player_id: player_id,
        delta: -n,
        new_life: player.life - n,
        reason: :cost,
        source_id: obj.object_id
      }
    ]
  end

  defp non_mana_cost_element_events({:pay_life, 0}, _state, _player_id, _obj, _ability), do: []

  defp non_mana_cost_element_events({:pay_energy, n}, _state, player_id, _obj, _ability)
       when is_integer(n) and n > 0 do
    [%Events.RemovePlayerCounter{player_id: player_id, kind: "energy", amount: n}]
  end

  defp non_mana_cost_element_events({:pay_energy, 0}, _state, _player_id, _obj, _ability), do: []

  defp non_mana_cost_element_events(:reveal_self_from_hand, state, _player_id, obj, _ability) do
    [
      %Events.CardsShown{
        entity_ids: [obj.entity_id],
        viewers: state.turn_order,
        reason: :reveal
      }
    ]
  end

  defp non_mana_cost_element_events(
         {:return_unblocked_attacker, _count},
         _state,
         _player_id,
         _obj,
         _ability
       ),
       do: []

  defp non_mana_cost_element_events({:mana, _}, _state, _player_id, _obj, _ability), do: []

  # CR 702.49a / CR 702.49c / CR 509.1h: Unblocked attacking creatures controlled by player_id
  # on the battlefield, using effective characteristics.
  # CR 401.5: Snapshot each player's top library object_id when an action begins; if the
  # top card changes before the action finishes, Projection hides the new top card.
  @doc false
  def freeze_library_tops(%GameState{frozen_library_tops: frozen} = state)
      when map_size(frozen) > 0,
      do: state

  def freeze_library_tops(%GameState{} = state) do
    tops =
      Map.new(state.turn_order, fn pid ->
        {pid, Zones.top(state, {:library, pid})}
      end)

    %{state | frozen_library_tops: tops}
  end

  @doc false
  @spec ability_self_cost_constraints(
          GameObject.object_id() | nil,
          map(),
          [term()],
          map()
        ) :: %{
          tap_excluded: MapSet.t(GameObject.object_id()),
          leave_excluded: MapSet.t(GameObject.object_id()),
          counter_reqs: %{optional(GameObject.object_id()) => true}
        }
  defdelegate ability_self_cost_constraints(src_oid, ability, ab_cost, pr_opts),
    to: PaymentConstraints,
    as: :source_constraints

  @doc false
  @spec non_mana_cost_conflict_oids(
          GameState.t(),
          Player.id(),
          GameObject.object_id() | nil,
          [term()],
          Layers.snapshot() | nil
        ) :: %{
          tap_or_leave: MapSet.t(GameObject.object_id()),
          leave: MapSet.t(GameObject.object_id()),
          counter_or_leave: MapSet.t(GameObject.object_id())
        }
  defdelegate non_mana_cost_conflict_oids(state, player_id, src_oid, post_costs, snapshot \\ nil),
    to: PaymentConstraints,
    as: :conflicts

  defp start_zero_mana_activation_costs(state, player_id, act_ctx, deferred_triggers, events) do
    with {:ok, obj, chars} <-
           fetch_post_mana_source(state, player_id, act_ctx.source_oid, act_ctx.ability),
         :ok <- check_loyalty_limit(state, obj, act_ctx.ability),
         :ok <- check_max_per_turn(state, obj, act_ctx.ability),
         :ok <-
           ActivationCost.validate(state, player_id, obj, chars, act_ctx.ability) do
      start_activate_object_costs(
        state,
        player_id,
        %{
          pre_action_state: act_ctx.pre_action_state,
          source_oid: act_ctx.source_oid,
          source_entity_id: act_ctx.source_entity_id,
          source_name: act_ctx.source_name,
          ability: act_ctx.ability,
          stack_oid: act_ctx.stack_oid,
          mana_alloc: nil,
          deferred_target_triggers: deferred_triggers,
          mana_abilities_activated: [],
          non_reversible?: Map.get(act_ctx, :non_reversible?, false),
          selected_cost_events: []
        },
        events
      )
    end
  end

  defp resolve_permanent_spell(
         state,
         %GameObject{} = obj,
         chars,
         controller_id,
         valid_targets,
         prior_events
       ) do
    is_aura? = "Aura" in chars.subtypes
    attached_to = if is_aura?, do: extract_aura_attachment(valid_targets), else: nil

    # CR 303.4d / CR 303.4g / CR 303.4i / CR 310.10: An Aura spell that can't attach (missing
    # enchant target, or also a creature or battle) goes to its owner's graveyard instead of
    # entering :battlefield.
    if is_aura? and (is_nil(attached_to) or Characteristics.unattachable?(chars.types)) do
      send_unattachable_aura_to_graveyard(state, obj, controller_id, prior_events)
    else
      enter_permanent_spell_onto_battlefield(
        state,
        obj,
        chars,
        controller_id,
        attached_to,
        prior_events
      )
    end
  end

  defp enter_permanent_spell_onto_battlefield(
         state,
         %GameObject{object_id: top_oid, stack_data: sd} = obj,
         chars,
         controller_id,
         attached_to,
         prior_events
       ) do
    sd_map = sd || %{}
    cast? = obj.kind == :card
    dashed? = Map.get(sd_map, :dashed?, false)

    move = %Events.MoveZone{
      object_id: top_oid,
      to: :battlefield,
      controller_id: controller_id,
      reason: :resolve_spell,
      position: :bottom,
      attached_to: attached_to,
      kicked?: Map.get(sd_map, :kicked?, false),
      bestowed?: obj.bestowed?,
      x_value: Map.get(sd_map, :x_value),
      # CR 614.1c / CR 707.10: Only card spells on `:stack` were cast (not spell copies).
      cast?: cast?,
      cast_from_own_hand?: cast? and Map.get(sd_map, :cast_from_own_hand?, false),
      meta: %{
        active_face: obj.active_face,
        face_down?: obj.face_down?,
        face_down_kind: obj.meta.face_down_kind,
        convoked_by: Map.get(sd_map, :convoked_by, []),
        entry_copy_payments: Map.get(sd_map, :entry_copy_payments, %{}),
        dashed?: dashed?,
        mana_types_spent: if(cast?, do: Map.get(sd_map, :mana_types_spent, []), else: []),
        snow_mana_spent: if(cast?, do: Map.get(sd_map, :snow_mana_spent, 0), else: 0)
      }
    }

    # CR 608.3a / CR 614.12a: entering may ask an "as enters" choice first.
    EventPipeline.apply_all_and_continue(
      state,
      [move],
      {__MODULE__, :after_permanent_spell_enters,
       %{
         controller_id: controller_id,
         caster_id: Map.get(sd_map, :caster_id, controller_id),
         stack_oid: top_oid,
         entity_id: obj.entity_id,
         spell_name: chars.name,
         dashed?: dashed?,
         cast_with_self_flash_sac?: cast? and Map.get(sd_map, :cast_with_self_flash_sac?, false)
       }},
      prior_events
    )
  end

  defp send_unattachable_aura_to_graveyard(state, obj, controller_id, prior_events) do
    move = %Events.MoveZone{
      object_id: obj.object_id,
      to: {:graveyard, obj.owner_id},
      controller_id: obj.owner_id,
      reason: :resolve_spell,
      position: :top
    }

    EventPipeline.apply_all_and_continue(
      state,
      [move],
      {__MODULE__, :after_spell_moved,
       %{
         resolved: %{
           stack_oid: obj.object_id,
           controller_id: controller_id,
           entity_id: obj.entity_id
         }
       }},
      prior_events
    )
  end

  defp extract_aura_attachment(valid_targets) do
    case Map.get(valid_targets, :enchant) do
      [{:object, host_oid}] -> host_oid
      [{:player, pid}] -> {:player, pid}
      _ -> nil
    end
  end

  # --- Multi-Face, Face-Down, Extra Cost & Suspend Haste Helpers ---

  # CR 702.102a: A split card with fuse may be cast fused only from its controller's hand.
  defp validate_cast_face(player_id, %GameObject{} = obj, chars, face)
       when face in [[1, 2], :both] do
    cond do
      obj.base.layout != "split" or not MapSet.member?(chars.keywords, :fuse) ->
        {:error, :cannot_fuse}

      obj.zone != {:hand, player_id} ->
        {:error, :fuse_only_from_hand}

      true ->
        {:ok, :both}
    end
  end

  defp validate_cast_face(_player_id, _obj, _chars, 1), do: {:ok, 1}

  defp validate_cast_face(
         _player_id,
         %GameObject{base: %CardDefinition{layout: layout}},
         _chars,
         2
       )
       when layout in ["adventure", "modal_dfc", "split"],
       do: {:ok, 2}

  defp validate_cast_face(_player_id, _obj, _chars, face), do: {:error, {:invalid_face, face}}

  defp validate_cast_extra(nil), do: {:ok, nil}

  defp validate_cast_extra(extra) when is_list(extra) do
    cond do
      length(Enum.uniq(extra)) != length(extra) ->
        {:error, :duplicate_extra_cost}

      Enum.all?(extra, &(&1 == :buyback)) ->
        {:ok, extra}

      true ->
        bad = Enum.find(extra, &(&1 != :buyback))
        {:error, {:unsupported_extra_cost, bad}}
    end
  end

  defp validate_cast_extra(_other), do: {:error, :invalid_extra_cost}

  defp validate_requested_extra_against_plan(extra, spell_plan) when is_list(extra) do
    if :buyback in extra and is_nil(spell_plan.buyback_cost) do
      {:error, :no_buyback_ability}
    else
      :ok
    end
  end

  defp validate_requested_extra_against_plan(_extra, _spell_plan), do: :ok

  defp resolve_cast_characteristics(_obj, chars, face, using)
       when using in [:morph, :megamorph, :disguise] do
    cond do
      face != 1 ->
        {:error, :cannot_cast_face_down_alt_face}

      has_face_down_cast_ability?(chars, using) ->
        {:ok, face_down_cast_characteristics(chars, using), using}

      true ->
        {:error, :unavailable_cast_method}
    end
  end

  defp resolve_cast_characteristics(obj, chars, face, _using) do
    {:ok, stack_face_characteristics(obj, chars, face), nil}
  end

  defp has_face_down_cast_ability?(%Characteristics{abilities: abs}, :morph) do
    Enum.any?(abs, &(&1.kind == :morph and not Map.get(&1, :megamorph?, false)))
  end

  defp has_face_down_cast_ability?(%Characteristics{abilities: abs}, :megamorph) do
    Enum.any?(abs, &(&1.kind == :morph and Map.get(&1, :megamorph?, false)))
  end

  defp has_face_down_cast_ability?(%Characteristics{abilities: abs}, :disguise) do
    Enum.any?(abs, &(&1.kind == :disguise))
  end

  defp face_down_cast_kinds_for_chars(%Characteristics{abilities: abs}) do
    abs
    |> Enum.flat_map(fn
      %{kind: :morph, megamorph?: true} -> [:megamorph]
      %{kind: :morph} -> [:morph]
      %{kind: :disguise} -> [:disguise]
      _ -> []
    end)
    |> Enum.uniq()
  end

  defp face_down_cast_characteristics(%Characteristics{} = chars, kind) do
    disguise? = kind == :disguise

    ward_abilities =
      if disguise? do
        [
          %{
            id: :disguise_ward,
            line: 1,
            kind: :keyword,
            keywords: [{:ward, [{:mana, %{generic: 2}}]}]
          }
        ]
      else
        []
      end

    ward_kws =
      if disguise?, do: MapSet.new([{:ward, [{:mana, %{generic: 2}}]}]), else: MapSet.new()

    %{
      chars
      | name: "",
        names: [],
        mana_cost: nil,
        mana_value: 0,
        supertypes: [],
        types: [:creature],
        subtypes: [],
        colors: [],
        power: 2,
        toughness: 2,
        loyalty: nil,
        defense: nil,
        abilities: ward_abilities,
        keywords: ward_kws
    }
  end

  @doc false
  def stack_face_characteristics(
        %GameObject{
          zone: zone,
          face_down?: face_down?,
          base: %CardDefinition{layout: layout} = base
        },
        chars,
        face
      )
      when layout in ["adventure", "modal_dfc", "split"] or (zone == :exile and face_down?) do
    {face_card, split_names} = CardDefinition.effective_base(base, :stack, face)

    all_printed_abs =
      base.abilities ++ Enum.flat_map(base.faces, &Map.get(&1, :abilities, []))

    base_ab_ids = MapSet.new(all_printed_abs, &Map.get(&1, :id))

    # Preserve granted non-printed abilities (e.g., flashback given by another card),
    # adapting card-mana-cost flashback to the chosen half's mana cost (CR 702.34a).
    granted_abs =
      chars.abilities
      |> Enum.reject(&MapSet.member?(base_ab_ids, Map.get(&1, :id)))
      |> Enum.map(fn
        %{kind: :flashback, cost: [{:mana, mc}]} = fb when mc == chars.mana_cost ->
          case face_card.mana_cost do
            nil -> %{fb | cost: :unpayable}
            face_mc -> %{fb | cost: [{:mana, face_mc}]}
          end

        other ->
          other
      end)

    merged_abs = face_card.abilities ++ granted_abs

    kws =
      Enum.reduce(merged_abs, MapSet.new(), fn ab, acc ->
        MapSet.union(acc, Layers.ability_keywords(ab))
      end)

    %{
      chars
      | name: face_card.name,
        names: split_names || [face_card.name],
        mana_cost: face_card.mana_cost,
        mana_value: face_card.mana_value,
        supertypes: face_card.supertypes,
        types: face_card.types,
        subtypes: face_card.subtypes,
        colors: face_card.colors,
        power: face_card.power,
        toughness: face_card.toughness,
        defense: face_card.defense,
        loyalty: face_card.loyalty,
        abilities: merged_abs,
        keywords: kws
    }
  end

  def stack_face_characteristics(_obj, chars, _face), do: chars

  # CR 702.62a: A creature spell cast via Suspend's last-time-counter trigger gains
  # haste until its controller loses control of the spell or permanent it becomes.
  defp maybe_register_suspend_haste(state, %{suspend_haste_controller: nil}), do: state

  defp maybe_register_suspend_haste(state, %{
         suspend_haste_controller: ctrl_id,
         spell_id: spell_id,
         entity_id: entity_id
       }) do
    spell_chars = Characteristics.get!(state, spell_id)

    if :creature in spell_chars.types do
      {ce_id, state} = GameState.allocate_effect_id(state)
      {ts, state} = GameState.allocate_timestamp(state)

      ce = %ContinuousEffect{
        id: ce_id,
        source_object_id: spell_id,
        source_entity_id: entity_id,
        controller_id: ctrl_id,
        timestamp: ts,
        duration: {:until_control_changes, ctrl_id},
        # CR 702.62a / CR 611.2a: the haste is granted to the spell alone, so it is the
        # object's own ability and carries no grant provenance.
        filter: :self,
        affected_object_ids: MapSet.new([spell_id]),
        modifications: [{:layer6, {:grant_keyword, :haste}}]
      }

      %{state | continuous_effects: state.continuous_effects ++ [ce]}
    else
      state
    end
  end
end
