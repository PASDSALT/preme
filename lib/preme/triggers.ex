defmodule Preme.Triggers do
  @moduledoc """
  Coordinator for CR 603 triggered-ability collection (`Preme.EventPipeline`
  Stage 3) and APNAP stacking (`Preme.SBA` CR 117.5 fixed-point hook).

  ## Collection (`Preme.Triggers.Collection`)

    * `collect/3` batches simultaneous counter and damage events, runs a
      CR 603.10a look-back-in-time pass on `before_state` for leaves-the-battlefield
      events (preserving pre-departure characteristics, CR 603.3a effective
      controllers, and Stage 2 LKI), scans remaining post-triggerable events on
      `after_state`, and collects delayed (CR 603.7), madness (CR 702.35), and
      state-triggered (CR 603.8) abilities.
    * Enforces CR 603.4 intervening-`if` conditions and skips triggers whose
      controller has left the game (CR 800.4a). All collected triggered abilities
      are queued as `%Preme.PendingTrigger{}` entries rather than bypassing the
      stack.
    * Exposes CR 601.2c pre-payment `BecomesTargeted` snapshotting
      (`collect_becomes_targeted/4`, `enqueue_deferred/2`) and CR 603.2
      event-object identity helpers (`refers_to_event_object?/1`,
      `for_entity_id/1`).

  ## APNAP stacking (`flush_pending/3`)

    * Drains `state.pending_triggers` onto `:stack` in APNAP order (CR 603.3b),
      skipping departed players (CR 800.4a) and tracking active state triggers in
      `state.in_flight_state_triggers` so they cannot re-trigger mid-flush
      (CR 603.8).
    * Pre-removes triggers whose non-stack modes or targets are already
      unsatisfiable (CR 603.3c–d) before deciding whether to emit
      `:order_triggers`, then steps every surviving trigger (single or ordered)
      through `:choose_modes` (CR 603.3c, CR 700.2), `:choose_targets`
      (CR 603.3d), `:divide_among_targets` (CR 601.2d, CR 603.3d), backup-ability
      snapshotting (CR 702.165), `:stack` placement, and post-stacking
      `BecomesTargeted` emission (CR 603.2c).
    * Provides multiplayer departure recovery (`handle_player_departed/5`,
      `handle_other_player_departed/5`) and checkpoint determinization
      (`determinize_prompt/3`) for mid-flush prompts.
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
  alias Preme.Stack.TargetAnnouncement
  alias Preme.Stack.TargetPlan
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Triggers.Collection

  @typedoc """
  Outcome of advancing trigger stacking or handling a stacking prompt:
  completes with `{:ok, state, events}`, pauses for player input with
  `{:awaiting_input, player_id, prompt, state, events}`, or rejects invalid
  input with `{:error, reason}`.
  """
  @type step_result ::
          {:ok, GameState.t(), [Events.event()]}
          | {:awaiting_input, Player.id(), Prompt.t(), GameState.t(), [Events.event()]}
          | {:error, term()}

  @doc """
  Collects all triggered abilities caused by `executed_events` using
  `before_state` (for CR 603.10a look-back triggers) and `after_state` (for
  standard triggers, delayed triggers, madness, and state triggers), queuing
  `%Preme.PendingTrigger{}` entries onto `after_state.pending_triggers`.
  """
  @spec collect(GameState.t(), [Events.event()], GameState.t()) ::
          {GameState.t(), [Events.event()]}
  defdelegate collect(before_state, executed_events, after_state), to: Collection

  @doc """
  Checks all live objects for CR 603.8 state-triggered abilities
  (`event: :state_trigger`) whose conditions currently hold and that do not
  already have an instance in `state.pending_triggers`,
  `state.in_flight_state_triggers`, or `:stack`.
  """
  @spec collect_state_triggers(GameState.t()) :: {GameState.t(), [Events.event()]}
  defdelegate collect_state_triggers(state), to: Collection

  @doc """
  Evaluates a CR 603.4 / CR 608.2a intervening-`if` condition against `state`
  and `ctx`. Returns `true` when `condition` is `nil`.
  """
  @spec evaluate_condition(GameState.t(), term(), map()) :: boolean()
  defdelegate evaluate_condition(state, condition, ctx), to: Collection

  @doc """
  Snapshots "becomes the target of" triggers (such as ward) at CR 601.2c
  target-selection time before CR 601.2g–h costs are paid, returning deferred
  trigger entries to enqueue at CR 601.2i (or discard on CR 734.1 `:cancel`).

  CR 603.2c: deduplicates `refs` so each ability triggers at most once per
  distinct targeted object even if chosen for multiple target slots.
  """
  @spec collect_becomes_targeted(
          GameState.t(),
          [TargetSpec.target_ref()],
          Preme.GameObject.object_id(),
          Player.id()
        ) :: [map()]
  defdelegate collect_becomes_targeted(state, refs, stack_oid, controller_id), to: Collection

  @doc """
  Enqueues deferred CR 601.2c `BecomesTargeted` triggers onto
  `state.pending_triggers` once the spell or activated ability finishes being
  cast or activated (CR 601.2i), skipping any whose per-turn trigger limit is
  exhausted or whose controller has left the game (CR 800.4a).
  """
  @spec enqueue_deferred(GameState.t(), [map()]) :: {GameState.t(), [Events.event()]}
  defdelegate enqueue_deferred(state, deferred_list), to: Collection

  @doc """
  Returns `true` if a triggered ability's IR refers to the object its trigger
  event names (`:triggering_object`, a delayed trigger tracking the triggering
  move, or a target restriction such as `{:same_name_as, :triggering_object}`),
  inspected across the full unchosen ability: `effect`, `condition`, `targets`,
  and `modes` (CR 603.2).

  `trigger_condition` is excluded (checked only at trigger time, never at
  resolution), as are `filter` and `other_filter` (trigger-matching predicates).
  Nested ability scopes (granted abilities, custom specs, reflexive triggers)
  are not attributed to the outer trigger.
  """
  @spec refers_to_event_object?(map()) :: boolean()
  defdelegate refers_to_event_object?(trigger), to: Collection

  @doc """
  Returns the `entity_id` of the object named by a trigger's event when needed
  to disambiguate otherwise-identical trigger instances, or `nil` otherwise.

  Returns a non-`nil` `entity_id` iff the ability's IR refers to the event
  object and the trigger is not a self-only `:self` event (`persist`, `undying`,
  `cascade`, `storm`, whose IR uses `:triggering_object` as a synonym for
  `:self`).

  A map that already carries a precomputed `:for_entity_id` (such as a prompt
  summary or `stack_data`) returns it directly, since stacked triggers no longer
  carry `:event` or `:filter` and recomputing would misclassify self-only
  triggers.

  CR 603.3 / CR 603.3c: relies on the cached `refers?` flag captured before
  modal narrowing (`%PendingTrigger{event_object: %{refers?: _}}` or a summary's
  `:refers_to_event_object?`) so narrowing `modes` during
  `handle_trigger_choose_modes/4` does not drop the event-object identity when
  another unchosen mode referenced that object.
  """
  @spec for_entity_id(map()) :: GameObject.entity_id() | nil
  defdelegate for_entity_id(trigger_or_summary), to: Collection

  # Exposes the combined trigger-matcher clause manifest for template coverage checks.
  @doc false
  defdelegate __manifest_clauses__(), to: Collection

  # --- Multiplayer departure recovery during trigger stacking (CR 800.4a) ---

  # Prompt departure hook invoked when the player currently prompted for trigger
  # ordering, modes, targets, or division leaves the game (CR 800.4a): drops their
  # remaining triggers, prunes any of their in-flight state triggers, and resumes
  # APNAP stacking for surviving players.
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

  # Prompt departure hook invoked when a different player leaves the game while
  # a stacking prompt is open (CR 800.4a): prunes the departed player's queued
  # triggers and refreshes or removes the active prompt if their departure
  # invalidated legal targets or modes.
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

    action = trigger_target_action(trigger, chosen_targets)
    slot_ctx = TargetPlan.context(pid, action)
    chars_map = Characteristics.all(state)

    # CR 603.3d and 608.2b: only outstanding choices must still be possible.
    if Targeting.satisfiable?(state, [spec | rest_specs], slot_ctx, chars_map) do
      slot_opts =
        TargetAnnouncement.choose_options(state, pid, [spec | rest_specs], action, chars_map)

      updated_opts =
        Map.merge(
          prompt.options,
          Map.take(slot_opts, [:legal_targets, :min_targets, :max_targets])
        )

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

    case ModeSpec.offer(trigger.mode_count, modes, trigger.allow_repeat_modes?, legal_modes) do
      {:ok, min_m, max_m} ->
        legal_mode_ids = Enum.map(legal_modes, & &1.id)

        updated_ctx = %{
          ctx
          | legal_mode_ids: legal_mode_ids,
            remaining_players: live_players,
            remaining_triggers: live_triggers
        }

        updated = %{
          prompt
          | options:
              Map.merge(prompt.options, %{legal_modes: legal_mode_ids, min: min_m, max: max_m}),
            continuation: {__MODULE__, :handle_trigger_choose_modes, updated_ctx}
        }

        {:awaiting_input, pid, updated,
         %{state | priority_player_id: nil, pending_prompt: updated}, events}

      :none ->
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
        :handle_trigger_divide_among_targets,
        {departed_pid,
         %{remaining_players: rest_players, remaining_triggers: rest_triggers} = ctx},
        events
      ) do
    {live_players, live_triggers} =
      prune_departed_trigger_queue(state, departed_pid, rest_players, rest_triggers)

    # Preserve the original division, including shares that will be lost at resolution.
    updated_ctx = %{ctx | remaining_players: live_players, remaining_triggers: live_triggers}

    updated = %{
      prompt
      | continuation: {__MODULE__, :handle_trigger_divide_among_targets, updated_ctx}
    }

    {:awaiting_input, pid, updated, %{state | priority_player_id: nil, pending_prompt: updated},
     events}
  end

  def handle_other_player_departed(state, %Prompt{} = prompt, _fun, _info, events) do
    {:awaiting_input, prompt.player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  defp prune_departed_trigger_queue(state, _departed_pid, rest_players, rest_triggers) do
    live_players = Enum.filter(rest_players, &Player.live?(state.players, &1))

    live_triggers =
      Enum.filter(rest_triggers, fn %PendingTrigger{controller_id: ctrl} ->
        Player.live?(state.players, ctrl)
      end)

    {live_players, live_triggers}
  end

  defp departed_triggers_from_ctx(%{player_triggers: trigs}) when is_list(trigs), do: trigs

  defp departed_triggers_from_ctx(%{trigger: %PendingTrigger{} = trig} = ctx) do
    [trig | Map.get(ctx, :remaining_for_player, [])]
  end

  defp departed_triggers_from_ctx(_ctx), do: []

  @doc """
  Flushes all queued `state.pending_triggers` onto `:stack` in APNAP order
  (CR 603.3b), then invokes `apply(mod, fun, [state, ctx, events])`.

  Skips triggers controlled by players who have left the game (CR 800.4a) and
  records in-flight state triggers in `state.in_flight_state_triggers` until
  each is stacked or the flush completes so they cannot re-fire mid-flush
  (CR 603.8). Pauses with `{:awaiting_input, ...}` whenever a player must order
  multiple triggers, choose modes, choose targets, or divide an amount among
  targets.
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

  # Serializable continuation for `:order_triggers` prompts (CR 603.3b).
  # Expects `chosen_order` as a permutation of `prompt.options.trigger_ids` in
  # bottom-to-top stacking order (the last element becomes topmost and resolves first).
  @doc false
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

  # Serializable continuation for triggered-ability `:choose_modes` prompts
  # (CR 603.3c, CR 700.2). Mandatory triggers cannot be cancelled; chosen modes
  # are compiled into the trigger and propagated to remaining unique-mode copies.
  @doc false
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

  # Serializable continuation for triggered-ability `:choose_targets` prompts
  # (CR 603.3d). Mandatory triggers cannot be cancelled.
  @doc false
  @spec handle_trigger_choose_targets(GameState.t(), Prompt.t(), term(), map()) :: step_result()
  def handle_trigger_choose_targets(
        %GameState{} = state,
        %Prompt{player_id: pid},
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
    action = trigger_target_action(trigger, chosen_targets)

    with {:ok, next_chosen} <-
           TargetAnnouncement.select(
             state,
             pid,
             action,
             %{spec: spec, remaining_specs: rest_specs},
             answer
           ) do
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

  # Serializable continuation for triggered-ability `:divide_among_targets` prompts
  # (CR 601.2d, CR 603.3d).
  @doc false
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

  # --- APNAP stacking, modal/target announcement, and stack placement (CR 603.3b–d) ---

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
    active_specs = TargetAnnouncement.active_specs(target_specs, t_ctx)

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
    divide_specs = TargetPlan.divisions(trigger_target_action(trigger, chosen_targets))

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
    action = trigger_target_action(trigger, chosen_targets)
    slot_options = TargetAnnouncement.choose_options(state, pid, [spec | rest_specs], action)

    source_options = %{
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
      for_entity_id: for_entity_id(trigger)
    }

    prompt = %Prompt{
      id: prompt_id,
      player_id: pid,
      kind: :choose_targets,
      message: "#{player.name}: Choose target for {SELF}'s trigger.",
      allow_mana_abilities?: false,
      options: Map.merge(source_options, slot_options),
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
         [%TargetSpec{id: sid} = spec | rest_specs],
         chosen_targets,
         chosen_divisions,
         queue,
         acc_events
       ) do
    pid = trigger.controller_id
    action = trigger_target_action(trigger, chosen_targets)

    case TargetAnnouncement.divide_spec(pid, spec, action) do
      :skip ->
        continue_trigger_divisions(
          state,
          trigger,
          rest_specs,
          chosen_targets,
          chosen_divisions,
          queue,
          acc_events
        )

      {:ok, chosen_refs, total} ->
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

  defp trigger_target_action(%PendingTrigger{} = t, chosen_targets) do
    %{
      target_specs: t.targets,
      chosen_targets: chosen_targets,
      base_context: trigger_target_ctx(t)
    }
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

  # CR 700.2d: For "choose one that hasn't been chosen" triggers scoped to an
  # object, exclude modes recorded on the live object, its LKI, or prior copies
  # stacked earlier in the same flush.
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

    # CR 603.2c / CR 603.3d: Emit BecomesTargeted once per distinct targeted object (e.g. ward).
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

  # Stacking prompts expose only public trigger metadata, so checkpoint
  # determinization returns them unchanged without rebinding hidden cards.
  @doc false
  @spec determinize_prompt(GameState.t(), Prompt.t(), map()) ::
          {:ok, Prompt.t()} | {:error, :incompatible_checkpoint}
  def determinize_prompt(_state, %Prompt{continuation: {__MODULE__, fun, %{}}} = p, _m)
      when fun in @prompt_handlers,
      do: {:ok, p}

  def determinize_prompt(_state, _prompt, _moves), do: {:error, :incompatible_checkpoint}
end
