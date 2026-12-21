defmodule Preme.Triggers.Collection do
  @moduledoc """
  Collects pending triggers from event batches, state checks and deferred targets.
  This stage never executes events or places triggers on the stack.
  """

  alias Preme.Characteristics
  alias Preme.CombatState
  alias Preme.ContinuousEffect
  alias Preme.DelayedTrigger
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.Layers.CardMeta
  alias Preme.Layers.ObjectCache
  alias Preme.LKI
  alias Preme.ModeSpec
  alias Preme.PendingTrigger
  alias Preme.Player
  alias Preme.Predicate
  alias Preme.TargetSpec
  alias Preme.TurnHistory
  alias Preme.Zones

  use Preme.Templates.ClauseRecorder, functions: [:extract_subjects, :look_back_matcher?]

  # --- Stage 3: Trigger Collection (CR 603.2, 603.6, 603.10) ---

  @doc """
  Collects all triggered abilities caused by `executed_events` using
  `before_state` (for CR 603.10a look-back triggers) and `after_state` (for
  standard triggers), queuing `%Preme.PendingTrigger{}` entries onto
  `after_state.pending_triggers`.
  """
  @spec collect(GameState.t(), [Events.event()], GameState.t()) ::
          {GameState.t(), [Events.event()]}
  def collect(%GameState{}, _executed_events, %GameState{status: :finished} = after_state) do
    {after_state, []}
  end

  def collect(%GameState{}, [], %GameState{} = after_state) do
    {after_state, []}
  end

  def collect(%GameState{} = before_state, executed_events, %GameState{} = after_state)
      when is_list(executed_events) do
    has_sacrifices? = Enum.any?(executed_events, &sacrifice_move_event?/1)
    initial_pre_cm = if has_sacrifices?, do: Characteristics.all(before_state), else: nil

    events_to_scan =
      aggregate_add_counters(executed_events) ++
        damage_received(executed_events) ++
        aggregate_combat_damage(executed_events) ++
        aggregate_sacrifices(executed_events, before_state, initial_pre_cm)

    {final_state, rev_events, _pre_cm, _post_cm} =
      Enum.reduce(events_to_scan, {after_state, [], initial_pre_cm, nil}, fn event,
                                                                             {acc_state, acc_rev,
                                                                              pre_cm, post_cm} ->
        {after_lbt, lbt_evs, next_pre_cm} =
          if look_back_event?(event) do
            cm = pre_cm || Characteristics.all(before_state)
            {s1, evs1} = scan_objects(before_state, acc_state, event, true, cm)
            {s1, evs1, cm}
          else
            {acc_state, [], pre_cm}
          end

        {after_std, std_evs, next_post_cm} =
          if post_triggerable_event?(event) do
            cm = post_cm || Characteristics.all(after_lbt)
            {s2, evs2} = scan_objects(before_state, after_lbt, event, false, cm)
            {s2, evs2, cm}
          else
            {after_lbt, [], post_cm}
          end

        next_rev = Enum.reverse(std_evs, Enum.reverse(lbt_evs, acc_rev))
        {after_std, next_rev, next_pre_cm, next_post_cm}
      end)

    {final_state, delayed_events} = collect_delayed(final_state, executed_events)
    {after_madness, madness_events} = collect_madness_triggers(final_state, executed_events)
    {after_state_triggers, st_events} = collect_state_triggers(after_madness)

    {after_state_triggers,
     Enum.reverse(rev_events) ++ delayed_events ++ madness_events ++ st_events}
  end

  @doc """
  CR 603.8: Checks all live objects for state-triggered abilities (`event: :state_trigger`)
  whose `trigger_condition` currently holds and that do not already have an instance
  waiting in `pending_triggers` or on `:stack`.
  """
  @spec collect_state_triggers(GameState.t()) :: {GameState.t(), [Events.event()]}
  def collect_state_triggers(%GameState{status: :finished} = state) do
    {state, []}
  end

  def collect_state_triggers(%GameState{} = state) do
    if has_possible_state_triggers?(state) do
      chars_map = Characteristics.all(state)

      state.objects
      |> Map.keys()
      |> Enum.sort()
      |> Enum.reduce({state, []}, fn oid, acc ->
        collect_state_triggers_for_object(acc, oid, chars_map)
      end)
    else
      {state, []}
    end
  end

  defp collect_state_triggers_for_object({acc_state, acc_evs}, oid, chars_map) do
    obj = Map.fetch!(acc_state.objects, oid)
    chars = Map.fetch!(chars_map, oid)
    ctrl = chars.controller_id || obj.owner_id

    if player_lost?(acc_state, ctrl) do
      {acc_state, acc_evs}
    else
      zone_kind = Zones.zone_kind(obj.zone)
      source = %{oid: oid, obj: obj, chars: chars, ctrl: ctrl}

      chars
      |> state_trigger_abilities_in_zone(zone_kind)
      |> Enum.reduce({acc_state, acc_evs}, fn ab, acc ->
        maybe_queue_state_trigger(acc, ab, source)
      end)
    end
  end

  defp state_trigger_abilities_in_zone(chars, zone_kind) do
    Enum.filter(chars.abilities, fn
      %{kind: :triggered, event: :state_trigger} = ab ->
        Characteristics.functions_in_zone?(ab, zone_kind, subtypes: chars.subtypes)

      _ ->
        false
    end)
  end

  defp maybe_queue_state_trigger({s_cur, evs_cur}, ab, source) do
    if state_trigger_active?(s_cur, source.oid, ab.id) do
      {s_cur, evs_cur}
    else
      maybe_queue_trigger(s_cur, evs_cur, ab, %{
        controller_id: source.ctrl,
        source_object_id: source.oid,
        source_entity_id: source.obj.entity_id,
        source_zone: source.obj.zone,
        source_name: source.chars.name,
        source_lki: nil,
        x_value: nil,
        prior_chosen_modes: MapSet.new(),
        triggering_event: nil,
        triggering_subject: {:object, source.oid}
      })
    end
  end

  defp has_possible_state_triggers?(%GameState{continuous_effects: ces, objects: objects}) do
    ObjectCache.sync(objects).state_trigger_count > 0 or
      Enum.any?(ces, &ce_has_state_trigger?/1)
  end

  defp ce_has_state_trigger?(%ContinuousEffect{modifications: mods}),
    do: CardMeta.mods_have_state_trigger?(mods)

  defp ce_has_state_trigger?(_), do: false

  # CR 603.8: A state-triggered ability doesn't trigger again while an instance of it is
  # waiting to go on the stack (including in-flight during `flush_pending`) or is on `:stack`.
  defp state_trigger_active?(%GameState{} = state, source_oid, ab_id) do
    in_pending? =
      Enum.any?(state.pending_triggers, fn
        %PendingTrigger{source_object_id: ^source_oid, ability_id: ^ab_id} -> true
        _ -> false
      end)

    in_flight? = MapSet.member?(state.in_flight_state_triggers, {source_oid, ab_id})

    in_pending? or in_flight? or
      Enum.any?(Zones.ids(state, :stack), fn stack_oid ->
        case Map.get(state.objects, stack_oid) do
          %GameObject{
            kind: :ability,
            stack_data: %{
              kind: :triggered_ability,
              source_object_id: ^source_oid,
              ability_id: ^ab_id
            }
          } ->
            true

          _ ->
            false
        end
      end)
  end

  # --- CR 603.7: Delayed triggered abilities ---

  defp collect_delayed(%GameState{delayed_triggers: []} = state, _events), do: {state, []}

  defp collect_delayed(%GameState{} = state, events) do
    Enum.reduce(events, {state, []}, fn ev, {acc, evs} -> match_delayed(acc, ev, evs) end)
  end

  # "When you next cast an instant or sorcery spell this turn" (CR 603.7b: once). A copy is
  # not cast (CR 707.10), so it never matches.
  defp match_delayed(state, %Events.CastSpell{player_id: caster, object_id: spell_oid} = ev, evs) do
    {fired, kept} =
      Enum.split_with(state.delayed_triggers, fn
        %DelayedTrigger{event: :cast_spell, controller_id: ^caster} = dt ->
          spell_matches?(state, spell_oid, dt)

        _ ->
          false
      end)

    retained = kept ++ Enum.filter(fired, &(&1.once? == false))
    queue_delayed(%{state | delayed_triggers: retained}, fired, ev, {:object, spell_oid}, evs)
  end

  # CR 106.6a: "When that mana is spent to cast a red instant or sorcery spell". A tagged unit
  # spent on anything else can never trigger again, so its delayed trigger is removed.
  defp match_delayed(state, %Events.SpendMana{tags: [_ | _] = tags, spent_on: on} = ev, evs) do
    {spent, kept} =
      Enum.split_with(state.delayed_triggers, fn
        %DelayedTrigger{event: {:mana_spent, tag}} -> tag in tags
        _ -> false
      end)

    fired =
      if match?(%{kind: :spell}, ev.spend_context) and not is_nil(on) do
        Enum.filter(spent, &spell_matches?(state, on, &1))
      else
        []
      end

    retained = kept ++ Enum.filter(fired, &(&1.once? == false))
    subj = if is_integer(on), do: {:object, on}, else: nil
    queue_delayed(%{state | delayed_triggers: retained}, fired, ev, subj, evs)
  end

  # CR 603.7b: Step-based delayed triggers ("at the beginning of the next turn's upkeep",
  # "at the beginning of your next upkeep", "at end of combat", "at the beginning of the
  # next end step", "at the beginning of the next cleanup step").
  defp match_delayed(state, %Events.StepChanged{step: step} = ev, evs)
       when step in [:upkeep, :end_of_combat, :end_step, :cleanup] do
    active_pid = state.active_player_id
    turn_num = state.turn_number

    {fired, kept} =
      Enum.split_with(state.delayed_triggers, fn
        %DelayedTrigger{
          event: {:step_begins, ^step},
          filter: filter,
          controller_id: ctrl,
          min_turn: min_t
        } ->
          (is_nil(min_t) or turn_num >= min_t) and
            delayed_step_filter_matches?(filter, active_pid, ctrl)

        _ ->
          false
      end)

    retained = kept ++ Enum.filter(fired, &(&1.once? == false))

    queue_delayed(
      %{state | delayed_triggers: retained},
      fired,
      ev,
      {:player, active_pid},
      evs
    )
  end

  # CR 603.7 / CR 400.7e: "When that creature dies this turn" (tracked one-shot) and
  # "Whenever a creature dies this turn" (repeatable filtered) delayed triggers.
  defp match_delayed(
         state,
         %Events.MoveZone{
           from: :battlefield,
           to: {:graveyard, _},
           object_id: old_oid,
           new_object_id: new_oid,
           lki_snapshot: lki
         } = ev,
         evs
       ) do
    {fired, kept} =
      Enum.split_with(state.delayed_triggers, fn
        %DelayedTrigger{event: :dies, tracked_object_ids: [_ | _] = tracked} ->
          old_oid in tracked

        %DelayedTrigger{event: :dies, filter: filter, controller_id: ctrl, source_object_id: src} ->
          delayed_dies_lki_matches?(lki, filter, ctrl, src)

        _ ->
          false
      end)

    retained = kept ++ Enum.filter(fired, &(&1.once? == false))
    subj = if is_integer(new_oid), do: {:object, new_oid}, else: {:object, old_oid}
    queue_delayed(%{state | delayed_triggers: retained}, fired, ev, subj, evs)
  end

  defp match_delayed(state, _ev, evs), do: {state, evs}

  defp delayed_dies_lki_matches?(
         %Preme.LKI{characteristics: %Characteristics{} = chars} = lki,
         filter,
         ctrl,
         src_oid
       ) do
    ctx = Predicate.context_for_object(lki, %{controller_id: ctrl, source_object_id: src_oid})
    Predicate.matches_object?(chars, Predicate.normalize(filter), ctx)
  end

  defp delayed_dies_lki_matches?(_lki, _filter, _ctrl, _src_oid), do: false

  defp delayed_step_filter_matches?(filter, _active_pid, _ctrl) when filter in [nil, :any],
    do: true

  defp delayed_step_filter_matches?(filter, active_pid, ctrl) when filter in [:you, :controller],
    do: active_pid == ctrl

  defp delayed_step_filter_matches?(:opponent, active_pid, ctrl), do: active_pid != ctrl
  defp delayed_step_filter_matches?({:player, pid}, active_pid, _ctrl), do: active_pid == pid
  defp delayed_step_filter_matches?(_filter, _active_pid, _ctrl), do: false

  @doc "Tags whose delayed mana-spent triggers would fire for this spell (CR 106.6a)."
  def matching_mana_tags(state, spell_id) when is_integer(spell_id) do
    for %DelayedTrigger{event: {:mana_spent, tag}} = trigger <- state.delayed_triggers,
        spell_matches?(state, spell_id, trigger),
        do: tag
  end

  def matching_mana_tags(_, _), do: []

  defp spell_matches?(state, oid, %DelayedTrigger{filter: filter, controller_id: ctrl}) do
    case {Map.get(state.objects, oid), Characteristics.get(state, oid)} do
      {%GameObject{zone: :stack} = obj, {:ok, chars}} ->
        ctx = Predicate.context_for_object(obj, %{controller_id: ctrl})
        Predicate.matches_object?(chars, Predicate.normalize(filter), ctx)

      _ ->
        false
    end
  end

  defp queue_delayed(state, fired, ev, triggering_subject, evs) do
    Enum.reduce(fired, {state, evs}, fn %DelayedTrigger{} = dt, acc ->
      queue_single_delayed(acc, dt, ev, triggering_subject)
    end)
  end

  defp queue_single_delayed({acc, acc_evs}, %DelayedTrigger{} = dt, ev, triggering_subject) do
    # CR 800.4a: A player who has left the game does not put delayed triggers on the stack.
    if player_lost?(acc, dt.controller_id) do
      {acc, acc_evs}
    else
      ab = %{
        id: {:delayed, dt.id},
        line: dt.line,
        kind: :triggered,
        event: dt.event,
        filter: :any,
        targets: dt.targets,
        effect: dt.effect,
        text: dt.text
      }

      src_zone = object_zone(acc, dt.source_object_id)

      src_lki =
        if is_nil(src_zone) and is_integer(dt.source_object_id) do
          Map.get(acc.lki, dt.source_object_id)
        else
          nil
        end

      meta = %{
        controller_id: dt.controller_id,
        source_object_id: dt.source_object_id,
        source_entity_id: dt.source_entity_id,
        source_zone: src_zone,
        source_name: dt.source_name,
        triggering_event: ev,
        triggering_subject: triggering_subject,
        source_lki: src_lki,
        x_value: Map.get(dt, :x_value),
        tracked_object_ids: dt.tracked_object_ids || []
      }

      maybe_queue_trigger(acc, acc_evs, ab, meta)
    end
  end

  defp object_zone(state, oid) do
    case oid && Map.get(state.objects, oid) do
      %GameObject{zone: zone} -> zone
      _ -> nil
    end
  end

  @doc """
  Evaluates a CR 603.4 / CR 608.2a intervening-`if` condition against `state` and `ctx`.
  """
  @spec evaluate_condition(GameState.t(), term(), map()) :: boolean()
  def evaluate_condition(_state, nil, _ctx), do: true
  def evaluate_condition(state, cond_expr, ctx), do: Eval.eval_bool(state, cond_expr, ctx, %{})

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
  def collect_becomes_targeted(%GameState{status: :finished}, _refs, _stack_oid, _ctrl),
    do: []

  def collect_becomes_targeted(%GameState{} = state, target_refs, stack_oid, controller_id)
      when is_list(target_refs) do
    object_refs =
      target_refs
      |> Enum.filter(&match?({:object, _}, &1))
      |> Enum.uniq()

    if object_refs == [] do
      []
    else
      chars_map = Characteristics.all(state)

      Enum.flat_map(object_refs, fn {:object, _target_oid} = ref ->
        collect_becomes_targeted_for_ref(state, chars_map, ref, stack_oid, controller_id)
      end)
    end
  end

  defp collect_becomes_targeted_for_ref(state, chars_map, ref, stack_oid, controller_id) do
    ev = %Events.BecomesTargeted{
      target_ref: ref,
      stack_object_id: stack_oid,
      controller_id: controller_id
    }

    state.objects
    |> Map.keys()
    |> Enum.sort()
    |> Enum.flat_map(&collect_deferred_for_object(state, chars_map, &1, ev))
  end

  @doc """
  CR 601.2i: Enqueues deferred CR 601.2c become-targeted triggers onto
  `state.pending_triggers` once the spell or activated ability finishes being
  cast/activated, skipping any whose controller has left the game.
  """
  @spec enqueue_deferred(GameState.t(), [map()]) :: {GameState.t(), [Events.event()]}
  def enqueue_deferred(%GameState{} = state, []), do: {state, []}

  def enqueue_deferred(%GameState{} = state, deferred_list) when is_list(deferred_list) do
    Enum.reduce(deferred_list, {state, []}, &enqueue_single_deferred/2)
  end

  defp enqueue_single_deferred({ab, meta}, {acc_state, acc_evs}) do
    if over_turn_trigger_limit?(acc_state, ab, meta.source_object_id) or
         player_lost?(acc_state, meta.controller_id) do
      {acc_state, acc_evs}
    else
      queue_trigger(acc_state, acc_evs, ab, meta)
    end
  end

  defp collect_deferred_for_object(state, chars_map, oid, ev) do
    obj = Map.fetch!(state.objects, oid)
    chars = Map.fetch!(chars_map, oid)
    ctrl = chars.controller_id

    if player_lost?(state, ctrl) do
      []
    else
      zone_kind = Zones.zone_kind(obj.zone)
      source = %{oid: oid, obj: obj, chars: chars, ctrl: ctrl}

      chars
      |> triggered_abilities_for_pass(zone_kind, false)
      |> Enum.flat_map(&collect_deferred_for_ability(state, chars_map, source, &1, ev))
    end
  end

  defp collect_deferred_for_ability(state, chars_map, source, ab, ev) do
    subjects =
      matching_subjects(ab, ev, false, source.oid, source.ctrl, state, chars_map)

    if subjects == [] do
      []
    else
      source_lki =
        LKI.from_object(source.obj, source.chars,
          attacking?: LKI.attacking_in_state?(state, source.oid),
          blocking?: LKI.blocking_in_state?(state, source.oid)
        )

      Enum.flat_map(subjects, fn subject ->
        maybe_build_deferred_trigger(state, source, source_lki, ab, subject)
      end)
    end
  end

  defp maybe_build_deferred_trigger(state, source, source_lki, ab, {subj_ref, sub_event}) do
    trig_pid = resolve_triggering_player_id(state, subj_ref, sub_event)

    meta = %{
      controller_id: source.ctrl,
      source_object_id: source.oid,
      source_entity_id: source.obj.entity_id,
      source_zone: source.obj.zone,
      source_name: source.chars.name,
      source_lki: source_lki,
      triggering_event: sub_event,
      triggering_subject: subj_ref,
      triggering_player_id: trig_pid
    }

    cond_ctx = %{
      controller_id: source.ctrl,
      source_object_id: source.oid,
      source_lki: source_lki,
      triggering_event: sub_event,
      triggering_subject: subj_ref,
      triggering_player_id: trig_pid
    }

    if trigger_conditions_met?(state, ab, cond_ctx) do
      [{ab, meta}]
    else
      []
    end
  end

  # --- Collection Internals ---

  # CR 603.10a / CR 603.6c: Leaves-the-battlefield triggers look back in time.
  defp look_back_event?(%Events.MoveZone{from: :battlefield, to: to, object_id: oid})
       when to != :battlefield and not is_nil(oid),
       do: true

  defp look_back_event?(%Events.CeaseToExist{
         object_id: oid,
         lki_snapshot: %{zone: :battlefield}
       })
       when not is_nil(oid),
       do: true

  defp look_back_event?(%{sacrificed_batch: true, object_ids: [_ | _]}), do: true
  defp look_back_event?(_), do: false

  defp sacrifice_move_event?(%Events.MoveZone{
         from: :battlefield,
         to: to,
         reason: :sacrifice,
         object_id: oid
       })
       when to != :battlefield and not is_nil(oid),
       do: true

  defp sacrifice_move_event?(_), do: false

  # CR 603.2c / CR 603.10a / CR 701.17a: Aggregate simultaneous sacrifice MoveZone events
  # per sacrificing player (pre-departure controller) so "Whenever <player> sacrifices one
  # or more <filter>" triggers fire once per batch per sacrificer.
  defp aggregate_sacrifices(_events, _before_state, nil), do: []

  defp aggregate_sacrifices(events, before_state, pre_cm) do
    {order, grouped} =
      Enum.reduce(events, {[], %{}}, fn event, {ord, acc} ->
        if sacrifice_move_event?(event) do
          oid = event.object_id
          sac_pid = sacrifice_player_id(oid, before_state, pre_cm)
          add_sacrifice_to_batch(ord, acc, sac_pid, oid, event)
        else
          {ord, acc}
        end
      end)

    order
    |> Enum.reverse()
    |> Enum.map(fn sac_pid ->
      %{oids: rev_oids, events: rev_evs} = Map.fetch!(grouped, sac_pid)

      %{
        sacrificed_batch: true,
        sacrificer_id: sac_pid,
        object_ids: Enum.reverse(rev_oids),
        events: Enum.reverse(rev_evs)
      }
    end)
  end

  defp sacrifice_player_id(oid, before_state, pre_cm) do
    case Map.get(pre_cm, oid) do
      %{controller_id: c} when not is_nil(c) ->
        c

      _ ->
        case Map.get(before_state.objects, oid) do
          %{controller_id: c} -> c
          _ -> nil
        end
    end
  end

  defp add_sacrifice_to_batch(ord, acc, nil, _oid, _event), do: {ord, acc}

  defp add_sacrifice_to_batch(ord, acc, sac_pid, oid, event) do
    case Map.fetch(acc, sac_pid) do
      {:ok, entry} ->
        {ord, Map.put(acc, sac_pid, %{oids: [oid | entry.oids], events: [event | entry.events]})}

      :error ->
        {[sac_pid | ord], Map.put(acc, sac_pid, %{oids: [oid], events: [event]})}
    end
  end

  # CR 603.2c / CR 122.6: Aggregate simultaneous AddCounter events on the same permanent
  # in a single batch so "one or more counters" triggers fire once per permanent, not once
  # per counter kind.
  defp aggregate_add_counters(events) do
    batches = collect_add_counter_batches(events)

    if map_size(batches) == 0 do
      events
    else
      replace_add_counters_with_batches(events, batches)
    end
  end

  defp collect_add_counter_batches(events) do
    Enum.reduce(events, %{}, fn
      %Events.AddCounter{amount: amt, object_id: oid, kind: kind, by_player_id: by_pid} = ev, acc
      when is_integer(amt) and amt > 0 and not is_nil(oid) ->
        entry = {kind, amt, by_pid}

        Map.update(
          acc,
          oid,
          %{counters_put_batch: true, object_id: oid, entries: [entry], event: ev},
          fn b -> %{b | entries: b.entries ++ [entry]} end
        )

      _, acc ->
        acc
    end)
  end

  defp replace_add_counters_with_batches(events, batches) do
    {rev, _emitted} =
      Enum.reduce(events, {[], MapSet.new()}, fn
        %Events.AddCounter{amount: amt, object_id: oid}, {acc, seen}
        when is_integer(amt) and amt > 0 and not is_nil(oid) ->
          if MapSet.member?(seen, oid) do
            {acc, seen}
          else
            {[Map.fetch!(batches, oid) | acc], MapSet.put(seen, oid)}
          end

        other, {acc, seen} ->
          {[other | acc], seen}
      end)

    Enum.reverse(rev)
  end

  # CR 603.2c, 510.2. A simultaneous batch is one hit per recipient,
  # even if several blockers deal it. Keep outgoing triggers separate.
  defp damage_received(events) do
    events
    |> Enum.reduce(%{}, fn
      %Events.DealDamage{target: {:object, victim}, amount: amount}, totals
      when is_integer(amount) and amount > 0 ->
        Map.update(totals, victim, amount, &(&1 + amount))

      _, totals ->
        totals
    end)
    |> Enum.sort()
    |> Enum.map(fn {victim, amount} -> %{damage_received_by: victim, amount: amount} end)
  end

  # CR 510.2: Sum simultaneous combat damage per source so "deals combat damage" triggers
  # once per source even when split across multiple blockers and/or a defending player.
  defp aggregate_combat_damage(events) do
    {order, sums} =
      Enum.reduce(events, {[], %{}}, fn
        %Events.DealDamage{combat?: true, amount: amt, source_id: src}, {ord, acc}
        when is_integer(amt) and amt > 0 and is_integer(src) ->
          if Map.has_key?(acc, src) do
            {ord, Map.update!(acc, src, &(&1 + amt))}
          else
            {ord ++ [src], Map.put(acc, src, amt)}
          end

        _, acc ->
          acc
      end)

    Enum.map(order, fn src ->
      %{combat_damage_batch: true, source_id: src, amount: Map.fetch!(sums, src)}
    end)
  end

  defp post_triggerable_event?(%Events.MoveZone{from: from, to: :battlefield, new_object_id: oid})
       when from != :battlefield and not is_nil(oid),
       do: true

  defp post_triggerable_event?(%Events.ActivateAbility{stack_object_id: oid})
       when is_integer(oid),
       do: true

  defp post_triggerable_event?(%Events.DealDamage{combat?: false, source_id: src, amount: amt})
       when is_integer(src) and is_integer(amt) and amt > 0,
       do: true

  defp post_triggerable_event?(%Events.CreateToken{object_ids: [_ | _]}), do: true

  defp post_triggerable_event?(%Events.LifeChange{delta: d}) when is_integer(d) and d != 0,
    do: true

  defp post_triggerable_event?(%Events.DeclareAttackers{attackers: attackers})
       when is_map(attackers) and map_size(attackers) > 0,
       do: true

  defp post_triggerable_event?(%Events.DeclareBlockers{blockers: blockers})
       when is_map(blockers) and map_size(blockers) > 0,
       do: true

  defp post_triggerable_event?(%Events.DealDamage{
         amount: amt,
         source_id: src,
         target: {:player, _}
       })
       when is_integer(amt) and amt > 0 and not is_nil(src),
       do: true

  defp post_triggerable_event?(%Events.DealDamage{
         combat?: true,
         amount: amt,
         source_id: src,
         target: {:object, _}
       })
       when is_integer(amt) and amt > 0 and not is_nil(src),
       do: true

  defp post_triggerable_event?(%{damage_received_by: _}), do: true

  defp post_triggerable_event?(%{combat_damage_batch: true, source_id: src, amount: amt})
       when is_integer(src) and is_integer(amt) and amt > 0,
       do: true

  defp post_triggerable_event?(%Events.TapPermanent{changed?: true, object_id: oid})
       when not is_nil(oid),
       do: true

  defp post_triggerable_event?(%Events.UntapPermanent{changed?: true, object_id: oid})
       when not is_nil(oid),
       do: true

  defp post_triggerable_event?(%{counters_put_batch: true, object_id: oid, entries: [_ | _]})
       when not is_nil(oid),
       do: true

  defp post_triggerable_event?(%Events.AddCounter{amount: amt, object_id: oid})
       when is_integer(amt) and amt > 0 and not is_nil(oid),
       do: true

  defp post_triggerable_event?(%Events.AddPlayerCounter{amount: amt, player_id: pid})
       when is_integer(amt) and amt > 0 and not is_nil(pid),
       do: true

  defp post_triggerable_event?(%Events.ExploreCompleted{object_id: oid})
       when not is_nil(oid),
       do: true

  defp post_triggerable_event?(%Events.DiscardCard{player_id: pid}) when not is_nil(pid), do: true
  defp post_triggerable_event?(%Events.CardCycled{player_id: pid}) when not is_nil(pid), do: true

  defp post_triggerable_event?(%Events.StepChanged{step: step})
       when step in [:upkeep, :draw, :beginning_of_combat, :end_step],
       do: true

  defp post_triggerable_event?(%Events.CastSpell{object_id: oid}) when not is_nil(oid), do: true

  defp post_triggerable_event?(%Events.DrawCard{failed?: false, draw_number: n})
       when is_integer(n),
       do: true

  defp post_triggerable_event?(%Events.BecomesTargeted{target_ref: {:object, oid}})
       when not is_nil(oid),
       do: true

  defp post_triggerable_event?(%Events.TurnedFaceUp{object_id: oid}) when not is_nil(oid),
    do: true

  defp post_triggerable_event?(%Events.BecamePlotted{object_id: oid}) when not is_nil(oid),
    do: true

  defp post_triggerable_event?(%Events.CardForetold{player_id: pid}) when not is_nil(pid),
    do: true

  defp post_triggerable_event?(%Events.Investigate{player_id: pid}) when not is_nil(pid),
    do: true

  defp post_triggerable_event?(%Events.RemoveCounter{object_id: oid, kind: "time", amount: amt})
       when not is_nil(oid) and is_integer(amt) and amt > 0,
       do: true

  defp post_triggerable_event?(_), do: false

  defp look_back_matcher?(:dies), do: true
  defp look_back_matcher?(:sacrificed), do: true
  defp look_back_matcher?(:sacrificed_batch), do: true
  defp look_back_matcher?(:leaves_battlefield), do: true
  defp look_back_matcher?(_), do: false

  defp matcher_in_pass?({:any_of, matchers}, look_back?) when is_list(matchers) do
    Enum.any?(matchers, &(look_back_matcher?(&1) == look_back?))
  end

  defp matcher_in_pass?(matcher, look_back?), do: look_back_matcher?(matcher) == look_back?

  defp expand_matchers_for_pass({:any_of, matchers}, look_back?) when is_list(matchers) do
    Enum.filter(matchers, &(look_back_matcher?(&1) == look_back?))
  end

  defp expand_matchers_for_pass(matcher, look_back?) do
    if look_back_matcher?(matcher) == look_back?, do: [matcher], else: []
  end

  defp scan_objects(before_state, after_state, event, look_back?, chars_map) do
    scan_state = if look_back?, do: before_state, else: after_state

    object_ids = candidate_trigger_oids(scan_state)

    Enum.reduce(object_ids, {after_state, []}, fn oid, acc ->
      scan_single_object(scan_state, chars_map, oid, event, look_back?, acc)
    end)
  end

  defp candidate_trigger_oids(%GameState{} = scan_state) do
    summary = ObjectCache.sync(scan_state.objects)

    if summary.off_board_filter_count > 0 or
         Enum.any?(scan_state.continuous_effects, &ce_may_grant_library_trigger?/1) do
      scan_state.objects |> Map.keys() |> Enum.sort()
    else
      collect_non_library_trigger_oids(scan_state, summary)
    end
  end

  defp collect_non_library_trigger_oids(
         %GameState{zones: zones, objects: objects} = state,
         summary
       ) do
    # Scan every zone except `{:library, _}` so any future zone added to `Preme.Zones`
    # (e.g. `:sideboard`, `:attraction_deck`, `:ante`) is automatically scanned.
    non_lib =
      Enum.reduce(zones, [], fn
        {{:library, _}, _oids}, acc -> acc
        {_zone_key, oids}, acc when is_list(oids) -> oids ++ acc
        _, acc -> acc
      end)

    extras = extra_trigger_oids(state.continuous_effects, summary)
    oids = if extras == [], do: non_lib, else: Enum.uniq(non_lib ++ extras)

    oids
    |> Enum.filter(&Map.has_key?(objects, &1))
    |> Enum.sort()
  end

  defp extra_trigger_oids(ces, summary) do
    ce_oids =
      Enum.flat_map(ces, fn
        %ContinuousEffect{affected_object_ids: %MapSet{} = oids} -> MapSet.to_list(oids)
        _ -> []
      end)

    if map_size(summary.library_trigger_oids) == 0 and
         map_size(summary.off_board_active_oids) == 0 and ce_oids == [] do
      []
    else
      Map.keys(summary.library_trigger_oids) ++
        Map.keys(summary.off_board_active_oids) ++ ce_oids
    end
  end

  defp ce_may_grant_library_trigger?(%ContinuousEffect{
         affected_object_ids: oids,
         modifications: mods
       })
       when is_list(mods) do
    is_nil(oids) and
      Enum.any?(mods, fn
        {layer, _} when layer in [:layer1, :layer4, :layer6] -> true
        _ -> false
      end)
  end

  defp ce_may_grant_library_trigger?(_), do: false

  defp triggered_abilities_for_pass(%{abilities: []}, _zone_kind, _look_back?), do: []

  defp triggered_abilities_for_pass(chars, zone_kind, look_back?) do
    Enum.filter(chars.abilities, fn
      %{kind: :triggered, event: ev_m} = ab ->
        matcher_in_pass?(ev_m, look_back?) and
          Characteristics.functions_in_zone?(ab, zone_kind, subtypes: chars.subtypes)

      _ ->
        false
    end)
  end

  defp scan_single_object(scan_state, chars_map, oid, event, look_back?, acc) do
    chars = Map.fetch!(chars_map, oid)

    if chars.abilities == [] do
      acc
    else
      scan_nonempty_object(scan_state, chars_map, oid, chars, event, look_back?, acc)
    end
  end

  defp scan_nonempty_object(
         scan_state,
         chars_map,
         oid,
         chars,
         event,
         look_back?,
         {acc_state, _acc_events} = acc
       ) do
    obj = Map.fetch!(scan_state.objects, oid)
    ctrl = chars.controller_id || obj.owner_id

    # CR 603.3a / PIE finding #15: Lost players do not queue triggers.
    if player_lost?(acc_state, ctrl) do
      acc
    else
      zone_kind = Zones.zone_kind(obj.zone)
      source = %{oid: oid, obj: obj, chars: chars, ctrl: ctrl}
      trigs = triggered_abilities_for_pass(chars, zone_kind, look_back?)
      queue_object_triggers(trigs, scan_state, chars_map, source, event, look_back?, acc)
    end
  end

  defp queue_object_triggers([], _scan_state, _chars_map, _source, _event, _look_back?, acc),
    do: acc

  defp queue_object_triggers(trigs, scan_state, chars_map, source, event, look_back?, acc) do
    Enum.reduce(trigs, acc, fn ab, inner_acc ->
      queue_ability_matches(scan_state, chars_map, source, ab, event, look_back?, inner_acc)
    end)
  end

  defp queue_ability_matches(scan_state, chars_map, source, ab, event, look_back?, acc) do
    subjects =
      matching_subjects(ab, event, look_back?, source.oid, source.ctrl, scan_state, chars_map)

    if subjects == [] do
      acc
    else
      {s_cur, _evs_cur} = acc
      source_lki = resolve_trigger_source_lki(s_cur, scan_state, source, look_back?)
      prior_modes = resolve_prior_chosen_modes(ab, source.obj)

      Enum.reduce(subjects, acc, fn {subj_ref, sub_event}, {s2, evs2} ->
        maybe_queue_trigger(s2, evs2, ab, %{
          controller_id: source.ctrl,
          source_object_id: source.oid,
          source_entity_id: source.obj.entity_id,
          source_zone: source.obj.zone,
          source_name: source.chars.name,
          source_lki: source_lki,
          x_value: etb_x_value(sub_event, source.oid),
          prior_chosen_modes: prior_modes,
          triggering_event: sub_event,
          triggering_subject: subj_ref
        })
      end)
    end
  end

  defp resolve_trigger_source_lki(state, scan_state, source, look_back?) do
    Map.get(state.lki, source.oid) || build_look_back_lki(scan_state, source, look_back?)
  end

  defp build_look_back_lki(scan_state, source, true) do
    LKI.from_object(source.obj, source.chars,
      attacking?: LKI.attacking_in_state?(scan_state, source.oid),
      blocking?: LKI.blocking_in_state?(scan_state, source.oid)
    )
  end

  defp build_look_back_lki(_scan_state, _source, false), do: nil

  defp resolve_prior_chosen_modes(ab, obj) do
    if Map.get(ab, :unique_modes_per_object?, false) do
      Map.get(obj.chosen_modes || %{}, ab.id, MapSet.new())
    else
      MapSet.new()
    end
  end

  # CR 107.3m / CR 708.8: Propagate X from a resolving permanent spell into its ETB triggers,
  # and from turning a permanent face up for a morph/disguise cost containing X.
  defp etb_x_value(
         %Events.MoveZone{to: :battlefield, new_object_id: oid, x_value: xv},
         oid
       )
       when is_integer(xv),
       do: xv

  defp etb_x_value(%Events.TurnedFaceUp{object_id: oid, x_value: xv}, oid)
       when is_integer(xv),
       do: xv

  defp etb_x_value(_sub_event, _oid), do: nil

  # A token or a new entry after a zone change has no payment record.
  defp matching_subjects(
         %{entry_copy_cost: _, id: id},
         %Events.MoveZone{to: :battlefield, new_object_id: oid} = event,
         false,
         oid,
         _ctrl,
         _state,
         _chars_map
       ) do
    payments = Events.MoveZone.meta(event, :entry_copy_payments, %{})
    if Map.get(payments, id, 0) > 0, do: [{{:object, oid}, event}], else: []
  end

  defp matching_subjects(%{entry_copy_cost: _}, _, _, _, _, _, _), do: []

  # CR 702.78b / 702.153b. A different instance on the same spell
  # might have been paid, so test the trigger ID as well as the source.
  defp matching_subjects(
         %{copy_cost: _, id: id},
         %Events.CastSpell{object_id: oid} = event,
         false,
         oid,
         _ctrl,
         state,
         _chars_map
       ) do
    paid = Map.get(state.objects[oid].stack_data, :paid_copy_triggers, [])
    if id in paid, do: [{{:object, oid}, event}], else: []
  end

  # CR 702.154d. The cost belongs to one keyword instance. Its helper
  # supplies the power even if another instance on this attacker was paid.
  defp matching_subjects(
         %{event: :enlist, id: id},
         %Events.DeclareAttackers{enlisted: paid} = event,
         false,
         source_oid,
         _ctrl,
         _scan_state,
         _chars_map
       ) do
    case Map.fetch(paid, {source_oid, id}) do
      {:ok, helper} -> [{{:object, helper}, event}]
      :error -> []
    end
  end

  defp matching_subjects(
         %{event: matcher} = ab,
         event,
         look_back?,
         source_oid,
         ctrl,
         scan_state,
         chars_map
       ) do
    ctx = %{
      ab: ab,
      filter: Map.get(ab, :filter, :self),
      source_oid: source_oid,
      ctrl: ctrl,
      scan_state: scan_state,
      chars_map: chars_map
    }

    matcher
    |> expand_matchers_for_pass(look_back?)
    |> Enum.flat_map(&extract_subjects(&1, event, scan_state))
    |> Enum.flat_map(&match_extracted_subject(&1, ctx))
    |> dedup_counters_put_matches()
  end

  defp match_extracted_subject(
         {subject_ref,
          %Events.BecomesTargeted{stack_object_id: stack_oid, controller_id: src_ctrl} = sub_ev},
         %{ab: ab, ctrl: ctrl} = ctx
       ) do
    if source_controller_matches?(Map.get(ab, :source_controller), src_ctrl, ctrl) and
         subject_matches_common?(subject_ref, ctx) do
      [{:other_match, {:object, stack_oid}, sub_ev}]
    else
      []
    end
  end

  defp match_extracted_subject(
         {subject_ref, %Events.DiscardCard{new_object_id: new_oid, entity_id: eid} = sub_ev},
         %{ab: ab, source_oid: source_oid, scan_state: scan_state} = ctx
       ) do
    if other_card_ok?(ab, eid, source_oid, scan_state) and
         subject_matches_common?(subject_ref, ctx) do
      trig_subj = if is_integer(new_oid), do: {:object, new_oid}, else: subject_ref
      [{:other_match, trig_subj, sub_ev}]
    else
      []
    end
  end

  defp match_extracted_subject(
         {{:player, pid}, %Events.CardCycled{new_object_id: new_oid, entity_id: eid} = sub_ev},
         %{ab: ab, filter: :self, source_oid: source_oid, ctrl: ctrl, scan_state: scan_state}
       ) do
    same_card? =
      new_oid == source_oid or
        match?(%{entity_id: ^eid}, Map.get(scan_state.objects, source_oid))

    if pid == ctrl and same_card? and
         during_matches?(Map.get(ab, :during), scan_state.active_player_id, ctrl) do
      [{:other_match, {:object, source_oid}, sub_ev}]
    else
      []
    end
  end

  defp match_extracted_subject(
         {subject_ref, %Events.CardCycled{new_object_id: new_oid, entity_id: eid} = sub_ev},
         %{ab: ab, source_oid: source_oid, scan_state: scan_state} = ctx
       ) do
    if other_card_ok?(ab, eid, source_oid, scan_state) and
         first_time_ok?(ab, sub_ev, subject_ref, scan_state) and
         subject_matches_common?(subject_ref, ctx) do
      trig_subj = if is_integer(new_oid), do: {:object, new_oid}, else: subject_ref
      [{:other_match, trig_subj, sub_ev}]
    else
      []
    end
  end

  defp match_extracted_subject(
         {subject_ref, %Events.CastSpell{player_id: caster_pid} = sub_ev},
         %{ab: ab, ctrl: ctrl} = ctx
       ) do
    if caster_matches?(Map.get(ab, :caster), caster_pid, ctrl) and
         subject_matches_common?(subject_ref, ctx) do
      [{:other_match, subject_ref, sub_ev}]
    else
      []
    end
  end

  defp match_extracted_subject(
         {subject_ref,
          %{counters_put_event: true, kind: kind, by_player_id: by_pid, event: orig_ev}},
         %{ab: ab, ctrl: ctrl, chars_map: chars_map} = ctx
       ) do
    eff_by_pid = resolve_counter_placer(by_pid, subject_ref, chars_map)

    if counter_kind_matches?(Map.get(ab, :counter_kind), kind) and
         by_you_matches?(Map.get(ab, :by_you?), eff_by_pid, ctrl) and
         subject_matches_common?(subject_ref, ctx) do
      [{:counters_put_match, subject_ref, orig_ev}]
    else
      []
    end
  end

  defp match_extracted_subject(
         {{:combat_pair, actor_oid, other_oid}, sub_ev},
         %{
           ab: ab,
           ctrl: ctrl,
           source_oid: source_oid,
           scan_state: scan_state,
           chars_map: chars_map
         } =
           ctx
       ) do
    other_filter = Map.get(ab, :other_filter, {:and, [:permanent, {:type, :creature}]})

    other_matches? =
      case {Map.get(scan_state.objects, other_oid), Map.get(chars_map, other_oid)} do
        {%GameObject{} = other_obj, %Characteristics{} = other_chars} ->
          pred_ctx =
            Predicate.context_for_object(other_obj, %{
              controller_id: ctrl,
              source_object_id: source_oid
            })

          Predicate.matches_object?(other_chars, Predicate.normalize(other_filter), pred_ctx)

        _ ->
          false
      end

    if other_matches? and subject_matches_common?({:object, actor_oid}, ctx) do
      [{:other_match, {:object, other_oid}, sub_ev}]
    else
      []
    end
  end

  defp match_extracted_subject(
         {subject_ref, %Events.AddPlayerCounter{kind: kind} = sub_ev},
         %{ab: ab} = ctx
       ) do
    if counter_kind_matches?(Map.get(ab, :counter_kind), kind) and
         subject_matches_common?(subject_ref, ctx) do
      [{:other_match, subject_ref, sub_ev}]
    else
      []
    end
  end

  # CR 701.44b–c: When a permanent explores after leaving the battlefield, evaluate
  # `:explores` predicate filters against its LKI snapshot.
  defp match_extracted_subject(
         {{:object, subj_oid} = subject_ref, %Events.ExploreCompleted{} = sub_ev},
         %{
           ab: ab,
           filter: filter,
           source_oid: source_oid,
           ctrl: ctrl,
           scan_state: scan_state
         } = ctx
       ) do
    matched? =
      if Map.has_key?(scan_state.objects, subj_oid) do
        subject_matches_common?(subject_ref, ctx)
      else
        during_matches?(Map.get(ab, :during), scan_state.active_player_id, ctrl) and
          matches_lki_filter?(filter, subj_oid, source_oid, ctrl, scan_state)
      end

    if matched?, do: [{:other_match, subject_ref, sub_ev}], else: []
  end

  defp match_extracted_subject(
         {{:sacrificed_batch, sac_pid, oids}, %{events: [first_ev | _]}},
         %{ab: ab, ctrl: ctrl} = ctx
       ) do
    if sacrificer_matches?(Map.get(ab, :sacrificer), sac_pid, ctrl) and
         Enum.any?(oids, &subject_matches_common?({:object, &1}, ctx)) do
      [{:other_match, {:player, sac_pid}, first_ev}]
    else
      []
    end
  end

  defp match_extracted_subject(
         {{:object, old_oid} = subject_ref, %Events.MoveZone{reason: :sacrifice} = sub_ev},
         %{
           ab: %{sacrificer: sac_req} = ab,
           ctrl: ctrl,
           chars_map: chars_map,
           scan_state: scan_state
         } =
           ctx
       )
       when not is_nil(sac_req) do
    sac_pid =
      case Map.get(chars_map, old_oid) do
        %{controller_id: c} -> c
        _ -> nil
      end

    if sacrificer_matches?(sac_req, sac_pid, ctrl) and
         first_time_ok?(ab, sub_ev, subject_ref, scan_state) and
         subject_matches_common?(subject_ref, ctx) do
      [{:other_match, subject_ref, sub_ev}]
    else
      []
    end
  end

  defp match_extracted_subject({subject_ref, sub_ev}, %{ab: ab, scan_state: scan_state} = ctx) do
    if first_time_ok?(ab, sub_ev, subject_ref, scan_state) and
         subject_matches_common?(subject_ref, ctx) do
      [{:other_match, subject_ref, sub_ev}]
    else
      []
    end
  end

  defp subject_matches_common?(subject_ref, %{
         ab: ab,
         filter: filter,
         source_oid: source_oid,
         ctrl: ctrl,
         scan_state: scan_state,
         chars_map: chars_map
       }) do
    during_matches?(Map.get(ab, :during), scan_state.active_player_id, ctrl) and
      matches_filter?(filter, subject_ref, source_oid, ctrl, scan_state, chars_map)
  end

  # D16: Resolve ETB counter placer via evaluated characteristics when flagged.
  defp resolve_counter_placer(:from_chars, {:object, target_oid}, chars_map) do
    case Map.get(chars_map, target_oid) do
      %{controller_id: c} -> c
      _ -> nil
    end
  end

  defp resolve_counter_placer(by_pid, _subject_ref, _chars_map), do: by_pid

  # CR 603.2c / CR 122.6a: Simultaneous counter placements on one permanent (from
  # entering with multiple kinds or a batch of AddCounter events) fire `:counters_put`
  # at most once per `{subject_ref, orig_ev}` (including inside `{:any_of, ...}`).
  defp dedup_counters_put_matches(matched) do
    {rev, _seen} =
      Enum.reduce(matched, {[], MapSet.new()}, fn
        {:counters_put_match, subj_ref, orig_ev}, {acc, seen} ->
          key = {subj_ref, orig_ev}

          if MapSet.member?(seen, key) do
            {acc, seen}
          else
            {[{subj_ref, orig_ev} | acc], MapSet.put(seen, key)}
          end

        {:other_match, subj_ref, sub_ev}, {acc, seen} ->
          {[{subj_ref, sub_ev} | acc], seen}
      end)

    Enum.reverse(rev)
  end

  defp counter_kind_matches?(nil, _kind), do: true
  defp counter_kind_matches?(:any, _kind), do: true
  defp counter_kind_matches?(req, kind), do: req == kind

  defp by_you_matches?(true, by_pid, ctrl), do: by_pid == ctrl
  defp by_you_matches?(_, _by_pid, _ctrl), do: true

  defp caster_matches?(nil, _caster_pid, _ctrl), do: true
  defp caster_matches?(:any, _caster_pid, _ctrl), do: true
  defp caster_matches?(:you, caster_pid, ctrl), do: caster_pid == ctrl
  defp caster_matches?(:opponent, caster_pid, ctrl), do: caster_pid != ctrl

  defp sacrificer_matches?(nil, _sac_pid, _ctrl), do: true
  defp sacrificer_matches?(:any, _sac_pid, _ctrl), do: true
  defp sacrificer_matches?(:controller, sac_pid, ctrl), do: sac_pid == ctrl
  defp sacrificer_matches?(:you, sac_pid, ctrl), do: sac_pid == ctrl
  defp sacrificer_matches?(:opponent, sac_pid, ctrl), do: not is_nil(sac_pid) and sac_pid != ctrl

  defp during_matches?(nil, _active_pid, _ctrl), do: true
  defp during_matches?(:your_turn, active_pid, ctrl), do: active_pid == ctrl
  defp during_matches?(:opponents_turn, active_pid, ctrl), do: active_pid != ctrl

  defp first_time_ok?(
         %{first_time_each_turn?: true},
         %Events.DeclareAttackers{},
         {:object, att_oid},
         scan_state
       ) do
    TurnHistory.attack_count(scan_state.turn_history, att_oid) == 1
  end

  defp first_time_ok?(
         %{first_time_each_turn?: true},
         %Events.LifeChange{gain_number: gn},
         {:player, _pid},
         _scan_state
       ) do
    gn == 1
  end

  defp first_time_ok?(
         %{first_time_each_turn?: true},
         %Events.CardCycled{cycle_number: cn},
         {:player, _pid},
         _scan_state
       ) do
    cn == 1
  end

  defp first_time_ok?(
         %{first_time_each_turn?: true},
         %Events.Investigate{investigate_number: n},
         {:player, _pid},
         _scan_state
       ) do
    n == 1
  end

  defp first_time_ok?(_ab, _sub_ev, _subject_ref, _scan_state), do: true

  defp other_card_ok?(%{other_card?: true}, eid, source_oid, scan_state) when not is_nil(eid) do
    case Map.get(scan_state.objects, source_oid) do
      %{entity_id: src_eid} when not is_nil(src_eid) -> eid != src_eid
      _ -> true
    end
  end

  defp other_card_ok?(_ab, _eid, _source_oid, _scan_state), do: true

  defp source_controller_matches?(nil, _src_ctrl, _obs_ctrl), do: true
  defp source_controller_matches?(:opponent, src_ctrl, obs_ctrl), do: src_ctrl != obs_ctrl
  defp source_controller_matches?(:you, src_ctrl, obs_ctrl), do: src_ctrl == obs_ctrl

  # CR 603.6a: Enters the battlefield.
  defp extract_subjects(
         :enters_battlefield,
         %Events.MoveZone{from: from, to: :battlefield, new_object_id: new_oid} = event,
         _scan_state
       )
       when from != :battlefield and not is_nil(new_oid) do
    [{{:object, new_oid}, event}]
  end

  defp extract_subjects(
         :enters_battlefield,
         %Events.CreateToken{object_ids: oids} = event,
         _scan_state
       )
       when oids != [] do
    Enum.map(oids, fn oid ->
      {{:object, oid}, %{event | object_ids: [oid]}}
    end)
  end

  # CR 700.4 / CR 603.6c / CR 603.10a: Dies (battlefield -> graveyard).
  defp extract_subjects(
         :dies,
         %Events.MoveZone{from: :battlefield, to: {:graveyard, _}, object_id: old_oid} = event,
         _scan_state
       )
       when not is_nil(old_oid) do
    [{{:object, old_oid}, event}]
  end

  # CR 603.10a / CR 701.17a / CR 614.6: Sacrificed permanent (regardless of post-replacement zone).
  defp extract_subjects(
         :sacrificed,
         %Events.MoveZone{from: :battlefield, to: to, reason: :sacrifice, object_id: old_oid} =
           event,
         _scan_state
       )
       when to != :battlefield and not is_nil(old_oid) do
    [{{:object, old_oid}, event}]
  end

  # CR 603.2c / CR 603.10a: Simultaneous sacrifices aggregated per sacrificer.
  defp extract_subjects(
         :sacrificed_batch,
         %{sacrificed_batch: true, sacrificer_id: sac_pid, object_ids: oids, events: [_ | _]} =
           batch_ev,
         _scan_state
       ) do
    [{{:sacrificed_batch, sac_pid, oids}, batch_ev}]
  end

  # CR 119.9 / CR 702.15e: Life gained (strictly positive life-gain event).
  defp extract_subjects(
         :life_gained,
         %Events.LifeChange{player_id: pid, delta: d} = event,
         _scan_state
       )
       when is_integer(d) and d > 0 do
    [{{:player, pid}, event}]
  end

  # CR 119.3 / CR 120.3a: Life lost (strictly negative life-change event).
  defp extract_subjects(
         :life_lost,
         %Events.LifeChange{player_id: pid, delta: d} = event,
         _scan_state
       )
       when is_integer(d) and d < 0 do
    [{{:player, pid}, event}]
  end

  # CR 121.1: Any successful card draw.
  defp extract_subjects(
         :draws_card,
         %Events.DrawCard{player_id: pid, failed?: false} = event,
         _scan_state
       )
       when not is_nil(pid) do
    [{{:player, pid}, event}]
  end

  # CR 121.1 / CR 603.2: "Whenever you draw your second card each turn" — the draw that
  # brings the player's count this turn to `n` (counting draws before the ability existed).
  defp extract_subjects(
         {:nth_card_drawn, n},
         %Events.DrawCard{player_id: pid, draw_number: n, failed?: false} = event,
         _scan_state
       ) do
    [{{:player, pid}, event}]
  end

  # CR 508.3a: Declared as an attacker (narrowed per attacker).
  defp extract_subjects(
         :attacks,
         %Events.DeclareAttackers{attackers: attackers} = event,
         _scan_state
       )
       when is_map(attackers) and map_size(attackers) > 0 do
    attackers
    |> Map.keys()
    |> Enum.sort()
    |> Enum.map(fn oid ->
      {{:object, oid}, %{event | attackers: %{oid => Map.fetch!(attackers, oid)}}}
    end)
  end

  # CR 702.83a / CR 506.5: Sole declared attacker ("attacks alone").
  defp extract_subjects(
         :attacks_alone,
         %Events.DeclareAttackers{attackers: attackers} = event,
         _scan_state
       )
       when is_map(attackers) and map_size(attackers) == 1 do
    [{oid, defender}] = Map.to_list(attackers)
    [{{:object, oid}, %{event | attackers: %{oid => defender}}}]
  end

  # CR 509.3a: Declared as a blocker (once per blocker).
  defp extract_subjects(
         :blocks,
         %Events.DeclareBlockers{blockers: blockers} = event,
         _scan_state
       )
       when is_map(blockers) and map_size(blockers) > 0 do
    blockers
    |> Map.keys()
    |> Enum.sort()
    |> Enum.map(fn bid -> {{:object, bid}, event} end)
  end

  # CR 509.3c: Becomes blocked (once per blocked attacker regardless of blocker count).
  defp extract_subjects(
         :becomes_blocked,
         %Events.DeclareBlockers{blockers: blockers} = event,
         _scan_state
       )
       when is_map(blockers) and map_size(blockers) > 0 do
    blockers
    |> Map.values()
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(fn aid -> {{:object, aid}, event} end)
  end

  # CR 509.3b: Blocks a specific creature (once per `{blocker, attacker}` pair).
  defp extract_subjects(
         :blocks_creature,
         %Events.DeclareBlockers{blockers: blockers} = event,
         _scan_state
       )
       when is_map(blockers) and map_size(blockers) > 0 do
    for {bid, aids} <- Enum.sort_by(blockers, &elem(&1, 0)),
        aid <- Enum.sort(List.wrap(aids)) do
      {{:combat_pair, bid, aid}, event}
    end
  end

  # CR 509.3d: Becomes blocked by a specific creature (once per `{attacker, blocker}` pair).
  defp extract_subjects(
         :becomes_blocked_by,
         %Events.DeclareBlockers{blockers: blockers} = event,
         _scan_state
       )
       when is_map(blockers) and map_size(blockers) > 0 do
    for {bid, aids} <- blockers,
        aid <- List.wrap(aids) do
      {aid, bid}
    end
    |> Enum.sort()
    |> Enum.map(fn {aid, bid} -> {{:combat_pair, aid, bid}, event} end)
  end

  defp extract_subjects(:is_dealt_damage, %{damage_received_by: id} = event, _state),
    do: [{{:object, id}, event}]

  # CR 510.3a: Deals combat damage to a creature (once per damaged creature).
  defp extract_subjects(
         :deals_combat_damage_to_creature,
         %Events.DealDamage{combat?: true, amount: amt, source_id: src, target: {:object, tgt}} =
           event,
         _scan_state
       )
       when is_integer(amt) and amt > 0 and is_integer(src) and is_integer(tgt) do
    [{{:combat_pair, src, tgt}, event}]
  end

  # CR 508.3a: "Whenever you attack with N or more creatures" (fires once per combat).
  defp extract_subjects(
         {:attacks_with_count, n},
         %Events.DeclareAttackers{player_id: pid, attackers: attackers} = event,
         _scan_state
       )
       when is_integer(n) and is_map(attackers) and map_size(attackers) >= n do
    [{{:player, pid}, event}]
  end

  # CR 510.2: Deals combat damage to a player (once per player dealt combat damage).
  defp extract_subjects(
         :deals_combat_damage_to_player,
         %Events.DealDamage{combat?: true, amount: amt, source_id: src, target: {:player, _}} =
           event,
         _scan_state
       )
       when is_integer(amt) and amt > 0 and not is_nil(src) do
    [{{:object, src}, event}]
  end

  # CR 120.3 / CR 603.2: "Whenever a source you control deals noncombat damage to an opponent".
  defp extract_subjects(
         :deals_noncombat_damage_to_opponent,
         %Events.DealDamage{
           combat?: false,
           amount: amt,
           source_id: src,
           target: {:player, victim}
         } =
           event,
         _scan_state
       )
       when is_integer(amt) and amt > 0 and not is_nil(src) and not is_nil(victim) do
    [{{:noncombat_damage, src, victim}, event}]
  end

  # CR 602.2b / 605.3b: Only nonmana abilities have an object on the stack.
  defp extract_subjects(
         :activates_nonmana_ability,
         %Events.ActivateAbility{player_id: pid, stack_object_id: oid} = event,
         _scan_state
       )
       when is_integer(oid) do
    [{{:player, pid}, event}]
  end

  defp extract_subjects(:deals_damage, %{combat_damage_batch: true} = event, state),
    do: extract_subjects(:deals_combat_damage, event, state)

  defp extract_subjects(
         :deals_damage,
         %Events.DealDamage{combat?: false, source_id: src, amount: amt} = event,
         _scan_state
       )
       when is_integer(src) and is_integer(amt) and amt > 0 do
    [{{:object, src}, event}]
  end

  # CR 510.2: Deals combat damage (aggregated once per source per combat damage step).
  defp extract_subjects(
         :deals_combat_damage,
         %{combat_damage_batch: true, source_id: src} = event,
         _scan_state
       )
       when is_integer(src) do
    [{{:object, src}, event}]
  end

  # CR 701.21a: Permanent becomes tapped (only when transitioning untapped -> tapped).
  defp extract_subjects(
         :becomes_tapped,
         %Events.TapPermanent{changed?: true, object_id: oid} = event,
         _scan_state
       )
       when not is_nil(oid) do
    [{{:object, oid}, event}]
  end

  # CR 701.21b: Permanent becomes untapped (only when transitioning tapped -> untapped).
  defp extract_subjects(
         :becomes_untapped,
         %Events.UntapPermanent{changed?: true, object_id: oid} = event,
         _scan_state
       )
       when not is_nil(oid) do
    [{{:object, oid}, event}]
  end

  # CR 122.6 / CR 122.6a: One or more counters put on a permanent (directly or on entry).
  defp extract_subjects(
         :counters_put,
         %{counters_put_batch: true, object_id: oid, entries: entries, event: first_ev},
         _scan_state
       )
       when not is_nil(oid) and is_list(entries) do
    Enum.map(entries, fn {kind, amt, by_pid} ->
      {{:object, oid},
       %{
         counters_put_event: true,
         kind: kind,
         amount: amt,
         by_player_id: by_pid,
         event: first_ev
       }}
    end)
  end

  defp extract_subjects(
         :counters_put,
         %Events.AddCounter{object_id: oid, kind: kind, amount: amt, by_player_id: by_pid} =
           event,
         _scan_state
       )
       when is_integer(amt) and amt > 0 and not is_nil(oid) do
    [
      {{:object, oid},
       %{
         counters_put_event: true,
         kind: kind,
         amount: amt,
         by_player_id: by_pid,
         event: event
       }}
    ]
  end

  # CR 603.6c / CR 603.10a: Leaves-the-battlefield triggers fire on any MoveZone off `:battlefield`
  # or when a permanent ceases to exist because its owner leaves the game.
  defp extract_subjects(
         :leaves_battlefield,
         %Events.MoveZone{from: :battlefield, to: to, object_id: oid} = event,
         _scan_state
       )
       when to != :battlefield and not is_nil(oid) do
    [{{:object, oid}, event}]
  end

  defp extract_subjects(
         :leaves_battlefield,
         %Events.CeaseToExist{object_id: oid, lki_snapshot: %{zone: :battlefield}} = event,
         _scan_state
       )
       when not is_nil(oid) do
    [{{:object, oid}, event}]
  end

  defp extract_subjects(
         :counters_put,
         %Events.MoveZone{
           from: from,
           to: :battlefield,
           new_object_id: oid,
           enters_with_counters: counters
         } = event,
         _scan_state
       )
       when from != :battlefield and not is_nil(oid) and is_map(counters) and
              map_size(counters) > 0 do
    counters
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn
      {kind, amt} when is_integer(amt) and amt > 0 ->
        [
          {{:object, oid},
           %{
             counters_put_event: true,
             kind: kind,
             amount: amt,
             by_player_id: :from_chars,
             event: event
           }}
        ]

      _ ->
        []
    end)
  end

  defp extract_subjects(
         :counters_put,
         %Events.CreateToken{object_ids: oids, enters_with_counters: counters} = event,
         _scan_state
       )
       when oids != [] and is_map(counters) and map_size(counters) > 0 do
    Enum.flat_map(oids, fn oid ->
      counters
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn
        {kind, amt} when is_integer(amt) and amt > 0 ->
          [
            {{:object, oid},
             %{
               counters_put_event: true,
               kind: kind,
               amount: amt,
               by_player_id: :from_chars,
               event: %{event | object_ids: [oid]}
             }}
          ]

        _ ->
          []
      end)
    end)
  end

  # CR 701.8a: Player discards a card.
  defp extract_subjects(
         :discards_card,
         %Events.DiscardCard{player_id: pid} = event,
         _scan_state
       )
       when not is_nil(pid) do
    [{{:player, pid}, event}]
  end

  # CR 702.29a/c: Player cycles a card (including typecycling).
  defp extract_subjects(
         :cycled,
         %Events.CardCycled{player_id: pid} = event,
         _scan_state
       )
       when not is_nil(pid) do
    [{{:player, pid}, event}]
  end

  # CR 503.1a / CR 507.1 / CR 513.1a: Beginning of upkeep / combat / end step.
  defp extract_subjects(
         {:step_begins, step},
         %Events.StepChanged{step: step} = event,
         scan_state
       )
       when not is_nil(scan_state.active_player_id) do
    [{{:player, scan_state.active_player_id}, event}]
  end

  # CR 601.2i / CR 702.108a: Spell cast (e.g. Prowess).
  defp extract_subjects(
         :cast_spell,
         %Events.CastSpell{object_id: spell_oid} = event,
         _scan_state
       )
       when not is_nil(spell_oid) do
    [{{:object, spell_oid}, event}]
  end

  # CR 601.2c / CR 702.21a: Permanent becomes targeted (e.g. Ward).
  defp extract_subjects(
         :becomes_targeted,
         %Events.BecomesTargeted{target_ref: {:object, target_oid}} = event,
         _scan_state
       )
       when not is_nil(target_oid) do
    [{{:object, target_oid}, event}]
  end

  # CR 107.14 / CR 122.1: Player gains one or more counters of a kind (e.g. {E}).
  defp extract_subjects(
         :player_counters_added,
         %Events.AddPlayerCounter{player_id: pid, amount: amt} = event,
         _scan_state
       )
       when not is_nil(pid) and is_integer(amt) and amt > 0 do
    [{{:player, pid}, event}]
  end

  # CR 701.44b–c: Permanent completes exploring.
  defp extract_subjects(
         :explores,
         %Events.ExploreCompleted{object_id: oid} = event,
         _scan_state
       )
       when not is_nil(oid) do
    [{{:object, oid}, event}]
  end

  # CR 708.8: Permanent is turned face up.
  defp extract_subjects(
         :turned_face_up,
         %Events.TurnedFaceUp{object_id: oid} = event,
         _scan_state
       )
       when not is_nil(oid) do
    [{{:object, oid}, event}]
  end

  # CR 702.170c: Card becomes plotted in exile.
  defp extract_subjects(
         :became_plotted,
         %Events.BecamePlotted{object_id: oid} = event,
         _scan_state
       )
       when not is_nil(oid) do
    [{{:object, oid}, event}]
  end

  # CR 702.143c: Player foretells a card via the special action.
  defp extract_subjects(
         :foretold,
         %Events.CardForetold{player_id: pid} = event,
         _scan_state
       )
       when not is_nil(pid) do
    [{{:player, pid}, event}]
  end

  # CR 701.16a: Player investigates.
  defp extract_subjects(
         :investigate,
         %Events.Investigate{player_id: pid} = event,
         _scan_state
       )
       when not is_nil(pid) do
    [{{:player, pid}, event}]
  end

  # CR 702.62a: One or more time counters removed from an object.
  defp extract_subjects(
         :time_counter_removed,
         %Events.RemoveCounter{object_id: oid, kind: "time", amount: amt} = event,
         _scan_state
       )
       when not is_nil(oid) and is_integer(amt) and amt > 0 do
    List.duplicate({{:object, oid}, event}, amt)
  end

  # CR 702.62a: Last time counter removed from an object (remaining time counters == 0).
  defp extract_subjects(
         :last_time_counter_removed,
         %Events.RemoveCounter{object_id: oid, kind: "time", amount: amt} = event,
         scan_state
       )
       when not is_nil(oid) and is_integer(amt) and amt > 0 do
    case Map.get(scan_state.objects, oid) do
      %GameObject{counters: counters} ->
        if Map.get(counters, "time", 0) == 0 do
          [{{:object, oid}, event}]
        else
          []
        end

      _ ->
        []
    end
  end

  defp extract_subjects(_matcher, _event, _scan_state), do: []

  defp matches_filter?(:self, {:object, oid}, source_oid, _ctrl, _scan_state, _chars_map),
    do: oid == source_oid

  defp matches_filter?(:controller, {:player, pid}, _source_oid, ctrl, _scan_state, _chars_map),
    do: pid == ctrl

  defp matches_filter?(:you, {:player, pid}, _source_oid, ctrl, _scan_state, _chars_map),
    do: pid == ctrl

  defp matches_filter?(:opponent, {:player, pid}, _source_oid, ctrl, _scan_state, _chars_map),
    do: pid != ctrl

  defp matches_filter?(
         :controller,
         {:noncombat_damage, src_oid, victim_pid},
         _source_oid,
         ctrl,
         scan_state,
         chars_map
       ) do
    src_ctrl =
      case Map.fetch(chars_map, src_oid) do
        {:ok, %{controller_id: c}} when not is_nil(c) ->
          c

        _ ->
          case Map.get(scan_state.lki, src_oid) do
            %{controller_id: c} -> c
            _ -> nil
          end
      end

    src_ctrl == ctrl and victim_pid != ctrl
  end

  defp matches_filter?(:any, _subject, _source_oid, _ctrl, _scan_state, _chars_map), do: true

  defp matches_filter?(
         {:predicate, pred},
         {:object, subj_oid},
         source_oid,
         ctrl,
         scan_state,
         chars_map
       ) do
    with {:ok, subj_obj} <- Map.fetch(scan_state.objects, subj_oid),
         {:ok, subj_chars} <- Map.fetch(chars_map, subj_oid) do
      pred_ctx = build_predicate_context(subj_obj, subj_oid, source_oid, ctrl, scan_state)
      Predicate.matches_object?(subj_chars, pred, pred_ctx)
    else
      _ -> false
    end
  end

  defp matches_filter?(_filter, _subject, _source_oid, _ctrl, _scan_state, _chars_map), do: false

  defp matches_lki_filter?(:self, subj_oid, source_oid, _ctrl, _scan_state),
    do: subj_oid == source_oid

  defp matches_lki_filter?(:any, _subj_oid, _source_oid, _ctrl, _scan_state), do: true

  defp matches_lki_filter?({:predicate, pred}, subj_oid, source_oid, ctrl, scan_state) do
    case Map.get(scan_state.lki, subj_oid) do
      %Preme.LKI{characteristics: %{} = subj_chars} = lki ->
        src_obj = Map.get(scan_state.objects, source_oid)

        pred_ctx =
          Predicate.context_for_object(lki, %{
            controller_id: ctrl,
            source_object_id: source_oid,
            source_entity_id: src_obj && src_obj.entity_id,
            choices: (src_obj && src_obj.choices) || %{}
          })

        Predicate.matches_object?(subj_chars, pred, pred_ctx)

      _ ->
        false
    end
  end

  defp matches_lki_filter?(_filter, _subj_oid, _source_oid, _ctrl, _scan_state), do: false

  defp build_predicate_context(subj_obj, subj_oid, source_oid, ctrl, scan_state) do
    src_obj = Map.get(scan_state.objects, source_oid)
    attacking? = CombatState.attacking?(scan_state.combat, subj_oid)
    blocking? = CombatState.blocking?(scan_state.combat, subj_oid)

    Predicate.context_for_object(subj_obj, %{
      controller_id: ctrl,
      source_object_id: source_oid,
      source_entity_id: src_obj && src_obj.entity_id,
      attached_to_source?: attached_to_object?(src_obj, subj_oid),
      attacking?: attacking?,
      in_combat?: attacking? or blocking?,
      dealt_damage_by_self_this_turn?:
        TurnHistory.dealt_damage_this_turn?(scan_state.turn_history, source_oid, subj_oid),
      choices: (src_obj && src_obj.choices) || %{},
      chosen_targets: stack_chosen_targets(subj_obj.stack_data)
    })
  end

  defp attached_to_object?(%{attached_to: subj_oid}, subj_oid), do: true
  defp attached_to_object?(_src_obj, _subj_oid), do: false

  defp stack_chosen_targets(%{targets: t}) when is_map(t), do: t
  defp stack_chosen_targets(_stack_data), do: nil

  def player_lost?(state, player_id) do
    match?(%Player{lost?: true}, Map.get(state.players, player_id))
  end

  defp over_turn_trigger_limit?(state, ab, source_object_id) do
    case Map.get(ab, :max_triggers_per_turn) do
      max_per_turn when is_integer(max_per_turn) ->
        TurnHistory.ability_trigger_count(state.turn_history, source_object_id, ab.id) >=
          max_per_turn

      _ ->
        false
    end
  end

  defp trigger_conditions_met?(state, ab, cond_ctx) do
    evaluate_condition(state, Map.get(ab, :trigger_condition), cond_ctx) and
      evaluate_condition(state, Map.get(ab, :condition), cond_ctx)
  end

  defp maybe_queue_trigger(state, acc_events, ab, meta) do
    if over_turn_trigger_limit?(state, ab, meta.source_object_id) do
      {state, acc_events}
    else
      triggering_player_id =
        resolve_triggering_player_id(state, meta.triggering_subject, meta.triggering_event)

      meta = Map.put(meta, :triggering_player_id, triggering_player_id)

      cond_ctx = %{
        controller_id: meta.controller_id,
        source_object_id: meta.source_object_id,
        source_lki: meta.source_lki,
        triggering_event: meta.triggering_event,
        triggering_subject: meta.triggering_subject,
        triggering_player_id: triggering_player_id,
        x_value: Map.get(meta, :x_value)
      }

      # CR 603.4 & CR 603.8: Trigger-time condition (e.g. state triggers, "while...") and
      # intervening-if condition must hold at trigger time; only `condition` copies onto
      # PendingTrigger for resolution re-checking.
      if trigger_conditions_met?(state, ab, cond_ctx) do
        queue_trigger(state, acc_events, ab, meta)
      else
        {state, acc_events}
      end
    end
  end

  defp queue_trigger(state, acc_events, ab, meta) do
    {tid, next_state} = GameState.allocate_trigger_id(state)
    line = Map.get(ab, :line, 1)
    max_per_turn = Map.get(ab, :max_triggers_per_turn)

    next_history =
      record_ability_trigger_if_limited(
        next_state.turn_history,
        max_per_turn,
        meta.source_object_id,
        ab.id
      )

    pending = build_pending_trigger(state, tid, ab, meta)

    queued_ev = %Events.TriggerQueued{
      trigger_id: tid,
      controller_id: meta.controller_id,
      source_object_id: meta.source_object_id,
      source_entity_id: meta.source_entity_id,
      source_zone: meta.source_zone,
      source_name: meta.source_name,
      ability_id: ab.id,
      line: line
    }

    {%{
       next_state
       | turn_history: next_history,
         pending_triggers: next_state.pending_triggers ++ [pending]
     }, acc_events ++ [queued_ev]}
  end

  defp record_ability_trigger_if_limited(turn_history, max_per_turn, source_object_id, ab_id)
       when is_integer(max_per_turn) do
    TurnHistory.record_ability_trigger(turn_history, source_object_id, ab_id)
  end

  defp record_ability_trigger_if_limited(turn_history, _max_per_turn, _source_object_id, _ab_id) do
    turn_history
  end

  defp build_pending_trigger(state, tid, ab, meta) do
    triggering_object_id =
      Eval.triggering_object_id(meta.triggering_subject, meta.triggering_event)

    %PendingTrigger{
      id: tid,
      controller_id: meta.controller_id,
      source_object_id: meta.source_object_id,
      source_entity_id: meta.source_entity_id,
      source_zone: meta.source_zone,
      source_name: meta.source_name,
      ability_id: ab.id,
      line: Map.get(ab, :line, 1),
      from_object_id: Map.get(ab, :from_object_id),
      from_entity_id: Map.get(ab, :from_entity_id),
      from_line: Map.get(ab, :from_line),
      text: Map.get(ab, :text),
      event: ab.event,
      filter: Map.get(ab, :filter, :self),
      targets: Map.get(ab, :targets, []),
      effect: Map.get(ab, :effect),
      modes: Map.get(ab, :modes, []),
      mode_count: Map.get(ab, :mode_count),
      allow_repeat_modes?: Map.get(ab, :allow_repeat_modes?, false),
      unique_modes: %{
        per_object?: Map.get(ab, :unique_modes_per_object?, false),
        prior_chosen: Map.get(meta, :prior_chosen_modes, MapSet.new())
      },
      condition: Map.get(ab, :condition),
      triggering_event: meta.triggering_event,
      triggering_subject: meta.triggering_subject,
      triggering_player_id: Map.get(meta, :triggering_player_id),
      event_object: %{
        object_id: triggering_object_id,
        entity_id: resolve_trigger_object_entity_id(state, triggering_object_id),
        refers?: refers_to_event_object?(ab)
      },
      source_lki: meta.source_lki,
      x_value: Map.get(meta, :x_value),
      tracked_object_ids: Map.get(meta, :tracked_object_ids, [])
    }
  end

  # CR 400.7: The event object's physical `entity_id` is captured when the trigger is
  # queued, so it stays available after the object leaves its zone or was already in
  # `state.lki` (as for `:dies` / `:sacrificed` / `:leaves_battlefield`).
  defp resolve_trigger_object_entity_id(_state, oid) when not is_integer(oid), do: nil

  defp resolve_trigger_object_entity_id(state, oid) do
    case Map.get(state.objects, oid) do
      %GameObject{entity_id: eid} when not is_nil(eid) ->
        eid

      _ ->
        case Map.get(state.lki, oid) do
          %LKI{entity_id: eid} when not is_nil(eid) -> eid
          _ -> nil
        end
    end
  end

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
  def refers_to_event_object?(ab_or_trigger) do
    Enum.any?(
      [
        Map.get(ab_or_trigger, :effect),
        Map.get(ab_or_trigger, :condition),
        Map.get(ab_or_trigger, :targets, []),
        Map.get(ab_or_trigger, :modes, [])
      ],
      &ir_references_event_object?/1
    )
  end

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
  def for_entity_id(%{for_entity_id: cached}), do: cached

  def for_entity_id(trigger_or_summary) do
    cond do
      not refers_to_event_object_cached?(trigger_or_summary) ->
        nil

      self_only_event_trigger?(
        Map.get(trigger_or_summary, :event),
        Map.get(trigger_or_summary, :filter)
      ) ->
        nil

      true ->
        cached_event_object_entity_id(trigger_or_summary)
    end
  end

  # The cached answer wins when present (CR 603.3c); a plain map without it is recomputed.
  defp refers_to_event_object_cached?(%PendingTrigger{event_object: %{refers?: cached}}),
    do: cached

  defp refers_to_event_object_cached?(%{refers_to_event_object?: cached})
       when is_boolean(cached),
       do: cached

  defp refers_to_event_object_cached?(trigger_or_summary),
    do: refers_to_event_object?(trigger_or_summary)

  defp cached_event_object_entity_id(%PendingTrigger{event_object: %{entity_id: eid}}), do: eid

  defp cached_event_object_entity_id(trigger_or_summary) do
    case Map.get(trigger_or_summary, :triggering_object_entity_id) do
      eid when is_integer(eid) -> eid
      _ -> nil
    end
  end

  # CR 509.3 / CR 603.2: The two-object events whose `filter: :self` matches the
  # source while the trigger event names the *other* object; every other `:self` event
  # names the source itself, so its `:triggering_object` is a synonym for `:self`.
  @two_object_events [
    :enlist,
    :blocks_creature,
    :becomes_blocked_by,
    :deals_combat_damage_to_creature,
    :becomes_targeted
  ]

  defp self_only_event_trigger?(event, :self), do: not event_names_other_object?(event)
  defp self_only_event_trigger?(_event, _filter), do: false

  defp event_names_other_object?(ev) when is_atom(ev), do: ev in @two_object_events

  defp event_names_other_object?({:any_of, evs}) when is_list(evs),
    do: Enum.any?(evs, &event_names_other_object?/1)

  defp event_names_other_object?(_), do: false

  # Scope boundaries mirror `Preme.IR.Validator.validate_trigger_referents/3`.
  defp ir_references_event_object?(:triggering_object), do: true

  defp ir_references_event_object?(
         {:create_delayed_trigger, %{tracked_source: :triggering_move}}
       ),
       do: true

  defp ir_references_event_object?({:create_delayed_trigger, %{tracked_subject: subj}}),
    do: ir_references_event_object?(subj)

  defp ir_references_event_object?({:create_delayed_trigger, _spec}), do: false

  defp ir_references_event_object?({:layer6, {:grant_ability, _ab}}), do: false
  defp ir_references_event_object?({:custom, _spec, _kws}), do: false
  defp ir_references_event_object?({:rule, _rule}), do: false
  defp ir_references_event_object?({:queue_reflexive_trigger, _body}), do: false

  defp ir_references_event_object?({:copy_of, obj_subj, _exc}),
    do: ir_references_event_object?(obj_subj)

  defp ir_references_event_object?({:create_emblem, subj, _inner_ab}),
    do: ir_references_event_object?(subj)

  defp ir_references_event_object?({:add_mana, _m, mult, _opts}),
    do: ir_references_event_object?(mult)

  defp ir_references_event_object?({:add_mana_choice, _a, mult, _opts}),
    do: ir_references_event_object?(mult)

  defp ir_references_event_object?({:add_mana_tracked, _m, mult, _spec}),
    do: ir_references_event_object?(mult)

  defp ir_references_event_object?({:register_effect, :continuous, spec}) when is_map(spec),
    do: ir_references_event_object?(Map.delete(spec, :filter))

  defp ir_references_event_object?({:register_effect, :replacement, %{affected: subj}}),
    do: ir_references_event_object?(subj)

  # CR 603.12: a reflexive trigger is its own triggered ability; only payer & cost here.
  defp ir_references_event_object?({:may_pay_cost, payer, cost, {:reflexive_trigger, _body}}),
    do: ir_references_event_object?(payer) or ir_references_event_object?(cost)

  defp ir_references_event_object?(%TargetSpec{filter: filter}),
    do: ir_references_event_object?(filter)

  defp ir_references_event_object?(%ModeSpec{targets: targets, effect: effect}),
    do: ir_references_event_object?(targets) or ir_references_event_object?(effect)

  defp ir_references_event_object?(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.any?(&ir_references_event_object?/1)

  defp ir_references_event_object?(term) when is_list(term),
    do: Enum.any?(term, &ir_references_event_object?/1)

  defp ir_references_event_object?(term) when is_map(term) and not is_struct(term),
    do: term |> Map.values() |> Enum.any?(&ir_references_event_object?/1)

  defp ir_references_event_object?(_other), do: false

  # CR 603.3d / CR 608.2b: Derive the triggering player using the shared `IR.Eval` helper.
  defp resolve_triggering_player_id(state, subj, ev) do
    Eval.resolve_triggering_player_id(state, subj, ev)
  end

  # CR 702.35a: When a card is exiled via the madness discard replacement, queue its
  # exile-zone madness trigger for its owner.
  defp collect_madness_triggers(state, executed_events) do
    Enum.reduce(executed_events, {state, []}, fn
      %Events.MoveZone{
        to: :exile,
        reason: :madness_exile,
        object_id: old_hand_oid,
        new_object_id: exiled_oid,
        meta: move_meta
      } = ev,
      {acc_state, acc_evs}
      when is_integer(exiled_oid) ->
        maybe_queue_madness_trigger(
          acc_state,
          acc_evs,
          ev,
          old_hand_oid,
          exiled_oid,
          move_meta
        )

      _, acc ->
        acc
    end)
  end

  defp maybe_queue_madness_trigger(state, acc_evs, ev, old_hand_oid, exiled_oid, move_meta) do
    case Map.get(state.objects, exiled_oid) do
      %GameObject{owner_id: owner_id} = obj ->
        if player_lost?(state, owner_id) do
          {state, acc_evs}
        else
          queue_madness_trigger(state, acc_evs, ev, obj, old_hand_oid, exiled_oid, move_meta)
        end

      _ ->
        {state, acc_evs}
    end
  end

  defp queue_madness_trigger(
         acc_state,
         acc_evs,
         ev,
         %GameObject{owner_id: owner_id, entity_id: eid} = obj,
         old_hand_oid,
         exiled_oid,
         move_meta
       ) do
    {trig_id, s1} = GameState.allocate_trigger_id(acc_state)
    name = obj.base.name
    mc = Map.get(move_meta, :madness_cost)
    src_info = Map.get(move_meta, :madness_source) || %{}
    line = Map.get(src_info, :line) || 1
    from_oid = Map.get(src_info, :from_object_id)
    from_eid = Map.get(src_info, :from_entity_id)
    from_line = Map.get(src_info, :from_line)

    pending = %PendingTrigger{
      id: trig_id,
      controller_id: owner_id,
      source_object_id: exiled_oid,
      source_entity_id: eid,
      source_zone: :exile,
      source_name: name,
      ability_id: {:keyword_trigger, :madness, 0},
      line: line,
      from_object_id: from_oid,
      from_entity_id: from_eid,
      from_line: from_line,
      text:
        "When #{name} is exiled this way, you may cast it by paying its madness cost rather than paying its mana cost. If you don't, put it into your graveyard.",
      event: :discards_card,
      triggering_event: ev,
      triggering_subject: {:object, exiled_oid},
      event_object: %{object_id: exiled_oid, entity_id: eid, refers?: false},
      targets: [],
      effect: {:madness_trigger, exiled_oid, old_hand_oid, mc}
    }

    queued_ev = %Events.TriggerQueued{
      trigger_id: trig_id,
      controller_id: owner_id,
      source_object_id: exiled_oid,
      source_entity_id: eid,
      ability_id: {:keyword_trigger, :madness, 0},
      line: line
    }

    {%{s1 | pending_triggers: s1.pending_triggers ++ [pending]}, acc_evs ++ [queued_ev]}
  end
end
