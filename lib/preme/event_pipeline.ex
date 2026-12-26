defmodule Preme.EventPipeline do
  @moduledoc """
  Three-stage structured mutation pipeline for `%Preme.GameState{}`:

      Stage 1: replacements & prevention (CR 614–616)
        -> Stage 2: pre-batch snapshot & event execution
        -> derived sub-batches -> Stage 3: reconciliation & trigger collection (CR 603)

  Every game-state mutation flows through this coordinator so simultaneous
  events share a single pre-batch snapshot of last-known information (CR 704.8)
  and rule effects (CR 104.3f), emit events once on the transition that commits
  them, and trigger abilities once over the completed batch:

    * **Stage 1 (CR 614–616):** `Preme.Replacements.plan_batch/2` applies
      self-replacement, replacement, and prevention effects. Single-card draws
      first offer CR 702.52 dredge via `Preme.EventPipeline.Dredge`.
    * **Stage 2 (execution):** Captures pre-batch LKI before mutating state,
      runs `PlayerLost` ahead of `PlayerWon` within the same batch (CR 104.3f),
      stamps a shared `batch_id` onto simultaneous zone moves, tokens, and
      face-up changes, adjusts combat deathtouch excess (CR 120.10, CR 702.2c),
      and ends the game immediately if losses leave one or zero active players
      (CR 104.2a, CR 104.4a).
    * **Derived sub-batches & Stage 3:** Advances deferred draw moves, damage
      counters (wither/infect/toxic), and aggregated lifelink life gain
      (CR 120.3f, CR 702.15b) through Stage 1 replacements via
      `Preme.EventPipeline.Batch`, reconciles layer-2 control changes
      (`Preme.Layers.ControlReconciler`, CR 613.1b) and combat membership
      (CR 506.4), and collects triggered abilities once via
      `Preme.Triggers.Collection.collect/3`.
    * **Post-batch tail (pausable path):** Prompts for CR 404.3 simultaneous
      graveyard ordering (`Preme.EventPipeline.GraveyardOrder`), then
      immediately returns any CR 610.3 exiled cards linked to permanents that
      just left `:battlefield` before invoking the caller's continuation.

  ## Entry points

    * `apply_all_and_continue/5` and `apply_all_with_batch_events/4` are the
      standard pausable entry points for any batch that may require player
      input (CR 616.1 choices, CR 614.12a entry choices, dredge, CR 404.3
      graveyard ordering, or CR 610.3 exile-link returns).
    * `apply_event/2` and `apply_all/2` execute synchronously for batches
      guaranteed not to pause for CR 616.1 choices or CR 610.3 returns
      (raising `ArgumentError` if either occurs).
    * Helper modules owned by this coordinator: `Preme.EventPipeline.Batch`,
      `Preme.EventPipeline.CompoundMove`, `Preme.EventPipeline.Dredge`,
      `Preme.EventPipeline.Entry`, and `Preme.EventPipeline.GraveyardOrder`.
  """

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.CombatState
  alias Preme.ContinuousEffect
  alias Preme.DelayedTrigger
  alias Preme.Effects.Myriad
  alias Preme.EventPipeline.Batch
  alias Preme.EventPipeline.CompoundMove
  alias Preme.EventPipeline.Dredge
  alias Preme.EventPipeline.GraveyardOrder
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Layers.ControlReconciler
  alias Preme.LKI
  alias Preme.ManaPool
  alias Preme.Player
  alias Preme.Predicate
  alias Preme.Predicate.Facts
  alias Preme.Prompt
  alias Preme.ReplacementEffect
  alias Preme.Replacements
  alias Preme.RuleEffects
  alias Preme.Targeting
  alias Preme.Triggers.Collection
  alias Preme.TurnHistory
  alias Preme.Zones
  require Preme.ZoneEntry, as: ZoneEntry

  @doc """
  Applies a single event synchronously through all three pipeline stages
  (equivalent to `apply_all(state, [event])`).

  Raises `ArgumentError` if Stage 1 or a derived sub-event requires a CR 616.1
  choice or if the batch triggers CR 610.3 exile-link returns.
  """
  @spec apply_event(GameState.t(), Events.event()) :: {GameState.t(), [Events.event()]}
  def apply_event(%GameState{} = state, event) do
    apply_all(state, [event])
  end

  @doc """
  Claims any matching floating one-shot `unclaimed_next_spell_filter` continuous
  effects controlled by `player_id` onto `stack_oid` once its stack
  characteristics are established (CR 601.2a–b, CR 611.2a, CR 702.51a).

  Called before CR 601.2f–h cost payment so granted payment keywords (such as
  convoke, improvise, or delve) function during payment; cancelled casts roll
  the claim back automatically via `pre_action_state`.
  """
  @spec claim_next_spell_effects_for_stack_object(
          GameState.t(),
          GameObject.object_id(),
          Player.id()
        ) :: GameState.t()
  def claim_next_spell_effects_for_stack_object(%GameState{} = state, stack_oid, player_id)
      when is_integer(stack_oid) do
    {kind, _origin} = cast_spell_object_info(state, stack_oid)
    chars = fetch_chars_or_nil(state, stack_oid)
    claim_next_spell_effects(state, stack_oid, player_id, kind, chars)
  end

  @doc """
  Applies a simultaneous batch of events synchronously through all three stages:

    1. Plans Stage 1 replacements (`Preme.Replacements.plan_batch/2`, CR 614–616).
    2. Captures pre-batch last-known information (CR 704.8) and rule effects
       before executing mutations, derived damage counters, and aggregated
       lifelink life gain.
    3. Reconciles layer-2 control changes and combat membership, then runs a
       single Stage 3 trigger-collection pass across the batch.

  Raises `ArgumentError` if Stage 1 or a derived sub-event hits a CR 616.1
  choice or if the batch triggers CR 610.3 exile-link returns; callers that may
  encounter either must use `apply_all_and_continue/5`.
  """
  @spec apply_all(GameState.t(), [Events.event()]) :: {GameState.t(), [Events.event()]}
  def apply_all(%GameState{} = state, []), do: {state, []}

  def apply_all(%GameState{} = before_state, events) when is_list(events) do
    # Stage 1: Replacements (CR 614–616). A batch that needs a player's choice must go
    # through `apply_all_and_continue/4`; deciding it silently here would break CR 616.1.
    case Replacements.plan_batch(before_state, events) do
      {:done, replaced_events} ->
        {next_state, emitted} = execute_and_collect(before_state, replaced_events)

        case extract_exile_link_returns(next_state, emitted) do
          {final_state, []} ->
            {final_state, emitted}

          {_final_state, _returns} ->
            raise ArgumentError,
                  "EventPipeline.apply_all/2 triggered CR 610.3 exile-link returns; " <>
                    "use apply_all_and_continue/4"
        end

      {:choose, pid, kind, _opts, _plan} ->
        raise ArgumentError,
              "EventPipeline.apply_all/2 met a CR 616.1 choice (#{inspect(kind)}) for #{inspect(pid)}; " <>
                "use apply_all_and_continue/4"
    end
  end

  defp track_deferred({:deferred_draw, %Events.DrawCard{player_id: pid}}, ctx),
    do: Map.update(ctx, :deferred_draw_players, MapSet.new([pid]), &MapSet.put(&1, pid))

  # CR 120.10 counts earlier damage in this batch, even when its -1/-1
  # counters still await replacement choices. Count the damage before any
  # counter multipliers and never mark it on the actual permanent.
  defp track_deferred(
         {:deferred_damage_counter, %Events.AddCounter{object_id: oid, kind: "-1/-1", amount: n}},
         ctx
       ),
       do: Map.update(ctx, {:pending_wither, oid}, n, &(&1 + n))

  defp track_deferred(_, ctx), do: ctx

  # Stages 2 and 3 for a synchronous batch whose Stage 1 replacements are final.
  defp execute_and_collect(before_state, []), do: {before_state, []}

  defp execute_and_collect(%GameState{} = before_state, replaced_events) do
    {after_state, emitted, pre_lki, _deferred, _deferred_draws, _batch_id} =
      execute_primary_stage(before_state, replaced_events, false)

    if after_state.status == :finished do
      {after_state, emitted}
    else
      {after_lifelink_state, lifelink_events} =
        apply_batch_lifelink(after_state, emitted, pre_lki)

      finalize_after_sub_batches(
        before_state,
        after_lifelink_state,
        emitted ++ lifelink_events,
        pre_lki
      )
    end
  end

  # CR 120.10, 702.2c. A single point of combat damage from a
  # deathtouch source is lethal for the whole simultaneous batch.
  # Charge that point to its source, even if other hits were visited
  # first. Preserve the larger excess for an already lethal recipient.
  defp combat_excess(events) do
    lethal =
      for %Events.DealDamage{combat?: true, deathtouch?: true, amount: n, target: target} <-
            events,
          n > 0,
          into: MapSet.new(),
          do: target

    if MapSet.size(lethal) == 0 do
      events
    else
      unpaid =
        Enum.filter(lethal, fn target ->
          first =
            Enum.find(
              events,
              &match?(
                %Events.DealDamage{combat?: true, target: ^target, amount: n} when n > 0,
                &1
              )
            )

          first.excess < first.amount
        end)
        |> MapSet.new()

      {result, _} =
        Enum.map_reduce(events, unpaid, fn
          %Events.DealDamage{combat?: true, target: target, amount: n} = hit, unpaid when n > 0 ->
            cond do
              not MapSet.member?(lethal, target) ->
                {hit, unpaid}

              hit.deathtouch? and MapSet.member?(unpaid, target) ->
                {%{hit | excess: n - 1}, MapSet.delete(unpaid, target)}

              true ->
                {%{hit | excess: n}, unpaid}
            end

          other, unpaid ->
            {other, unpaid}
        end)

      result
    end
  end

  defp execute_primary_stage(%GameState{} = before_state, replaced_events, defer_damage_counters?) do
    state_after_rep = before_state

    # Pre-batch LKI snapshot (CR 704.8) so simultaneous leaves see pre-batch characteristics
    pre_lki =
      state_after_rep
      |> snapshot_batch_lki(replaced_events)
      |> maybe_put_pre_batch_rule_effects(state_after_rep, replaced_events)
      |> then(fn m ->
        if defer_damage_counters?, do: Map.put(m, :defer_damage_counters?, true), else: m
      end)

    # Stage 2: Execute
    # CR 104.3f: If a player would simultaneously win and lose, they lose — run
    # PlayerLost events before PlayerWon events within the same simultaneous batch.
    ordered_events =
      if Enum.any?(replaced_events, &match?(%Events.PlayerWon{}, &1)) and
           Enum.any?(replaced_events, &match?(%Events.PlayerLost{}, &1)) do
        {losses, rest} = Enum.split_with(replaced_events, &match?(%Events.PlayerLost{}, &1))
        losses ++ rest
      else
        replaced_events
      end

    batch_id = state_after_rep.counters.next_timestamp

    {after_state, raw_emitted, _execution_context} =
      Enum.reduce(ordered_events, {state_after_rep, [], pre_lki}, fn ev,
                                                                     {acc_state, emitted, ctx} ->
        {next_state, new_events} = execute(acc_state, ev, ctx)
        {next_state, emitted ++ new_events, Enum.reduce(new_events, ctx, &track_deferred/2)}
      end)

    {deferred_wrappers, rest_emitted} =
      Enum.split_with(raw_emitted, &match?({:deferred_damage_counter, _}, &1))

    {deferred_draw_wrappers, emitted} =
      Enum.split_with(rest_emitted, &match?({:deferred_draw, _}, &1))

    deferred = Enum.map(deferred_wrappers, fn {:deferred_damage_counter, ev} -> ev end)

    deferred_draws =
      Enum.map(deferred_draw_wrappers, fn {:deferred_draw, draw_ev} -> {:draw, draw_ev} end)

    emitted = combat_excess(emitted)
    {after_state, emitted} = stamp_move_batch_id(after_state, emitted, batch_id)

    # CR 104.2a / CR 104.4a: If a player lost or conceded in this batch and zero or one
    # active player remains, the game ends immediately (overriding every "can't win" effect).
    {after_state, end_events} = maybe_end_game_after_losses(after_state, emitted)

    {after_state, emitted ++ end_events, Map.delete(pre_lki, :defer_damage_counters?), deferred,
     deferred_draws, batch_id}
  end

  defp finalize_after_sub_batches(
         _before_state,
         %GameState{status: :finished} = after_state,
         emitted,
         _pre_lki
       ) do
    {after_state, emitted}
  end

  defp finalize_after_sub_batches(before_state, after_state, emitted, pre_lki) do
    # CR 613.1b / CR 302.6 / CR 506.4: Turn layer-2 control changes caused by this batch
    # into ControlChanged events, executed before triggers are collected.
    {after_control_state, control_events} =
      after_state
      |> ControlReconciler.detect()
      |> Enum.reduce({after_state, []}, fn ev, {acc_state, acc_evs} ->
        {next_state, evs} = execute(acc_state, ev, pre_lki)
        {next_state, acc_evs ++ evs}
      end)

    # CR 506.4 / CR 506.4c / CR 506.4d: Remove combatants that stopped being creatures
    # and attacked planeswalkers that stopped being planeswalkers.
    after_combat_state = reconcile_combat_membership(after_control_state)

    all_emitted = emitted ++ control_events

    # Stage 3: Collect triggers once over the complete simultaneous batch.
    {final_state, trigger_events} =
      Collection.collect(before_state, all_emitted, after_combat_state)

    {final_state, all_emitted ++ trigger_events}
  end

  defp maybe_put_pre_batch_rule_effects(pre_lki, state, events) do
    if Enum.any?(events, &(match?(%Events.PlayerLost{}, &1) or match?(%Events.PlayerWon{}, &1))) do
      Map.put(pre_lki, :rule_effects, Characteristics.rule_effects(state))
    else
      pre_lki
    end
  end

  defp reconcile_combat_membership(%GameState{combat: nil} = state), do: state

  defp reconcile_combat_membership(
         %GameState{combat: %CombatState{attackers: a, blockers: b}} = state
       )
       when map_size(a) == 0 and map_size(b) == 0,
       do: state

  defp reconcile_combat_membership(%GameState{combat: %CombatState{} = combat} = state) do
    chars_map = Characteristics.all(state)

    combat1 =
      combat
      |> non_creature_combatants(state, chars_map)
      |> Enum.reduce(combat, &CombatState.remove_combatant(&2, &1))

    combat2 =
      combat1
      |> non_planeswalker_attack_targets(state, chars_map)
      |> Enum.reduce(combat1, &CombatState.remove_attack_target(&2, &1))

    %{state | combat: combat2}
  end

  defp non_creature_combatants(combat, state, chars_map) do
    (Map.keys(combat.attackers) ++ Map.keys(combat.blockers))
    |> Enum.uniq()
    |> Enum.reject(&battlefield_has_type?(state, chars_map, &1, :creature))
  end

  defp non_planeswalker_attack_targets(combat, state, chars_map) do
    for({_aid, {:object, pw_oid}} <- combat.attackers, do: pw_oid)
    |> Enum.uniq()
    |> Enum.reject(&battlefield_has_type?(state, chars_map, &1, :planeswalker))
  end

  defp battlefield_has_type?(state, chars_map, oid, type) do
    with {:ok, %{zone: :battlefield}} <- Map.fetch(state.objects, oid),
         {:ok, %{types: types}} <- Map.fetch(chars_map, oid) do
      type in types
    else
      _ -> false
    end
  end

  defp maybe_end_game_after_losses(%GameState{status: :finished} = state, _emitted),
    do: {state, []}

  defp maybe_end_game_after_losses(%GameState{} = state, emitted) do
    any_left? =
      Enum.any?(emitted, fn
        %Events.PlayerLost{} -> true
        %Events.PlayerConceded{} -> true
        _ -> false
      end)

    if any_left? do
      remaining = GameState.active_players(state)
      total_players = length(state.turn_order)

      cond do
        remaining == [] ->
          execute(state, %Events.GameEnded{outcome: :draw}, %{})

        length(remaining) == 1 and total_players > 1 ->
          [winner] = remaining
          execute(state, %Events.GameEnded{outcome: {:win, winner}}, %{})

        true ->
          {state, []}
      end
    else
      {state, []}
    end
  end

  defp stamp_move_batch_id(state, emitted, batch_id) do
    {tagged, objects} =
      Enum.map_reduce(emitted, state.objects, fn
        %Events.MoveZone{new_object_id: new_oid} = mz, objs when is_integer(new_oid) ->
          {%{mz | batch_id: batch_id}, put_object_batch_id(objs, new_oid, batch_id)}

        %Events.CreateToken{object_ids: oids} = ct, objs when is_list(oids) and oids != [] ->
          next_objs = Enum.reduce(oids, objs, &put_object_batch_id(&2, &1, batch_id))
          {ct, next_objs}

        %Events.TurnedFaceUp{object_id: oid} = tfu, objs when is_integer(oid) ->
          {tfu, put_turned_face_up_batch_id(objs, oid, batch_id)}

        ev, objs ->
          {ev, objs}
      end)

    {%{state | objects: objects}, tagged}
  end

  defp put_object_batch_id(objs, oid, batch_id) do
    case Map.fetch(objs, oid) do
      {:ok, obj} -> Map.put(objs, oid, %{obj | meta: %{obj.meta | move_batch_id: batch_id}})
      :error -> objs
    end
  end

  defp put_turned_face_up_batch_id(objs, oid, batch_id) do
    case Map.fetch(objs, oid) do
      {:ok, obj} ->
        Map.put(objs, oid, %{obj | meta: %{obj.meta | turned_face_up_batch_id: batch_id}})

      :error ->
        objs
    end
  end

  defp apply_turn_face_up_counters(obj, oid, pid, ts, counters_to_add) do
    counters_to_add
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce({obj.counters, obj.counter_timestamps || %{}, []}, fn
      {kind, amt}, {c_acc, ts_acc, evs} when is_binary(kind) and is_integer(amt) and amt > 0 ->
        next_c = Map.update(c_acc, kind, amt, &(&1 + amt))
        next_ts = Map.put(ts_acc, kind, ts)

        add_ev = %Events.AddCounter{
          object_id: oid,
          kind: kind,
          amount: amt,
          by_player_id: pid,
          from_effect?: true
        }

        {next_c, next_ts, evs ++ [add_ev]}

      _, acc ->
        acc
    end)
  end

  @doc """
  Applies a simultaneous batch of events through the pausable pipeline and
  invokes the serializable continuation `{mod, fun, ctx}` with
  `(state, ctx, prior_events ++ new_events)` (or four arguments when
  `with_batch?: true`).

  Handles CR 702.52 dredge offers on single-card draws, Stage 1 replacement and
  entry prompts (CR 616.1, CR 614.12a), pausable derived sub-batches
  (`Preme.EventPipeline.Batch`), CR 404.3 simultaneous graveyard ordering, and
  CR 610.3 exile-link returns.

  ## Options

    * `:with_batch?` - when `true`, invokes `k` with four arguments
      `(state, ctx, caller_events, batch_events)`. Defaults to `false`.
    * `:on_illegal_filtered_discard` - optional `{mod, fun, ctx}` abort
      callback invoked under CR 701.9c / CR 734.1 if a replacement moves a
      characteristic-filtered discard cost to a hidden zone without revealing
      it.
  """
  @spec apply_all_and_continue(
          GameState.t(),
          [Events.event()],
          {module(), atom(), map()},
          [Events.event()],
          keyword()
        ) :: term()
  def apply_all_and_continue(
        %GameState{} = state,
        events,
        {_mod, _fun, _ctx} = k,
        prior_events \\ [],
        opts \\ []
      ) do
    # CR 121.2, 121.6b: Turn and VM submit one draw at a time. Check
    # again after each replacement, including cards milled by the last one.
    with [%Events.DrawCard{player_id: pid} = draw] <- events,
         true <- live_player?(state, pid),
         [_ | _] = choices <- Dredge.options(state, pid) do
      prompt = %{reason: :dredge, options: choices ++ [:draw]}
      ctx = %{draw: draw, k: k, with_batch?: Keyword.get(opts, :with_batch?, false)}
      pause_for_replacement_choice(state, pid, :choose_option, prompt, ctx, prior_events)
    else
      _ -> plan_and_continue(state, events, k, prior_events, opts)
    end
  end

  defp plan_and_continue(state, events, k, prior_events, opts) do
    abort = Keyword.get(opts, :on_illegal_filtered_discard)
    with_batch? = Keyword.get(opts, :with_batch?, false)

    case Replacements.plan_batch(state, events) do
      {:done, replaced} ->
        execute_or_abort_filtered_discard(
          state,
          replaced,
          k,
          prior_events,
          with_batch?,
          {abort, []}
        )

      {:choose, pid, kind, prompt_opts, plan} ->
        base =
          if with_batch?, do: %{plan: plan, k: k, with_batch?: true}, else: %{plan: plan, k: k}

        ctx = if abort, do: Map.put(base, :on_illegal_filtered_discard, abort), else: base

        pause_for_replacement_choice(state, pid, kind, prompt_opts, ctx, prior_events)
    end
  end

  @doc """
  Same as `apply_all_and_continue/5` with `with_batch?: true`, invoking `k`
  with four arguments `(state, ctx, caller_events, batch_events)`.

  `batch_events` contains only the events produced by this batch (isolated from
  `prior_events` even across prompt pauses, for lexical `:let` bindings).
  Forward only `caller_events` to the next continuation; it already includes
  this action's events, whereas after a pause `batch_events` can also contain
  events delivered by the transition that opened the prompt.
  """
  @spec apply_all_with_batch_events(
          GameState.t(),
          [Events.event()],
          {module(), atom(), map()},
          [Events.event()]
        ) :: term()
  def apply_all_with_batch_events(
        %GameState{} = state,
        events,
        {_mod, _fun, _ctx} = k,
        prior_events \\ []
      ) do
    apply_all_and_continue(state, events, k, prior_events, with_batch?: true)
  end

  # Serialized prompt continuation for CR 702.52 dredge choices, CR 616.1
  # replacement/prevention ordering, and CR 614.12a "as enters" choices.
  # `:valid_card_names` is injected transiently by the engine for `:choose_card_name`
  # and popped here so it is never persisted inside `%GameState{}`. An answer
  # rejected by the plan returns `{:error, _}` and leaves the prompt pending.
  @doc false
  @spec handle_replacement_choice(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_replacement_choice(state, prompt, answer, %{draw: draw} = ctx) do
    cleared = %{state | pending_prompt: nil}

    cond do
      answer == :draw ->
        plan_and_continue(cleared, [draw], ctx.k, [], with_batch?: ctx.with_batch?)

      answer in prompt.options.options ->
        Dredge.replace_draw(cleared, draw.player_id, answer, ctx)

      true ->
        {:error, :invalid_option_choice}
    end
  end

  def handle_replacement_choice(%GameState{} = state, %Prompt{}, answer, %{plan: plan} = ctx) do
    cleared = %{state | pending_prompt: nil}
    {valid_card_names, clean_ctx} = Map.pop(ctx, :valid_card_names)

    case Replacements.resume(cleared, plan, answer, valid_card_names: valid_card_names) do
      {:error, _} = err ->
        err

      {:done, replaced} ->
        resume_planned_events(cleared, replaced, clean_ctx, [])

      {:choose, pid, kind, opts, next_plan} ->
        pause_for_replacement_choice(cleared, pid, kind, opts, %{clean_ctx | plan: next_plan}, [])
    end
  end

  # Prompt-owner departure hook invoked via `Preme.Prompt.owner_departed/3` when
  # the player answering a dredge, replacement, or graveyard-order prompt leaves
  # the game (CR 800.4a).
  @doc false
  def handle_player_departed(state, _prompt, :handle_replacement_choice, %{draw: _} = ctx, events) do
    Dredge.resume(state, ctx, events, [])
  end

  def handle_player_departed(
        %GameState{} = state,
        %Prompt{player_id: departed_pid},
        :handle_replacement_choice,
        %{plan: _} = ctx,
        events
      ) do
    refresh_replacement(state, departed_pid, ctx, events)
  end

  # CR 800.4a: The departed owner's cards left the game with them, so their arrangement is
  # moot and the remaining owners answer in turn. The concession's own events belong to this
  # transition, so they are handed out here and never stored for a second delivery.
  def handle_player_departed(
        %GameState{} = state,
        %Prompt{},
        :handle_graveyard_order,
        ctx,
        events
      ) do
    gather_graveyard_order_choices(state, Map.get(ctx, :pending_plans, []), ctx, events)
  end

  def handle_player_departed(_state, _prompt, _fun, _ctx, _events), do: :fallback

  defp resume_planned_events(
         state,
         replaced,
         %{batch: %Batch{} = batch, draw_completion: draw_ev} = clean_ctx,
         prior_events
       ) do
    batch_id = Map.get(batch, :batch_id) || state.counters.next_timestamp

    {after_subs, sub_emitted} =
      execute_replaced_draw_sub_batch(state, replaced, draw_ev, batch.pre_lki, batch_id)

    advance_sub_batches(
      after_subs,
      Batch.append_emitted(batch, sub_emitted),
      clean_ctx.k,
      prior_events,
      Map.get(clean_ctx, :with_batch?, false)
    )
  end

  defp resume_planned_events(
         state,
         replaced,
         %{batch: %Batch{} = batch} = clean_ctx,
         prior_events
       ) do
    batch_id = Map.get(batch, :batch_id) || state.counters.next_timestamp

    {after_subs, sub_emitted} =
      execute_replaced_sub_batch(state, replaced, batch.pre_lki, batch_id)

    advance_sub_batches(
      after_subs,
      Batch.append_emitted(batch, sub_emitted),
      clean_ctx.k,
      prior_events,
      Map.get(clean_ctx, :with_batch?, false)
    )
  end

  # Legacy checkpoint compatibility: upgrades plain `%{sub_batch: ...}` contexts saved
  # before `Preme.EventPipeline.Batch` existed.
  defp resume_planned_events(
         state,
         replaced,
         %{sub_batch: %{before_state: before_state, primary_emitted: primary, pre_lki: pre_lki}} =
           clean_ctx,
         prior_events
       ) do
    lifelink_events = build_batch_lifelink_events(state, primary, pre_lki)
    batch = Batch.new(before_state, pre_lki, primary, [lifelink_events])
    resume_planned_events(state, replaced, Map.put(clean_ctx, :batch, batch), prior_events)
  end

  defp resume_planned_events(state, replaced, clean_ctx, prior_events) do
    execute_or_abort_filtered_discard(
      state,
      replaced,
      clean_ctx.k,
      prior_events,
      Map.get(clean_ctx, :with_batch?, false),
      {Map.get(clean_ctx, :on_illegal_filtered_discard), prior_events}
    )
  end

  # CR 701.9c: A card discarded to pay a cost that specifies a characteristic about the
  # discarded card is illegal if a replacement effect moves it to a hidden zone without
  # revealing it; return to the moment before the cost was paid (CR 734.1).
  # Costs from an initial announcement roll back with it. When a player
  # leaves during a replacement choice, the events of that new action
  # remain committed even if the surviving replacement cancels payment.
  defp execute_or_abort_filtered_discard(
         state,
         replaced,
         k,
         prior_events,
         with_batch?,
         {abort, committed}
       ) do
    if abort != nil and illegal_hidden_filtered_discard?(replaced) do
      {abort_mod, abort_fun, abort_ctx} = abort

      case apply(abort_mod, abort_fun, [state, abort_ctx]) do
        {:ok, out, events} ->
          {:ok, out, committed ++ events}

        {:awaiting_input, pid, prompt, out, events} ->
          {:awaiting_input, pid, prompt, out, committed ++ events}

        other ->
          other
      end
    else
      execute_pausable_batch_and_continue(state, replaced, k, prior_events, with_batch?)
    end
  end

  # CR 120.4c / CR 120.3f / CR 616.1: Runs Stage 2 on `replaced`, then advances any
  # derived sub-batches (toxic/infect/wither counters and aggregated lifelink life gain)
  # through `Replacements.plan_batch` so every CR 616.1 choice pauses and resumes cleanly
  # before a single Stage 3 finalization and trigger collection pass.
  defp execute_pausable_batch_and_continue(before_state, [], k, prior_events, with_batch?) do
    finish_batch_and_continue(before_state, [], k, prior_events, with_batch?)
  end

  defp execute_pausable_batch_and_continue(before_state, replaced, k, prior_events, with_batch?) do
    {after_primary, primary_emitted, pre_lki, deferred_counters, deferred_draws, batch_id} =
      execute_primary_stage(before_state, replaced, true)

    if after_primary.status == :finished do
      finish_batch_and_continue(after_primary, primary_emitted, k, prior_events, with_batch?)
    else
      lifelink_events = build_batch_lifelink_events(after_primary, primary_emitted, pre_lki)

      batch =
        Batch.new(
          before_state,
          pre_lki,
          primary_emitted,
          deferred_draws ++ [deferred_counters, lifelink_events],
          batch_id
        )

      advance_sub_batches(after_primary, batch, k, prior_events, with_batch?)
    end
  end

  defp advance_sub_batches(
         %GameState{status: :finished} = state,
         batch,
         k,
         prior_events,
         with_batch?
       ) do
    finish_batch_and_continue(state, batch.emitted, k, prior_events, with_batch?)
  end

  defp advance_sub_batches(state, %Batch{} = batch, k, prior_events, with_batch?) do
    batch_id = Map.get(batch, :batch_id) || state.counters.next_timestamp

    case Batch.pop_next(batch) do
      :done ->
        {final_state, new_events} =
          finalize_after_sub_batches(batch.before_state, state, batch.emitted, batch.pre_lki)

        finish_batch_and_continue(final_state, new_events, k, prior_events, with_batch?)

      {:next, {:draw, %Events.DrawCard{player_id: pid} = draw_ev}, next_batch} ->
        if Player.live?(state.players, pid) do
          case List.first(Zones.card_ids(state, {:library, pid})) do
            nil ->
              # CR 121.4 / CR 704.5b: Mark player as having attempted to draw from empty library.
              player = Map.fetch!(state.players, pid)
              players = Map.put(state.players, pid, %{player | drew_from_empty_library?: true})
              next_state = %{state | players: players}

              advance_sub_batches(
                next_state,
                Batch.append_emitted(next_batch, [%{draw_ev | failed?: true}]),
                k,
                prior_events,
                with_batch?
              )

            top_oid ->
              move = CompoundMove.for_draw(pid, top_oid)

              advance_draw_sub_batch(
                state,
                %{draw_ev | object_id: top_oid},
                move,
                next_batch,
                batch_id,
                k,
                prior_events,
                with_batch?
              )
          end
        else
          advance_sub_batches(state, next_batch, k, prior_events, with_batch?)
        end

      {:next, {:draw_move, draw_ev, move}, next_batch} ->
        advance_draw_sub_batch(
          state,
          draw_ev,
          move,
          next_batch,
          batch_id,
          k,
          prior_events,
          with_batch?
        )

      {:next, sub_events, next_batch} ->
        case Replacements.plan_batch(state, sub_events) do
          {:done, replaced_subs} ->
            {after_subs, sub_emitted} =
              execute_replaced_sub_batch(state, replaced_subs, next_batch.pre_lki, batch_id)

            advance_sub_batches(
              after_subs,
              Batch.append_emitted(next_batch, sub_emitted),
              k,
              prior_events,
              with_batch?
            )

          {:choose, pid, kind, prompt_opts, sub_plan} ->
            pause_for_replacement_choice(
              state,
              pid,
              kind,
              prompt_opts,
              %{plan: sub_plan, k: k, with_batch?: with_batch?, batch: next_batch},
              prior_events
            )
        end
    end
  end

  defp advance_draw_sub_batch(
         state,
         draw_ev,
         move,
         next_batch,
         batch_id,
         k,
         prior_events,
         with_batch?
       ) do
    case Replacements.plan_batch(state, [move]) do
      {:done, replaced_subs} ->
        {after_subs, sub_emitted} =
          execute_replaced_draw_sub_batch(
            state,
            replaced_subs,
            draw_ev,
            next_batch.pre_lki,
            batch_id
          )

        advance_sub_batches(
          after_subs,
          Batch.append_emitted(next_batch, sub_emitted),
          k,
          prior_events,
          with_batch?
        )

      {:choose, pid, kind, prompt_opts, sub_plan} ->
        pause_for_replacement_choice(
          state,
          pid,
          kind,
          prompt_opts,
          %{
            plan: sub_plan,
            k: k,
            with_batch?: with_batch?,
            batch: next_batch,
            draw_completion: draw_ev
          },
          prior_events
        )
    end
  end

  defp execute_replaced_sub_batch(state, replaced_subs, pre_lki, batch_id) do
    {notes, actual_subs} =
      Enum.split_with(replaced_subs, &match?(%Events.ReplacementsOrdered{}, &1))

    {after_subs, sub_emitted} =
      (actual_subs ++ notes)
      |> Enum.reduce({state, []}, fn ev, {acc_state, acc_evs} ->
        {next_state, evs} = execute(acc_state, ev, pre_lki)
        {next_state, acc_evs ++ evs}
      end)

    {after_subs, sub_emitted} = stamp_move_batch_id(after_subs, sub_emitted, batch_id)
    {after_subs, end_events} = maybe_end_game_after_losses(after_subs, sub_emitted)
    {after_subs, sub_emitted ++ end_events}
  end

  defp execute_replaced_draw_sub_batch(state, replaced_subs, draw_ev, pre_lki, batch_id) do
    {notes, actual_subs} =
      Enum.split_with(replaced_subs, &match?(%Events.ReplacementsOrdered{}, &1))

    {after_subs, moved_events} =
      (actual_subs ++ notes)
      |> Enum.reduce({state, []}, fn ev, {acc_state, acc_evs} ->
        {next_state, evs} = execute(acc_state, ev, pre_lki)
        {next_state, acc_evs ++ evs}
      end)

    {after_subs, moved_events} = stamp_move_batch_id(after_subs, moved_events, batch_id)

    {after_draw, draw_events} =
      if after_subs.status == :finished,
        do: {after_subs, moved_events},
        else: finish_draw_from_moved_events(after_subs, draw_ev, moved_events)

    {after_end, end_events} = maybe_end_game_after_losses(after_draw, draw_events)
    {after_end, draw_events ++ end_events}
  end

  defp illegal_hidden_filtered_discard?(replaced) do
    Enum.any?(replaced, fn
      %Events.DiscardCard{filtered_cost?: true, move: %Events.MoveZone{to: to, reveal?: rev?}} ->
        rev? != true and not Zones.public?(to)

      _ ->
        false
    end)
  end

  # Serialized continuation invoked after a CR 610.3 exile-link return batch finishes.
  @doc false
  def after_exile_returns(
        %GameState{} = state,
        %{k: {mod, fun, kctx}, with_batch?: true, batch_events: b},
        all_events
      ) do
    apply(mod, fun, [state, kctx, all_events, b])
  end

  def after_exile_returns(%GameState{} = state, %{k: {mod, fun, kctx}}, all_events) do
    apply(mod, fun, [state, kctx, all_events])
  end

  # CR 610.3 / CR 111.8: After Stages 2 & 3 of a batch finish, immediately return any
  # non-token exiled cards linked to permanents that just left `:battlefield` as a
  # follow-up one-shot batch (never using the stack, pausing for CR 303.4f / ETB choices).
  defp finish_batch_and_continue(
         %GameState{status: :finished} = state,
         new_events,
         _k,
         prior_events,
         _with_batch?
       ) do
    {:ok, state, prior_events ++ new_events}
  end

  # CR 404.3: A batch that put two or more cards into one graveyard simultaneously pauses
  # for the owner's arrangement before the batch tail runs, after the cards are already in
  # their public zone and every replacement effect has been applied (CR 614.6).
  defp finish_batch_and_continue(state, new_events, k, prior_events, with_batch?) do
    case GraveyardOrder.plans(state, new_events) do
      [] ->
        batch_tail(state, new_events, k, prior_events ++ new_events, with_batch?)

      plans ->
        # Single-delivery invariant: the batch's moves are already committed in `state`, so
        # the first pause hands the driver `prior_events ++ new_events` once, and subsequent
        # transitions (an answer or concession) emit only the events they themselves produce.
        cont = %{k: k, with_batch?: with_batch?, batch_events: new_events}

        gather_graveyard_order_choices(state, plans, cont, prior_events ++ new_events)
    end
  end

  # --- Simultaneous graveyard ordering (CR 404.3) ---

  # Serialized prompt continuation for `:order_graveyard_cards` (CR 404.3): expects an
  # exact permutation of `prompt.options.cards` listed top first; any other answer
  # returns `{:error, :invalid_graveyard_order}` and leaves the prompt pending.
  @doc false
  @spec handle_graveyard_order(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_graveyard_order(state, prompt, answer, ctx) do
    GraveyardOrder.answer(state, prompt, answer, ctx) |> finish_graveyard_order()
  end

  # Other-player departure hook invoked when a non-owner leaves the game while a
  # graveyard-order or replacement prompt is open (CR 800.4a).
  @doc false
  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{options: %{cards: _}} = prompt,
        :handle_graveyard_order,
        {departed_pid, ctx},
        events
      ) do
    GraveyardOrder.handle_departure(state, prompt, {departed_pid, ctx}, events)
    |> finish_graveyard_order()
  end

  # CR 800.4a: A departure can invalidate replacement ordering, prevention splits,
  # attachment/copy/return/reveal/opponent-hand choices, or a borrowed entering
  # object even when the prompt owner stays. Re-evaluate affected prompts while
  # keeping unrelated value prompt IDs intact.
  def handle_other_player_departed(
        state,
        %Prompt{} = prompt,
        :handle_replacement_choice,
        {departed_pid, %{plan: plan} = ctx},
        events
      ) do
    if replacement_prompt_needs_refresh?(state, prompt, plan) do
      refresh_replacement(%{state | pending_prompt: nil}, departed_pid, ctx, events)
    else
      pruned_plan = Replacements.prune_departed_non_active(state, plan, departed_pid)

      updated = %{
        prompt
        | continuation: {__MODULE__, :handle_replacement_choice, %{ctx | plan: pruned_plan}}
      }

      {:awaiting_input, prompt.player_id, updated,
       %{state | priority_player_id: nil, pending_prompt: updated}, events}
    end
  end

  def handle_other_player_departed(state, %Prompt{} = prompt, _fun, _info, events) do
    {:awaiting_input, prompt.player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  @board_dependent_replacement_kinds [
    :choose_replacement,
    :choose_prevention_split,
    :choose_attach
  ]

  @board_dependent_replacement_reasons [
    :myriad_attack,
    :mobilize_attack,
    :devour,
    :return,
    :enter_as_copy,
    :look_hand,
    :reveal
  ]

  defp replacement_prompt_needs_refresh?(state, %Prompt{kind: kind, options: opts}, plan) do
    kind in @board_dependent_replacement_kinds or
      Map.get(opts, :reason) in @board_dependent_replacement_reasons or
      missing_prompt_object?(state, opts) or
      Replacements.active_sub_object_departed?(state, plan)
  end

  defp missing_prompt_object?(state, opts) do
    Enum.any?([:source_object_id, :object_id], fn key ->
      case Map.get(opts, key) do
        oid when is_integer(oid) -> not Map.has_key?(state.objects, oid)
        _ -> false
      end
    end)
  end

  defp gather_graveyard_order_choices(state, plans, cont, events) do
    GraveyardOrder.advance(state, plans, cont, events) |> finish_graveyard_order()
  end

  defp refresh_replacement(state, departed_pid, %{plan: plan} = ctx, events) do
    clean_ctx = Map.delete(ctx, :valid_card_names)

    case Replacements.handle_player_departed(state, plan, departed_pid) do
      {:done, replaced} ->
        resume_planned_events(state, replaced, clean_ctx, events)

      {:choose, pid, kind, opts, next_plan} ->
        pause_for_replacement_choice(
          state,
          pid,
          kind,
          opts,
          %{clean_ctx | plan: next_plan},
          events
        )
    end
  end

  defp finish_graveyard_order({:refresh, state, prompt, live_cards, ctx, rest_plans, events}) do
    refreshed = refresh_graveyard_order_prompt(prompt, live_cards, ctx, rest_plans)
    cleared = %{state | pending_prompt: refreshed, priority_player_id: nil}
    {:awaiting_input, prompt.player_id, refreshed, cleared, events}
  end

  defp finish_graveyard_order({:pause, state, pid, cards, rest_plans, cont, emit_events}) do
    player = Map.fetch!(state.players, pid)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: pid,
      kind: :order_graveyard_cards,
      message: "#{player.name}: Order #{length(cards)} cards put into your graveyard, top first.",
      options: %{cards: cards, owner_id: pid},
      continuation:
        {__MODULE__, :handle_graveyard_order,
         Map.merge(cont, %{cards: cards, pending_plans: rest_plans})},
      allow_mana_abilities?: false
    }

    {:awaiting_input, pid, prompt, %{state | pending_prompt: prompt, priority_player_id: nil},
     emit_events}
  end

  # Runs the batch tail (`extract_exile_link_returns/2`, then `k`) once graveyard ordering
  # is settled. Because the batch's events were already delivered on the pause that raised
  # the prompt, this transition emits only the events it produced itself (empty on a plain
  # answer, or the departure events when a player left).
  defp finish_graveyard_order({:resume, state, cont, emit_events}) do
    batch_tail(state, cont.batch_events, cont.k, emit_events, cont.with_batch?)
  end

  defp finish_graveyard_order({:error, _} = error), do: error

  # CR 800.4a: The prompt a driver holds and the list the continuation validates an answer
  # against must be the same list, so both are rewritten from the pile.
  defp refresh_graveyard_order_prompt(prompt, live_cards, cont, rest_plans) do
    options = Map.put(prompt.options, :cards, live_cards)

    continuation =
      {__MODULE__, :handle_graveyard_order,
       Map.merge(cont, %{cards: live_cards, pending_plans: rest_plans})}

    %{prompt | options: options, continuation: continuation}
  end

  defp batch_tail(state, new_events, {mod, fun, kctx}, caller_events, with_batch?) do
    {next_state, return_moves} = extract_exile_link_returns(state, new_events)

    case return_moves do
      [] ->
        if with_batch? do
          apply(mod, fun, [next_state, kctx, caller_events, new_events])
        else
          apply(mod, fun, [next_state, kctx, caller_events])
        end

      moves ->
        apply_all_and_continue(
          next_state,
          moves,
          {__MODULE__, :after_exile_returns,
           %{k: {mod, fun, kctx}, with_batch?: with_batch?, batch_events: new_events}},
          caller_events
        )
    end
  end

  defp extract_exile_link_returns(%GameState{exile_links: []} = state, _new_events),
    do: {state, []}

  defp extract_exile_link_returns(%GameState{exile_links: links} = state, new_events) do
    left_bf =
      new_events
      |> Enum.flat_map(fn
        %Events.MoveZone{from: :battlefield, to: to, object_id: oid}
        when to != :battlefield and is_integer(oid) ->
          [oid]

        %Events.CeaseToExist{object_id: oid, lki_snapshot: %{zone: :battlefield}}
        when is_integer(oid) ->
          [oid]

        _ ->
          []
      end)
      |> MapSet.new()

    {triggered, kept_raw} =
      Enum.split_with(links, &MapSet.member?(left_bf, &1.source_object_id))

    # Prune stale links whose exiled object is no longer in :exile (CR 400.7).
    kept =
      Enum.filter(kept_raw, fn %{exiled_object_id: eoid} ->
        match?(%GameObject{zone: :exile}, Map.get(state.objects, eoid))
      end)

    return_moves =
      triggered
      |> Enum.flat_map(fn %{exiled_object_id: eoid} ->
        case Map.get(state.objects, eoid) do
          # CR 111.8: A token that has left the battlefield can't return.
          %GameObject{zone: :exile, kind: kind, owner_id: owner} when kind != :token ->
            [
              %Events.MoveZone{
                object_id: eoid,
                to: :battlefield,
                controller_id: owner,
                reason: :exile_return,
                position: :bottom
              }
            ]

          _ ->
            []
        end
      end)

    {%{state | exile_links: kept}, return_moves}
  end

  defp pause_for_replacement_choice(state, pid, kind, opts, ctx, emitted_events) do
    {side_events, clean_opts} = Map.pop(opts, :side_events, [])
    {prompt_id, state} = GameState.allocate_prompt_id(state)
    message = replacement_prompt_message(kind, clean_opts)

    prompt = %Prompt{
      id: prompt_id,
      player_id: pid,
      kind: kind,
      message: message,
      allow_mana_abilities?: false,
      options: clean_opts,
      continuation: {__MODULE__, :handle_replacement_choice, ctx}
    }

    {:awaiting_input, pid, prompt, %{state | pending_prompt: prompt, priority_player_id: nil},
     emitted_events ++ side_events}
  end

  defp replacement_prompt_message(:choose_replacement, _opts),
    do: "Choose the replacement or prevention effect to apply first."

  defp replacement_prompt_message(:choose_creature_type, _opts), do: "Choose a creature type."
  defp replacement_prompt_message(:choose_color, _opts), do: "Choose a color."
  defp replacement_prompt_message(:choose_card_name, _opts), do: "Choose any card name."

  defp replacement_prompt_message(:choose_option, %{reason: :dredge}),
    do: "Choose a card to dredge or draw normally."

  defp replacement_prompt_message(:choose_option, %{reason: :mobilize_attack}),
    do: "Choose who this Warrior token attacks."

  defp replacement_prompt_message(:choose_option, %{reason: :myriad_attack}),
    do: "Choose who this Myriad token attacks."

  defp replacement_prompt_message(:choose_player, _opts), do: "Choose a player."

  defp replacement_prompt_message(:choose_prevention_split, _opts),
    do: "Choose how to divide damage prevented by the shield."

  defp replacement_prompt_message(:choose_attach, _opts),
    do: "Choose a permanent or player to attach to."

  defp replacement_prompt_message(:confirm_may, opts),
    do: "Choose whether to #{Map.get(opts, :action, "perform the optional action")}."

  defp replacement_prompt_message(:pay_optional_cost, _opts),
    do: "Choose whether to pay the optional cost."

  defp replacement_prompt_message(:choose_objects, %{reason: :devour, multiplier: n}),
    do: "Devour #{n}: Choose any number of creatures you control to sacrifice."

  defp replacement_prompt_message(:choose_objects, _opts), do: "Choose object(s)."

  defp snapshot_batch_lki(state, events) do
    oids =
      events
      |> Enum.flat_map(fn
        %Events.MoveZone{object_id: oid} when not is_nil(oid) -> [oid]
        %Events.DestroyPermanent{object_id: oid} when not is_nil(oid) -> [oid]
        %Events.CounterStackObject{object_id: oid} when not is_nil(oid) -> [oid]
        %Events.DiscardCard{object_id: oid} when not is_nil(oid) -> [oid]
        %Events.SurveilCompleted{graveyard: gy_ids} when is_list(gy_ids) -> gy_ids
        %Events.CeaseToExist{object_id: oid} when not is_nil(oid) -> [oid]
        %Events.DealDamage{source_id: src_id} when not is_nil(src_id) -> [src_id]
        _ -> []
      end)
      |> Enum.uniq()

    build_lki_snapshots(state, oids)
  end

  defp build_lki_snapshots(_state, []), do: %{}

  defp build_lki_snapshots(state, oids) do
    chars_map = Characteristics.all(state)
    Enum.reduce(oids, %{}, &put_lki_snapshot(&2, state, chars_map, &1))
  end

  defp put_lki_snapshot(acc, state, chars_map, oid) do
    case Map.fetch(state.objects, oid) do
      {:ok, obj} ->
        Map.put(
          acc,
          oid,
          LKI.from_object(obj, Map.fetch!(chars_map, oid),
            attacking?: LKI.attacking_in_state?(state, oid),
            blocking?: LKI.blocking_in_state?(state, oid)
          )
        )

      :error ->
        acc
    end
  end

  # --- Stage 2: Event execution ---

  defp execute(
         state,
         %Events.StartingPlayerChosen{starting_player_id: sp, turn_order: order} = ev,
         _pre_lki
       ) do
    {%{state | turn_order: order, active_player_id: sp}, [ev]}
  end

  defp execute(state, %Events.MulliganDecision{} = ev, _pre_lki) do
    {state, [ev]}
  end

  defp execute(
         state,
         %Events.TurnStarted{turn_number: tn, active_player_id: active_pid} = ev,
         _pre_lki
       ) do
    # CR 305.2: Reset lands played this turn for all players at turn start.
    players =
      Map.new(state.players, fn {pid, player} ->
        {pid, %{player | lands_played_this_turn: 0}}
      end)

    # CR 302.6: Mark permanents currently controlled by active_pid as continuously
    # controlled, and clear stale active_pid control on permanents they no longer control.
    objects = update_turn_start_control(state, active_pid)

    next_schedule = %{
      state.turn_schedule
      | extra_phases_after: %{},
        pending_phase_queue: []
    }

    next_state = %{
      state
      | turn_number: tn,
        active_player_id: active_pid,
        players: players,
        objects: objects,
        turn_history: TurnHistory.reset_for_turn(state.turn_history),
        turn_schedule: next_schedule
    }

    {next_state, [ev]}
  end

  defp execute(state, %Events.PhaseChanged{phase: phase} = ev, _pre_lki) do
    {%{state | phase: phase}, [ev]}
  end

  defp execute(state, %Events.StepChanged{phase: phase, step: :upkeep} = ev, _pre_lki) do
    players =
      case state.active_player_id do
        nil ->
          state.players

        active_pid ->
          Map.update!(state.players, active_pid, fn p ->
            %{p | upkeeps_begun: p.upkeeps_begun + 1}
          end)
      end

    {%{state | phase: phase, step: :upkeep, players: players}, [ev]}
  end

  defp execute(state, %Events.StepChanged{phase: phase, step: step} = ev, _pre_lki)
       when step == :declare_attackers or phase == :postcombat_main do
    history = Map.put(state.turn_history, :attack_window_closed?, true)
    {%{state | phase: phase, step: step, turn_history: history}, [ev]}
  end

  defp execute(state, %Events.StepChanged{phase: phase, step: step} = ev, _pre_lki) do
    {%{state | phase: phase, step: step}, [ev]}
  end

  defp execute(state, %Events.MoveZone{object_id: oid, to: raw_to_zone} = ev, pre_lki) do
    case Map.fetch(state.objects, oid) do
      :error ->
        {state, []}

      {:ok, %GameObject{} = old_obj} ->
        # CR 400.3: A card/object going to any hand, graveyard, or library goes to its owner's.
        to_zone = ZoneEntry.owner_zone(raw_to_zone, old_obj.owner_id)
        execute_move_zone(state, old_obj, to_zone, %{ev | to: to_zone}, pre_lki)
    end
  end

  defp execute(state, %Events.DrawCard{player_id: pid} = ev, pre_lki) do
    if live_player?(state, pid) do
      execute_live_draw_card(state, pid, ev, pre_lki)
    else
      {state, []}
    end
  end

  defp execute(state, %Events.DiscardCard{player_id: pid, object_id: oid} = ev, pre_lki) do
    move = CompoundMove.for_discard(ev)

    {next_state, moved_events} = execute_decided_move(state, ev.move, move, pre_lki)

    case Enum.find(moved_events, &match?(%Events.MoveZone{}, &1)) do
      %Events.MoveZone{} = moved ->
        done_ev = %{
          ev
          | new_object_id: moved.new_object_id,
            entity_id: moved.entity_id,
            move: moved
        }

        next_state = %{
          next_state
          | turn_history: TurnHistory.record_event(next_state.turn_history, done_ev)
        }

        if ev.reason == :cycling do
          {cycle_num, next_history} = TurnHistory.record_cycle(next_state.turn_history, pid)
          next_state = %{next_state | turn_history: next_history}

          cycled_ev = %Events.CardCycled{
            player_id: pid,
            object_id: oid,
            new_object_id: moved.new_object_id,
            entity_id: moved.entity_id,
            cycle_number: cycle_num
          }

          {next_state, moved_events ++ [done_ev, cycled_ev]}
        else
          {next_state, moved_events ++ [done_ev]}
        end

      nil ->
        {next_state, moved_events}
    end
  end

  defp execute(state, %Events.PhaseOut{} = ev, _pre_lki), do: Preme.Phasing.phase_out(state, ev)
  defp execute(state, %Events.PhaseIn{} = ev, _pre_lki), do: Preme.Phasing.phase_in(state, ev)

  defp execute(state, %Events.TapPermanent{object_id: oid} = ev, _pre_lki) do
    case Map.fetch(state.objects, oid) do
      {:ok, %GameObject{tapped?: false} = obj} ->
        {%{state | objects: Map.put(state.objects, oid, %{obj | tapped?: true})},
         [%{ev | changed?: true}]}

      _ ->
        {state, []}
    end
  end

  defp execute(state, %Events.UntapPermanent{object_id: oid} = ev, _pre_lki) do
    case Map.fetch(state.objects, oid) do
      {:ok, %GameObject{tapped?: true} = obj} ->
        {%{state | objects: Map.put(state.objects, oid, %{obj | tapped?: false})},
         [%{ev | changed?: true}]}

      _ ->
        {state, []}
    end
  end

  defp execute(state, %Events.PlayLand{player_id: pid} = ev, pre_lki) do
    move = CompoundMove.for_play_land(ev)

    {next_state, moved_events} = execute_decided_move(state, ev.move, move, pre_lki)
    player = Map.fetch!(next_state.players, pid)

    players =
      Map.put(next_state.players, pid, %{
        player
        | lands_played_this_turn: player.lands_played_this_turn + 1
      })

    done_ev =
      case Enum.find(moved_events, &match?(%Events.MoveZone{}, &1)) do
        %Events.MoveZone{} = moved ->
          %{ev | new_object_id: moved.new_object_id, entity_id: moved.entity_id, move: moved}

        nil ->
          ev
      end

    next_history =
      case ev.permission_use do
        {src_oid, ptype} when is_integer(src_oid) and is_atom(ptype) ->
          TurnHistory.record_permission_use(next_state.turn_history, src_oid, ptype)

        _ ->
          next_state.turn_history
      end

    {%{next_state | players: players, turn_history: next_history}, moved_events ++ [done_ev]}
  end

  defp execute(
         state,
         %Events.CastSpell{object_id: oid, player_id: pid, permission_use: perm_use} = ev,
         _pre_lki
       ) do
    {kind, origin_zone} = cast_spell_object_info(state, oid)
    pre_chars = fetch_chars_or_nil(state, oid)

    # CR 611.2a / CR 702.85a / CR 702.40a: Claim any matching floating one-shot
    # "the next ... spell you cast this turn has cascade/storm" effects onto `oid`
    # before snapshotting chars and before Stage 3 trigger collection.
    state = claim_next_spell_effects(state, oid, pid, kind, pre_chars)
    chars = fetch_chars_or_nil(state, oid) || pre_chars

    {seq, th} =
      TurnHistory.record_spell_cast(state.turn_history, oid, pid, kind, chars, origin_zone)

    th = maybe_record_permission_use(th, perm_use)
    {%{state | turn_history: th}, [%{ev | cast_seq: seq}]}
  end

  # CR 606.3 / CR 602.5b: record the activation counts the ability's limits read.
  defp execute(
         state,
         %Events.ActivateAbility{source_object_id: oid, ability_id: ab_id} = ev,
         _pre_lki
       ) do
    next_state =
      Enum.reduce(ev.limits, state, fn
        :loyalty, acc ->
          %{acc | turn_history: TurnHistory.record_loyalty_activation(acc.turn_history, oid)}

        :per_turn, acc ->
          %{
            acc
            | turn_history: TurnHistory.record_ability_activation(acc.turn_history, oid, ab_id)
          }

        :per_object, acc ->
          case Map.get(acc.objects, oid) do
            %GameObject{} = obj ->
              counts = Map.update(obj.activations || %{}, ab_id, 1, &(&1 + 1))
              %{acc | objects: Map.put(acc.objects, oid, %{obj | activations: counts})}

            nil ->
              acc
          end
      end)

    {next_state, [ev]}
  end

  # CR 602.2a: Place an activated ability object onto :stack.
  defp execute(state, %Events.PutAbilityOnStack{stack_data: sd} = ev, _pre_lki) when is_map(sd) do
    {stack_oid, state} = GameState.allocate_object_id(state)
    {ts, state} = GameState.allocate_timestamp(state)

    ab_obj = %GameObject{
      object_id: stack_oid,
      entity_id: nil,
      kind: :ability,
      definition_id: ev.definition_id,
      owner_id: ev.player_id,
      controller_id: ev.player_id,
      zone: :stack,
      base: nil,
      stack_data: sd,
      timestamp: ts,
      entered_turn: state.turn_number
    }

    zones = Map.update!(state.zones, :stack, &[stack_oid | &1])
    objects = Map.put(state.objects, stack_oid, ab_obj)
    {%{state | zones: zones, objects: objects}, [%{ev | stack_object_id: stack_oid}]}
  end

  defp execute(state, %Events.PutAbilityOnStack{} = ev, _pre_lki) do
    {state, [ev]}
  end

  defp execute(state, %Events.ResolveSpell{} = ev, _pre_lki) do
    {state, [ev]}
  end

  defp execute(state, %Events.ResolveAbility{} = ev, _pre_lki) do
    {state, [ev]}
  end

  defp execute(
         state,
         %Events.AddMana{
           player_id: pid,
           mana_type: mt,
           source_id: src_id,
           amount: amt,
           tag: tag,
           restriction: restr,
           on_spend_effect: on_spend_eff,
           persist_until_eot?: persist?,
           snow_source?: preset_snow?
         } = ev,
         pre_lki
       ) do
    player = Map.fetch!(state.players, pid)
    # CR 106.11: Adding {S} adds {C}; snow property comes from the source's snow supertype.
    effective_mt = if mt == :S, do: :C, else: mt
    snow_source? = preset_snow? or snow_mana_source?(state, src_id, pre_lki)

    next_pool =
      ManaPool.add_special(player.mana_pool, effective_mt, amt,
        tag: tag,
        restriction: restr,
        on_spend_effect: on_spend_eff,
        persist_until_eot?: persist?,
        snow_source?: snow_source?
      )

    players = Map.put(state.players, pid, %{player | mana_pool: next_pool})
    done_ev = %{ev | mana_type: effective_mt, snow_source?: snow_source?}
    {%{state | players: players}, [done_ev]}
  end

  # CR 106.6 / CR 400.7a: Tagged units spent are recorded on the event for Stage 3 delayed
  # triggers; matching `on_spend_effect` units immediately register continuous effects on the
  # spell on `:stack` (inherently non-copiable per CR 707.2, migrating to `:battlefield` on entry).
  defp execute(state, %Events.SpendMana{player_id: pid, allocation: alloc} = ev, _pre_lki) do
    player = Map.fetch!(state.players, pid)

    {:ok, next_pool, tags, spent_effects, snow_spent} =
      ManaPool.spend_tracked_detailed(
        player.mana_pool,
        alloc,
        ev.prefer_tags,
        ev.spend_context,
        ev.prefer_units
      )

    players = Map.put(state.players, pid, %{player | mana_pool: next_pool})

    next_state =
      %{state | players: players}
      |> record_spell_payment(ev.spent_on, snow_spent, player.mana_pool, next_pool)

    done_ev = %{
      ev
      | tags: tags,
        spent_units: player.mana_pool.units -- next_pool.units,
        spent_effects: spent_effects,
        snow_spent: snow_spent
    }

    {after_eff_state, reg_evs} =
      apply_mana_on_spend_effects(next_state, pid, ev.spent_on, ev.spend_context, spent_effects)

    {after_eff_state, [done_ev | reg_evs]}
  end

  # CR 106.4 / CR 500.5: Emptied mana is lost; a delayed trigger on spending a lost unit can
  # never trigger and is removed.
  defp execute(state, %Events.EmptyManaPool{player_id: pid} = ev, _pre_lki) do
    player = Map.fetch!(state.players, pid)

    with false <- ManaPool.empty?(player.mana_pool),
         {next_pool, removed} when map_size(removed) > 0 <-
           ManaPool.empty(player.mana_pool, Map.get(ev, :reason, :step_or_phase)) do
      remaining_tags = MapSet.new(ManaPool.tags(next_pool))

      lost_tags =
        Enum.reject(ManaPool.tags(player.mana_pool), &MapSet.member?(remaining_tags, &1))

      players = Map.put(state.players, pid, %{player | mana_pool: next_pool})

      delayed =
        Enum.reject(state.delayed_triggers, fn
          %DelayedTrigger{event: {:mana_spent, tag}} -> tag in lost_tags
          _ -> false
        end)

      {%{state | players: players, delayed_triggers: delayed}, [%{ev | removed: removed}]}
    else
      _ -> {state, []}
    end
  end

  # CR 603.7a: A delayed triggered ability exists from the moment it is created.
  defp execute(
         state,
         %Events.CreateDelayedTrigger{delayed_trigger: %DelayedTrigger{} = dt} = ev,
         _pre_lki
       ) do
    {id, state} = if is_nil(dt.id), do: GameState.allocate_effect_id(state), else: {dt.id, state}
    dt = %{dt | id: id}
    {%{state | delayed_triggers: state.delayed_triggers ++ [dt]}, [%{ev | delayed_trigger: dt}]}
  end

  # CR 707.10 / CR 800.4b / CR 800.4d: A copy of a spell is put directly onto the stack
  # (on top); it isn't cast. If its controller has left the game, it isn't created.
  # CR 707.10c / CR 702.21a: Each distinct target becomes targeted by the copy once placed.
  defp execute(state, %Events.CreateSpellCopy{object: %GameObject{} = copy} = ev, _pre_lki) do
    if live_player?(state, copy.controller_id) do
      execute_live_create_spell_copy(state, copy, ev)
    else
      {state, []}
    end
  end

  defp execute(state, %Events.DealDamage{amount: amt}, _pre_lki) when amt <= 0 do
    {state, []}
  end

  defp execute(
         state,
         %Events.DealDamage{
           source_id: src_id,
           target: {:player, pid},
           amount: amt,
           combat?: combat?
         } =
           ev,
         pre_lki
       ) do
    case Map.fetch(state.players, pid) do
      {:ok, %Player{lost?: false} = player} ->
        {src_chars, src_ctrl} = source_damage_chars(state, src_id, pre_lki)
        src_kws = if src_chars, do: src_chars.keywords, else: MapSet.new()
        infect? = MapSet.member?(src_kws, :infect)

        # CR 120.3b / CR 120.3g / CR 120.4c / CR 702.90b / CR 702.164c:
        # Combine infect and combat-damage toxic poison counters into one AddPlayerCounter
        # event so player-counter replacements apply once to the total damage result.
        toxic_val =
          if combat? and src_chars, do: Characteristics.total_toxic_value(src_chars), else: 0

        total_poison = if(infect?, do: amt, else: 0) + toxic_val

        {state, base_evs} =
          if infect? do
            next_history = TurnHistory.record_event(state.turn_history, ev)
            {%{state | turn_history: next_history}, [ev]}
          else
            new_life = player.life - amt
            players = Map.put(state.players, pid, %{player | life: new_life})

            life_ev = %Events.LifeChange{
              player_id: pid,
              delta: -amt,
              new_life: new_life,
              reason: :damage
            }

            next_history =
              state.turn_history
              |> TurnHistory.record_event(ev)
              |> TurnHistory.record_event(life_ev)

            {%{state | players: players, turn_history: next_history}, [ev, life_ev]}
          end

        {state, poison_evs} =
          if total_poison > 0 do
            execute_damage_counter_sub_event(
              state,
              %Events.AddPlayerCounter{
                player_id: pid,
                kind: "poison",
                amount: total_poison,
                by_player_id: src_ctrl
              },
              pre_lki
            )
          else
            {state, []}
          end

        {state, base_evs ++ poison_evs}

      _ ->
        {state, []}
    end
  end

  defp execute(state, %Events.DealDamage{target: {:object, oid}} = ev, pre_lki) do
    case Map.fetch(state.objects, oid) do
      {:ok, %GameObject{zone: :battlefield} = obj} ->
        apply_permanent_damage(state, obj, ev, pre_lki)

      _ ->
        {state, []}
    end
  end

  # CR 119.9 / CR 119.10: Changing life by 0 does not cause a life gain or loss event.
  defp execute(state, %Events.LifeChange{delta: 0}, _pre_lki), do: {state, []}

  defp execute(state, %Events.LifeChange{player_id: pid, delta: delta} = ev, _pre_lki) do
    case Map.fetch(state.players, pid) do
      {:ok, %Player{lost?: false} = player} ->
        apply_life_change(state, pid, player, delta, ev)

      _ ->
        {state, []}
    end
  end

  # CR 701.19a / CR 614.8: Consume the one-shot regeneration shield, remove all marked
  # damage and deathtouch flag, tap the permanent (emitting TapPermanent only if it was
  # untapped), and remove it from combat (preserving blocked_attackers per CR 509.1h).
  defp execute(
         state,
         %Events.RegeneratePermanent{
           object_id: oid,
           shield_effect_id: shield_id,
           controller_id: ctrl
         } = ev,
         _pre_lki
       ) do
    remaining_repls = Enum.reject(state.replacement_effects, &(&1.id == shield_id))
    state = %{state | replacement_effects: remaining_repls}

    case Map.fetch(state.objects, oid) do
      {:ok, %GameObject{zone: :battlefield} = obj} ->
        was_tapped? = obj.tapped?

        updated = %{
          obj
          | tapped?: true,
            damage_marked: 0,
            damaged_by_deathtouch?: false
        }

        next_state = %{
          state
          | objects: Map.put(state.objects, oid, updated),
            combat: CombatState.remove_from_combat(state.combat, oid)
        }

        emitted =
          if was_tapped? do
            [ev]
          else
            [%Events.TapPermanent{object_id: oid, player_id: ctrl, changed?: true}, ev]
          end

        {next_state, emitted}

      _ ->
        {state, []}
    end
  end

  defp execute(state, %Events.DestroyPermanent{object_id: oid} = ev, pre_lki) do
    # CR 608.2h / CR 701.8a / CR 702.12b: Check :indestructible against pre-batch
    # characteristics so simultaneous destruction honors static indestructible grants.
    chars_result =
      case Map.get(pre_lki, oid) do
        %{characteristics: chars} -> {:ok, chars}
        _ -> Characteristics.get(state, oid)
      end

    with {:ok, %GameObject{zone: :battlefield, owner_id: owner_id}} <-
           Map.fetch(state.objects, oid),
         {:ok, chars} <- chars_result,
         false <- MapSet.member?(chars.keywords, :indestructible) do
      move = CompoundMove.for_destroy(ev, owner_id)

      {next_state, moved_events} = execute_decided_move(state, ev.move, move, pre_lki)

      case Enum.find(moved_events, &match?(%Events.MoveZone{}, &1)) do
        %Events.MoveZone{} = moved ->
          done_ev = %{ev | new_object_id: moved.new_object_id, lki_snapshot: moved.lki_snapshot}
          {next_state, moved_events ++ [done_ev]}

        nil ->
          {next_state, moved_events}
      end
    else
      # CR 702.12b: Permanents with indestructible can't be destroyed.
      _ ->
        {state, []}
    end
  end

  defp execute(state, %Events.CeaseToExist{object_id: oid} = ev, pre_lki) do
    case Map.fetch(state.objects, oid) do
      {:ok, %GameObject{zone: zone}} ->
        lki_snap = Map.get(pre_lki, oid) || LKI.capture(state, oid)
        zones = Map.update!(state.zones, zone, &List.delete(&1, oid))
        bf_ids = Map.get(zones, :battlefield, [])

        objects =
          state.objects
          |> Map.delete(oid)
          |> detach_attached_to(bf_ids, oid)

        lki = Map.put(state.lki, oid, lki_snap)

        combat =
          if zone == :battlefield,
            do: CombatState.remove_from_combat(state.combat, oid),
            else: state.combat

        done_ev = %{ev | lki_snapshot: lki_snap}
        history = TurnHistory.record_event(state.turn_history, done_ev)

        {%{
           state
           | zones: zones,
             objects: objects,
             lki: lki,
             combat: combat,
             turn_history: history
         }, [done_ev]}

      :error ->
        {state, []}
    end
  end

  defp execute(state, %Events.ClearDamage{object_id: oid} = ev, _pre_lki) when not is_nil(oid) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: :battlefield} = obj ->
        cleared = %{obj | damage_marked: 0, damaged_by_deathtouch?: false}
        ids = if obj.damage_marked > 0, do: [oid], else: []
        {put_in(state.objects[oid], cleared), [%{ev | cleared_ids: ids}]}

      _ ->
        {state, []}
    end
  end

  defp execute(state, %Events.ClearDamage{} = ev, _pre_lki) do
    {objects, cleared} =
      Enum.reduce(state.objects, {state.objects, []}, fn
        {oid, %GameObject{damage_marked: dmg} = obj}, {acc_objs, acc_ids} when dmg > 0 ->
          {Map.put(acc_objs, oid, %{obj | damage_marked: 0}), [oid | acc_ids]}

        _, acc ->
          acc
      end)

    # CR 514.2 explicitly includes phased-out permanents.
    {phased_out, cleared} =
      Enum.reduce(state.phased_out, {state.phased_out, cleared}, fn
        {oid, {pid, %{damage_marked: n} = obj}}, {acc, ids} when n > 0 ->
          {Map.put(acc, oid, {pid, %{obj | damage_marked: 0}}), [oid | ids]}

        _, acc ->
          acc
      end)

    if cleared == [] do
      {state, []}
    else
      {%{state | objects: objects, phased_out: phased_out},
       [%{ev | cleared_ids: Enum.reverse(cleared)}]}
    end
  end

  defp execute(state, %Events.BecomeRenowned{object_id: oid} = ev, _pre_lki) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: :battlefield, meta: %{renowned?: false}} ->
        {put_in(state.objects[oid].meta.renowned?, true), [ev]}

      _ ->
        {state, []}
    end
  end

  defp execute(state, %Events.AddCounter{object_id: oid, kind: kind, amount: amt} = ev, _pre_lki)
       when is_integer(amt) and amt > 0 do
    case Map.fetch(state.objects, oid) do
      {:ok, %GameObject{counters: counters, counter_timestamps: c_ts} = obj} ->
        # CR 613.7c: Each counter of that kind receives the new timestamp.
        {ts, state} = GameState.allocate_timestamp(state)
        next_counters = Map.update(counters, kind, amt, &(&1 + amt))
        next_c_ts = Map.put(c_ts, kind, ts)

        objects =
          Map.put(state.objects, oid, %{
            obj
            | counters: next_counters,
              counter_timestamps: next_c_ts
          })

        {%{state | objects: objects}, [ev]}

      :error ->
        {state, []}
    end
  end

  defp execute(state, %Events.AddCounter{}, _pre_lki), do: {state, []}

  defp execute(
         state,
         %Events.AddPlayerCounter{player_id: pid, kind: kind, amount: amt} = ev,
         _pre_lki
       )
       when is_integer(amt) and amt > 0 do
    case Map.fetch(state.players, pid) do
      {:ok, %{lost?: false} = player} ->
        next_counters = Map.update(player.counters || %{}, kind, amt, &(&1 + amt))
        players = Map.put(state.players, pid, %{player | counters: next_counters})
        {%{state | players: players}, [ev]}

      _ ->
        {state, []}
    end
  end

  defp execute(state, %Events.AddPlayerCounter{}, _pre_lki), do: {state, []}

  defp execute(
         state,
         %Events.RemovePlayerCounter{player_id: pid, kind: kind, amount: amt} = ev,
         _pre_lki
       )
       when is_integer(amt) and amt > 0 do
    with {:ok, %{lost?: false} = player} <- Map.fetch(state.players, pid),
         counters = player.counters || %{},
         current = Map.get(counters, kind, 0),
         removed when removed > 0 <- min(current, amt) do
      next_counters = put_or_delete_counter(counters, kind, current - removed)
      players = Map.put(state.players, pid, %{player | counters: next_counters})
      {%{state | players: players}, [%{ev | amount: removed}]}
    else
      _ -> {state, []}
    end
  end

  defp execute(state, %Events.RemovePlayerCounter{}, _pre_lki), do: {state, []}

  defp execute(
         state,
         %Events.RemoveCounter{object_id: oid, kind: kind, amount: amt} = ev,
         _pre_lki
       )
       when is_integer(amt) and amt > 0 do
    with {:ok, %GameObject{counters: counters, counter_timestamps: c_ts} = obj} <-
           Map.fetch(state.objects, oid),
         current = Map.get(counters, kind, 0),
         removed when removed > 0 <- min(current, amt) do
      {next_counters, next_c_ts} =
        update_object_counters(counters, c_ts, kind, current - removed)

      objects =
        Map.put(state.objects, oid, %{
          obj
          | counters: next_counters,
            counter_timestamps: next_c_ts
        })

      {%{state | objects: objects}, [%{ev | amount: removed}]}
    else
      _ -> {state, []}
    end
  end

  defp execute(state, %Events.RemoveCounter{}, _pre_lki), do: {state, []}

  # CR 701.3a–c / CR 301.5c / CR 613.7e: Allowlist attachment guard.
  # Re-attaching to the same object is a no-op preserving timestamp; moving to a
  # different object updates attached_to and allocates a fresh timestamp.
  defp execute(
         state,
         %Events.AttachPermanent{object_id: oid, target_id: target_id} = ev,
         _pre_lki
       ) do
    with {:ok, %GameObject{zone: :battlefield} = src_obj} <- Map.fetch(state.objects, oid),
         {:ok, %GameObject{zone: :battlefield}} <- Map.fetch(state.objects, target_id),
         true <- oid != target_id,
         # CR 701.3b–c: Attaching to the same permanent does nothing and keeps timestamp.
         true <- src_obj.attached_to != target_id,
         true <- legal_attachment?(state, oid, target_id) do
      {ts, state} = GameState.allocate_timestamp(state)
      updated = %{src_obj | attached_to: target_id, timestamp: ts}
      objects = Map.put(state.objects, oid, updated)
      {%{state | objects: objects}, [%{ev | previous_target_id: src_obj.attached_to}]}
    else
      _ -> {state, []}
    end
  end

  # CR 701.3d / CR 704.5n / CR 704.5p / CR 702.103f: Unattach (and unbestow) permanent
  # while leaving it on `:battlefield`.
  defp execute(
         state,
         %Events.UnattachPermanent{object_id: oid, unbestow?: unbestow?} = ev,
         _pre_lki
       ) do
    case Map.fetch(state.objects, oid) do
      {:ok, %GameObject{zone: :battlefield, attached_to: prev, bestowed?: was_bestowed?} = obj}
      when not is_nil(prev) or (unbestow? and was_bestowed?) ->
        objects = Map.put(state.objects, oid, %{obj | attached_to: nil, bestowed?: false})
        {%{state | objects: objects}, [%{ev | previous_target_id: prev}]}

      _ ->
        {state, []}
    end
  end

  # CR 114.1–114.4 / CR 800.4d: Create an emblem in :command zone whose ability functions
  # in :command (skipped if the player has already left the game).
  defp execute(
         state,
         %Events.CreateEmblem{controller_id: ctrl, emblem_name: name, ability: ability} = ev,
         _pre_lki
       ) do
    if live_player?(state, ctrl) do
      execute_live_create_emblem(state, ctrl, name, ability, ev)
    else
      {state, []}
    end
  end

  defp execute(state, %Events.BecomesTargeted{} = ev, _pre_lki), do: {state, [ev]}

  defp execute(
         state,
         %Events.CreateToken{controller_id: ctrl, token_def: token_def, amount: amt} = ev,
         _pre_lki
       )
       when is_integer(amt) and amt > 0 do
    case Map.fetch(state.players, ctrl) do
      {:ok, %Player{lost?: false}} ->
        create_tokens(state, ctrl, token_def, amt, ev)

      _ ->
        {state, []}
    end
  end

  defp execute(state, %Events.CreateToken{}, _pre_lki), do: {state, []}

  defp execute(state, %Events.Investigate{player_id: pid} = ev, _pre_lki) do
    {num, history} = TurnHistory.record_investigate(state.turn_history, pid)
    {%{state | turn_history: history}, [%{ev | investigate_number: num}]}
  end

  defp execute(state, %Events.Explore{} = ev, _pre_lki), do: {state, [ev]}
  defp execute(state, %Events.ExploreCompleted{} = ev, _pre_lki), do: {state, [ev]}

  defp execute(
         state,
         %Events.ScryCompleted{player_id: pid, top: top_ids, bottom: bottom_ids} = ev,
         _pre_lki
       ) do
    # CR 701.22a: Place top cards on top in chosen order and bottom cards on bottom
    # in chosen order, keeping untouched library cards in between.
    lib_key = {:library, pid}
    current = Zones.ids(state, lib_key)
    moved_set = MapSet.new(top_ids ++ bottom_ids)
    remaining = Enum.reject(current, &MapSet.member?(moved_set, &1))
    reordered = top_ids ++ remaining ++ bottom_ids
    zones = Map.put(state.zones, lib_key, reordered)
    {%{state | zones: zones}, [ev]}
  end

  defp execute(
         state,
         %Events.SurveilCompleted{player_id: pid, top: top_ids, graveyard: gy_ids} = ev,
         pre_lki
       ) do
    # CR 701.25a / CR 614.6: Execute the graveyard moves Stage 1 decided (already
    # replaced) while the cards remain valid library objects, then place any
    # still-in-library top cards at the head of the library in chosen order.
    moves =
      ev.moves || Enum.map(gy_ids, &CompoundMove.for_surveil(pid, &1))

    {after_gy, gy_events} =
      Enum.reduce(moves, {state, []}, fn move, {acc_s, acc_evs} ->
        {s_next, moved_evs} = execute(acc_s, move, pre_lki)
        {s_next, acc_evs ++ moved_evs}
      end)

    lib_key = {:library, pid}
    current = Zones.ids(after_gy, lib_key)
    current_set = MapSet.new(current)
    kept_top = Enum.filter(top_ids, &MapSet.member?(current_set, &1))
    kept_top_set = MapSet.new(kept_top)
    remaining = Enum.reject(current, &MapSet.member?(kept_top_set, &1))
    reordered = kept_top ++ remaining
    zones = Map.put(after_gy.zones, lib_key, reordered)
    {%{after_gy | zones: zones}, gy_events ++ [ev]}
  end

  defp execute(
         state,
         %Events.LibraryBottomPut{player_id: pid, object_ids: oids, random?: random?} = ev,
         _pre_lki
       ) do
    lib_key = {:library, pid}
    current = Zones.ids(state, lib_key)
    current_set = MapSet.new(current)
    present = Enum.filter(oids, &MapSet.member?(current_set, &1))

    if present == [] do
      {state, []}
    else
      {ordered_rest, state} =
        if random? do
          GameState.shuffle_list(state, present)
        else
          {present, state}
        end

      rest_set = MapSet.new(present)
      kept_top = Enum.reject(current, &MapSet.member?(rest_set, &1))
      zones = Map.put(state.zones, lib_key, kept_top ++ ordered_rest)
      {%{state | zones: zones}, [%{ev | object_ids: ordered_rest}]}
    end
  end

  defp execute(
         state,
         %Events.LibraryTopPut{player_id: pid, object_ids: oids} = ev,
         _pre_lki
       ) do
    lib_key = {:library, pid}
    current = Zones.ids(state, lib_key)
    current_set = MapSet.new(current)
    present = Enum.filter(oids, &MapSet.member?(current_set, &1))

    if present == [] do
      {state, []}
    else
      present_set = MapSet.new(present)
      remaining = Enum.reject(current, &MapSet.member?(present_set, &1))
      zones = Map.put(state.zones, lib_key, present ++ remaining)
      {%{state | zones: zones}, [%{ev | object_ids: present}]}
    end
  end

  defp execute(state, %Events.DeclareAttackers{} = ev, _pre_lki) do
    next_history = TurnHistory.record_event(state.turn_history, ev)
    {%{state | turn_history: next_history}, [ev]}
  end

  defp execute(state, %Events.DeclareBlockers{} = ev, _pre_lki), do: {state, [ev]}

  defp execute(state, %Events.TriggerQueued{} = ev, _pre_lki), do: {state, [ev]}

  # CR 603.3b: Place a triggered ability object onto :stack.
  defp execute(state, %Events.TriggerStacked{stack_data: sd} = ev, _pre_lki) when is_map(sd) do
    {stack_oid, state} = GameState.allocate_object_id(state)
    {ts, state} = GameState.allocate_timestamp(state)

    stack_obj = %GameObject{
      object_id: stack_oid,
      entity_id: nil,
      kind: :ability,
      definition_id: nil,
      owner_id: ev.controller_id,
      controller_id: ev.controller_id,
      zone: :stack,
      base: nil,
      stack_data: sd,
      timestamp: ts,
      entered_turn: state.turn_number
    }

    zones = Map.update!(state.zones, :stack, &[stack_oid | &1])
    objects = Map.put(state.objects, stack_oid, stack_obj)
    {%{state | zones: zones, objects: objects}, [%{ev | stack_object_id: stack_oid}]}
  end

  defp execute(state, %Events.TriggerStacked{} = ev, _pre_lki), do: {state, [ev]}
  defp execute(state, %Events.TriggerRemoved{} = ev, _pre_lki), do: {state, [ev]}

  # CR 701.6a: Counter a spell (put into owner's graveyard) or stack ability (cease to exist).
  defp execute(state, %Events.CounterStackObject{object_id: oid} = ev, pre_lki) do
    case Map.fetch(state.objects, oid) do
      {:ok, %GameObject{zone: :stack, kind: :card, owner_id: owner_id}} ->
        move = CompoundMove.for_counter(ev, owner_id)

        {next_state, moved_events} = execute_decided_move(state, ev.move, move, pre_lki)

        case Enum.find(moved_events, &match?(%Events.MoveZone{}, &1)) do
          %Events.MoveZone{} = moved ->
            done_ev = %{ev | new_object_id: moved.new_object_id, lki_snapshot: moved.lki_snapshot}
            {next_state, moved_events ++ [done_ev]}

          nil ->
            {next_state, moved_events}
        end

      {:ok, %GameObject{zone: :stack}} ->
        case execute(state, %Events.CeaseToExist{object_id: oid}, pre_lki) do
          {next_state, [%Events.CeaseToExist{} = ceased | _] = cease_events} ->
            done_ev = %{ev | lki_snapshot: ceased.lki_snapshot}
            {next_state, cease_events ++ [done_ev]}

          {next_state, other_events} ->
            {next_state, other_events}
        end

      _ ->
        {state, []}
    end
  end

  defp execute(
         state,
         %Events.RegisterContinuousEffect{effect: %ContinuousEffect{} = eff} = ev,
         _pre_lki
       ) do
    {eid, state} =
      if is_nil(eff.id), do: GameState.allocate_effect_id(state), else: {eff.id, state}

    {ts, state} =
      if is_nil(eff.timestamp),
        do: GameState.allocate_timestamp(state),
        else: {eff.timestamp, state}

    resolved_dur =
      ContinuousEffect.resolve_duration(eff.duration, eff.controller_id, state.turn_number)

    final_eff = %{eff | id: eid, timestamp: ts, duration: resolved_dur}
    next_state = %{state | continuous_effects: state.continuous_effects ++ [final_eff]}
    {next_state, [%{ev | effect: final_eff}]}
  end

  # CR 614.1 / CR 615.1: A floating replacement or prevention effect from a resolving
  # spell or ability; its objects are locked at creation (CR 611.2c).
  defp execute(
         state,
         %Events.RegisterReplacementEffect{effect: %ReplacementEffect{} = eff} = ev,
         _pre_lki
       ) do
    {eid, state} =
      if is_nil(eff.id), do: GameState.allocate_effect_id(state), else: {eff.id, state}

    {ts, state} =
      if is_nil(eff.timestamp),
        do: GameState.allocate_timestamp(state),
        else: {eff.timestamp, state}

    resolved_dur =
      ContinuousEffect.resolve_duration(eff.duration, eff.controller_id, state.turn_number)

    final_eff = %{eff | id: eid, timestamp: ts, duration: resolved_dur}
    next_state = %{state | replacement_effects: state.replacement_effects ++ [final_eff]}
    {next_state, [%{ev | effect: final_eff}]}
  end

  # CR 615.7: Decrement a finite prevention shield's remaining capacity, removing it when exhausted.
  defp execute(
         state,
         %Events.UpdatePreventionShield{effect_id: eff_id, remaining: rem} = ev,
         _pre_lki
       ) do
    updated =
      if rem <= 0 do
        Enum.reject(state.replacement_effects, &(&1.id == eff_id))
      else
        Enum.map(state.replacement_effects, fn
          %ReplacementEffect{id: ^eff_id} = r ->
            %{r | remaining: rem, modification: {:prevent_up_to, rem}}

          r ->
            r
        end)
      end

    {%{state | replacement_effects: updated}, [ev]}
  end

  # CR 514.2: "until end of turn" and "this turn" effects end together in cleanup. Effects
  # locked to objects that have all left their zones no longer do anything (CR 400.7)
  # and are dropped at the same time.
  defp execute(state, %Events.ExpireContinuousEffects{duration: dur} = ev, _pre_lki) do
    {expired, kept} =
      Enum.split_with(
        state.continuous_effects,
        &(continuous_effect_expires?(&1, ev, state) or
            not affected_object_live?(state, &1.affected_object_ids))
      )

    {expired_rep, kept_rep} =
      Enum.split_with(state.replacement_effects, fn
        %ReplacementEffect{} = r ->
          duration_expires?(r.duration, dur, state) or
            not affected_object_live?(state, r.affected_object_ids)

        _ ->
          false
      end)

    # CR 614.10a: A skipped upkeep cannot carry a next-turn draw past that turn.
    {expired_dt, kept_dt} =
      Enum.split_with(state.delayed_triggers, fn
        %DelayedTrigger{expires: :end_of_turn, min_turn: first_turn} ->
          dur == :until_end_of_turn and (is_nil(first_turn) or state.turn_number >= first_turn)

        _ ->
          false
      end)

    # CR 514.2: End "until end of turn" mana-retention effects (mana stays in the pool until
    # cleanup ends under CR 500.5).
    next_players =
      if dur == :until_end_of_turn do
        Map.new(state.players, fn {pid, player} ->
          {pid, %{player | mana_pool: ManaPool.expire_eot_persistence(player.mana_pool)}}
        end)
      else
        state.players
      end

    if expired == [] and expired_rep == [] and expired_dt == [] do
      {%{state | players: next_players}, []}
    else
      expired_ids = Enum.map(expired ++ expired_rep ++ expired_dt, & &1.id)

      {%{
         state
         | players: next_players,
           continuous_effects: kept,
           replacement_effects: kept_rep,
           delayed_triggers: kept_dt
       }, [%{ev | expired_ids: expired_ids}]}
    end
  end

  defp execute(state, %Events.ShuffleLibrary{player_id: pid} = ev, _pre_lki) do
    lib_ids = Zones.ids(state, {:library, pid})
    {shuffled, state} = GameState.shuffle_list(state, lib_ids)
    zones = Map.put(state.zones, {:library, pid}, shuffled)
    {%{state | zones: zones}, [ev]}
  end

  defp execute(state, %Events.PlayerLost{player_id: pid} = ev, pre_lki) do
    case Map.fetch(state.players, pid) do
      {:ok, %{lost?: false} = player} ->
        rules = Map.get(pre_lki, :rule_effects) || Characteristics.rule_effects(state)

        if RuleEffects.cant_lose?(rules, pid) do
          # CR 101.2 / CR 104.3b-e: "can't lose the game" prevents any loss event.
          {state, []}
        else
          players = Map.put(state.players, pid, %{player | lost?: true})
          combat = CombatState.remove_player(state.combat, pid)
          passed = MapSet.delete(state.passed_priority, pid)

          {next, dep_events} =
            apply_departure_cleanup(
              %{state | players: players, combat: combat, passed_priority: passed},
              pid,
              pre_lki
            )

          {next, [ev | dep_events]}
        end

      _ ->
        {state, []}
    end
  end

  defp execute(%GameState{status: :finished} = state, %Events.PlayerWon{}, _pre_lki),
    do: {state, []}

  defp execute(state, %Events.PlayerWon{player_id: pid} = ev, pre_lki) do
    case Map.fetch(state.players, pid) do
      {:ok, %{lost?: false}} ->
        rules = Map.get(pre_lki, :rule_effects) || Characteristics.rule_effects(state)

        if RuleEffects.cant_win?(rules, pid) do
          # CR 104.2b / CR 101.2: Effect-based win is prevented by "can't win the game".
          {state, []}
        else
          {end_state, end_evs} = execute(state, %Events.GameEnded{outcome: {:win, pid}}, %{})
          {end_state, [ev | end_evs]}
        end

      _ ->
        {state, []}
    end
  end

  defp execute(state, %Events.PlayerConceded{player_id: pid} = ev, pre_lki) do
    case Map.fetch(state.players, pid) do
      {:ok, %{lost?: false} = player} ->
        players = Map.put(state.players, pid, %{player | lost?: true, conceded?: true})
        combat = CombatState.remove_player(state.combat, pid)
        passed = MapSet.delete(state.passed_priority, pid)

        {next, dep_events} =
          apply_departure_cleanup(
            %{state | players: players, combat: combat, passed_priority: passed},
            pid,
            pre_lki
          )

        {next, [ev | dep_events]}

      _ ->
        {state, []}
    end
  end

  defp execute(state, %Events.GameEnded{outcome: outcome} = ev, _pre_lki) do
    reveal_evs = hidden_object_reveal_events(state, Map.values(state.objects))

    next_state = %{
      state
      | status: :finished,
        outcome: outcome,
        priority_player_id: nil,
        passed_priority: MapSet.new(),
        pending_prompt: nil
    }

    {next_state, reveal_evs ++ [ev]}
  end

  defp execute(state, %Events.CardsShown{} = ev, _pre_lki) do
    {state, [ev]}
  end

  defp execute(state, %Events.ReplacementsOrdered{} = ev, _pre_lki) do
    {state, [ev]}
  end

  defp execute(state, %Events.OptionalActionDeclined{} = ev, _pre_lki) do
    {state, [ev]}
  end

  # CR 613.1b / CR 302.6 / CR 506.4: a layer-2 control change resets continuous control
  # (summoning sickness), removes the permanent from combat, and expires any
  # `{:until_control_changes, orig_pid}` effects (e.g. CR 702.62a suspend haste);
  # attachments stay (CR 303.4e).
  defp execute(state, %Events.ControlChanged{object_id: oid, to: to} = ev, _pre_lki) do
    case Map.fetch(state.objects, oid) do
      {:ok, %GameObject{zone: :battlefield} = obj} ->
        to_upkeeps = Map.fetch!(state.players, to).upkeeps_begun

        updated = %{
          obj
          | observed_controller_id: to,
            controlled_since_turn_start: nil,
            control_acquired_at_upkeep:
              Map.put(obj.control_acquired_at_upkeep || %{}, to, to_upkeeps)
        }

        kept_effects =
          Enum.reject(state.continuous_effects, fn
            %ContinuousEffect{
              duration: {:until_control_changes, orig_pid},
              affected_object_ids: %MapSet{} = oids
            } ->
              to != orig_pid and MapSet.member?(oids, oid)

            _ ->
              false
          end)

        {%{
           state
           | objects: Map.put(state.objects, oid, updated),
             combat: CombatState.remove_from_combat(state.combat, oid),
             continuous_effects: kept_effects
         }, [ev]}

      _ ->
        {state, []}
    end
  end

  # CR 708.8 / CR 613.7f / CR 702.37b: Turning a face-down permanent face up is an
  # in-place status change (no CR 400.7 identity change, no ETB triggers), assigns a
  # fresh timestamp, and atomically places any replacement counters (megamorph, etc.).
  defp execute(
         state,
         %Events.TurnedFaceUp{object_id: oid, player_id: pid, counters: add_counters} = ev,
         _pre_lki
       ) do
    case Map.fetch(state.objects, oid) do
      {:ok, %GameObject{zone: :battlefield, face_down?: true} = obj} ->
        if manifest_or_cloak_instant_or_sorcery?(obj) do
          # CR 701.40g / CR 701.58g: A manifested or cloaked instant/sorcery card that
          # would be turned face up is revealed and stays face down instead.
          reveal_ev = %Events.CardsShown{
            entity_ids: [obj.entity_id],
            viewers: state.turn_order,
            reason: :reveal
          }

          {state, [reveal_ev]}
        else
          {ts, state} = GameState.allocate_timestamp(state)
          counters_to_add = add_counters || %{}

          {merged_counters, merged_ts, counter_evs} =
            apply_turn_face_up_counters(obj, oid, pid, ts, counters_to_add)

          updated = %{
            obj
            | face_down?: false,
              timestamp: ts,
              counters: merged_counters,
              counter_timestamps: merged_ts,
              meta: %{obj.meta | face_down_kind: nil}
          }

          {%{state | objects: Map.put(state.objects, oid, updated)}, [ev | counter_evs]}
        end

      _ ->
        {state, []}
    end
  end

  defp execute(state, %Events.BecamePlotted{} = ev, _pre_lki), do: {state, [ev]}
  defp execute(state, %Events.CardForetold{} = ev, _pre_lki), do: {state, [ev]}

  defp execute(state, %Events.ActionCancelled{} = ev, _pre_lki) do
    {state, [ev]}
  end

  # CR 115.7a / CR 115.7f: Update a stack object's chosen targets in place and remap any divisions.
  defp execute(
         state,
         %Events.RetargetStackObject{object_id: oid, new_targets: new_targets} = ev,
         _pre_lki
       ) do
    case Map.fetch(state.objects, oid) do
      {:ok, %GameObject{zone: :stack, stack_data: sd} = obj} when is_map(sd) ->
        updated = %{obj | stack_data: retarget_stack_data(sd, new_targets)}
        {%{state | objects: Map.put(state.objects, oid, updated)}, [ev]}

      _ ->
        {state, []}
    end
  end

  # CR 500.8: Push an extra phase onto the LIFO stack after `anchor_phase`.
  defp execute(
         state,
         %Events.ScheduleExtraPhase{phase: phase, anchor_phase: anchor} = ev,
         _pre_lki
       ) do
    next_map =
      Map.update(state.turn_schedule.extra_phases_after, anchor, [phase], &[phase | &1])

    next_schedule = %{state.turn_schedule | extra_phases_after: next_map}
    {%{state | turn_schedule: next_schedule}, [ev]}
  end

  defp execute(
         state,
         %Events.RecordAbilityResolution{source_object_id: oid, ability_id: ab_id} = ev,
         _pre_lki
       ) do
    next_history = TurnHistory.record_ability_resolution(state.turn_history, oid, ab_id)
    {%{state | turn_history: next_history}, [ev]}
  end

  defp claim_next_spell_effects(state, oid, pid, :card, %Characteristics{} = chars) do
    if Enum.any?(state.continuous_effects, &(not is_nil(&1.unclaimed_next_spell_filter))) do
      updated =
        Enum.map(
          state.continuous_effects,
          &maybe_claim_next_spell_effect(state, &1, oid, pid, chars)
        )

      %{state | continuous_effects: updated}
    else
      state
    end
  end

  defp claim_next_spell_effects(state, _oid, _pid, _kind, _chars), do: state

  defp maybe_claim_next_spell_effect(
         state,
         %ContinuousEffect{unclaimed_next_spell_filter: pred, controller_id: pid} = eff,
         oid,
         pid,
         chars
       )
       when not is_nil(pred) do
    facts =
      Facts.stack_preview(state,
        controller_id: pid,
        source_object_id: eff.source_object_id,
        kind: :card
      )

    pred_ctx = Facts.object_context(facts, Map.get(state.objects, oid), %{object_id: oid})

    if Predicate.matches_object?(chars, Predicate.normalize(pred), pred_ctx) do
      %{eff | unclaimed_next_spell_filter: nil, affected_object_ids: MapSet.new([oid])}
    else
      eff
    end
  end

  defp maybe_claim_next_spell_effect(_state, other, _oid, _pid, _chars), do: other

  defp cast_spell_object_info(state, oid) do
    case Map.get(state.objects, oid) do
      %GameObject{kind: kind, stack_data: sd} -> {kind, Map.get(sd || %{}, :origin_zone)}
      _ -> {:card, nil}
    end
  end

  defp fetch_chars_or_nil(state, oid) do
    case Characteristics.get(state, oid) do
      {:ok, c} -> c
      _ -> nil
    end
  end

  defp maybe_record_permission_use(th, {src_oid, ptype})
       when is_integer(src_oid) and is_atom(ptype),
       do: TurnHistory.record_permission_use(th, src_oid, ptype)

  defp maybe_record_permission_use(th, _perm_use), do: th

  defp execute_live_draw_card(state, pid, ev, pre_lki) do
    already_deferred? =
      Map.get(pre_lki, :defer_damage_counters?, false) and
        MapSet.member?(Map.get(pre_lki, :deferred_draw_players, MapSet.new()), pid)

    if already_deferred? do
      {state, [{:deferred_draw, ev}]}
    else
      case List.first(Zones.card_ids(state, {:library, pid})) do
        nil ->
          # CR 121.4 / CR 704.5b: Mark player as having attempted to draw from empty library.
          player = Map.fetch!(state.players, pid)
          players = Map.put(state.players, pid, %{player | drew_from_empty_library?: true})
          {%{state | players: players}, [%{ev | failed?: true}]}

        top_oid ->
          move = CompoundMove.for_draw(pid, top_oid)
          execute_draw_move(state, %{ev | object_id: top_oid}, move, pre_lki)
      end
    end
  end

  defp execute_draw_move(state, draw_ev, move, pre_lki) do
    case {Replacements.plan_batch(state, [move]),
          Map.get(pre_lki, :defer_damage_counters?, false)} do
      {{:done, replaced}, _} ->
        {next_state, moved_events} = execute_replaced_events_inline(state, replaced, pre_lki)
        finish_draw_from_moved_events(next_state, draw_ev, moved_events)

      {{:choose, _pid, _kind, _opts, _plan}, true} ->
        {state, [{:deferred_draw, %{draw_ev | object_id: nil}}]}

      {{:choose, pid, kind, _opts, _plan}, false} ->
        raise ArgumentError,
              "replacement choice (#{inspect(kind)}) for #{inspect(pid)} in a draw sub-event; use apply_all_and_continue/4"
    end
  end

  defp finish_draw_from_moved_events(
         next_state,
         %Events.DrawCard{player_id: pid, object_id: top_oid} = ev,
         moved_events
       ) do
    case Enum.find(moved_events, &match?(%Events.MoveZone{}, &1)) do
      %Events.MoveZone{} = moved ->
        # "Whenever you draw your second card each turn": count draws per player.
        history = TurnHistory.record_draw(next_state.turn_history, pid)

        done_ev = %{
          ev
          | object_id: top_oid,
            new_object_id: moved.new_object_id,
            entity_id: moved.entity_id,
            failed?: false,
            draw_number: TurnHistory.cards_drawn(history, pid)
        }

        {%{next_state | turn_history: history}, moved_events ++ [done_ev]}

      nil ->
        {next_state, moved_events}
    end
  end

  defp execute_live_create_spell_copy(state, copy, ev) do
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)
    # The copy gets its own identity while it exists, so drivers can follow it on the stack.
    copy = %{copy | object_id: oid, entity_id: eid, timestamp: ts, zone: :stack}

    next_state = %{
      state
      | objects: Map.put(state.objects, oid, copy),
        zones: Map.update(state.zones, :stack, [oid], &[oid | &1])
    }

    target_events =
      (copy.stack_data || %{})
      |> Map.get(:targets, %{})
      |> Map.values()
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.map(fn ref ->
        %Events.BecomesTargeted{
          target_ref: ref,
          stack_object_id: oid,
          controller_id: copy.controller_id
        }
      end)

    {next_state, [%{ev | object: copy} | target_events]}
  end

  defp execute_live_create_emblem(state, ctrl, name, ability, ev) do
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)

    cmd_ability = stamp_command_source_zone(ability)

    emblem_def = %CardDefinition{
      oracle_id: "",
      name: name,
      layout: "emblem",
      mana_cost: nil,
      mana_value: 0,
      supertypes: [],
      types: [],
      subtypes: [],
      colors: [],
      abilities: [cmd_ability],
      supported?: true
    }

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      kind: :emblem,
      definition_id: nil,
      owner_id: ctrl,
      controller_id: ctrl,
      zone: :command,
      base: emblem_def,
      timestamp: ts,
      entered_turn: state.turn_number
    }

    zones = Map.update!(state.zones, :command, &(&1 ++ [oid]))
    objects = Map.put(state.objects, oid, obj)
    {%{state | zones: zones, objects: objects}, [%{ev | object_id: oid, entity_id: eid}]}
  end

  defp apply_life_change(state, pid, player, delta, ev) do
    new_life = player.life + delta
    players = Map.put(state.players, pid, %{player | life: new_life})

    {done_ev, next_history} =
      if is_integer(delta) and delta > 0 do
        {gain_num, hist1} = TurnHistory.record_life_gain_event(state.turn_history, pid)
        ev_with_num = %{ev | new_life: new_life, gain_number: gain_num}
        {ev_with_num, TurnHistory.record_event(hist1, ev_with_num)}
      else
        ev_done = %{ev | new_life: new_life}
        {ev_done, TurnHistory.record_event(state.turn_history, ev_done)}
      end

    {%{state | players: players, turn_history: next_history}, [done_ev]}
  end

  # CR 111.1–111.2: The player who creates a token is both its owner and initial controller.
  # (CR 614.1d enters_tapped? replacements have already been applied in Stage 1.)
  defp create_tokens(state, ctrl, token_def, amt, ev) do
    {next_state, rev_oids, rev_eids} =
      Enum.reduce(1..amt, {state, [], []}, fn _i, {acc_s, oids, eids} ->
        {oid, acc_s} = GameState.allocate_object_id(acc_s)
        {eid, acc_s} = GameState.allocate_entity_id(acc_s)
        {ts, acc_s} = GameState.allocate_timestamp(acc_s)

        counters = ev.enters_with_counters || %{}
        counter_timestamps = Map.new(counters, fn {k, _v} -> {k, ts} end)

        obj = %GameObject{
          object_id: oid,
          entity_id: eid,
          kind: :token,
          definition_id: token_def.oracle_id,
          owner_id: ctrl,
          controller_id: ctrl,
          zone: :battlefield,
          base: token_def,
          attached_to: ev.attached_to,
          tapped?: ev.enters_tapped?,
          controlled_since_turn_start: nil,
          counters: counters,
          counter_timestamps: counter_timestamps,
          timestamp: ts,
          entered_turn: acc_s.turn_number,
          observed_controller_id: ctrl,
          control_acquired_at_upkeep: %{ctrl => Map.fetch!(acc_s.players, ctrl).upkeeps_begun},
          choices: ev.choices || %{}
        }

        zones = Map.update!(acc_s.zones, :battlefield, &(&1 ++ [oid]))
        objects = Map.put(acc_s.objects, oid, obj)
        {%{acc_s | zones: zones, objects: objects}, [oid | oids], [eid | eids]}
      end)

    done_ev = %{
      ev
      | object_ids: Enum.reverse(rev_oids),
        entity_ids: Enum.reverse(rev_eids)
    }

    next_state =
      case Map.get(done_ev, :enters_attacking) do
        {{kind, _}, _} when kind in [:player, :object] ->
          # CR 508.4a. A destination chosen earlier in this batch may
          # have left while a subsequent token was awaiting its choice.
          if valid_token_attack?(state, done_ev.enters_attacking) do
            Enum.reduce(
              done_ev.object_ids,
              next_state,
              &maybe_enter_attacking(&2, done_ev, :battlefield, &1)
            )
          else
            next_state
          end

        _ ->
          next_state
      end

    register_entering_effects(next_state, done_ev, :battlefield, done_ev.object_ids)
  end

  defp valid_token_attack?(state, {{:player, pid}, pid}), do: live_player?(state, pid)

  defp valid_token_attack?(state, {target, defender}),
    do: target in Myriad.destinations(state, defender)

  # CR 302.6: Mark permanents currently controlled by active_pid as continuously
  # controlled, and clear stale active_pid control on permanents they no longer control.
  defp update_turn_start_control(state, active_pid) do
    chars_map = Characteristics.all(state)
    bf_ids = MapSet.new(Zones.ids(state, :battlefield))

    Map.new(state.objects, fn {oid, obj} ->
      {oid, mark_continuous_control(oid, obj, bf_ids, chars_map, active_pid)}
    end)
  end

  defp mark_continuous_control(oid, obj, bf_ids, chars_map, active_pid) do
    if MapSet.member?(bf_ids, oid) do
      mark_battlefield_control(obj, Map.fetch!(chars_map, oid).controller_id, active_pid)
    else
      obj
    end
  end

  defp mark_battlefield_control(obj, active_pid, active_pid),
    do: %{obj | controlled_since_turn_start: active_pid}

  defp mark_battlefield_control(
         %GameObject{controlled_since_turn_start: active_pid} = obj,
         _eff_ctrl,
         active_pid
       ),
       do: %{obj | controlled_since_turn_start: nil}

  defp mark_battlefield_control(obj, _eff_ctrl, _active_pid), do: obj

  defp apply_permanent_damage(
         state,
         %GameObject{object_id: oid} = obj,
         %Events.DealDamage{source_id: src_id, amount: amt} = ev,
         pre_lki
       ) do
    target_chars = Characteristics.get!(state, oid)
    is_creature? = :creature in target_chars.types
    is_planeswalker? = :planeswalker in target_chars.types
    is_battle? = :battle in target_chars.types

    if is_creature? or is_planeswalker? or is_battle? do
      {src_kws, src_ctrl} = source_damage_info(state, src_id, pre_lki)
      deathtouch? = is_creature? and MapSet.member?(src_kws, :deathtouch)

      wither_or_infect? =
        is_creature? and (MapSet.member?(src_kws, :wither) or MapSet.member?(src_kws, :infect))

      excess =
        compute_excess_damage(
          {is_creature?, is_planeswalker?, is_battle?},
          amt,
          target_chars,
          %{obj | damage_marked: obj.damage_marked + Map.get(pre_lki, {:pending_wither, oid}, 0)},
          deathtouch?
        )

      done_ev = %{ev | excess: excess, deathtouch?: deathtouch?}

      {state, counter_evs} =
        apply_creature_damage(
          state,
          obj,
          is_creature?,
          wither_or_infect?,
          {amt, deathtouch?, src_ctrl, not ev.combat?},
          pre_lki
        )

      {state, rem_evs} =
        maybe_remove_planeswalker_loyalty(state, oid, is_planeswalker?, amt, pre_lki)

      {state, def_evs} =
        maybe_remove_battle_defense(state, oid, is_battle?, amt, pre_lki)

      next_history = TurnHistory.record_event(state.turn_history, done_ev)
      {%{state | turn_history: next_history}, [done_ev | counter_evs ++ rem_evs ++ def_evs]}
    else
      {state, []}
    end
  end

  # CR 120.3d / CR 120.4c / CR 510.2 / CR 609.1 / CR 614.16 / CR 702.80a / CR 702.90c:
  # Damage from a source with wither or infect puts -1/-1 counters on a creature instead
  # of marking damage (still setting deathtouch). Combat damage is a turn-based action
  # (`from_effect?: false`), while noncombat damage comes from an effect (`from_effect?: true`).
  defp apply_creature_damage(
         state,
         %GameObject{object_id: oid} = obj,
         true,
         true,
         {amt, deathtouch?, src_ctrl, from_effect?},
         pre_lki
       ) do
    state =
      if deathtouch? and not obj.damaged_by_deathtouch? do
        %{state | objects: Map.put(state.objects, oid, %{obj | damaged_by_deathtouch?: true})}
      else
        state
      end

    execute_damage_counter_sub_event(
      state,
      %Events.AddCounter{
        object_id: oid,
        kind: "-1/-1",
        amount: amt,
        by_player_id: src_ctrl,
        from_effect?: from_effect?
      },
      pre_lki
    )
  end

  defp apply_creature_damage(
         state,
         obj,
         is_creature?,
         false,
         {amt, deathtouch?, _src_ctrl, _from_effect?},
         _lki
       ) do
    {maybe_mark_creature_damage(state, obj, is_creature?, amt, deathtouch?), []}
  end

  defp apply_creature_damage(state, _obj, false, _wither?, _dmg_info, _lki), do: {state, []}

  # CR 120.4a / CR 120.10 / CR 702.12b: Compute excess damage pre-marking (post-replacement
  # and prevention); for multi-type permanents among creature/planeswalker/battle, excess is
  # the greatest across the card types it has.
  defp compute_excess_damage(
         {is_creature?, is_planeswalker?, is_battle?},
         amt,
         target_chars,
         obj,
         deathtouch?
       ) do
    candidates =
      []
      |> maybe_prepend_excess(is_creature?, fn ->
        creature_excess(amt, target_chars, obj, deathtouch?)
      end)
      |> maybe_prepend_excess(is_planeswalker?, fn -> planeswalker_excess(amt, obj) end)
      |> maybe_prepend_excess(is_battle?, fn -> battle_excess(amt, obj) end)

    Enum.max(candidates, fn -> 0 end)
  end

  defp maybe_prepend_excess(acc, true, fun), do: [fun.() | acc]
  defp maybe_prepend_excess(acc, false, _fun), do: acc

  # CR 120.3e: Damage dealt to a creature marks damage (and deathtouch).
  defp maybe_mark_creature_damage(
         state,
         %GameObject{object_id: oid} = obj,
         true,
         amt,
         deathtouch?
       ) do
    updated = %{
      obj
      | damage_marked: obj.damage_marked + amt,
        damaged_by_deathtouch?: obj.damaged_by_deathtouch? or deathtouch?
    }

    %{state | objects: Map.put(state.objects, oid, updated)}
  end

  defp maybe_mark_creature_damage(state, _obj, false, _amt, _deathtouch?), do: state

  # RemoveCounter has no replacement choices. Apply it inline so the next hit
  # in this batch sees the remaining loyalty or defense for CR 120.10.
  # CR 120.3c: Damage dealt to a planeswalker removes that many loyalty counters
  # (evaluated independently of :creature so creature-planeswalkers get both).
  defp maybe_remove_planeswalker_loyalty(state, oid, true, amt, pre_lki) do
    execute_sub_event(
      state,
      %Events.RemoveCounter{object_id: oid, kind: "loyalty", amount: amt},
      pre_lki
    )
  end

  defp maybe_remove_planeswalker_loyalty(state, _oid, false, _amt, _pre_lki), do: {state, []}

  # CR 120.3h / CR 310.6: Damage dealt to a battle removes that many defense counters
  # (evaluated independently of :creature / :planeswalker for multi-type permanents).
  defp maybe_remove_battle_defense(state, oid, true, amt, pre_lki) do
    execute_sub_event(
      state,
      %Events.RemoveCounter{object_id: oid, kind: "defense", amount: amt},
      pre_lki
    )
  end

  defp maybe_remove_battle_defense(state, _oid, false, _amt, _pre_lki), do: {state, []}

  defp put_or_delete_counter(counters, kind, 0), do: Map.delete(counters, kind)
  defp put_or_delete_counter(counters, kind, remaining), do: Map.put(counters, kind, remaining)

  defp update_object_counters(counters, c_ts, kind, 0),
    do: {Map.delete(counters, kind), Map.delete(c_ts, kind)}

  defp update_object_counters(counters, c_ts, kind, remaining),
    do: {Map.put(counters, kind, remaining), c_ts}

  @doc """
  Returns `true` if permanent `oid` (an Equipment or Aura) can legally attach
  to permanent `target_id` under current characteristics (CR 301.5c, CR 303.4d,
  CR 303.4j, CR 310.10, CR 702.5c, CR 702.16c).
  """
  @spec legal_attachment?(GameState.t(), GameObject.object_id(), GameObject.object_id()) ::
          boolean()
  def legal_attachment?(%GameState{} = state, oid, target_id) do
    legal_attachment?(state, oid, target_id, Characteristics.all(state))
  end

  @doc """
  Same as `legal_attachment?/3`, reusing a pre-computed `chars_map` from
  `Preme.Characteristics.all/1`.
  """
  def legal_attachment?(%GameState{} = state, oid, target_id, chars_map) do
    src_chars = Map.fetch!(chars_map, oid)
    target_chars = Map.fetch!(chars_map, target_id)

    cond do
      "Equipment" in src_chars.subtypes ->
        src_obj = Map.fetch!(state.objects, oid)

        src_ctx =
          state
          |> Facts.live(chars_map: chars_map, source_power: :unavailable)
          |> Facts.object_context(src_obj)

        not Characteristics.unattachable?(src_chars.types) and
          :creature in target_chars.types and
          not Characteristics.protected_from?(target_chars.keywords, src_chars, src_ctx, nil)

      "Aura" in src_chars.subtypes ->
        legal_aura_attachment?(state, oid, target_id, src_chars, chars_map)

      true ->
        false
    end
  end

  # CR 303.4d / CR 303.4j / CR 310.10 / CR 702.5c: An Aura that's also a creature or battle
  # can't enchant anything; an Aura with multiple enchant abilities must satisfy all of them.
  defp legal_aura_attachment?(state, oid, target_id, src_chars, chars_map) do
    with false <- Characteristics.unattachable?(src_chars.types),
         [_ | _] = filters <-
           for(%{kind: :enchant, filter: filter} <- src_chars.abilities, do: filter) do
      ctx = %{
        controller_id: src_chars.controller_id,
        source_object_id: oid,
        attachment?: true
      }

      Enum.all?(
        filters,
        &Targeting.matches_filter?(state, &1, {:object, target_id}, ctx, chars_map)
      )
    else
      _ -> false
    end
  end

  defp retarget_stack_data(sd, new_targets) do
    updated = Map.put(sd, :targets, new_targets)

    case Map.get(updated, :divisions) do
      divs when is_map(divs) and map_size(divs) > 0 ->
        Map.put(updated, :divisions, Targeting.remap_divisions(divs, sd.targets, new_targets))

      _ ->
        updated
    end
  end

  # CR 119.9 / CR 120.3f / CR 702.15b / CR 702.15e: Aggregate lifelink life gain
  # per {source_id, beneficiary_player_id} across a simultaneous damage batch so
  # one source dealing damage to multiple recipients causes one life-gain event,
  # while multiple lifelink sources cause separate life-gain events.
  defp build_batch_lifelink_events(state, emitted, pre_lki) do
    {order, totals} =
      Enum.reduce(emitted, {[], %{}}, &accumulate_lifelink_gain(&1, &2, state, pre_lki))

    Enum.map(order, fn {src_id, beneficiary} = key ->
      amt = Map.fetch!(totals, key)
      player = Map.fetch!(state.players, beneficiary)

      %Events.LifeChange{
        player_id: beneficiary,
        delta: amt,
        new_life: player.life + amt,
        reason: :lifelink,
        source_id: src_id
      }
    end)
  end

  defp apply_batch_lifelink(state, emitted, pre_lki) do
    state
    |> build_batch_lifelink_events(emitted, pre_lki)
    |> Enum.reduce({state, []}, fn life_ev, {acc_state, acc_evs} ->
      {next_state, new_evs} = execute_sub_event(acc_state, life_ev, pre_lki)
      {next_state, acc_evs ++ new_evs}
    end)
  end

  defp accumulate_lifelink_gain(
         %Events.DealDamage{source_id: src_id, amount: amt},
         {ord, acc},
         state,
         pre_lki
       )
       when amt > 0 do
    {kws, beneficiary} = source_damage_info(state, src_id, pre_lki)

    if MapSet.member?(kws, :lifelink) and not is_nil(beneficiary) and
         Player.live?(state.players, beneficiary) do
      record_lifelink_total(ord, acc, {src_id, beneficiary}, amt)
    else
      {ord, acc}
    end
  end

  defp accumulate_lifelink_gain(_event, acc, _state, _pre_lki), do: acc

  defp record_lifelink_total(ord, acc, key, amt) do
    if Map.has_key?(acc, key) do
      {ord, Map.update!(acc, key, &(&1 + amt))}
    else
      {ord ++ [key], Map.put(acc, key, amt)}
    end
  end

  defp source_damage_info(state, src_id, pre_lki) do
    case source_damage_chars(state, src_id, pre_lki) do
      {%Characteristics{keywords: kws}, beneficiary} -> {kws, beneficiary}
      {nil, beneficiary} -> {MapSet.new(), beneficiary}
    end
  end

  defp source_damage_chars(_state, nil, _pre_lki), do: {nil, nil}

  defp source_damage_chars(state, src_id, pre_lki) do
    # CR 120.3 / CR 510.2 / CR 702.15b / CR 702.164c: All results of a simultaneous
    # damage batch (infect, wither, toxic, lifelink, deathtouch) read each source's
    # characteristics as they existed at the moment damage was dealt (`pre_lki`),
    # before poison/life changes from the same batch alter conditional statics.
    case Map.get(pre_lki, src_id) do
      %{characteristics: chars, owner_id: owner} ->
        {chars, chars.controller_id || owner}

      _ ->
        case Characteristics.get(state, src_id) do
          {:ok, chars} ->
            {chars, chars.controller_id || object_owner_id(state, src_id)}

          {:error, _} ->
            lki_damage_chars(state, src_id, pre_lki)
        end
    end
  end

  defp object_owner_id(state, oid) do
    case Map.fetch(state.objects, oid) do
      {:ok, obj} -> obj.owner_id
      :error -> nil
    end
  end

  defp lki_damage_chars(state, src_id, pre_lki) do
    case Map.get(pre_lki, src_id) || Map.get(state.lki, src_id) do
      %{characteristics: chars, owner_id: owner} ->
        {chars, chars.controller_id || owner}

      _ ->
        {nil, nil}
    end
  end

  # Synchronous sub-event path used only by `apply_all/2` (and unlowered fallback
  # moves). Pausable `apply_all_and_continue/4` routes derived sub-events through
  # `EventPipeline.Batch` and `Replacements.plan_batch/2`.
  defp execute_damage_counter_sub_event(state, sub_event, %{defer_damage_counters?: true}) do
    {state, [{:deferred_damage_counter, sub_event}]}
  end

  defp execute_damage_counter_sub_event(state, sub_event, pre_lki) do
    execute_sub_event(state, sub_event, pre_lki)
  end

  defp execute_sub_event(state, sub_event, pre_lki) do
    case Replacements.plan_batch(state, [sub_event]) do
      {:done, replaced} ->
        execute_replaced_events_inline(state, replaced, pre_lki)

      {:choose, pid, kind, _opts, _plan} ->
        raise ArgumentError,
              "EventPipeline.apply_all/2 met a CR 616.1 choice (#{inspect(kind)}) for #{inspect(pid)} in a sub-event; use apply_all_and_continue/4"
    end
  end

  defp execute_replaced_events_inline(state, replaced, pre_lki) do
    # A `ReplacementsOrdered` note goes after the event it explains, so callers still
    # find the executed event first.
    {notes, actual} = Enum.split_with(replaced, &match?(%Events.ReplacementsOrdered{}, &1))

    (actual ++ notes)
    |> Enum.reduce({state, []}, fn ev, {acc_state, acc_evs} ->
      {next_state, evs} = execute(acc_state, ev, pre_lki)
      {next_state, acc_evs ++ evs}
    end)
  end

  # CR 611.2e / CR 613.7n: "It has flying and is an Angel in addition to its other types"
  # applies as the permanent enters, so triggers on entering already see it; its
  # timestamp follows the permanent's own.
  defp register_entering_effects(
         state,
         %{entering_effects: [_ | _] = effs} = done_ev,
         :battlefield,
         entering_ids
       ) do
    ids = MapSet.new(List.wrap(entering_ids))

    Enum.reduce(effs, {state, [done_ev]}, fn %ContinuousEffect{} = template,
                                             {acc_state, acc_evs} ->
      {eid, acc_state} = GameState.allocate_effect_id(acc_state)
      {ts, acc_state} = GameState.allocate_timestamp(acc_state)

      resolved_dur =
        ContinuousEffect.resolve_duration(
          template.duration,
          template.controller_id,
          acc_state.turn_number
        )

      eff = %{
        template
        | id: eid,
          timestamp: ts,
          duration: resolved_dur,
          affected_object_ids: ids
      }

      reg = %Events.RegisterContinuousEffect{effect: eff}
      {%{acc_state | continuous_effects: acc_state.continuous_effects ++ [eff]}, acc_evs ++ [reg]}
    end)
  end

  defp register_entering_effects(state, done_ev, _to_zone, _new_oid), do: {state, [done_ev]}

  # The zone move Stage 1 decided for a compound event (already replaced), or the
  # default move passed through the replacement loop now.
  defp execute_decided_move(state, %Events.MoveZone{} = decided, _default, pre_lki),
    do: execute(state, decided, pre_lki)

  defp execute_decided_move(state, nil, default, pre_lki),
    do: execute_sub_event(state, default, pre_lki)

  defp insert_in_zone(list, oid, :top), do: [oid | list]
  defp insert_in_zone(list, oid, :bottom), do: list ++ [oid]

  defp graveyard_top_position(to_zone, position) do
    if Zones.zone_kind(to_zone) == :graveyard, do: :top, else: position
  end

  defp stamp_command_source_zone(%{kind: :static_group, statics: statics} = ab)
       when is_list(statics) do
    %{ab | statics: Enum.map(statics, &stamp_command_source_zone/1)}
  end

  defp stamp_command_source_zone(%{} = ab) do
    Map.put(ab, :source_zones, [:command])
  end

  defp creature_excess(amt, target_chars, obj, deathtouch?) do
    toughness = if is_integer(target_chars.toughness), do: target_chars.toughness, else: 0
    remaining = max(toughness - obj.damage_marked, 0)
    lethal_needed = if deathtouch? and remaining > 0, do: 1, else: remaining
    max(amt - lethal_needed, 0)
  end

  defp planeswalker_excess(amt, obj) do
    loyalty = Map.get(obj.counters || %{}, "loyalty", 0)
    max(amt - loyalty, 0)
  end

  defp battle_excess(amt, obj) do
    defense = Map.get(obj.counters || %{}, "defense", 0)
    max(amt - defense, 0)
  end

  defp apply_mana_on_spend_effects(state, _pid, _spent_on, _spend_ctx, []), do: {state, []}

  defp apply_mana_on_spend_effects(
         state,
         pid,
         spell_oid,
         %{kind: :spell},
         spent_effects
       )
       when is_integer(spell_oid) do
    case {Map.get(state.objects, spell_oid), Characteristics.get(state, spell_oid)} do
      {%GameObject{zone: :stack} = spell_obj, {:ok, spell_chars}} ->
        pred_ctx =
          state
          |> Facts.live(chars_map: :none, controller_id: pid, source_power: :unavailable)
          |> Facts.object_context(spell_obj)

        Enum.reduce(
          spent_effects,
          {state, []},
          &maybe_register_mana_spend_effect(&1, &2, pid, spell_oid, spell_chars, pred_ctx)
        )

      _ ->
        {state, []}
    end
  end

  defp apply_mana_on_spend_effects(state, _pid, _spent_on, _spend_ctx, _spent_effects),
    do: {state, []}

  defp maybe_register_mana_spend_effect(
         eff,
         {acc_state, acc_evs},
         pid,
         spell_oid,
         spell_chars,
         pred_ctx
       ) do
    if Predicate.matches_object?(spell_chars, Predicate.normalize(eff.filter), pred_ctx) do
      {eff_id, s1} = GameState.allocate_effect_id(acc_state)
      {ts, s2} = GameState.allocate_timestamp(s1)

      resolved_dur =
        ContinuousEffect.resolve_duration(
          Map.get(eff, :duration, :until_end_of_turn),
          pid,
          s2.turn_number
        )

      ce = %ContinuousEffect{
        id: eff_id,
        controller_id: pid,
        source_object_id: Map.get(eff, :source_object_id),
        source_name: Map.get(eff, :source_name),
        timestamp: ts,
        duration: resolved_dur,
        affected_object_ids: MapSet.new([spell_oid]),
        modifications: eff.modifications
      }

      s3 = %{s2 | continuous_effects: s2.continuous_effects ++ [ce]}
      {s3, acc_evs ++ [%Events.RegisterContinuousEffect{effect: ce}]}
    else
      {acc_state, acc_evs}
    end
  end

  defp continuous_effect_expires?(
         %ContinuousEffect{duration: {:until_next_untap_step, {:player, pid}}},
         %Events.ExpireContinuousEffects{duration: {:until_next_untap_step, active_pid}},
         _state
       ) do
    pid == active_pid
  end

  defp continuous_effect_expires?(
         %ContinuousEffect{
           duration: {:until_next_untap_step, :any_controller},
           affected_object_ids: %MapSet{} = oids
         },
         %Events.ExpireContinuousEffects{
           duration: {:until_next_untap_step, _active_pid},
           controlled_oids: controlled_oids
         },
         state
       ) do
    ctrl_set = controlled_oids || MapSet.new()

    Enum.all?(oids, fn oid ->
      MapSet.member?(ctrl_set, oid) or
        (not Map.has_key?(state.phased_out, oid) and
           not match?(%GameObject{zone: :battlefield}, Map.get(state.objects, oid)))
    end)
  end

  defp continuous_effect_expires?(
         %ContinuousEffect{duration: eff_dur},
         %Events.ExpireContinuousEffects{duration: dur},
         state
       ) do
    duration_expires?(eff_dur, dur, state)
  end

  # CR 514.2 / CR 611.2a: `:until_end_of_player_next_turn` expires during cleanup of the
  # named player's next turn (any turn strictly after `created_turn` where `pid` is active).
  defp duration_expires?(eff_dur, dur, _state) when eff_dur == dur, do: true

  defp duration_expires?(
         {:until_end_of_player_next_turn, pid, created_turn},
         :until_end_of_turn,
         %GameState{active_player_id: active_pid, turn_number: tn}
       ) do
    active_pid == pid and tn > created_turn
  end

  defp duration_expires?(_eff_dur, _dur, _state), do: false

  defp execute_move_zone(
         state,
         %GameObject{object_id: oid, zone: from_zone} = old_obj,
         to_zone,
         ev,
         pre_lki
       )
       when from_zone == to_zone do
    # Reposition within the same zone without resetting CR 400.7 identity.
    # CR 614.1a / CR 701.20a / CR 701.24a: Still reveal and shuffle if replaced
    # (e.g. graveyard-to-library redirect).
    reveal_evs = maybe_reveal_events(state, old_obj, from_zone, ev.reveal?)

    zone_list = List.delete(Zones.ids(state, from_zone), oid)
    new_list = insert_in_zone(zone_list, oid, ev.position)
    state = %{state | zones: Map.put(state.zones, from_zone, new_list)}

    done_ev = %{
      ev
      | from: from_zone,
        new_object_id: oid,
        entity_id: old_obj.entity_id,
        owner_id: old_obj.owner_id
    }

    {final_state, shuffle_evs} =
      maybe_shuffle_after_move(state, old_obj.owner_id, ev.shuffle_after?, pre_lki)

    {final_state, reveal_evs ++ [done_ev] ++ shuffle_evs}
  end

  # CR 111.8: A token that has left the battlefield can't move to another zone or return.
  defp execute_move_zone(state, %{kind: kind, zone: from}, to, _, _)
       when ZoneEntry.departed_token(kind, from, to), do: {state, []}

  defp execute_move_zone(state, old_obj, _to_zone, ev, pre_lki) do
    case Preme.EventPipeline.Entry.check(state, old_obj, ev, &current_chars(state, &1)) do
      :drop -> {state, []}
      move -> do_execute_move_zone(state, old_obj, old_obj.zone, move.to, move, pre_lki)
    end
  end

  defp current_chars(state, oid) do
    case Characteristics.get(state, oid) do
      {:ok, chars} -> chars
      _ -> nil
    end
  end

  defp do_execute_move_zone(
         state,
         %GameObject{object_id: oid} = old_obj,
         from_zone,
         to_zone,
         ev,
         pre_lki
       ) do
    reveal_evs =
      maybe_reveal_events(state, old_obj, from_zone, ev.reveal?) ++
        maybe_face_down_leave_reveal(state, old_obj, from_zone, to_zone)

    lki_snap = Map.get(pre_lki, oid) || LKI.capture(state, oid)
    {new_oid, state} = GameState.allocate_object_id(state)
    {ts, state} = GameState.allocate_timestamp(state)
    controller_id = ev.controller_id || old_obj.owner_id

    control_acquired_at_upkeep =
      if to_zone == :battlefield do
        %{controller_id => Map.fetch!(state.players, controller_id).upkeeps_begun}
      else
        %{}
      end

    new_obj =
      old_obj
      |> GameObject.reset_for_zone(to_zone,
        object_id: new_oid,
        timestamp: ts,
        controller_id: controller_id,
        entered_turn: state.turn_number,
        stack_data: ev.stack_data,
        attached_to: ev.attached_to,
        tapped?: ev.enters_tapped?,
        counters: ev.enters_with_counters,
        choices: ev.choices,
        kicked?: ev.kicked?,
        control_acquired_at_upkeep: control_acquired_at_upkeep,
        unearthed?: ev.unearthed?,
        bestowed?: ev.bestowed?,
        face_down?: Events.MoveZone.meta(ev, :face_down?, false),
        face_down_kind: Events.MoveZone.meta(ev, :face_down_kind),
        active_face: Events.MoveZone.meta(ev, :active_face, 1),
        on_adventure_for: Events.MoveZone.meta(ev, :on_adventure_for),
        convoked_by: Events.MoveZone.meta(ev, :convoked_by, []),
        dashed?: Events.MoveZone.meta(ev, :dashed?, false),
        foretold_turn: Events.MoveZone.meta(ev, :foretold_turn),
        foretold_cost: Events.MoveZone.meta(ev, :foretold_cost),
        plotted_turn: Events.MoveZone.meta(ev, :plotted_turn),
        copy_base: Events.MoveZone.meta(ev, :copy_base),
        snow_mana_spent: Events.MoveZone.meta(ev, :snow_mana_spent, 0),
        move_reason: ev.reason
      )
      |> maybe_promote_resolving_copy(old_obj, to_zone, ev.reason)

    # CR 404.1: Any object put into a graveyard goes on top of its owner's graveyard, whatever
    # `position` the moving event carried (a CR 304.4 / 307.4 instant-or-sorcery redirect, or a
    # `{:redirect, :graveyard}` replacement, may carry a `:battlefield` move's `:bottom`).
    effective_position = graveyard_top_position(to_zone, ev.position)

    from_ids = List.delete(Zones.ids(state, from_zone), oid)
    to_ids = insert_in_zone(Zones.ids(state, to_zone), new_oid, effective_position)

    zones =
      state.zones
      |> Map.put(from_zone, from_ids)
      |> Map.put(to_zone, to_ids)

    bf_ids = Map.get(zones, :battlefield, [])

    objects =
      state.objects
      |> Map.delete(oid)
      |> detach_attached_to(bf_ids, oid)
      |> Map.put(new_oid, new_obj)
      |> maybe_record_exile_link(to_zone, ev.link_to_source_id, new_oid)

    lki = Map.put(state.lki, oid, lki_snap)
    combat = maybe_remove_from_combat(state.combat, from_zone, oid)

    done_ev = %{
      ev
      | from: from_zone,
        position: effective_position,
        new_object_id: new_oid,
        entity_id: old_obj.entity_id,
        owner_id: old_obj.owner_id,
        controller_id: controller_id,
        lki_snapshot: lki_snap
    }

    next_history = TurnHistory.record_event(state.turn_history, done_ev)

    continuous_effects =
      maybe_migrate_spell_effects(
        state.continuous_effects,
        from_zone,
        to_zone,
        oid,
        new_oid,
        controller_id
      )

    next_state = %{
      state
      | zones: zones,
        objects: objects,
        lki: lki,
        combat: combat,
        continuous_effects: continuous_effects,
        turn_history: next_history
    }

    {after_enter_state, enter_evs} =
      register_entering_effects(next_state, done_ev, to_zone, new_oid)

    after_attacking_state =
      maybe_enter_attacking(after_enter_state, done_ev, to_zone, new_oid)

    {after_rebound_state, rebound_evs} =
      maybe_create_rebound_delayed_trigger(
        after_attacking_state,
        done_ev,
        old_obj,
        lki_snap,
        to_zone,
        new_oid
      )

    {final_state, shuffle_evs} =
      maybe_shuffle_after_move(after_rebound_state, old_obj.owner_id, ev.shuffle_after?, pre_lki)

    plotted_evs =
      if to_zone == :exile and
           (ev.reason == :plot or not is_nil(Events.MoveZone.meta(ev, :plotted_turn))) do
        [%Events.BecamePlotted{object_id: new_oid, player_id: controller_id}]
      else
        []
      end

    foretold_evs =
      if to_zone == :exile and ev.reason == :foretell do
        [
          %Events.CardForetold{
            object_id: new_oid,
            entity_id: old_obj.entity_id,
            player_id: controller_id
          }
        ]
      else
        []
      end

    {final_state,
     reveal_evs ++ enter_evs ++ rebound_evs ++ plotted_evs ++ foretold_evs ++ shuffle_evs}
  end

  # CR 702.49c / CR 508.4 / CR 508.4d: Register a creature put onto the battlefield attacking
  # directly in `state.combat` (without emitting `DeclareAttackers`).
  defp maybe_enter_attacking(
         %GameState{combat: %CombatState{} = combat} = state,
         %{enters_attacking: {target, defender}},
         :battlefield,
         new_oid
       )
       when not is_nil(target) do
    case Characteristics.get(state, new_oid) do
      {:ok, %{types: types}} ->
        if :creature in types do
          register_entering_attacker(state, combat, new_oid, target, defender)
        else
          state
        end

      _ ->
        state
    end
  end

  defp maybe_enter_attacking(state, _ev, _to_zone, _new_oid), do: state

  defp register_entering_attacker(state, combat, new_oid, target, defender) do
    next_unblocked =
      if combat.blockers_declared?,
        do: MapSet.put(combat.unblocked_attackers, new_oid),
        else: combat.unblocked_attackers

    next_defenders =
      if defender,
        do: Map.put(combat.attacker_defenders, new_oid, defender),
        else: combat.attacker_defenders

    next_combat = %{
      combat
      | any_attacker_declared?: true,
        attackers: Map.put(combat.attackers, new_oid, target),
        attacker_defenders: next_defenders,
        unblocked_attackers: next_unblocked
    }

    %{state | combat: next_combat}
  end

  # CR 702.88a / CR 603.7a: When rebound exiles a resolving spell cast from hand, create a
  # one-shot delayed trigger at the beginning of its controller's next upkeep to cast the
  # exiled card without paying its mana cost.
  defp maybe_create_rebound_delayed_trigger(
         state,
         %Events.MoveZone{rebound_controller_id: ctrl_pid},
         old_obj,
         lki_snap,
         :exile,
         new_oid
       )
       when not is_nil(ctrl_pid) do
    dt = %Preme.DelayedTrigger{
      controller_id: ctrl_pid,
      source_object_id: old_obj.object_id,
      source_entity_id: old_obj.entity_id,
      source_name: lki_snap.characteristics.name,
      line: nil,
      text: "Rebound",
      event: {:step_begins, :upkeep},
      filter: :controller,
      tracked_object_ids: [new_oid],
      once?: true,
      expires: :never,
      effect:
        {:cast_from_objects, :controller, {:tracked, 0},
         %{
           without_paying?: true,
           any_number?: false,
           ignore_timing?: true,
           forbid_alternative_costs?: true
         }}
    }

    execute(state, %Events.CreateDelayedTrigger{delayed_trigger: dt}, %{})
  end

  defp maybe_create_rebound_delayed_trigger(state, _ev, _old_obj, _lki, _to_zone, _new_oid),
    do: {state, []}

  defp maybe_reveal_events(state, old_obj, from_zone, true) do
    [
      %Events.CardsShown{
        entity_ids: [old_obj.entity_id],
        viewers: state.turn_order,
        reason: :reveal,
        from_library?: match?({:library, _}, from_zone)
      }
    ]
  end

  defp maybe_reveal_events(_state, _old_obj, _from_zone, _reveal?), do: []

  # CR 708.9: If a face-down permanent or face-down spell leaves the battlefield or stack
  # (except a face-down spell resolving onto the battlefield), its controller must reveal it
  # to all players.
  defp maybe_face_down_leave_reveal(
         state,
         %GameObject{face_down?: true, entity_id: eid},
         from_zone,
         to_zone
       )
       when from_zone in [:battlefield, :stack] and to_zone != :battlefield and not is_nil(eid) do
    [
      %Events.CardsShown{
        entity_ids: [eid],
        viewers: state.turn_order,
        reason: :face_down_reveal,
        from_library?: false
      }
    ]
  end

  defp maybe_face_down_leave_reveal(_state, _old_obj, _from_zone, _to_zone), do: []

  # CR 708.9 / CR 702.143f: Reveal face-down battlefield/stack objects and foretold exiled
  # cards to all players when their owner/controller leaves the game or the game ends.
  defp hidden_object_reveal_events(state, objs) do
    fd_eids =
      objs
      |> Enum.filter(
        &(&1.face_down? and &1.zone in [:battlefield, :stack] and not is_nil(&1.entity_id))
      )
      |> Enum.sort_by(& &1.object_id)
      |> Enum.map(& &1.entity_id)

    foretold_eids =
      objs
      |> Enum.filter(
        &(&1.face_down? and &1.zone == :exile and &1.meta.face_down_kind == :foretold and
            not is_nil(&1.entity_id))
      )
      |> Enum.sort_by(& &1.object_id)
      |> Enum.map(& &1.entity_id)

    fd_ev =
      if fd_eids != [] do
        [
          %Events.CardsShown{
            entity_ids: fd_eids,
            viewers: state.turn_order,
            reason: :face_down_reveal,
            from_library?: false
          }
        ]
      else
        []
      end

    foretold_ev =
      if foretold_eids != [] do
        [
          %Events.CardsShown{
            entity_ids: foretold_eids,
            viewers: state.turn_order,
            reason: :foretold_reveal,
            from_library?: false
          }
        ]
      else
        []
      end

    fd_ev ++ foretold_ev
  end

  defp maybe_shuffle_after_move(state, owner_id, true, pre_lki) do
    execute(state, %Events.ShuffleLibrary{player_id: owner_id}, pre_lki)
  end

  defp maybe_shuffle_after_move(state, _owner_id, _shuffle_after?, _pre_lki), do: {state, []}

  # CR 608.3f / CR 707.10f: A resolving copy of a permanent spell becomes a token
  # permanent as it enters the battlefield (without firing token-creation events).
  defp maybe_promote_resolving_copy(
         new_obj,
         %GameObject{kind: :copy},
         :battlefield,
         :resolve_spell
       ),
       do: %{new_obj | kind: :token}

  defp maybe_promote_resolving_copy(new_obj, _old_obj, _to_zone, _reason), do: new_obj

  # CR 506.4: Leaving the battlefield removes the permanent from combat.
  defp maybe_remove_from_combat(combat, :battlefield, oid),
    do: CombatState.remove_from_combat(combat, oid)

  defp maybe_remove_from_combat(combat, _from_zone, _oid), do: combat

  # CR 400.7a: Continuous effects modifying a permanent spell on the stack continue to
  # apply to the permanent it becomes as it moves from `:stack` to `:battlefield`.
  defp maybe_migrate_spell_effects(effects, :stack, :battlefield, oid, new_oid, new_ctrl),
    do: ContinuousEffect.on_spell_entry(effects, oid, new_oid, new_ctrl, :committed)

  defp maybe_migrate_spell_effects(effects, _from_zone, _to_zone, _oid, _new_oid, _new_ctrl),
    do: effects

  defp maybe_record_exile_link(objects, :exile, src_oid, new_oid) when is_integer(src_oid) do
    case Map.get(objects, src_oid) do
      %GameObject{zone: :battlefield, linked_exiled_ids: prev} = src_obj ->
        Map.put(objects, src_oid, %{src_obj | linked_exiled_ids: prev ++ [new_oid]})

      _ ->
        objects
    end
  end

  defp maybe_record_exile_link(objects, _to_zone, _src_oid, _new_oid), do: objects

  # CR 800.4a: In multiplayer games (>2 players), when a player leaves the game:
  # 1. All objects owned by that player leave the game (via `%Events.CeaseToExist{}` so
  #    CR 610.3 exile-link returns and CR 603.6c LTB triggers fire) and any effects giving
  #    that player control of any objects or players end.
  # 2. Any non-card objects on `:stack` controlled by that player cease to exist.
  # 3. Any remaining objects still controlled by that player (including `kind: :card` stack
  #    spells and default-controlled permanents) are exiled.
  defp apply_departure_cleanup(%GameState{turn_order: order} = state, _pid, _pre_lki)
       when length(order) <= 2,
       do: {state, []}

  defp apply_departure_cleanup(%GameState{} = state, pid, pre_lki) do
    state = Preme.Phasing.player_left(state, pid)
    before_stack = Zones.ids(state, :stack)

    owned_oids =
      for {oid, %GameObject{owner_id: ^pid}} <- state.objects, do: oid

    # CR 708.9 / CR 702.143f: Reveal leaving player's owned face-down permanents/spells and
    # foretold cards before they cease to exist (non-owned controlled objects are revealed
    # when exiled by `exile_remaining_controlled/3`).
    leaving_objs =
      for {_oid, %GameObject{owner_id: ^pid} = obj} <- state.objects,
          do: obj

    departure_reveal_evs = hidden_object_reveal_events(state, leaving_objs)

    owned_lki = Map.merge(build_lki_snapshots(state, owned_oids), pre_lki)

    state = %{
      state
      | continuous_effects:
          Enum.reject(state.continuous_effects, &gives_player_control?(&1, pid)),
        pending_triggers: Enum.reject(state.pending_triggers, &(&1.controller_id == pid)),
        delayed_triggers: Enum.reject(state.delayed_triggers, &(&1.controller_id == pid))
    }

    {state, owned_events} = cease_objects(state, Enum.sort(owned_oids), owned_lki)

    non_card_stack_oids =
      for {oid, %GameObject{zone: :stack, kind: kind, controller_id: ^pid}} <- state.objects,
          kind != :card,
          do: oid

    non_card_lki = Map.merge(build_lki_snapshots(state, non_card_stack_oids), owned_lki)

    {state, stack_cease_events} =
      cease_objects(state, Enum.sort(non_card_stack_oids), non_card_lki)

    departed_set = MapSet.new(owned_oids ++ non_card_stack_oids)
    state = detach_from_departed(state, departed_set, pid)

    {state, exile_events} = exile_remaining_controlled(state, pid, pre_lki)

    # CR 800.4a / CR 117.4: If any object left the stack when this player departed,
    # the stack changed and remaining players get a fresh round of priority passes.
    state =
      if Zones.ids(state, :stack) != before_stack do
        %{state | passed_priority: MapSet.new()}
      else
        state
      end

    {state, departure_reveal_evs ++ owned_events ++ stack_cease_events ++ exile_events}
  end

  defp cease_objects(state, oids, lki_map) do
    Enum.reduce(oids, {state, []}, fn oid, {acc_state, acc_evs} ->
      {next_state, evs} = execute(acc_state, %Events.CeaseToExist{object_id: oid}, lki_map)
      {next_state, acc_evs ++ evs}
    end)
  end

  defp detach_from_departed(state, departed_set, pid) do
    objects =
      Map.new(state.objects, fn {oid, obj} ->
        if MapSet.member?(departed_set, obj.attached_to) or obj.attached_to == {:player, pid} do
          {oid, %{obj | attached_to: nil}}
        else
          {oid, obj}
        end
      end)

    %{state | objects: objects}
  end

  # CR 701.3d: When an object leaves the zone it was in, any Aura, Equipment, or
  # Fortification attached to it immediately ceases to be attached to it (preserving
  # `bestowed?` until SBA 702.103f and preserving simultaneous-leave `pre_lki`).
  defp detach_attached_to(objects, bf_ids, departed_oid) do
    Enum.reduce(bf_ids, objects, fn bf_oid, acc ->
      case Map.get(acc, bf_oid) do
        %GameObject{attached_to: ^departed_oid} = att_obj ->
          Map.put(acc, bf_oid, %{att_obj | attached_to: nil})

        _ ->
          acc
      end
    end)
  end

  defp exile_remaining_controlled(state, pid, pre_lki) do
    chars_map = Characteristics.all(state)

    remaining_oids =
      state.objects
      |> Enum.flat_map(fn {oid, obj} ->
        ctrl =
          case Map.get(chars_map, oid) do
            %{controller_id: c} -> c
            _ -> obj.controller_id
          end

        if obj.zone in [:battlefield, :stack] and ctrl == pid, do: [oid], else: []
      end)
      |> Enum.sort()

    {state, phased_ids} = Preme.Phasing.prepare_departure_exiles(state, pid)
    remaining_oids = remaining_oids ++ Enum.sort(phased_ids)
    exile_lki = Map.merge(build_lki_snapshots(state, remaining_oids), pre_lki)

    Enum.reduce(remaining_oids, {state, []}, fn oid, {acc_state, acc_evs} ->
      case Map.get(acc_state.objects, oid) do
        %GameObject{} = obj ->
          move = %Events.MoveZone{
            object_id: oid,
            from: obj.zone,
            to: :exile,
            controller_id: obj.owner_id,
            reason: :effect,
            position: :bottom
          }

          {next_state, evs} = execute(acc_state, move, exile_lki)
          {next_state, acc_evs ++ evs}

        nil ->
          {acc_state, acc_evs}
      end
    end)
  end

  defp live_player?(%GameState{players: players}, pid) do
    Player.live?(players, pid)
  end

  defp gives_player_control?(%ContinuousEffect{controller_id: ctrl, modifications: mods}, pid) do
    Enum.any?(mods, fn
      {:layer2, {:set_controller, {:player, ^pid}}} -> true
      {:layer2, {:set_controller, :source_controller}} -> ctrl == pid
      _ -> false
    end)
  end

  defp gives_player_control?(_, _pid), do: false

  defp record_spell_payment(state, spent_on, snow_spent, before_pool, after_pool)
       when is_integer(spent_on) do
    case Map.get(state.objects, spent_on) do
      %GameObject{zone: :stack, stack_data: %{} = sd} = obj ->
        types = for {type, n} <- before_pool.mana, n > after_pool.mana[type], do: type

        updated_sd =
          sd
          |> Map.update(:mana_types_spent, types, &Enum.uniq(&1 ++ types))
          |> Map.update(:snow_mana_spent, snow_spent, &(&1 + snow_spent))

        %{state | objects: Map.put(state.objects, spent_on, %{obj | stack_data: updated_sd})}

      _ ->
        state
    end
  end

  defp record_spell_payment(state, _spent_on, _snow_spent, _before_pool, _after_pool), do: state

  # CR 106.3 / CR 113.7a / CR 205.4g: Snow mana is mana produced by a snow source
  # (checking live characteristics first, then LKI if the source left the zone as a cost).
  defp snow_mana_source?(_state, nil, _pre_lki), do: false

  defp snow_mana_source?(state, src_id, pre_lki) when is_integer(src_id) do
    case Characteristics.get(state, src_id) do
      {:ok, chars} ->
        :snow in chars.supertypes

      _ ->
        case Map.get(pre_lki, src_id) || Map.get(state.lki, src_id) do
          %LKI{characteristics: %{supertypes: supertypes}} -> :snow in supertypes
          _ -> false
        end
    end
  end

  defp snow_mana_source?(_state, _src_id, _pre_lki), do: false

  defp manifest_or_cloak_instant_or_sorcery?(%GameObject{
         base: %CardDefinition{} = base,
         meta: %GameObject.Meta{face_down_kind: kind}
       })
       when kind in [:manifest, :cloak] do
    case CardDefinition.face_at(base, 1) do
      {:ok, front} -> :instant in front.types or :sorcery in front.types
      :error -> false
    end
  end

  defp manifest_or_cloak_instant_or_sorcery?(_), do: false

  defp affected_object_live?(state, %MapSet{} = oids) do
    Enum.any?(oids, &(Map.has_key?(state.objects, &1) or Map.has_key?(state.phased_out, &1)))
  end

  defp affected_object_live?(_, _), do: true

  # --- Determinization ---

  # Continuation-owner hook called by `Preme.Determinize.sample/4` to verify that
  # a pending graveyard-order, dredge, or replacement prompt carries no multi-seat
  # batched private state and references no resampled hidden object IDs.
  @doc false
  @spec determinize_prompt(GameState.t(), Prompt.t(), map()) ::
          {:ok, Prompt.t()} | {:error, :batched_private_choices | :incompatible_checkpoint}
  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_graveyard_order, %{pending_plans: []}}} = p,
        _m
      ),
      do: {:ok, p}

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_graveyard_order, %{}}},
        _m
      ),
      do: {:error, :batched_private_choices}

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_replacement_choice, %{draw: _}}} = p,
        _m
      ),
      do: {:ok, p}

  def determinize_prompt(
        _state,
        %Prompt{
          continuation: {__MODULE__, :handle_replacement_choice, %{plan: %{} = plan} = ctx}
        } = p,
        moves
      ) do
    if replacement_plan_determinizable?(plan, ctx, moves),
      do: {:ok, p},
      else: {:error, :batched_private_choices}
  end

  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_replacement_choice, %{}}},
        _m
      ),
      do: {:error, :batched_private_choices}

  def determinize_prompt(_state, _prompt, _moves), do: {:error, :incompatible_checkpoint}

  defp replacement_plan_determinizable?(plan, ctx, moves) do
    pending_idx = Map.get(plan, :pending)
    items = Map.get(plan, :items, %{})

    no_prior_splits? =
      Map.get(plan, :shield_splits, %{}) == %{} and
        MapSet.size(Map.get(plan, :split_decided, MapSet.new())) == 0

    other_items_clean? =
      Enum.all?(items, fn
        {^pending_idx, _item} ->
          true

        {_idx, item} ->
          not Map.get(item, :finished?, false) and
            Map.get(item, :side_done, []) == [] and
            Map.get(item, :side_subs, []) == [] and
            Enum.all?(Map.get(item, :subs, []), &Enum.empty?(Map.get(&1, :applied, [])))
      end)

    batch_clean? =
      case Map.get(ctx, :batch) do
        %Batch{emitted: emitted, pending_sub_batches: sub_batches} ->
          not plan_references_moved_oid?({emitted, sub_batches}, moves)

        _ ->
          true
      end

    draw_clean? =
      case Map.get(ctx, :draw_completion) do
        nil -> true
        draw_ev -> not plan_references_moved_oid?(draw_ev, moves)
      end

    no_prior_splits? and other_items_clean? and batch_clean? and draw_clean? and
      not plan_references_moved_oid?(plan, moves)
  end

  defp plan_references_moved_oid?(_term, moves) when map_size(moves) == 0, do: false

  defp plan_references_moved_oid?(term, moves) do
    moved =
      for {from, to} <- moves, from != to, into: MapSet.new(), do: from

    MapSet.size(moved) > 0 and term_contains_moved_oid?(term, moved)
  end

  defp term_contains_moved_oid?(%MapSet{} = set, moved),
    do: Enum.any?(set, &term_contains_moved_oid?(&1, moved))

  defp term_contains_moved_oid?(%{__struct__: mod} = struct, moved) do
    if String.starts_with?(Atom.to_string(mod), "Elixir.Preme.Events.") do
      struct
      |> Map.from_struct()
      |> Enum.any?(fn
        {:object_id, oid} when is_integer(oid) ->
          MapSet.member?(moved, oid)

        {:revealed_card_id, oid} when is_integer(oid) ->
          MapSet.member?(moved, oid)

        {:target, {:object, oid}} when is_integer(oid) ->
          MapSet.member?(moved, oid)

        {field, oids}
        when field in [:top, :bottom, :graveyard, :object_ids] and is_list(oids) ->
          Enum.any?(oids, &(is_integer(&1) and MapSet.member?(moved, &1)))

        {:move, %{} = m} ->
          term_contains_moved_oid?(m, moved)

        {:moves, ms} when is_list(ms) ->
          Enum.any?(ms, &term_contains_moved_oid?(&1, moved))

        _ ->
          false
      end)
    else
      false
    end
  end

  defp term_contains_moved_oid?(map, moved) when is_map(map),
    do: Enum.any?(map, fn {_k, v} -> term_contains_moved_oid?(v, moved) end)

  defp term_contains_moved_oid?(list, moved) when is_list(list),
    do: Enum.any?(list, &term_contains_moved_oid?(&1, moved))

  defp term_contains_moved_oid?({:entry_offer, _candidate, cands}, moved)
       when is_list(cands),
       do: Enum.any?(cands, &(is_integer(&1) and MapSet.member?(moved, &1)))

  defp term_contains_moved_oid?(tuple, moved) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.any?(&term_contains_moved_oid?(&1, moved))

  defp term_contains_moved_oid?(_, _moved), do: false
end
