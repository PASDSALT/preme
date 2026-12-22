defmodule Preme.Triggers do
  @moduledoc """
  CR 603 Triggered Abilities collection and APNAP stacking (`Preme.EventPipeline`
  Stage 3 and `Preme.SBA` CR 117.5 fixed-point hook).

  Ported and adapted from `Pie.Triggers` and `Pie.Triggers.Stacker` (D16):
    * `collect/3` runs a two-pass scan over each executed event: a CR 603.10a
      look-back-in-time pass on `before_state` for leaves-the-battlefield
      events (preserving pre-departure characteristics, effective controller per
      CR 603.3a, and Stage 2 LKI), and a post-event pass on `after_state` for
      standard triggers (CR 603.10 / CR 603.6a–b).
    * Enforces CR 603.4 intervening-`if` conditions, skips lost controllers
      (avoiding PIE finding #15), and never trusts a `mana_ability?` flag on
      triggers (avoiding PIE finding #9).
    * `flush_pending/3` places waiting `%Preme.PendingTrigger{}` entries onto
      `:stack` in APNAP order (CR 603.3b, D17), pre-removing triggers whose
      non-stack targets are already unsatisfiable (CR 603.3d) before prompting
      `:order_triggers`, and routing both single and ordered triggers through
      per-trigger target selection (`:choose_targets`, CR 603.3d).
  """

  alias Preme.Characteristics
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.ModeSpec
  alias Preme.PendingTrigger
  alias Preme.Player
  alias Preme.Prompt
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Triggers.Collection

  @type step_result ::
          {:ok, GameState.t(), [Events.event()]}
          | {:awaiting_input, Player.id(), Prompt.t(), GameState.t(), [Events.event()]}
          | {:error, term()}

  @doc """
  Collects all triggered abilities caused by `executed_events` using
  `before_state` (for CR 603.10a look-back triggers) and `after_state` (for
  standard triggers), queuing `%Preme.PendingTrigger{}` entries onto
  `after_state.pending_triggers`.
  """
  @spec collect(GameState.t(), [Events.event()], GameState.t()) ::
          {GameState.t(), [Events.event()]}
  defdelegate collect(before_state, executed_events, after_state), to: Collection

  @doc """
  CR 603.8: Checks all live objects for state-triggered abilities (`event: :state_trigger`)
  whose `trigger_condition` currently holds and that do not already have an instance
  waiting in `pending_triggers` or on `:stack`.
  """
  @spec collect_state_triggers(GameState.t()) :: {GameState.t(), [Events.event()]}
  defdelegate collect_state_triggers(state), to: Collection

  @doc """
  Evaluates a CR 603.4 / CR 608.2a intervening-`if` condition against `state` and `ctx`.
  """
  @spec evaluate_condition(GameState.t(), term(), map()) :: boolean()
  defdelegate evaluate_condition(state, condition, ctx), to: Collection

  @doc """
  CR 601.2c / CR 603.2c (avoiding PIE finding #13): Snapshots become-targeted
  triggers (e.g. Ward) at target-selection time BEFORE CR 601.2g–h cost payment,
  returning deferred trigger templates to be enqueued at CR 601.2i (or discarded
  on CR 734.1 `:cancel`). Emits once per distinct targeted object.
  """
  @spec collect_becomes_targeted(
          GameState.t(),
          [TargetSpec.target_ref()],
          Preme.GameObject.object_id(),
          Player.id()
        ) :: [map()]
  defdelegate collect_becomes_targeted(state, refs, stack_oid, controller_id), to: Collection

  @doc """
  CR 601.2i: Enqueues deferred CR 601.2c become-targeted triggers onto
  `state.pending_triggers` once the spell or activated ability finishes being
  cast/activated, skipping any whose controller has left the game.
  """
  @spec enqueue_deferred(GameState.t(), [map()]) :: {GameState.t(), [Events.event()]}
  defdelegate enqueue_deferred(state, deferred_list), to: Collection

  @doc """
  CR 603.2: whether a triggered ability's IR refers to the object its trigger event
  names (`:triggering_object`, a delayed trigger tracking the triggering move, or a
  target restriction such as `{:same_name_as, :triggering_object}`), inspected over the
  full unchosen ability: effect, condition, target specs and mode specs.

  `trigger_condition` is not inspected (it is checked at trigger time only and never
  re-checked at resolution), and neither are `filter` / `other_filter` (trigger-matching
  predicates). Nested ability scopes (granted abilities, custom specs, reflexive
  triggers, ...) are never falsely attributed to the outer trigger.
  """
  @spec refers_to_event_object?(map()) :: boolean()
  defdelegate refers_to_event_object?(trigger), to: Collection

  @doc """
  The oracle adapter's `for` key (SCENARIOS.md, 2026-12-10): the `entity_id` of the
  object an instance's trigger event names, iff the ability's text refers to that object
  and the trigger event is not a self-only `:self` event (Persist, Undying, Cascade,
  Storm, whose IR uses `:triggering_object` as a synonym for `:self`). `nil` otherwise.

  A map that already carries the computed `for_entity_id` — a prompt summary or a
  `stack_data` — returns it as it stands: those carry `:event` and `:filter` no more once
  the trigger is on the stack, so recomputing `self_only_event_trigger?/2` over them would
  read `nil` for both and hand a self-only trigger (Persist, Undying, Cascade, Storm) an
  identity it does not have.

  CR 603.3 / CR 603.3c: the ability on the stack has the text of the ability that created
  it, so a trigger judged by the cached field it carries — `%PendingTrigger.event_object.refers?`
  or a prompt summary's `refers_to_event_object?` — is never recomputed over narrowed IR:
  `handle_trigger_choose_modes/4` clears `modes` and replaces them with the chosen mode's
  IR, so a modal trigger whose *other* mode refers to the event object would otherwise lose
  its `for` identity at `:choose_targets` and on `:stack`.
  """
  @spec for_entity_id(map()) :: GameObject.entity_id() | nil
  defdelegate for_entity_id(trigger_or_summary), to: Collection

  @doc false
  defdelegate __manifest_clauses__(), to: Collection

  # --- CR 603.3b & CR 603.3d: APNAP Stacking, :order_triggers & :choose_targets ---

  @doc false
  def handle_player_departed(
        %GameState{} = state,
        %Prompt{player_id: departed_pid},
        _fun,
        %{remaining_players: rest_players, remaining_triggers: rest_triggers, on_complete: k} =
          ctx,
        events
      ) do
    departed_trigs = departed_triggers_from_ctx(ctx)

    pruned_in_flight =
      Enum.reduce(departed_trigs, state.in_flight_state_triggers, fn t, acc ->
        if t.event == :state_trigger,
          do: MapSet.delete(acc, {t.source_object_id, t.ability_id}),
          else: acc
      end)

    live_rest_players =
      Enum.filter(rest_players, fn pid ->
        pid != departed_pid and Player.live?(state.players, pid)
      end)

    live_rest_triggers =
      Enum.filter(rest_triggers, fn %PendingTrigger{controller_id: ctrl} ->
        ctrl != departed_pid and Player.live?(state.players, ctrl)
      end)

    next_state = %{state | in_flight_state_triggers: pruned_in_flight}
    process_apnap_players(next_state, live_rest_players, live_rest_triggers, events, k)
  end

  def handle_player_departed(%GameState{} = state, %Prompt{}, _fun, %{on_complete: k}, events) do
    flush_pending(state, events, k)
  end

  def handle_player_departed(_state, _prompt, _fun, _ctx, _events), do: :fallback

  @doc false
  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{player_id: pid} = prompt,
        :handle_trigger_choose_targets,
        {departed_pid,
         %{
           trigger: trigger,
           spec: spec,
           remaining_specs: rest_specs,
           chosen_targets: chosen_targets,
           remaining_for_player: rest_for_player,
           remaining_players: rest_players,
           remaining_triggers: rest_triggers,
           on_complete: on_complete
         } = ctx},
        events
      ) do
    {live_players, live_triggers} =
      prune_departed_trigger_queue(state, departed_pid, rest_players, rest_triggers)

    slot_ctx = Map.put(trigger_target_ctx(trigger), :chosen_targets, chosen_targets)
    chars_map = Characteristics.all(state)

    if Targeting.satisfiable?(state, [spec | rest_specs], slot_ctx, chars_map) do
      legal = Targeting.legal_targets(state, spec, slot_ctx, chars_map)

      {min_targets, max_targets} =
        Targeting.prompt_count_bounds(state, spec, legal, slot_ctx, rest_specs, chars_map)

      updated_opts =
        Map.merge(prompt.options, %{
          legal_targets: legal,
          min_targets: min_targets,
          max_targets: max_targets
        })

      updated_ctx = %{
        ctx
        | remaining_players: live_players,
          remaining_triggers: live_triggers
      }

      updated = %{
        prompt
        | options: updated_opts,
          continuation: {__MODULE__, :handle_trigger_choose_targets, updated_ctx}
      }

      {:awaiting_input, pid, updated, %{state | priority_player_id: nil, pending_prompt: updated},
       events}
    else
      {next_state, removed_evs} = emit_triggers_removed(%{state | pending_prompt: nil}, [trigger])

      stack_triggers_one_by_one(
        next_state,
        rest_for_player,
        live_players,
        live_triggers,
        events ++ removed_evs,
        on_complete
      )
    end
  end

  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{player_id: pid} = prompt,
        :handle_trigger_choose_modes,
        {departed_pid,
         %{
           trigger: %PendingTrigger{modes: modes} = trigger,
           remaining_for_player: rest_for_player,
           remaining_players: rest_players,
           remaining_triggers: rest_triggers,
           on_complete: on_complete
         } = ctx},
        events
      ) do
    {live_players, live_triggers} =
      prune_departed_trigger_queue(state, departed_pid, rest_players, rest_triggers)

    chars_map = Characteristics.all(state)
    t_ctx = trigger_target_ctx(trigger)
    eligible_modes = available_modes(state, trigger)

    legal_modes =
      Enum.filter(eligible_modes, fn %ModeSpec{targets: specs} ->
        Targeting.satisfiable?(state, specs, t_ctx, chars_map)
      end)

    offer = ModeSpec.offer(trigger.mode_count, modes, trigger.allow_repeat_modes?, legal_modes)

    if offer != :none do
      legal_mode_ids = Enum.map(legal_modes, & &1.id)

      updated_ctx = %{
        ctx
        | legal_mode_ids: legal_mode_ids,
          remaining_players: live_players,
          remaining_triggers: live_triggers
      }

      updated = %{
        prompt
        | options: Map.put(prompt.options, :legal_modes, legal_mode_ids),
          continuation: {__MODULE__, :handle_trigger_choose_modes, updated_ctx}
      }

      {:awaiting_input, pid, updated, %{state | priority_player_id: nil, pending_prompt: updated},
       events}
    else
      {next_state, removed_evs} =
        emit_triggers_removed(%{state | pending_prompt: nil}, [trigger], :no_legal_modes)

      stack_triggers_one_by_one(
        next_state,
        rest_for_player,
        live_players,
        live_triggers,
        events ++ removed_evs,
        on_complete
      )
    end
  end

  # A departing owner can take a borrowed target with them. Re-evaluate
  # which triggers can still stack and rebuild their target summaries
  # before asking for an order (CR 603.3b–d, 800.4a).
  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{player_id: pid, id: prompt_id},
        :handle_order_triggers,
        {departed_pid, ctx},
        events
      ) do
    {players, triggers} =
      prune_departed_trigger_queue(
        state,
        departed_pid,
        ctx.remaining_players,
        ctx.remaining_triggers
      )

    refreshed = %{ctx | remaining_players: players, remaining_triggers: triggers}
    process_player_triggers(%{state | pending_prompt: nil}, pid, refreshed, events, prompt_id)
  end

  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{player_id: pid} = prompt,
        fun,
        {departed_pid,
         %{remaining_players: rest_players, remaining_triggers: rest_triggers} = ctx},
        events
      )
      when fun == :handle_trigger_divide_among_targets do
    {live_players, live_triggers} =
      prune_departed_trigger_queue(state, departed_pid, rest_players, rest_triggers)

    updated_ctx = %{ctx | remaining_players: live_players, remaining_triggers: live_triggers}
    updated = %{prompt | continuation: {__MODULE__, fun, updated_ctx}}

    {:awaiting_input, pid, updated, %{state | priority_player_id: nil, pending_prompt: updated},
     events}
  end

  def handle_other_player_departed(state, %Prompt{} = prompt, _fun, _info, events) do
    {:awaiting_input, prompt.player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  defp prune_departed_trigger_queue(state, departed_pid, rest_players, rest_triggers) do
    live_players =
      Enum.filter(rest_players, fn pid ->
        pid != departed_pid and Player.live?(state.players, pid)
      end)

    live_triggers =
      Enum.filter(rest_triggers, fn %PendingTrigger{controller_id: ctrl} ->
        ctrl != departed_pid and Player.live?(state.players, ctrl)
      end)

    {live_players, live_triggers}
  end

  defp departed_triggers_from_ctx(%{player_triggers: trigs}) when is_list(trigs), do: trigs

  defp departed_triggers_from_ctx(%{trigger: %PendingTrigger{} = trig} = ctx) do
    [trig | Map.get(ctx, :remaining_for_player, [])]
  end

  defp departed_triggers_from_ctx(_ctx), do: []

  @doc """
  Flushes all `state.pending_triggers` onto `:stack` in APNAP order (CR 603.3b),
  then invokes `apply(mod, fun, [state, ctx, events])`.
  """
  @spec flush_pending(GameState.t(), [Events.event()], {module(), atom(), map()}) :: step_result()
  def flush_pending(%GameState{pending_triggers: []} = state, prior_events, {mod, fun, ctx}) do
    apply(mod, fun, [state, ctx, prior_events])
  end

  def flush_pending(%GameState{} = state, prior_events, on_complete) do
    apnap = GameState.apnap_order(state, include_lost?: false)

    live_triggers =
      Enum.filter(state.pending_triggers, fn %PendingTrigger{controller_id: ctrl} ->
        Player.live?(state.players, ctrl)
      end)

    in_flight =
      live_triggers
      |> Enum.filter(&(&1.event == :state_trigger))
      |> Enum.reduce(state.in_flight_state_triggers, fn t, acc ->
        MapSet.put(acc, {t.source_object_id, t.ability_id})
      end)

    cleared = %{state | pending_triggers: [], in_flight_state_triggers: in_flight}
    process_apnap_players(cleared, apnap, live_triggers, prior_events, on_complete)
  end

  @doc """
  Serializable continuation callback for `:order_triggers` prompts (CR 603.3b).

  Expects `chosen_order` as a permutation of `prompt.options.trigger_ids` in
  bottom-to-top stacking order (pushed sequentially onto `:stack` so the last
  element becomes topmost and resolves first).
  """
  @spec handle_order_triggers(GameState.t(), Prompt.t(), term(), map()) :: step_result()
  def handle_order_triggers(
        %GameState{} = state,
        %Prompt{options: %{trigger_ids: expected_ids}},
        chosen_order,
        %{
          player_triggers: player_triggers,
          remaining_players: rest_players,
          remaining_triggers: rest_triggers,
          on_complete: on_complete
        }
      )
      when is_list(chosen_order) do
    if List.improper?(chosen_order) or
         length(chosen_order) != length(expected_ids) or
         MapSet.new(chosen_order) != MapSet.new(expected_ids) do
      {:error, :invalid_trigger_order}
    else
      by_id = Map.new(player_triggers, &{&1.id, &1})
      ordered = Enum.map(chosen_order, &Map.fetch!(by_id, &1))
      cleared = %{state | pending_prompt: nil}

      stack_triggers_one_by_one(
        cleared,
        ordered,
        rest_players,
        rest_triggers,
        [],
        on_complete
      )
    end
  end

  def handle_order_triggers(_state, _prompt, _answer, _ctx), do: {:error, :invalid_trigger_order}

  @doc """
  Serializable continuation callback for triggered-ability `:choose_modes`
  prompts (CR 603.3c / CR 700.2). Mandatory triggers cannot be cancelled.
  """
  @spec handle_trigger_choose_modes(GameState.t(), Prompt.t(), term(), map()) :: step_result()
  def handle_trigger_choose_modes(
        %GameState{} = state,
        %Prompt{},
        answer,
        %{
          trigger: %PendingTrigger{} = trigger,
          legal_mode_ids: legal_mode_ids,
          remaining_for_player: rest_for_player,
          remaining_players: rest_players,
          remaining_triggers: rest_triggers,
          on_complete: on_complete
        }
      ) do
    with {:ok, chosen_mode_ids} <-
           ModeSpec.validate_selection(
             trigger.modes,
             legal_mode_ids,
             answer,
             trigger.mode_count,
             trigger.allow_repeat_modes?
           ) do
      %{targets: compiled_specs, effect: compiled_effect, mode_slots: mode_slots} =
        ModeSpec.compile_chosen(trigger.modes, chosen_mode_ids)

      mode_labels =
        trigger.modes
        |> Enum.filter(&(&1.id in chosen_mode_ids))
        |> Map.new(fn %ModeSpec{id: id, label: label} -> {id, label} end)

      resolved_trigger = %{
        trigger
        | modes: [],
          targets: compiled_specs,
          effect: compiled_effect,
          chosen_modes: chosen_mode_ids,
          mode_labels: mode_labels,
          mode_slots: mode_slots
      }

      cleared =
        state
        |> record_unique_modes(trigger, chosen_mode_ids)
        |> Map.put(:pending_prompt, nil)

      updated_rest_for_player = propagate_unique_modes(rest_for_player, trigger, chosen_mode_ids)
      updated_rest_triggers = propagate_unique_modes(rest_triggers, trigger, chosen_mode_ids)

      stack_triggers_one_by_one(
        cleared,
        [resolved_trigger | updated_rest_for_player],
        rest_players,
        updated_rest_triggers,
        [],
        on_complete
      )
    end
  end

  @doc """
  Serializable continuation callback for triggered-ability `:choose_targets`
  prompts (CR 603.3d). Mandatory triggers cannot be cancelled.
  """
  @spec handle_trigger_choose_targets(GameState.t(), Prompt.t(), term(), map()) :: step_result()
  def handle_trigger_choose_targets(
        %GameState{} = state,
        %Prompt{},
        answer,
        %{
          trigger: trigger,
          spec: spec,
          remaining_specs: rest_specs,
          chosen_targets: chosen_targets,
          remaining_for_player: rest_for_player,
          remaining_players: rest_players,
          remaining_triggers: rest_triggers,
          on_complete: on_complete
        }
      ) do
    t_ctx = Map.put(trigger_target_ctx(trigger), :chosen_targets, chosen_targets)

    with {:ok, chosen_refs} <- Targeting.validate_slot_selection(state, spec, answer, t_ctx) do
      next_chosen = Map.put(chosen_targets, spec.id, chosen_refs)

      # CR 603.3d / CR 601.2c: Reject choices that leave a remaining cross-slot target
      # unsatisfiable so mandatory triggers can never deadlock on an unanswerable slot.
      if rest_specs != [] and
           not Targeting.satisfiable?(
             state,
             rest_specs,
             Map.put(t_ctx, :chosen_targets, next_chosen)
           ) do
        {:error, :no_legal_targets}
      else
        cleared = %{state | pending_prompt: nil}

        queue = %{
          remaining_for_player: rest_for_player,
          remaining_players: rest_players,
          remaining_triggers: rest_triggers,
          on_complete: on_complete
        }

        choose_trigger_targets(cleared, trigger, rest_specs, next_chosen, queue, [])
      end
    end
  end

  @doc """
  Continuation callback for trigger `:divide_among_targets` prompts (CR 601.2d / CR 603.3d).
  """
  @spec handle_trigger_divide_among_targets(GameState.t(), Prompt.t(), term(), map()) ::
          step_result()
  def handle_trigger_divide_among_targets(
        %GameState{} = state,
        %Prompt{},
        answer,
        %{
          trigger: trigger,
          slot_id: slot_id,
          total: total,
          chosen_refs: chosen_refs,
          remaining_specs: rest_specs,
          chosen_targets: chosen_targets,
          chosen_divisions: chosen_divisions,
          remaining_for_player: rest_for_player,
          remaining_players: rest_players,
          remaining_triggers: rest_triggers,
          on_complete: on_complete
        }
      ) do
    with {:ok, validated} <- Targeting.validate_division(chosen_refs, total, answer) do
      next_divisions = Map.put(chosen_divisions, slot_id, validated)
      cleared = %{state | pending_prompt: nil}

      queue = %{
        remaining_for_player: rest_for_player,
        remaining_players: rest_players,
        remaining_triggers: rest_triggers,
        on_complete: on_complete
      }

      continue_trigger_divisions(
        cleared,
        trigger,
        rest_specs,
        chosen_targets,
        next_divisions,
        queue,
        []
      )
    end
  end

  # --- Stacking Internals (CR 603.3b & CR 603.3d) ---

  defp process_apnap_players(state, [], _remaining_triggers, acc_events, {mod, fun, ctx}) do
    cleaned = %{state | in_flight_state_triggers: MapSet.new()}
    apply(mod, fun, [cleaned, ctx, acc_events])
  end

  defp process_apnap_players(
         state,
         [pid | rest_players],
         remaining_triggers,
         acc_events,
         on_complete
       ) do
    {mine, others} = Enum.split_with(remaining_triggers, &(&1.controller_id == pid))

    if mine == [] or Collection.player_lost?(state, pid) do
      process_apnap_players(state, rest_players, others, acc_events, on_complete)
    else
      ctx = %{
        player_triggers: mine,
        remaining_players: rest_players,
        remaining_triggers: others,
        on_complete: on_complete
      }

      process_player_triggers(state, pid, ctx, acc_events, nil)
    end
  end

  defp process_player_triggers(state, pid, ctx, acc_events, prompt_id) do
    %{
      player_triggers: mine,
      remaining_players: rest_players,
      remaining_triggers: others,
      on_complete: on_complete
    } = ctx

    # CR 603.3c–d: Pre-remove triggers whose non-stack modes/targets are already
    # unsatisfiable BEFORE deciding whether to emit :order_triggers.
    {removable, stackable} =
      Enum.split_with(mine, &trigger_pre_removable?(state, &1))

    {state, removed_evs} = remove_unstackable_triggers(state, removable)
    next_events = acc_events ++ removed_evs

    case stackable do
      [] ->
        process_apnap_players(state, rest_players, others, next_events, on_complete)

      [single] ->
        # Route single triggers through the same per-trigger stacking path so targeted
        # single triggers check satisfiability and prompt :choose_targets.
        stack_triggers_one_by_one(
          state,
          [single],
          rest_players,
          others,
          next_events,
          on_complete
        )

      many ->
        prompt_order_triggers(state, pid, %{ctx | player_triggers: many}, next_events, prompt_id)
    end
  end

  defp remove_unstackable_triggers(state, removable) do
    Enum.reduce(removable, {state, []}, fn t, {acc_s, acc_e} ->
      reason = if t.modes != [], do: :no_legal_modes, else: :no_legal_targets
      {next_s, evs} = emit_triggers_removed(acc_s, [t], reason)
      {next_s, acc_e ++ evs}
    end)
  end

  defp include_entry_payment(summary, %{triggering_event: %{meta: %{entry_copy_payments: paid}}})
       when map_size(paid) > 0,
       do: Map.put(summary, :triggering_event, %{meta: %{entry_copy_payments: paid}})

  defp include_entry_payment(summary, _), do: summary

  defp prompt_order_triggers(state, pid, ctx, acc_events, existing_id) do
    # Preserve the recipient's prompt ID only while the ordering decision survives.
    {prompt_id, state} =
      if existing_id, do: {existing_id, state}, else: GameState.allocate_prompt_id(state)

    triggers = ctx.player_triggers
    player = Map.fetch!(state.players, pid)
    trigger_ids = Enum.map(triggers, & &1.id)

    trigger_summaries =
      Enum.map(triggers, fn t ->
        %{
          id: t.id,
          source_object_id: t.source_object_id,
          source_entity_id: t.source_entity_id,
          source_zone: t.source_zone,
          source_lki: t.source_lki,
          source_name: t.source_name,
          ability_id: t.ability_id,
          line: t.line,
          from_object_id: t.from_object_id,
          from_entity_id: t.from_entity_id,
          from_line: t.from_line,
          text: t.text,
          event: t.event,
          filter: t.filter,
          condition: t.condition,
          modes: t.modes,
          targets: t.targets,
          unambiguous_targets?: trigger_targets_unambiguous?(state, t),
          tracked_object_ids: t.tracked_object_ids,
          triggering_object_id: t.event_object.object_id,
          triggering_object_entity_id: t.event_object.entity_id,
          refers_to_event_object?: t.event_object.refers?,
          for_entity_id: for_entity_id(t),
          effect: t.effect
        }
        |> include_entry_payment(t)
      end)

    prompt = %Prompt{
      id: prompt_id,
      player_id: pid,
      kind: :order_triggers,
      message:
        "#{player.name}: Order #{length(triggers)} triggered abilities onto the stack (bottom to top; last resolves first).",
      options: %{
        order: :bottom_to_top,
        trigger_ids: trigger_ids,
        triggers: trigger_summaries
      },
      continuation: {__MODULE__, :handle_order_triggers, ctx},
      allow_mana_abilities?: false
    }

    paused = %{state | priority_player_id: nil, pending_prompt: prompt}
    {:awaiting_input, pid, prompt, paused, acc_events}
  end

  defp stack_triggers_one_by_one(state, [], rest_players, rest_triggers, acc_events, on_complete) do
    process_apnap_players(state, rest_players, rest_triggers, acc_events, on_complete)
  end

  defp stack_triggers_one_by_one(
         state,
         [%PendingTrigger{modes: [_ | _] = modes} = trigger | rest_for_player],
         rest_players,
         rest_triggers,
         acc_events,
         on_complete
       ) do
    t_ctx = trigger_target_ctx(trigger)
    chars_map = Characteristics.all(state)
    eligible_modes = available_modes(state, trigger)

    legal_modes =
      Enum.filter(eligible_modes, fn %ModeSpec{targets: specs} ->
        Targeting.satisfiable?(state, specs, t_ctx, chars_map)
      end)

    offer = ModeSpec.offer(trigger.mode_count, modes, trigger.allow_repeat_modes?, legal_modes)

    with {:ok, min_m, max_m} <- offer do
      pid = trigger.controller_id
      player = Map.fetch!(state.players, pid)
      {prompt_id, state} = GameState.allocate_prompt_id(state)
      legal_mode_ids = Enum.map(legal_modes, & &1.id)

      prompt = %Prompt{
        id: prompt_id,
        player_id: pid,
        kind: :choose_modes,
        message: "#{player.name}: Choose mode(s) for {SELF}'s trigger.",
        allow_mana_abilities?: false,
        options: %{
          source_kind: :triggered_ability,
          trigger_id: trigger.id,
          source_object_id: trigger.source_object_id,
          source_entity_id: trigger.source_entity_id,
          source_name: trigger.source_name,
          line: trigger.line,
          from_object_id: trigger.from_object_id,
          from_entity_id: trigger.from_entity_id,
          from_line: trigger.from_line,
          triggering_object_id: trigger.event_object.object_id,
          triggering_object_entity_id: trigger.event_object.entity_id,
          refers_to_event_object?: trigger.event_object.refers?,
          for_entity_id: for_entity_id(trigger),
          modes: modes,
          legal_modes: legal_mode_ids,
          min: min_m,
          max: max_m,
          allow_repeat?: trigger.allow_repeat_modes?
        },
        continuation:
          {__MODULE__, :handle_trigger_choose_modes,
           %{
             trigger: trigger,
             legal_mode_ids: legal_mode_ids,
             remaining_for_player: rest_for_player,
             remaining_players: rest_players,
             remaining_triggers: rest_triggers,
             on_complete: on_complete
           }}
      }

      paused = %{state | priority_player_id: nil, pending_prompt: prompt}
      {:awaiting_input, pid, prompt, paused, acc_events}
    else
      :none ->
        # CR 603.3c / CR 700.2a: Fewer than minimum legal modes exist; remove trigger without prompting.
        {next_state, removed_evs} = emit_triggers_removed(state, [trigger], :no_legal_modes)

        stack_triggers_one_by_one(
          next_state,
          rest_for_player,
          rest_players,
          rest_triggers,
          acc_events ++ removed_evs,
          on_complete
        )
    end
  end

  defp stack_triggers_one_by_one(
         state,
         [%PendingTrigger{targets: []} = trigger | rest_for_player],
         rest_players,
         rest_triggers,
         acc_events,
         on_complete
       ) do
    {next_state, stacked_evs} = push_trigger_to_stack(state, trigger, %{})

    stack_triggers_one_by_one(
      next_state,
      rest_for_player,
      rest_players,
      rest_triggers,
      acc_events ++ stacked_evs,
      on_complete
    )
  end

  defp stack_triggers_one_by_one(
         state,
         [%PendingTrigger{targets: target_specs} = trigger | rest_for_player],
         rest_players,
         rest_triggers,
         acc_events,
         on_complete
       ) do
    t_ctx = trigger_target_ctx(trigger)

    # CR 601.2d / CR 603.3d: Strip slots resolved to {0, 0} (e.g. optional division with X=0).
    active_specs =
      Enum.reject(target_specs, fn spec ->
        Targeting.effective_count_bounds(spec, t_ctx) == {0, 0}
      end)

    trigger =
      if length(active_specs) == length(target_specs) do
        trigger
      else
        %{trigger | targets: active_specs}
      end

    cond do
      active_specs == [] ->
        {next_state, stacked_evs} = push_trigger_to_stack(state, trigger, %{})

        stack_triggers_one_by_one(
          next_state,
          rest_for_player,
          rest_players,
          rest_triggers,
          acc_events ++ stacked_evs,
          on_complete
        )

      not Targeting.satisfiable?(state, active_specs, t_ctx) ->
        # CR 603.3d: No legal targets exist; remove ability from stack without prompting.
        {next_state, removed_evs} = emit_triggers_removed(state, [trigger])

        stack_triggers_one_by_one(
          next_state,
          rest_for_player,
          rest_players,
          rest_triggers,
          acc_events ++ removed_evs,
          on_complete
        )

      true ->
        queue = %{
          remaining_for_player: rest_for_player,
          remaining_players: rest_players,
          remaining_triggers: rest_triggers,
          on_complete: on_complete
        }

        choose_trigger_targets(state, trigger, active_specs, %{}, queue, acc_events)
    end
  end

  defp choose_trigger_targets(state, trigger, [], chosen_targets, queue, acc_events) do
    divide_specs =
      Enum.filter(trigger.targets, fn spec ->
        not is_nil(spec.divide) and Map.get(chosen_targets, spec.id, []) != []
      end)

    continue_trigger_divisions(
      state,
      trigger,
      divide_specs,
      chosen_targets,
      %{},
      queue,
      acc_events
    )
  end

  defp choose_trigger_targets(
         state,
         trigger,
         [%TargetSpec{} = spec | rest_specs],
         chosen_targets,
         queue,
         acc_events
       ) do
    pid = trigger.controller_id
    player = Map.fetch!(state.players, pid)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    slot_ctx = Map.put(trigger_target_ctx(trigger), :chosen_targets, chosen_targets)
    chars_map = Characteristics.all(state)
    legal = Targeting.legal_targets(state, spec, slot_ctx, chars_map)

    {min_targets, max_targets} =
      Targeting.prompt_count_bounds(state, spec, legal, slot_ctx, rest_specs, chars_map)

    prompt = %Prompt{
      id: prompt_id,
      player_id: pid,
      kind: :choose_targets,
      message: "#{player.name}: Choose target for {SELF}'s trigger.",
      allow_mana_abilities?: false,
      options: %{
        source_kind: :triggered_ability,
        trigger_id: trigger.id,
        source_object_id: trigger.source_object_id,
        source_entity_id: trigger.source_entity_id,
        source_name: trigger.source_name,
        line: trigger.line,
        from_object_id: trigger.from_object_id,
        from_entity_id: trigger.from_entity_id,
        from_line: trigger.from_line,
        triggering_object_id: trigger.event_object.object_id,
        triggering_object_entity_id: trigger.event_object.entity_id,
        refers_to_event_object?: trigger.event_object.refers?,
        for_entity_id: for_entity_id(trigger),
        slot_id: spec.id,
        spec: spec,
        min_targets: min_targets,
        max_targets: max_targets,
        slot_index: length(trigger.targets) - length(rest_specs),
        total_slots: length(trigger.targets),
        remaining_slot_bounds:
          Enum.map(rest_specs, fn %TargetSpec{} = s ->
            {mn, mx} = TargetSpec.count_bounds(s)
            %{min: mn, max: mx}
          end),
        legal_targets: legal
      },
      continuation:
        {__MODULE__, :handle_trigger_choose_targets,
         %{
           trigger: trigger,
           spec: spec,
           remaining_specs: rest_specs,
           chosen_targets: chosen_targets,
           remaining_for_player: queue.remaining_for_player,
           remaining_players: queue.remaining_players,
           remaining_triggers: queue.remaining_triggers,
           on_complete: queue.on_complete
         }}
    }

    paused = %{state | priority_player_id: nil, pending_prompt: prompt}
    {:awaiting_input, pid, prompt, paused, acc_events}
  end

  defp continue_trigger_divisions(
         state,
         trigger,
         [],
         chosen_targets,
         chosen_divisions,
         queue,
         acc_events
       ) do
    {next_state, stacked_evs} =
      push_trigger_to_stack(state, trigger, chosen_targets, chosen_divisions)

    stack_triggers_one_by_one(
      next_state,
      queue.remaining_for_player,
      queue.remaining_players,
      queue.remaining_triggers,
      acc_events ++ stacked_evs,
      queue.on_complete
    )
  end

  defp continue_trigger_divisions(
         state,
         trigger,
         [%TargetSpec{id: sid, divide: div_spec} | rest_specs],
         chosen_targets,
         chosen_divisions,
         queue,
         acc_events
       ) do
    chosen_refs = Map.get(chosen_targets, sid, [])
    total = if div_spec == :x, do: trigger.x_value || 0, else: div_spec

    if chosen_refs == [] or not is_integer(total) or total <= 0 do
      continue_trigger_divisions(
        state,
        trigger,
        rest_specs,
        chosen_targets,
        chosen_divisions,
        queue,
        acc_events
      )
    else
      pid = trigger.controller_id
      player = Map.fetch!(state.players, pid)
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: pid,
        kind: :divide_among_targets,
        message: "#{player.name}: Divide #{total} among targets for {SELF}'s trigger.",
        allow_mana_abilities?: false,
        options: %{
          source_kind: :triggered_ability,
          trigger_id: trigger.id,
          source_object_id: trigger.source_object_id,
          source_entity_id: trigger.source_entity_id,
          source_name: trigger.source_name,
          line: trigger.line,
          slot_id: sid,
          total: total,
          targets: chosen_refs
        },
        continuation:
          {__MODULE__, :handle_trigger_divide_among_targets,
           %{
             trigger: trigger,
             slot_id: sid,
             total: total,
             chosen_refs: chosen_refs,
             remaining_specs: rest_specs,
             chosen_targets: chosen_targets,
             chosen_divisions: chosen_divisions,
             remaining_for_player: queue.remaining_for_player,
             remaining_players: queue.remaining_players,
             remaining_triggers: queue.remaining_triggers,
             on_complete: queue.on_complete
           }}
      }

      paused = %{state | priority_player_id: nil, pending_prompt: prompt}
      {:awaiting_input, pid, prompt, paused, acc_events}
    end
  end

  defp trigger_target_ctx(%PendingTrigger{} = t) do
    %{
      controller_id: t.controller_id,
      source_object_id: t.source_object_id,
      source_entity_id: t.source_entity_id,
      source_lki: t.source_lki,
      triggering_player_id: t.triggering_player_id,
      stack_object_id: nil,
      x_value: t.x_value
    }
  end

  defp available_modes(
         state,
         %PendingTrigger{modes: modes, unique_modes: %{per_object?: true}} = t
       ) do
    live_chosen =
      case Map.get(state.objects, t.source_object_id) do
        %GameObject{chosen_modes: cm} when is_map(cm) ->
          Map.get(cm, t.ability_id, MapSet.new())

        _ ->
          case Map.get(state.lki, t.source_object_id) do
            %{chosen_modes: cm} when is_map(cm) -> Map.get(cm, t.ability_id, MapSet.new())
            _ -> MapSet.new()
          end
      end

    already_chosen = MapSet.union(t.unique_modes.prior_chosen, live_chosen)
    Enum.reject(modes, &MapSet.member?(already_chosen, &1.id))
  end

  defp available_modes(_state, %PendingTrigger{modes: modes}), do: modes

  defp record_unique_modes(
         state,
         %PendingTrigger{
           unique_modes: %{per_object?: true},
           source_object_id: src_oid,
           ability_id: ab_id
         },
         chosen_mode_ids
       )
       when is_integer(src_oid) do
    case Map.get(state.objects, src_oid) do
      %GameObject{chosen_modes: cm} = obj ->
        existing = Map.get(cm || %{}, ab_id, MapSet.new())
        updated_set = Enum.reduce(chosen_mode_ids, existing, &MapSet.put(&2, &1))
        updated_obj = %{obj | chosen_modes: Map.put(cm || %{}, ab_id, updated_set)}
        %{state | objects: Map.put(state.objects, src_oid, updated_obj)}

      _ ->
        case Map.get(state.lki, src_oid) do
          %{chosen_modes: cm} = lki ->
            existing = Map.get(cm || %{}, ab_id, MapSet.new())
            updated_set = Enum.reduce(chosen_mode_ids, existing, &MapSet.put(&2, &1))
            updated_lki = %{lki | chosen_modes: Map.put(cm || %{}, ab_id, updated_set)}
            %{state | lki: Map.put(state.lki, src_oid, updated_lki)}

          _ ->
            state
        end
    end
  end

  defp record_unique_modes(state, _trigger, _chosen_mode_ids), do: state

  defp propagate_unique_modes(
         triggers,
         %PendingTrigger{
           unique_modes: %{per_object?: true},
           source_object_id: src_oid,
           ability_id: ab_id
         },
         chosen_mode_ids
       ) do
    added = MapSet.new(chosen_mode_ids)

    Enum.map(triggers, fn
      %PendingTrigger{
        unique_modes: %{per_object?: true, prior_chosen: prior},
        source_object_id: ^src_oid,
        ability_id: ^ab_id
      } = t ->
        %{t | unique_modes: %{t.unique_modes | prior_chosen: MapSet.union(prior, added)}}

      other ->
        other
    end)
  end

  defp propagate_unique_modes(triggers, _trigger, _chosen_mode_ids), do: triggers

  defp trigger_pre_removable?(state, %PendingTrigger{modes: [_ | _] = modes} = t) do
    t_ctx = trigger_target_ctx(t)
    chars_map = Characteristics.all(state)
    eligible_modes = available_modes(state, t)

    if Enum.any?(eligible_modes, &Targeting.any_can_target_stack?(&1.targets)) do
      false
    else
      legal_modes =
        Enum.filter(eligible_modes, fn %ModeSpec{targets: specs} ->
          Targeting.satisfiable?(state, specs, t_ctx, chars_map)
        end)

      ModeSpec.offer(t.mode_count, modes, t.allow_repeat_modes?, legal_modes) == :none
    end
  end

  defp trigger_pre_removable?(state, %PendingTrigger{} = t) do
    t.targets != [] and
      not Targeting.any_can_target_stack?(t.targets) and
      not Targeting.satisfiable?(state, t.targets, trigger_target_ctx(t))
  end

  # CR 603.3b–d: Reports whether a trigger's mode AND target choices (if any) are
  # uniquely determined from the current board state so callers can detect interchangeable triggers.
  defp trigger_targets_unambiguous?(state, %PendingTrigger{modes: [_ | _] = modes} = t) do
    t_ctx = trigger_target_ctx(t)
    chars_map = Characteristics.all(state)
    {min_m, max_m} = ModeSpec.count_bounds(t.mode_count, modes, t.allow_repeat_modes?)
    eligible_modes = available_modes(state, t)

    if min_m != max_m or t.allow_repeat_modes? or
         Enum.any?(eligible_modes, &Targeting.any_can_target_stack?(&1.targets)) do
      false
    else
      legal_modes =
        Enum.filter(eligible_modes, fn %ModeSpec{targets: specs} ->
          Targeting.satisfiable?(state, specs, t_ctx, chars_map)
        end)

      length(legal_modes) == min_m and
        Enum.all?(legal_modes, fn %ModeSpec{targets: specs} ->
          specs_unambiguous?(state, specs, t_ctx, chars_map)
        end)
    end
  end

  defp trigger_targets_unambiguous?(_state, %PendingTrigger{targets: []}), do: true

  defp trigger_targets_unambiguous?(state, %PendingTrigger{targets: specs} = t) do
    specs_unambiguous?(state, specs, trigger_target_ctx(t), Characteristics.all(state))
  end

  defp specs_unambiguous?(_state, [], _t_ctx, _chars_map), do: true

  defp specs_unambiguous?(state, specs, t_ctx, chars_map) do
    if Targeting.any_can_target_stack?(specs) do
      false
    else
      do_specs_unambiguous?(state, specs, t_ctx, Map.get(t_ctx, :chosen_targets, %{}), chars_map)
    end
  end

  defp do_specs_unambiguous?(_state, [], _t_ctx, _chosen, _chars_map), do: true

  defp do_specs_unambiguous?(state, [%TargetSpec{} = spec | rest], t_ctx, chosen, chars_map) do
    slot_ctx = Map.put(t_ctx, :chosen_targets, chosen)
    {min, max} = Targeting.effective_count_bounds(spec, slot_ctx)

    if min == 1 and max == 1 do
      legal = Targeting.legal_targets(state, spec, slot_ctx, chars_map)

      if length(legal) <= 1 do
        do_specs_unambiguous?(state, rest, t_ctx, Map.put(chosen, spec.id, legal), chars_map)
      else
        false
      end
    else
      false
    end
  end

  defp emit_triggers_removed(state, triggers, reason \\ :no_legal_targets) do
    events =
      Enum.map(triggers, fn t ->
        %Events.TriggerRemoved{
          trigger_id: t.id,
          controller_id: t.controller_id,
          source_object_id: t.source_object_id,
          source_entity_id: t.source_entity_id,
          source_name: t.source_name,
          ability_id: t.ability_id,
          line: t.line,
          reason: reason
        }
      end)

    EventPipeline.apply_all(state, events)
  end

  defp push_trigger_to_stack(
         state,
         %PendingTrigger{} = trigger,
         chosen_targets,
         chosen_divisions \\ %{}
       ) do
    source_lki = trigger.source_lki || Map.get(state.lki, trigger.source_object_id)

    stack_data = %{
      kind: :triggered_ability,
      source_object_id: trigger.source_object_id,
      source_entity_id: trigger.source_entity_id,
      source_zone: trigger.source_zone,
      source_name: trigger.source_name,
      ability_id: trigger.ability_id,
      line: trigger.line,
      from_object_id: trigger.from_object_id,
      from_entity_id: trigger.from_entity_id,
      from_line: trigger.from_line,
      text: trigger.text,
      target_specs: trigger.targets,
      targets: chosen_targets,
      divisions: chosen_divisions,
      chosen_modes: trigger.chosen_modes,
      mode_labels: trigger.mode_labels || %{},
      mode_slots: trigger.mode_slots,
      effect: trigger.effect,
      condition: trigger.condition,
      triggering_event: trigger.triggering_event,
      triggering_subject: trigger.triggering_subject,
      triggering_player_id: trigger.triggering_player_id,
      triggering_object_id: trigger.event_object.object_id,
      triggering_object_entity_id: trigger.event_object.entity_id,
      refers_to_event_object?: trigger.event_object.refers?,
      for_entity_id: for_entity_id(trigger),
      source_lki: source_lki,
      x_value: trigger.x_value,
      tracked_object_ids: trigger.tracked_object_ids || [],
      backup_granted_mods: snapshot_backup_granted_mods(state, trigger, source_lki),
      controller_id: trigger.controller_id
    }

    ev = %Events.TriggerStacked{
      trigger_id: trigger.id,
      controller_id: trigger.controller_id,
      source_object_id: trigger.source_object_id,
      source_entity_id: trigger.source_entity_id,
      source_zone: trigger.source_zone,
      source_name: trigger.source_name,
      ability_id: trigger.ability_id,
      line: trigger.line,
      stack_data: stack_data
    }

    {next_state, stacked_evs} = EventPipeline.apply_event(state, ev)

    next_state =
      if trigger.event == :state_trigger do
        %{
          next_state
          | in_flight_state_triggers:
              MapSet.delete(
                next_state.in_flight_state_triggers,
                {trigger.source_object_id, trigger.ability_id}
              )
        }
      else
        next_state
      end

    stack_oid =
      case stacked_evs do
        [%Events.TriggerStacked{stack_object_id: oid} | _] -> oid
        _ -> nil
      end

    # CR 603.2c / CR 603.3d: Emit BecomesTargeted once per distinct targeted object (e.g. Ward).
    target_events =
      if stack_oid != nil do
        chosen_targets
        |> Map.values()
        |> List.flatten()
        |> Enum.filter(&match?({:object, _}, &1))
        |> Enum.uniq()
        |> Enum.map(fn ref ->
          %Events.BecomesTargeted{
            target_ref: ref,
            stack_object_id: stack_oid,
            controller_id: trigger.controller_id
          }
        end)
      else
        []
      end

    if target_events == [] do
      {next_state, stacked_evs}
    else
      {after_targets, tgt_evs} = EventPipeline.apply_all(next_state, target_events)
      {after_targets, stacked_evs ++ tgt_evs}
    end
  end

  # CR 702.165a–d: Snapshot abilities printed below the backup line once when the trigger
  # is put on the stack, excluding abilities granted by effects or added by copy exceptions.
  defp snapshot_backup_granted_mods(
         state,
         %PendingTrigger{
           effect: {:backup_resolve, _n, _subj},
           source_object_id: src_oid,
           line: backup_line
         },
         source_lki
       )
       when is_integer(backup_line) do
    source_chars =
      case Characteristics.get(state, src_oid) do
        {:ok, chars} -> chars
        {:error, _} -> source_lki && source_lki.characteristics
      end

    case source_chars do
      %Characteristics{abilities: abilities} when is_list(abilities) ->
        abilities
        |> Enum.filter(&backup_eligible_ability?(&1, backup_line))
        |> Enum.flat_map(&backup_ability_to_mods/1)

      _ ->
        []
    end
  end

  defp snapshot_backup_granted_mods(_state, _trigger, _source_lki), do: []

  defp backup_eligible_ability?(ab, backup_line) when is_map(ab) do
    not Map.get(ab, :granted?, false) and
      not Map.get(ab, :copy_added?, false) and
      not synthesized_keyword_ability?(ab) and
      is_integer(Map.get(ab, :line)) and
      ab.line > backup_line
  end

  defp backup_eligible_ability?(_, _), do: false

  defp synthesized_keyword_ability?(%{id: {:keyword_trigger, _, _}}), do: true
  defp synthesized_keyword_ability?(%{id: {:granted_keyword_trigger, _, _}}), do: true
  defp synthesized_keyword_ability?(%{id: {:granted_ability_keyword_trigger, _, _}}), do: true
  defp synthesized_keyword_ability?(_), do: false

  defp backup_ability_to_mods(%{kind: :keyword, keywords: kws}) when is_list(kws) do
    for kw <- kws, not match?({:backup, _}, kw), do: {:layer6, {:grant_keyword, kw}}
  end

  defp backup_ability_to_mods(ab) when is_map(ab) do
    [{:layer6, {:grant_ability, Map.put(ab, :preserve_line?, true)}}]
  end

  @prompt_handlers [
    :handle_order_triggers,
    :handle_trigger_choose_modes,
    :handle_trigger_choose_targets,
    :handle_trigger_divide_among_targets
  ]

  @doc false
  @spec determinize_prompt(GameState.t(), Prompt.t(), map()) ::
          {:ok, Prompt.t()} | {:error, :incompatible_checkpoint}
  def determinize_prompt(_state, %Prompt{continuation: {__MODULE__, fun, %{}}} = p, _m)
      when fun in @prompt_handlers,
      do: {:ok, p}

  def determinize_prompt(_state, _prompt, _moves), do: {:error, :incompatible_checkpoint}
end
