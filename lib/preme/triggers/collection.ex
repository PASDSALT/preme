defmodule Preme.Triggers.Collection do
  @moduledoc """
  Collects pending triggers from event batches, state checks and deferred targets.
  This stage never executes events or places triggers on the stack.
  """

  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.Events
  alias Preme.GameState
  alias Preme.Layers.ObjectCache
  alias Preme.Triggers.CounterBatch
  alias Preme.Triggers.DamageBatch
  alias Preme.Zones

  alias Preme.Triggers.{
    Damage,
    Definition,
    Departure,
    Subjects,
    Queue,
    Delayed,
    Deferred,
    StateTriggers,
    EventObject,
    Madness
  }

  import Preme.Triggers.Observation, only: [expand_matchers_for_pass: 2]
  import Preme.Triggers.Source
  import Preme.Triggers.Queue, only: [maybe_queue_trigger: 5]

  defdelegate collect_state_triggers(state), to: StateTriggers
  defdelegate collect_becomes_targeted(state, refs, stack_oid, controller_id), to: Deferred
  defdelegate enqueue_deferred(state, triggers), to: Deferred
  defdelegate player_lost?(state, pid), to: Queue
  defdelegate refers_to_event_object?(ab), to: EventObject
  defdelegate for_entity_id(trigger), to: EventObject
  defdelegate evaluate_condition(state, expr, ctx), to: Queue
  defdelegate matching_mana_tags(state, id), to: Delayed

  @doc false
  def __manifest_clauses__ do
    heads =
      Enum.flat_map(Definition.domains(), fn domain ->
        Map.fetch!(domain.__manifest_clauses__(), "extract_subjects/3")
      end)

    Map.put(Preme.Triggers.Observation.__manifest_clauses__(), "extract_subjects/3", heads)
  end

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
    events = CounterBatch.group(executed_events)
    {work, post_cm} = prepare_damage(events, after_state)
    work = prepare_departures(work, before_state, after_state)

    {final_state, rev_events, _post_cm} =
      Enum.reduce(work, {after_state, [], post_cm}, &collect_item(&1, &2, before_state))

    {final_state, delayed_events} = Delayed.collect_delayed(final_state, executed_events)

    {after_madness, madness_events} =
      Madness.collect_madness_triggers(final_state, executed_events)

    {after_state_triggers, st_events} = collect_state_triggers(after_madness)

    {after_state_triggers,
     Enum.reverse(rev_events) ++ delayed_events ++ madness_events ++ st_events}
  end

  # --- Collection Internals ---

  # Query departures on the pre-event board once. The queue still checks
  # controllers on the live board and emits grouped sacrifices last.
  defp prepare_departures(work, before, live) do
    if Enum.any?(work, &Departure.move?/1) do
      chars = Characteristics.all(before)
      batch = Departure.index(work, before, chars)

      visit = fn source, ab, acc ->
        arms = expand_matchers_for_pass(ab.event, true)

        Enum.reduce(Departure.candidates(batch, arms), acc, fn {slot, payload}, found ->
          case subjects_for(before, chars, source, ab, payload) do
            [] -> found
            subjects -> [{slot, {source, ab, subjects}} | found]
          end
        end)
      end

      matches = reduce_observers(before, live, chars, true, [], visit)
      Departure.schedule(batch, work, Enum.reverse(matches))
    else
      work
    end
  end

  # Only matching abilities enter the queue. Keep the original position
  # of each hit relative to unrelated events. Total matches come last.
  defp prepare_damage(events, state) do
    hits = for {%Events.DealDamage{} = hit, i} <- Enum.with_index(events), do: {i, hit}

    if hits == [] do
      {events, nil}
    else
      batch = DamageBatch.new(hits)
      chars = Characteristics.all(state)

      matches =
        reduce_observers(state, state, chars, false, [], fn source, ab, acc ->
          Enum.reduce(DamageBatch.candidates(batch, ab.event), acc, fn query, found ->
            payload = Damage.payload(batch, query)
            subjects = subjects_for(state, chars, source, ab, payload)

            case subjects do
              [] -> found
              _ -> [{query, {source, ab, subjects}} | found]
            end
          end)
        end)

      {by_hit, ordered} = DamageBatch.schedule(batch, Enum.reverse(matches))

      work =
        Enum.with_index(events, fn
          %Events.DealDamage{}, i -> {:matches, Map.get(by_hit, i, [])}
          event, _ -> event
        end)

      {work ++ [{:matches, ordered}], chars}
    end
  end

  defp collect_item({:matches, matches}, {state, rev, post_cm}, before) do
    {next, emitted} =
      Enum.reduce(matches, {state, []}, fn {source, ab, subjects}, {live, _} = acc ->
        observed = if source.pass == :before, do: before, else: live
        queue_subjects(observed, source, ab, subjects, acc)
      end)

    {next, Enum.reverse(emitted, rev), post_cm}
  end

  defp collect_item(event, {state, rev, post_cm} = acc, _) do
    if post_triggerable_event?(event) do
      chars = post_cm || Characteristics.all(state)

      visit = fn source, ab, queued ->
        subjects = subjects_for(state, chars, source, ab, event)
        queue_subjects(state, source, ab, subjects, queued)
      end

      {next, emitted} = reduce_observers(state, state, chars, false, {state, []}, visit)
      {next, Enum.reverse(emitted, rev), chars}
    else
      acc
    end
  end

  defp post_triggerable_event?(%Events.MoveZone{from: from, to: :battlefield, new_object_id: oid})
       when from != :battlefield and not is_nil(oid),
       do: true

  defp post_triggerable_event?(%Events.ActivateAbility{stack_object_id: oid})
       when is_integer(oid),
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

  defp post_triggerable_event?(%Events.TapPermanent{changed?: true, object_id: oid})
       when not is_nil(oid),
       do: true

  defp post_triggerable_event?(%Events.UntapPermanent{changed?: true, object_id: oid})
       when not is_nil(oid),
       do: true

  defp post_triggerable_event?(%CounterBatch{object_id: oid, entries: [_ | _]})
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

  defp post_triggerable_event?({:earlier_time_removal, _}), do: true

  defp post_triggerable_event?(%Events.RemoveCounter{object_id: oid, kind: "time", amount: amt})
       when not is_nil(oid) and is_integer(amt) and amt > 0,
       do: true

  defp post_triggerable_event?(_), do: false

  # Queueing changes trigger counts and pending entries, never the set of
  # observers. Loss is always checked against the live board.
  defp reduce_observers(observed, live, chars_map, look_back?, initial, visit) do
    pass = if look_back?, do: :before, else: :after

    Enum.reduce(candidate_trigger_oids(observed), initial, fn oid, acc ->
      chars = Map.fetch!(chars_map, oid)

      if chars.abilities == [] do
        acc
      else
        obj = Map.fetch!(observed.objects, oid)
        source = observer(pass, oid, obj, chars)

        if player_lost?(live, source.identity.controller_id) do
          acc
        else
          abilities = triggered_abilities_for_pass(chars, Zones.zone_kind(obj.zone), look_back?)
          Enum.reduce(abilities, acc, &visit.(source, &1, &2))
        end
      end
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

  defp subjects_for(scan_state, chars_map, source, ab, event) do
    Subjects.matching_subjects(
      ab,
      event,
      source.pass == :before,
      source.oid,
      source.identity.controller_id,
      scan_state,
      chars_map
    )
  end

  defp queue_subjects(_, _, _, [], acc), do: acc

  defp queue_subjects(scan_state, source, ab, subjects, acc) do
    {s_cur, _evs_cur} = acc
    source_lki = observer_lki(scan_state, source, s_cur.lki[source.oid])
    prior_modes = resolve_prior_chosen_modes(ab, source.obj)

    Enum.reduce(subjects, acc, fn {subj_ref, sub_event}, {s2, evs2} ->
      maybe_queue_trigger(
        s2,
        evs2,
        ab,
        scan_state,
        Map.merge(source.identity, %{
          source_lki: source_lki,
          x_value: etb_x_value(CounterBatch.origin(sub_event), source.oid),
          prior_chosen_modes: prior_modes,
          triggering_event: sub_event,
          triggering_subject: subj_ref
        })
      )
    end)
  end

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
end
