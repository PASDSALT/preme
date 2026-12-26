defmodule Preme.SBA do
  @moduledoc """
  Coordinator for the CR 704 state-based actions fixed-point loop, CR 117.5
  trigger-flushing cycle, CR 104 game-end checks, and CR 104.4b loop detection.

  ## Fixed-point loop (`check_and_continue/4`)

  Runs before any player receives priority (`Preme.Turn`), during cleanup
  (CR 514.3a), during CR 725.1 turn termination (with `flush_triggers?: false`),
  and from stack-resolution hooks:

    1. Collect CR 603.8 state-triggered abilities
       (`Preme.Triggers.collect_state_triggers/1`).
    2. Detect all applicable SBAs simultaneously against a single
       characteristics snapshot.
    3. Resolve any `:legend_rule` choices interactively in APNAP order
       (CR 704.5j), then execute all detected actions in a single
       `Preme.EventPipeline.apply_all_and_continue/4` batch (snapshotting
       pre-SBA last-known information per CR 704.8 and pausing on CR 616.1
       replacement choices).
    4. Check game end (`check_game_end/2`, CR 104.2a / CR 104.4a) and loop
       until no SBAs apply.
    5. Clear one-shot empty-library draw flags (CR 704.5b) and deathtouch
       damage flags (CR 704.5h), then — unless `flush_triggers?: false` — flush
       waiting triggers via `Preme.Triggers.flush_pending/3` and re-enter the
       loop before invoking the caller's `t:on_complete/0` callback.

  ## Checked state-based actions (CR 704.5)

    * **Player losses:** 0 or less life (CR 704.5a), attempted draw from an
      empty library (CR 704.5b), and 10 or more poison counters (CR 704.5c),
      respecting "can't lose" rule effects.
    * **Non-card cleanup:** tokens outside `:battlefield` (CR 704.5d) and spell
      copies or abilities outside `:stack` (CR 704.5e, CR 707.10a) cease to
      exist.
    * **Creatures:** toughness 0 or less put into owner's graveyard (CR 704.5f),
      lethal damage (CR 704.5g), and deathtouch damage (CR 704.5h), respecting
      indestructible (CR 702.12b).
    * **Planeswalkers and battles:** 0 or less loyalty (CR 704.5i) and 0 or
      less defense counters (CR 704.5v Siege trigger exception, CR 704.5w).
    * **Legend and world rules:** duplicate legendary permanents per player
      (CR 704.5j) and multiple world permanents (CR 704.5k).
    * **Attachments and counters:** illegal or unattached Auras (CR 704.5m,
      with CR 702.103f bestow unbestow exception), illegal Equipment or
      Fortification attachments including protection (CR 704.5n, CR 704.5p,
      CR 702.16d), creatures or battles attached to anything (CR 704.5p,
      CR 303.4d, CR 310.10), and `+1/+1` / `-1/-1` counter annihilation
      (CR 704.5q).

  ## Loop detection and prompt integration

  Normalized state fingerprinting (keyed by stable `entity_id`s rather than
  monotonic `object_id`s) ends the game in a draw if an unstoppable SBA or
  trigger-flush loop repeats a previously seen state (CR 104.4b). Exports
  `:legend_rule` continuations, multiplayer departure hooks
  (`handle_player_departed/5`, `handle_other_player_departed/5`), pipeline and
  trigger callbacks (`after_batch/3`, `after_triggers_flushed/3`), and
  checkpoint determinization (`determinize_prompt/3`).
  """

  alias Preme.Characteristics
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.PendingTrigger
  alias Preme.Predicate.Facts
  alias Preme.Prompt
  alias Preme.RuleEffects
  alias Preme.Targeting
  alias Preme.Triggers
  alias Preme.Zones

  @typedoc """
  Continuation MFA-context tuple `{module, function, ctx}` invoked as
  `apply(module, function, [state, ctx, events, any_sba_or_trigger?])` once the
  SBA and trigger-flushing fixed point finishes.
  """
  @type on_complete :: {module(), atom(), map()}

  @doc """
  Runs the CR 704 state-based actions fixed-point loop and (by default) CR 117.5
  trigger flushing starting from `state`, preserving `prior_events`, then
  invokes `on_complete`.

  Short-circuits with `{:ok, state, prior_events}` when `state.status` is
  already `:finished`. May return `{:ok, state, events}` or
  `{:awaiting_input, player_id, prompt, state, events}` if legend-rule choices,
  replacement choices, or trigger stacking pause for input.

  ## Options

    * `:flush_triggers?` — whether to flush `state.pending_triggers` via
      `Preme.Triggers.flush_pending/3` and re-check SBAs after a clean pass
      (default `true`). Pass `false` for CR 725.1c immediate turn termination.
  """
  @spec check_and_continue(GameState.t(), [Events.event()], on_complete(), keyword()) :: term()
  def check_and_continue(state, prior_events, on_complete, opts \\ [])

  def check_and_continue(%GameState{status: :finished} = state, prior_events, _on_complete, _opts) do
    {:ok, state, prior_events}
  end

  def check_and_continue(%GameState{} = state, prior_events, on_complete, opts) do
    flush_triggers? = Keyword.get(opts, :flush_triggers?, true)
    loop(state, prior_events, on_complete, false, MapSet.new(), flush_triggers?)
  end

  @doc """
  Checks whether the game has ended after one or more players left (CR 104.2a,
  CR 104.4a).

  Emits `%Preme.Events.GameEnded{outcome: :draw}` if zero active players remain
  or `{:win, winner}` if one active player remains in a multi-player game
  (`length(state.turn_order) > 1`; single-player states do not end). No-ops
  when `state.status == :finished`. Returns `{next_state, events}`.
  """
  @spec check_game_end(GameState.t(), [Events.event()]) :: {GameState.t(), [Events.event()]}
  def check_game_end(%GameState{status: :finished} = state, events), do: {state, events}

  def check_game_end(%GameState{} = state, events) do
    remaining = GameState.active_players(state)
    total_players = length(state.turn_order)

    cond do
      remaining == [] ->
        {next_state, end_events} =
          EventPipeline.apply_event(state, %Events.GameEnded{outcome: :draw})

        {next_state, events ++ end_events}

      length(remaining) == 1 and total_players > 1 ->
        [winner] = remaining

        {next_state, end_events} =
          EventPipeline.apply_event(state, %Events.GameEnded{outcome: {:win, winner}})

        {next_state, events ++ end_events}

      true ->
        {state, events}
    end
  end

  # --- Fixed-point loop (CR 704.3, CR 117.5, CR 104.4b) ---

  defp loop(
         %GameState{status: :finished} = state,
         events,
         _on_complete,
         _any_sba?,
         _seen,
         _flush_triggers?
       ) do
    {:ok, state, events}
  end

  defp loop(
         %GameState{} = state,
         events,
         on_complete,
         any_sba?,
         seen,
         flush_triggers?
       ) do
    # CR 603.8: Check state triggers (e.g., pre-satisfied setups or after SBA changes).
    {state, st_evs} = Triggers.collect_state_triggers(state)
    events = events ++ st_evs
    detected = detect(state)

    if empty?(detected) do
      finish_sba_pass(state, events, on_complete, any_sba?, seen, flush_triggers?)
    else
      apply_detected_sbas(state, detected, events, on_complete, seen, flush_triggers?)
    end
  end

  defp finish_sba_pass(state, events, {mod, fun, ctx} = on_complete, any_sba?, seen, flush?) do
    # CR 704.5b / CR 704.5h: Clear one-shot empty-library draw flags (even if prevented
    # by "can't lose", so removing the effect later never causes retroactive loss) and
    # deathtouch-damage flags once SBAs have been checked.
    cleaned = state |> clear_deathtouch_flags() |> clear_empty_library_flags()

    if flush? and cleaned.pending_triggers != [] do
      flush_pending_triggers(cleaned, events, on_complete, seen)
    else
      apply(mod, fun, [cleaned, ctx, events, any_sba?])
    end
  end

  defp flush_pending_triggers(cleaned, events, on_complete, seen) do
    # CR 117.5 / CR 603.3b / CR 104.4b: Place waiting triggered abilities on :stack in
    # APNAP order, then loop back to re-check SBAs and any further triggers. Guard
    # against repeating state-trigger-only removal loops via `seen`.
    flush_fp =
      {:flush, state_fingerprint(cleaned),
       Enum.map(cleaned.pending_triggers, &{&1.source_object_id, &1.ability_id, &1.event})}

    if MapSet.member?(seen, flush_fp) do
      end_game_in_draw(cleaned, events)
    else
      Triggers.flush_pending(
        cleaned,
        events,
        {__MODULE__, :after_triggers_flushed,
         %{on_complete: on_complete, seen: MapSet.put(seen, flush_fp)}}
      )
    end
  end

  defp apply_detected_sbas(state, detected, events, on_complete, seen, flush_triggers?) do
    fp = state_fingerprint(state)

    if MapSet.member?(seen, fp) do
      # CR 104.4b seam: unstoppable repeating SBA loop ends the game in a draw.
      end_game_in_draw(state, events)
    else
      batch_ctx = %{
        detected: detected,
        on_complete: on_complete,
        seen: seen,
        fp: fp,
        flush_triggers?: flush_triggers?
      }

      resolve_legend_groups(state, detected.legend_groups, [], events, batch_ctx)
    end
  end

  defp end_game_in_draw(state, events) do
    {end_state, end_events} =
      EventPipeline.apply_event(state, %Events.GameEnded{outcome: :draw})

    {:ok, end_state, events ++ end_events}
  end

  # --- Legend rule resolution (CR 704.5j) ---

  @doc """
  Prompt continuation for `:legend_rule` prompts (CR 704.5j).

  Accepts either `object_id` or `[object_id]` identifying the single legendary
  permanent from `prompt.options.candidates` to keep; every other permanent in
  the group is queued to be placed into its owner's graveyard simultaneously
  with the rest of the SBA batch (CR 704.3, CR 101.4). Returns
  `{:error, :invalid_legend_rule_choice}` on an invalid answer.
  """
  @spec handle_legend_rule(GameState.t(), Prompt.t(), term(), map()) :: term()
  def handle_legend_rule(
        %GameState{} = state,
        %Prompt{options: %{candidates: candidates}},
        answer,
        %{
          group: group,
          remaining_groups: rest_groups,
          chosen_to_discard: chosen_to_discard,
          detected: detected,
          on_complete: on_complete,
          seen: seen,
          fp: fp
        } = ctx
      ) do
    flush_triggers? = Map.get(ctx, :flush_triggers?, true)

    with keep_oid when is_integer(keep_oid) <- parse_legend_choice(answer),
         true <- keep_oid in candidates do
      to_gy = legend_group_graveyard_entries(state.objects, group.candidates, keep_oid)
      cleared = %{state | pending_prompt: nil}

      batch_ctx = %{
        detected: detected,
        on_complete: on_complete,
        seen: seen,
        fp: fp,
        flush_triggers?: flush_triggers?
      }

      resolve_legend_groups(cleared, rest_groups, chosen_to_discard ++ to_gy, [], batch_ctx)
    else
      _ -> {:error, :invalid_legend_rule_choice}
    end
  end

  defp parse_legend_choice(oid) when is_integer(oid), do: oid
  defp parse_legend_choice([oid]) when is_integer(oid), do: oid
  defp parse_legend_choice(_), do: nil

  defp legend_group_graveyard_entries(objects, candidates, keep_oid) do
    candidates
    |> Enum.reject(&(&1 == keep_oid))
    |> Enum.flat_map(&legend_graveyard_entry(objects, &1))
  end

  defp legend_graveyard_entry(objects, oid) do
    case Map.fetch(objects, oid) do
      {:ok, obj} -> [{oid, obj.owner_id, :legend_rule}]
      :error -> []
    end
  end

  defp resolve_legend_groups(
         state,
         [],
         legend_gy_entries,
         events,
         %{
           detected: detected,
           on_complete: on_complete,
           seen: seen,
           fp: fp,
           flush_triggers?: flush_triggers?
         }
       ) do
    merged_gy = dedupe_gy_entries(detected.put_in_graveyard ++ legend_gy_entries)
    merged_detected = %{detected | put_in_graveyard: merged_gy, legend_groups: []}

    # CR 616.1: a permanent the batch puts into a graveyard may face several
    # replacement effects (two "dies -> exile" effects of different spells), so the
    # batch goes through the pausable pipeline.
    execute_batch(state, merged_detected, events, %{
      on_complete: on_complete,
      seen: seen,
      fp: fp,
      flush_triggers?: flush_triggers?
    })
  end

  defp resolve_legend_groups(
         state,
         [group | rest_groups],
         chosen_to_discard,
         events,
         loop_ctx
       ) do
    chars_map = Characteristics.all(state)

    live_cands =
      live_legend_candidates(state, group.player_id, group.name, group.candidates, chars_map)

    case {Map.get(state.players, group.player_id), live_cands} do
      {%Preme.Player{lost?: false} = player, [_, _ | _]} ->
        updated_group = %{group | candidates: live_cands}

        prompt_legend_group(
          state,
          player,
          updated_group,
          rest_groups,
          chosen_to_discard,
          events,
          loop_ctx
        )

      _ ->
        resolve_legend_groups(state, rest_groups, chosen_to_discard, events, loop_ctx)
    end
  end

  defp prompt_legend_group(
         state,
         player,
         group,
         rest_groups,
         chosen_to_discard,
         events,
         %{
           detected: detected,
           on_complete: on_complete,
           seen: seen,
           fp: fp,
           flush_triggers?: flush_triggers?
         }
       ) do
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: group.player_id,
      kind: :legend_rule,
      message: "#{player.name}: Choose one legendary permanent named #{group.name} to keep.",
      options: %{
        name: group.name,
        candidates: group.candidates
      },
      continuation:
        {__MODULE__, :handle_legend_rule,
         %{
           group: group,
           remaining_groups: rest_groups,
           chosen_to_discard: chosen_to_discard,
           detected: detected,
           on_complete: on_complete,
           seen: seen,
           fp: fp,
           flush_triggers?: flush_triggers?
         }},
      allow_mana_abilities?: false
    }

    paused = %{state | priority_player_id: nil, pending_prompt: prompt}
    {:awaiting_input, group.player_id, prompt, paused, events}
  end

  defp live_legend_candidates(state, pid, name, candidates, chars_map) do
    Enum.filter(candidates, fn oid ->
      with %GameObject{zone: :battlefield} <- Map.get(state.objects, oid),
           %Characteristics{name: ^name} = chars <- Map.get(chars_map, oid) do
        legendary_permanent_for?(chars, pid)
      else
        _ -> false
      end
    end)
  end

  # Multiplayer departure hook called by `Preme.Engine` when the prompted player
  # leaves during `:legend_rule` (CR 800.4h); skips their group and continues.
  @doc false
  def handle_player_departed(
        %GameState{} = state,
        %Prompt{},
        :handle_legend_rule,
        %{remaining_groups: rest_groups, chosen_to_discard: chosen_to_discard} = ctx,
        events
      ) do
    resolve_legend_groups(state, rest_groups, chosen_to_discard, events, ctx)
  end

  def handle_player_departed(_state, _prompt, _fun, _ctx, _events), do: :fallback

  # Multiplayer departure hook called by `Preme.Engine` when another player leaves
  # while a `:legend_rule` prompt is active; re-validates live candidates and
  # prunes any remaining legend groups owned by departed seats.
  @doc false
  def handle_other_player_departed(
        %GameState{} = state,
        %Prompt{player_id: pid} = prompt,
        :handle_legend_rule,
        {departed_pid,
         %{
           group: group,
           remaining_groups: rest_groups,
           chosen_to_discard: chosen_to_discard
         } = ctx},
        events
      ) do
    chars_map = Characteristics.all(state)
    live_cands = live_legend_candidates(state, pid, group.name, group.candidates, chars_map)

    pruned_rest =
      Enum.filter(rest_groups, fn g ->
        g.player_id != departed_pid and
          Preme.Player.live?(state.players, g.player_id)
      end)

    if length(live_cands) <= 1 do
      resolve_legend_groups(
        %{state | pending_prompt: nil},
        pruned_rest,
        chosen_to_discard,
        events,
        ctx
      )
    else
      updated_group = %{group | candidates: live_cands}
      updated_ctx = %{ctx | group: updated_group, remaining_groups: pruned_rest}

      updated = %{
        prompt
        | options: Map.put(prompt.options, :candidates, live_cands),
          continuation: {__MODULE__, :handle_legend_rule, updated_ctx}
      }

      {:awaiting_input, pid, updated, %{state | priority_player_id: nil, pending_prompt: updated},
       events}
    end
  end

  def handle_other_player_departed(state, %Prompt{} = prompt, _fun, _info, events) do
    {:awaiting_input, prompt.player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  # Pipeline continuation invoked after a simultaneous SBA batch executes; checks
  # game end and loops back with the pre-batch fingerprint recorded in `seen`.
  @doc false
  def after_batch(
        %GameState{} = state,
        %{on_complete: on_complete, seen: seen, fp: fp} = ctx,
        all_events
      ) do
    flush_triggers? = Map.get(ctx, :flush_triggers?, true)
    {checked_state, all_events} = check_game_end(state, all_events)

    if checked_state.status == :finished do
      {:ok, checked_state, all_events}
    else
      loop(checked_state, all_events, on_complete, true, MapSet.put(seen, fp), flush_triggers?)
    end
  end

  # Preserve first-seen order when the same permanent is queued for graveyard
  # placement by more than one SBA (e.g., world rule and legend rule).
  defp dedupe_gy_entries(entries) do
    {rev, _seen} =
      Enum.reduce(entries, {[], MapSet.new()}, fn {oid, _owner, _reason} = entry, {acc, seen} ->
        if MapSet.member?(seen, oid),
          do: {acc, seen},
          else: {[entry | acc], MapSet.put(seen, oid)}
      end)

    Enum.reverse(rev)
  end

  # Continuation invoked by `Preme.Triggers.flush_pending/3` once waiting triggers
  # have been stacked; re-checks SBAs with `any_sba? = true` so cleanup knows to
  # grant priority and schedule another cleanup step.
  @doc false
  def after_triggers_flushed(
        %GameState{} = state,
        %{on_complete: on_complete, seen: seen},
        events
      ) do
    # CR 603.3b / CR 514.3a: Re-check SBAs and any further triggers, marking
    # `any_sba_or_trigger? = true` so cleanup schedules an extra cleanup step.
    loop(state, events, on_complete, true, seen, true)
  end

  # --- State-based action detection (CR 704.5) ---

  defp detect(%GameState{} = state) do
    %{chars: chars_map, rules: rules} = Characteristics.snapshot(state)
    player_losses = detect_player_losses(state, rules)
    bf_ids = Zones.ids(state, :battlefield)

    {put_in_gy, destroy, unattach, cancel_counters} =
      detect_battlefield_sbas(state, bf_ids, chars_map)

    world_gy = detect_world_rule(state, bf_ids, chars_map)

    %{
      player_losses: player_losses,
      cease_to_exist: detect_cease_to_exist(state),
      put_in_graveyard: dedupe_gy_entries(Enum.reverse(put_in_gy) ++ world_gy),
      destroy: Enum.reverse(destroy),
      unattach: Enum.reverse(unattach),
      cancel_counters: Enum.reverse(cancel_counters),
      legend_groups: detect_legend_groups(state, bf_ids, chars_map, player_losses)
    }
  end

  defp detect_player_losses(state, rules) do
    for pid <- state.turn_order,
        player = Map.fetch!(state.players, pid),
        not player.lost?,
        not RuleEffects.cant_lose?(rules, pid),
        reason <- player_loss_reasons(player) do
      {pid, reason}
    end
  end

  # CR 704.5d: a token in a zone other than the battlefield ceases to exist;
  # CR 704.5e / CR 707.10a / CR 725.1b: so does a copy of a spell or an ability in a zone
  # other than the stack.
  defp detect_cease_to_exist(state) do
    state.objects
    |> Enum.filter(fn {_oid, obj} -> ceases_to_exist?(obj) end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp ceases_to_exist?(%GameObject{kind: :token, zone: zone}), do: zone != :battlefield

  defp ceases_to_exist?(%GameObject{kind: kind, zone: zone}) when kind in [:copy, :ability],
    do: zone != :stack

  defp ceases_to_exist?(_), do: false

  defp detect_battlefield_sbas(state, bf_ids, chars_map) do
    Enum.reduce(bf_ids, {[], [], [], []}, fn oid, {gy_acc, dest_acc, unatt_acc, cancel_acc} ->
      obj = Map.fetch!(state.objects, oid)
      chars = Map.fetch!(chars_map, oid)

      {gy_acc, dest_acc} = check_creature_sbas(oid, obj, chars, {gy_acc, dest_acc})
      gy_acc = check_planeswalker_sbas(oid, obj, chars, gy_acc)
      gy_acc = check_battle_sbas(state, oid, obj, chars, gy_acc)

      {gy_acc, unatt_acc} =
        check_attachment_sbas(state, oid, obj, chars, chars_map, {gy_acc, unatt_acc})

      cancel_acc = check_plus_minus_counter_sba(oid, obj, cancel_acc)

      {gy_acc, dest_acc, unatt_acc, cancel_acc}
    end)
  end

  # CR 704.5q: If a permanent has both a +1/+1 counter and a -1/-1 counter on it, N +1/+1 and
  # N -1/-1 counters are removed from it, where N is the smaller of the two counts.
  defp check_plus_minus_counter_sba(oid, %GameObject{counters: counters}, acc) do
    plus = Map.get(counters, "+1/+1", 0)
    minus = Map.get(counters, "-1/-1", 0)

    if plus > 0 and minus > 0 do
      [{oid, min(plus, minus)} | acc]
    else
      acc
    end
  end

  defp check_creature_sbas(oid, obj, chars, acc) do
    if :creature in chars.types and is_integer(chars.toughness) do
      classify_creature_sba(oid, obj, chars, acc)
    else
      acc
    end
  end

  defp classify_creature_sba(oid, obj, chars, {gy_acc, dest_acc}) do
    indestructible? = MapSet.member?(chars.keywords, :indestructible)

    cond do
      # CR 704.5f: Toughness 0 or less -> owner's graveyard (not destroy).
      chars.toughness <= 0 ->
        {[{oid, obj.owner_id, :zero_toughness} | gy_acc], dest_acc}

      # CR 702.12b: Indestructible prevents destruction from lethal/deathtouch damage.
      indestructible? ->
        {gy_acc, dest_acc}

      # CR 704.5g: Lethal damage -> destroy (respecting indestructible, CR 702.12b).
      obj.damage_marked >= chars.toughness ->
        {gy_acc, [{oid, :lethal_damage} | dest_acc]}

      # CR 704.5h: Dealt damage by a source with deathtouch since last SBA check -> destroy.
      obj.damaged_by_deathtouch? ->
        {gy_acc, [{oid, :deathtouch} | dest_acc]}

      true ->
        {gy_acc, dest_acc}
    end
  end

  # CR 704.5i: Planeswalker with 0 or less loyalty -> owner's graveyard (not destroy).
  defp check_planeswalker_sbas(oid, obj, chars, gy_acc) do
    if :planeswalker in chars.types and Map.get(obj.counters, "loyalty", 0) <= 0 do
      [{oid, obj.owner_id, :zero_loyalty} | gy_acc]
    else
      gy_acc
    end
  end

  # CR 310.4c / CR 310.7 / CR 310.8 / CR 704.5v / CR 704.5w:
  # - A non-Siege battle with 0 defense counters is put into its owner's graveyard (704.5w).
  # - A Siege battle with 0 defense counters is put into its owner's graveyard unless it is
  #   the source of an ability that has triggered but not yet left the stack (704.5v).
  defp check_battle_sbas(state, oid, obj, chars, gy_acc) do
    if :battle in chars.types and Map.get(obj.counters, "defense", 0) <= 0 do
      if "Siege" in chars.subtypes and has_triggered_ability_pending_or_on_stack?(state, oid) do
        gy_acc
      else
        [{oid, obj.owner_id, :zero_defense} | gy_acc]
      end
    else
      gy_acc
    end
  end

  defp has_triggered_ability_pending_or_on_stack?(state, oid) do
    Enum.any?(state.pending_triggers, fn %PendingTrigger{source_object_id: src_oid} ->
      src_oid == oid
    end) or
      Enum.any?(Zones.ids(state, :stack), fn stack_oid ->
        match?(
          %GameObject{
            kind: :ability,
            stack_data: %{kind: :triggered_ability, source_object_id: ^oid}
          },
          Map.get(state.objects, stack_oid)
        )
      end)
  end

  # CR 303.4d / CR 310.10 / CR 704.5p -> CR 704.5m / CR 702.103f: A creature or battle
  # attached to anything (including an Aura that is also a creature or battle) becomes
  # unattached first (CR 704.5p); a bestowed Aura that becomes unattached or illegally
  # attached ceases to be bestowed in-place instead of going to its owner's graveyard
  # (CR 702.103f exception to 704.5m).
  defp check_attachment_sbas(state, oid, obj, chars, chars_map, {gy_acc, unatt_acc}) do
    cond do
      Characteristics.unattachable?(chars.types) and
          (not is_nil(obj.attached_to) or obj.bestowed?) ->
        {gy_acc, [{oid, obj.bestowed?} | unatt_acc]}

      "Aura" in chars.subtypes ->
        check_aura_attachment_sba(state, oid, obj, chars, chars_map, {gy_acc, unatt_acc})

      # CR 704.5n & CR 704.5p: Illegally attached Equipment / non-Aura permanent -> unattach.
      illegal_non_aura_attachment?(state, obj, chars, chars_map) ->
        {gy_acc, [{oid, obj.bestowed?} | unatt_acc]}

      true ->
        {gy_acc, unatt_acc}
    end
  end

  defp check_aura_attachment_sba(state, oid, obj, chars, chars_map, {gy_acc, unatt_acc}) do
    cond do
      not illegal_aura?(state, obj, chars, chars_map) ->
        {gy_acc, unatt_acc}

      obj.bestowed? ->
        {gy_acc, [{oid, true} | unatt_acc]}

      true ->
        {[{oid, obj.owner_id, :illegal_aura_attachment} | gy_acc], unatt_acc}
    end
  end

  # CR 704.5k: World rule — if two or more permanents have the world supertype,
  # all except the one that has had the world supertype for the shortest amount of
  # time are put into their owners' graveyards; on a tie for shortest, all go.
  defp detect_world_rule(state, bf_ids, chars_map) do
    worlds =
      for oid <- bf_ids,
          chars = Map.fetch!(chars_map, oid),
          :world in chars.supertypes do
        obj = Map.fetch!(state.objects, oid)
        {oid, obj.owner_id, world_acquired_key(state, oid, obj)}
      end

    world_rule_victims(worlds)
  end

  # Prefer batch IDs (shared by simultaneous entries/turn-face-ups on the
  # timestamp counter) so simultaneous world permanents tie per CR 704.5k.
  defp world_acquired_key(state, oid, obj) do
    fallback_key = obj.meta.turned_face_up_batch_id || obj.meta.move_batch_id || obj.timestamp

    if printed_world_permanent?(obj) do
      fallback_key
    else
      world_grant_timestamp(state, oid) || fallback_key
    end
  end

  defp printed_world_permanent?(%{face_down?: false, base: %Preme.CardDefinition{} = base} = obj) do
    {eff_base, _} = Preme.CardDefinition.effective_base(base, :battlefield, obj.active_face)
    :world in eff_base.supertypes
  end

  defp printed_world_permanent?(_obj), do: false

  defp world_grant_timestamp(state, oid) do
    state.continuous_effects
    |> Enum.filter(fn eff ->
      affects_oid?(eff, oid) and grants_world_supertype?(eff)
    end)
    |> Enum.map(& &1.timestamp)
    |> Enum.min(fn -> nil end)
  end

  defp affects_oid?(%{affected_object_ids: %MapSet{} = oids}, oid), do: MapSet.member?(oids, oid)
  defp affects_oid?(%{affected_object_ids: oids}, oid) when is_list(oids), do: oid in oids
  defp affects_oid?(%{affected_object_ids: nil}, _oid), do: true
  defp affects_oid?(_, _oid), do: false

  defp grants_world_supertype?(%{modifications: mods}) when is_list(mods) do
    Enum.any?(mods, fn
      {:layer4, {:type_change, spec}} when is_map(spec) ->
        :world in Map.get(spec, :add_supertypes, []) or
          :world in (Map.get(spec, :set_supertypes) || [])

      {:layer1, {:copy, %Preme.CardDefinition{supertypes: sus}}} ->
        :world in (sus || [])

      _ ->
        false
    end)
  end

  defp grants_world_supertype?(_), do: false

  defp world_rule_victims([_, _ | _] = worlds) do
    newest_key = worlds |> Enum.map(&elem(&1, 2)) |> Enum.max()
    newest = Enum.filter(worlds, fn {_oid, _owner, key} -> key == newest_key end)

    to_gy =
      if length(newest) == 1 do
        Enum.reject(worlds, fn {_oid, _owner, key} -> key == newest_key end)
      else
        worlds
      end

    Enum.map(to_gy, fn {oid, owner_id, _key} -> {oid, owner_id, :world_rule} end)
  end

  defp world_rule_victims(_worlds), do: []

  # CR 704.5j: Legend rule groups ordered in APNAP order (skipping players losing in this batch).
  defp detect_legend_groups(state, bf_ids, chars_map, player_losses) do
    losing_pids = MapSet.new(player_losses, &elem(&1, 0))

    state
    |> GameState.apnap_order(include_lost?: false)
    |> Enum.reject(&MapSet.member?(losing_pids, &1))
    |> Enum.flat_map(&player_legend_groups(&1, bf_ids, chars_map))
  end

  defp player_legend_groups(pid, bf_ids, chars_map) do
    bf_ids
    |> Enum.filter(&legendary_permanent_for?(Map.fetch!(chars_map, &1), pid))
    |> Enum.group_by(&Map.fetch!(chars_map, &1).name)
    |> Enum.filter(fn {_name, oids} -> length(oids) >= 2 end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {name, oids} ->
      %{player_id: pid, name: name, candidates: Enum.sort(oids)}
    end)
  end

  defp legendary_permanent_for?(chars, pid) do
    chars.controller_id == pid and
      :legendary in chars.supertypes and
      is_binary(chars.name) and
      chars.name != ""
  end

  defp illegal_non_aura_attachment?(_state, %GameObject{attached_to: nil}, _chars, _chars_map),
    do: false

  defp illegal_non_aura_attachment?(
         state,
         %GameObject{object_id: oid, attached_to: host_oid} = obj,
         chars,
         chars_map
       ) do
    cond do
      host_oid == oid ->
        true

      # CR 704.5p / CR 310.10: A creature or battle can't be attached to an object or player.
      Characteristics.unattachable?(chars.types) ->
        true

      not match?({:ok, %GameObject{zone: :battlefield}}, Map.fetch(state.objects, host_oid)) ->
        true

      # CR 704.5n / CR 702.16d: An Equipment attached to an illegal permanent (non-creature
      # or permanent with protection from it) becomes unattached.
      "Equipment" in chars.subtypes ->
        host_chars = Map.fetch!(chars_map, host_oid)

        equip_ctx =
          state
          |> Facts.live(chars_map: chars_map, source_power: :unavailable)
          |> Facts.object_context(obj)

        :creature not in host_chars.types or
          Characteristics.protected_from?(host_chars.keywords, chars, equip_ctx, nil)

      # CR 704.5p: Non-Aura, non-Equipment, non-Fortification permanent can't remain attached.
      "Fortification" in chars.subtypes ->
        host_chars = Map.fetch!(chars_map, host_oid)

        fort_ctx =
          state
          |> Facts.live(chars_map: chars_map, source_power: :unavailable)
          |> Facts.object_context(obj)

        :land not in host_chars.types or
          Characteristics.protected_from?(host_chars.keywords, chars, fort_ctx, nil)

      true ->
        true
    end
  end

  defp illegal_aura?(_state, %GameObject{attached_to: nil}, _chars, _chars_map), do: true

  defp illegal_aura?(_state, %GameObject{object_id: oid, attached_to: oid}, _chars, _chars_map),
    do: true

  defp illegal_aura?(
         state,
         %GameObject{object_id: oid, attached_to: target_oid},
         chars,
         chars_map
       ) do
    # CR 303.4d / CR 310.10 / CR 702.5c: An Aura that's also a creature or battle can't
    # enchant anything, and an Aura with multiple instances of enchant must satisfy all of them.
    with false <- Characteristics.unattachable?(chars.types),
         [_ | _] = filters <- enchant_filters(chars.abilities) do
      ctx = %{controller_id: chars.controller_id, source_object_id: oid, attachment?: true}
      not Enum.all?(filters, &legal_aura_target?(state, target_oid, &1, ctx, chars_map))
    else
      _ -> true
    end
  end

  defp enchant_filters(abilities) do
    for %{kind: :enchant, filter: filter} <- abilities, do: filter
  end

  defp legal_aura_target?(state, {:player, pid}, filter, ctx, chars_map) do
    case Map.get(state.players, pid) do
      %Preme.Player{lost?: false} ->
        Targeting.matches_filter?(state, filter, {:player, pid}, ctx, chars_map)

      _ ->
        false
    end
  end

  defp legal_aura_target?(state, target_oid, filter, ctx, chars_map) do
    case Map.fetch(state.objects, target_oid) do
      {:ok, %GameObject{zone: :battlefield}} ->
        Targeting.matches_filter?(state, filter, {:object, target_oid}, ctx, chars_map)

      _ ->
        false
    end
  end

  # CR 704.5a–c: Emit at most one loss reason per player per SBA pass so a player
  # meeting multiple loss conditions simultaneously only loses once.
  defp player_loss_reasons(player) do
    reasons = []
    reasons = if player.life <= 0, do: [:zero_life | reasons], else: reasons
    reasons = if player.drew_from_empty_library?, do: [:empty_library | reasons], else: reasons

    reasons =
      if Map.get(player.counters, "poison", 0) >= 10, do: [:poison | reasons], else: reasons

    case Enum.reverse(reasons) do
      [first | _] -> [first]
      [] -> []
    end
  end

  defp empty?(%{
         player_losses: [],
         cease_to_exist: [],
         put_in_graveyard: [],
         destroy: [],
         unattach: [],
         cancel_counters: [],
         legend_groups: []
       }),
       do: true

  defp empty?(_), do: false

  # --- Simultaneous batch execution (CR 704.3) ---

  defp execute_batch(%GameState{} = state, detected, prior_events, k_ctx) do
    # Clear one-shot drew_from_empty_library? flags (CR 704.5b) and
    # damaged_by_deathtouch? flags (CR 704.5h) once checked.
    players =
      Map.new(state.players, fn {pid, p} ->
        {pid, %{p | drew_from_empty_library?: false}}
      end)

    state = %{clear_deathtouch_flags(state) | players: players}

    # CR 704.3: Deduplicate permanents simultaneously in put_in_graveyard (e.g. 0-loyalty
    # creature-planeswalker or legend-rule victim) and destroy (lethal/deathtouch damage).
    gy_oids = MapSet.new(Enum.map(detected.put_in_graveyard, &elem(&1, 0)))

    dedup_destroy =
      Enum.reject(detected.destroy, fn {oid, _reason} -> MapSet.member?(gy_oids, oid) end)

    batch_events =
      Enum.map(detected.player_losses, fn {pid, reason} ->
        %Events.PlayerLost{player_id: pid, reason: reason}
      end) ++
        Enum.map(detected.cease_to_exist, fn oid ->
          %Events.CeaseToExist{object_id: oid}
        end) ++
        Enum.map(detected.put_in_graveyard, fn {oid, owner_id, reason} ->
          %Events.MoveZone{
            object_id: oid,
            to: {:graveyard, owner_id},
            controller_id: owner_id,
            reason: reason,
            position: :top
          }
        end) ++
        Enum.map(dedup_destroy, fn {oid, reason} ->
          %Events.DestroyPermanent{object_id: oid, reason: reason}
        end) ++
        Enum.map(detected.unattach, fn
          {oid, unbestow?} -> %Events.UnattachPermanent{object_id: oid, unbestow?: unbestow?}
          oid -> %Events.UnattachPermanent{object_id: oid}
        end) ++
        Enum.flat_map(detected.cancel_counters, fn {oid, n} ->
          [
            %Events.RemoveCounter{object_id: oid, kind: "+1/+1", amount: n},
            %Events.RemoveCounter{object_id: oid, kind: "-1/-1", amount: n}
          ]
        end)

    EventPipeline.apply_all_and_continue(
      state,
      batch_events,
      {__MODULE__, :after_batch, k_ctx},
      prior_events
    )
  end

  defp clear_empty_library_flags(%GameState{players: players} = state) do
    if Enum.any?(players, fn {_pid, p} -> p.drew_from_empty_library? end) do
      cleared =
        Map.new(players, fn {pid, p} ->
          {pid, %{p | drew_from_empty_library?: false}}
        end)

      %{state | players: cleared}
    else
      state
    end
  end

  defp clear_deathtouch_flags(%GameState{objects: objects} = state) do
    if Enum.any?(objects, fn {_oid, obj} -> obj.damaged_by_deathtouch? end) do
      cleared =
        Map.new(objects, fn
          {oid, %GameObject{damaged_by_deathtouch?: true} = obj} ->
            {oid, %{obj | damaged_by_deathtouch?: false}}

          entry ->
            entry
        end)

      %{state | objects: cleared}
    else
      state
    end
  end

  # --- Loop fingerprinting (CR 104.4b) and determinization ---

  # CR 104.4b: Normalize state without monotonic object_ids so zone-changing
  # infinite SBA loops still produce repeating fingerprints.
  defp state_fingerprint(%GameState{} = state) do
    chars_map = Characteristics.all(state)

    zone_sigs =
      Map.new(state.zones, fn {zk, oids} ->
        {zk, Enum.map(oids, &object_signature(state, chars_map, &1))}
      end)

    player_sigs =
      Map.new(state.players, fn {pid, p} ->
        {pid, {p.life, p.counters, p.lost?, p.drew_from_empty_library?}}
      end)

    {zone_sigs, player_sigs}
  end

  defp object_signature(state, chars_map, oid) do
    obj = Map.fetch!(state.objects, oid)
    chars = Map.fetch!(chars_map, oid)

    {
      obj.entity_id,
      obj.kind,
      obj.definition_id,
      chars.name,
      obj.owner_id,
      chars.controller_id,
      obj.damage_marked,
      obj.damaged_by_deathtouch?,
      obj.counters,
      obj.tapped?,
      attached_entity_id(state, obj.attached_to),
      chars.supertypes,
      chars.types,
      chars.subtypes,
      chars.keywords,
      chars.power,
      chars.toughness
    }
  end

  defp attached_entity_id(_state, nil), do: nil
  defp attached_entity_id(_state, {:player, _pid} = player_ref), do: player_ref

  defp attached_entity_id(state, attached_to) do
    case Map.get(state.objects, attached_to) do
      %GameObject{entity_id: eid} ->
        {:object, eid}

      _ ->
        case Preme.ObjectInfo.record(state, attached_to) do
          %{entity_id: eid} when not is_nil(eid) -> {:dangling, eid}
          _ -> :dangling
        end
    end
  end

  # Checkpoint determinization hook called by `Preme.Determinize`. `:legend_rule`
  # references only public battlefield permanents, so it passes through unchanged.
  @doc false
  @spec determinize_prompt(GameState.t(), Prompt.t(), map()) ::
          {:ok, Prompt.t()} | {:error, :incompatible_checkpoint}
  def determinize_prompt(
        _state,
        %Prompt{continuation: {__MODULE__, :handle_legend_rule, %{}}} = p,
        _m
      ),
      do: {:ok, p}

  def determinize_prompt(_state, _prompt, _moves), do: {:error, :incompatible_checkpoint}
end
