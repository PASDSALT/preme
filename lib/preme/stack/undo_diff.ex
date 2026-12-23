defmodule Preme.Stack.UndoDiff do
  @moduledoc """
  Captures and selectively reverses the non-mana state mutations of a single
  mana activation (CR 734.1).

  Mana-pool transitions are tracked and replayed separately by
  `Preme.Stack.ManaReplay` and `Preme.Stack.ManaRollback`. The diff map
  returned by `between/2` is embedded in pending prompts' activation logs, so
  its keys and value shapes form part of the serialized prompt contract;
  `restore/3` retains backwards-compatible handling for older serialized diff
  shapes (3-tuple `phased_in_objects`, set-encoded `permanent_departures`,
  partial turn-history count maps, and index-only zone positions).

  ## Field-partition ratchets

  `test/preme/architecture_ratchets_test.exs` enforces exhaustive, disjoint
  field partitions so newly added struct fields cannot silently drift out of
  rollback coverage:

    * `Preme.GameState` fields are partitioned into three buckets:
      1. *Tracked by `UndoDiff`*: `players` (life and player counters),
         `zones`, `objects`, `phased_out`, `lki`, `pending_triggers`,
         `in_flight_state_triggers`, `delayed_triggers`,
         `replacement_effects`, `continuous_effects`, `turn_history`,
         `exile_links`, `combat`, and `turn_schedule` (`extra_phases_after`).
      2. *Caller- or rollback-managed*: `frozen_library_tops`,
         `pending_prompt`, `suspended_prompts`, `priority_player_id`,
         `passed_priority`, `rng`, `counters`, and `mandatory_loop_tracker`.
      3. *Immutable or turn-frame fields*: `format_version`, `seed`, `status`,
         `outcome`, `turn_number`, `turn_order`, `active_player_id`, `phase`,
         `step`, and `predefined_tokens`.
    * `Preme.GameObject` fields are partitioned into four buckets:
      1. *Delta / specialized in-place diffing*: `tapped?`, `counters`,
         `counter_timestamps`, `damage_marked`, `damaged_by_deathtouch?`,
         `activations`, `attached_to`, and `linked_exiled_ids`.
      2. *Value-diffed in place* (`@in_place_value_fields`): `controller_id`,
         `observed_controller_id`, `controlled_since_turn_start`,
         `control_acquired_at_upkeep`, `timestamp`, `face_down?`,
         `active_face`, `chosen_modes`, `choices`, `base`, `stack_data`, and
         `bestowed?`.
      3. *Metadata value-diffed in place* (`@meta_fields`, covering every field
         of `Preme.GameObject.Meta`): `move_reason`, `move_batch_id`,
         `turned_face_up_batch_id`, `face_down_kind`, `on_adventure_for`,
         `convoked_by`, `renowned?`, `dashed?`, `foretold_turn`,
         `foretold_cost`, `plotted_turn`, `copy_base`, and `snow_mana_spent`.
      4. *Identity or zone-move-only fields* (captured wholesale inside
         `old_obj` on zone change/phasing): `object_id`, `entity_id`, `kind`,
         `definition_id`, `owner_id`, `zone`, `entered_turn`,
         `previous_object_id`, `kicked?`, and `unearthed?`.

  ## Restoration and merging across retained mana activations

  During partial rollback (`Preme.Stack.ManaRollback`), reversed entries are
  applied newest-first while surviving later activations remain in execution
  order:

    * Additive deltas (life, counters, damage marked, activation counts,
      turn-history counts, linked exile additions, extra phases, and prevention
      shield consumption) commute, so each reversed diff subtracts only its own
      contribution without clobbering retained activations.
    * Overwrite and first-hit fields must be rebased onto the surviving suffix
      before calling `restore/2`: `transfer_damage/2` hands off first-hit
      `damage_dealt_this_turn` pairs and deathtouch flags to the earliest later
      retained hit; `transfer_taps/2` and `transfer_field_changes/2` rebase
      later retained writes onto this diff's pre-activation value so both
      immediate partial restoration and any future outer cancellation stay
      exact.
    * Conditional guards on in-place field writes, counter timestamps, madness
      links, and mutated continuous/trigger records avoid overwriting values
      subsequently updated by a retained activation.
    * CR 800.4a departure checks ensure restoration never resurrects objects,
      phased-in permanents, triggers, or combat targets belonging to a player
      who has since left the game.
    * `Preme.TermIdentity.same?/2` skips unchanged subtrees by pointer identity
      while building diffs.
  """

  alias Preme.CombatState
  alias Preme.GameState
  alias Preme.Player
  alias Preme.TermIdentity
  alias Preme.TurnHistory

  # --- Diff capture ---

  @doc """
  Computes the non-mana state diff from `before_s` to `after_s` (or returns
  `nil` when `before_s` is `nil`).
  """
  def between(nil, _after_s), do: nil

  def between(before_s, after_s) do
    {obj_diffs, removed_oids, added_oids} = diff_all_objects(before_s.objects, after_s.objects)

    {moved_objects, phased_in_objects, created_objects} =
      build_moved_and_created(removed_oids, added_oids, before_s, after_s)

    {life_deltas, player_counter_deltas} = diff_player_fields(before_s.players, after_s.players)

    added_lki =
      if TermIdentity.same?(before_s.lki, after_s.lki),
        do: [],
        else: Map.keys(after_s.lki) -- Map.keys(before_s.lki)

    added_delayed =
      if TermIdentity.same?(before_s.delayed_triggers, after_s.delayed_triggers),
        do: [],
        else: after_s.delayed_triggers -- before_s.delayed_triggers

    added_exile_links =
      if TermIdentity.same?(before_s.exile_links, after_s.exile_links),
        do: [],
        else: after_s.exile_links -- before_s.exile_links

    %{
      player_life_deltas: life_deltas,
      player_counter_deltas: player_counter_deltas,
      object_tapped_changes: obj_diffs.tapped_changes,
      object_counter_deltas: obj_diffs.counter_deltas,
      object_counter_timestamps: obj_diffs.counter_timestamps,
      object_damage_deltas: obj_diffs.damage_deltas,
      deathtouch_changes: obj_diffs.deathtouch_changes,
      object_activation_deltas: obj_diffs.activation_deltas,
      object_attached_changes: obj_diffs.attached_changes,
      moved_objects: moved_objects,
      created_objects: created_objects,
      added_lki: added_lki,
      added_trigger_ids: added_struct_ids(before_s.pending_triggers, after_s.pending_triggers),
      added_delayed_triggers: added_delayed,
      added_ce_ids: added_struct_ids(before_s.continuous_effects, after_s.continuous_effects),
      consumed_effects:
        consumed_effects(before_s.replacement_effects, after_s.replacement_effects),
      added_re_ids: added_struct_ids(before_s.replacement_effects, after_s.replacement_effects),
      added_exile_links: added_exile_links,
      removed_records: removed_records(before_s, after_s),
      state_trigger_changes:
        set_change(before_s.in_flight_state_triggers, after_s.in_flight_state_triggers),
      linked_exile_changes: obj_diffs.linked_exile_changes,
      combat_diff: diff_combat_state(before_s.combat, after_s.combat),
      history_diff: diff_turn_history(before_s.turn_history, after_s.turn_history)
    }
    |> maybe_put_list(:phased_in_objects, phased_in_objects)
    |> maybe_put_list(:object_field_changes, obj_diffs.field_changes)
    |> record_extra_phases(before_s, after_s)
  end

  defp maybe_put_list(diff, _key, []), do: diff
  defp maybe_put_list(diff, key, list), do: Map.put(diff, key, list)

  # Store only additions. Multiple activations can schedule the same combat.
  defp record_extra_phases(diff, before_s, after_s) do
    before = before_s.turn_schedule.extra_phases_after

    added =
      for {anchor, phases} <- after_s.turn_schedule.extra_phases_after,
          extra = phases -- Map.get(before, anchor, []),
          extra != [],
          do: {anchor, extra}

    if added == [], do: diff, else: Map.put(diff, :extra_phases, added)
  end

  defp undo_extra_phases(state, %{extra_phases: added}) do
    update_in(state.turn_schedule.extra_phases_after, fn schedule ->
      Enum.reduce(added, schedule, &remove_phases/2)
    end)
  end

  defp undo_extra_phases(state, _diff), do: state

  defp remove_phases({anchor, phases}, schedule) do
    case Map.get(schedule, anchor, []) -- phases do
      [] -> Map.delete(schedule, anchor)
      remaining -> Map.put(schedule, anchor, remaining)
    end
  end

  # Records with their own lifetime (CR 603.7, 610.3) may disappear even
  # when their source stays put. Keep their order and leave later additions alone.
  defp removed_records(before_s, after_s) do
    for field <- [:pending_triggers, :continuous_effects, :delayed_triggers, :exile_links],
        original = Map.fetch!(before_s, field),
        current = Map.fetch!(after_s, field),
        not TermIdentity.same?(original, current),
        missing = original -- current,
        missing != [] do
      # A continuous effect can migrate to a new object without changing
      # identity. Restore it only if a later activation hasn't changed it again.
      changes = Enum.map(missing, &{&1, changed_record(field, &1, current)})
      {field, original, changes}
    end
  end

  defp changed_record(field, record, current)
       when field in [:continuous_effects, :pending_triggers],
       do: Enum.find(current, &(&1.id == record.id))

  defp changed_record(_, _, _), do: nil

  defp set_change(before_set, after_set) do
    if TermIdentity.same?(before_set, after_set) do
      {MapSet.new(), MapSet.new()}
    else
      {MapSet.difference(after_set, before_set), MapSet.difference(before_set, after_set)}
    end
  end

  defp restore_set(set, nil), do: set

  defp restore_set(set, {added, removed}),
    do: set |> MapSet.difference(added) |> MapSet.union(removed)

  defp diff_combat_state(b_c, a_c) do
    if TermIdentity.same?(b_c, a_c) or b_c == a_c do
      nil
    else
      do_diff_combat_state(b_c, a_c)
    end
  end

  defp do_diff_combat_state(%CombatState{} = b_c, %CombatState{} = a_c) do
    removed_attackers =
      for {aid, target} <- b_c.attackers,
          not Map.has_key?(a_c.attackers, aid) do
        %{
          oid: aid,
          target: target,
          defender: Map.get(b_c.attacker_defenders, aid),
          blocked_by: Map.get(b_c.blocked_by, aid),
          unblocked?: MapSet.member?(b_c.unblocked_attackers, aid),
          blocked?: MapSet.member?(b_c.blocked_attackers, aid),
          first_strike?: MapSet.member?(b_c.had_first_strike_at_start, aid)
        }
      end

    removed_blockers =
      for {bid, aids} <- b_c.blockers,
          not Map.has_key?(a_c.blockers, bid) do
        %{
          oid: bid,
          blocking: aids,
          first_strike?: MapSet.member?(b_c.had_first_strike_at_start, bid)
        }
      end

    cleared_targets =
      for {aid, target} <- b_c.attackers,
          not is_nil(target),
          Map.get(a_c.attackers, aid) == nil and Map.has_key?(a_c.attackers, aid) do
        {aid, target}
      end

    %{
      removed_attackers: removed_attackers,
      removed_blockers: removed_blockers,
      cleared_targets: cleared_targets
    }
  end

  defp do_diff_combat_state(_b_c, _a_c), do: nil

  defp added_struct_ids(before_list, after_list) do
    if TermIdentity.same?(before_list, after_list) do
      MapSet.new()
    else
      before_ids = MapSet.new(before_list, & &1.id)

      for item <- after_list,
          not MapSet.member?(before_ids, item.id),
          into: MapSet.new(),
          do: item.id
    end
  end

  # CR 615.7 / 734.1: another retained activation may consume the same shield.
  # Record only this activation's share, including the last point that removed it.
  defp consumed_effects(before_effects, after_effects) do
    if TermIdentity.same?(before_effects, after_effects) or before_effects == after_effects do
      []
    else
      compute_consumed_effects(before_effects, after_effects)
    end
  end

  defp compute_consumed_effects(before_effects, after_effects) do
    live = Map.new(after_effects, &{&1.id, &1})

    for {effect, index} <- Enum.with_index(before_effects),
        current <- [Map.get(live, effect.id)],
        is_nil(current) or current.remaining != effect.remaining do
      {index, effect, if(current, do: effect.remaining - current.remaining, else: :removed)}
    end
  end

  # CR 800.4a does not end prevention effects when their controller leaves.
  defp undo_replacements(effects, diff) do
    existing = Enum.reject(effects, &MapSet.member?(diff.added_re_ids, &1.id))

    diff
    |> Map.get(:consumed_effects, [])
    |> Enum.reduce(existing, &restore_effect/2)
  end

  defp restore_effect({index, effect, :removed}, effects),
    do: List.insert_at(effects, index, effect)

  defp restore_effect({index, effect, refund}, effects) do
    case Enum.find_index(effects, &(&1.id == effect.id)) do
      nil -> List.insert_at(effects, index, with_remaining(effect, refund))
      pos -> List.update_at(effects, pos, &with_remaining(&1, &1.remaining + refund))
    end
  end

  defp with_remaining(%{modification: {:prevent_up_to, _}} = effect, n),
    do: %{effect | remaining: n, modification: {:prevent_up_to, n}}

  defp with_remaining(effect, n), do: %{effect | remaining: n}

  defp diff_player_fields(before_players, after_players) do
    Enum.reduce(before_players, {[], []}, fn {pid, b_p}, {life_acc, cnt_acc} ->
      a_p = Map.fetch!(after_players, pid)
      delta = a_p.life - b_p.life
      next_life = if delta != 0, do: [{pid, delta} | life_acc], else: life_acc

      p_cnts =
        diff_count_maps(b_p.counters || %{}, a_p.counters || %{})
        |> Enum.map(fn {kind, d} -> {pid, kind, d} end)

      {next_life, p_cnts ++ cnt_acc}
    end)
  end

  # Value-diffed in-place `GameObject` fields; kept in sync with the
  # GameObject field-partition ratchet in `architecture_ratchets_test.exs`.
  @in_place_value_fields [
    :controller_id,
    :observed_controller_id,
    :controlled_since_turn_start,
    :control_acquired_at_upkeep,
    :timestamp,
    :face_down?,
    :active_face,
    :chosen_modes,
    :choices,
    :base,
    :stack_data,
    :bestowed?
  ]

  # Value-diffed `GameObject.Meta` fields; kept in sync with the Meta
  # field-partition ratchet in `architecture_ratchets_test.exs`.
  @meta_fields [
    :move_reason,
    :move_batch_id,
    :turned_face_up_batch_id,
    :face_down_kind,
    :on_adventure_for,
    :convoked_by,
    :renowned?,
    :dashed?,
    :foretold_turn,
    :foretold_cost,
    :plotted_turn,
    :copy_base,
    :snow_mana_spent
  ]

  defp diff_all_objects(before_objs, after_objs) do
    empty = %{
      tapped_changes: [],
      counter_deltas: [],
      counter_timestamps: [],
      damage_deltas: [],
      activation_deltas: [],
      attached_changes: [],
      deathtouch_changes: [],
      linked_exile_changes: [],
      field_changes: []
    }

    if TermIdentity.same?(before_objs, after_objs) do
      {empty, [], []}
    else
      do_diff_all_objects(before_objs, after_objs, empty)
    end
  end

  defp do_diff_all_objects(before_objs, after_objs, empty) do
    {diffs, rev_removed} =
      diff_objects_loop(:maps.iterator(before_objs), after_objs, empty, [])

    removed_oids = Enum.reverse(rev_removed)
    added_oids = find_added_oids(before_objs, after_objs, removed_oids)
    {diffs, removed_oids, added_oids}
  end

  defp find_added_oids(before_objs, after_objs, [])
       when map_size(before_objs) == map_size(after_objs),
       do: []

  defp find_added_oids(before_objs, after_objs, _removed_oids) do
    for oid <- Map.keys(after_objs), not Map.has_key?(before_objs, oid), do: oid
  end

  defp diff_objects_loop(iter, after_objs, acc, removed) do
    case :maps.next(iter) do
      {oid, b_obj, next_iter} ->
        {next_acc, next_removed} =
          diff_one_object(oid, b_obj, Map.fetch(after_objs, oid), acc, removed)

        diff_objects_loop(next_iter, after_objs, next_acc, next_removed)

      :none ->
        {acc, removed}
    end
  end

  defp diff_one_object(oid, _b_obj, :error, acc, removed), do: {acc, [oid | removed]}

  defp diff_one_object(oid, b_obj, {:ok, a_obj}, acc, removed) do
    if TermIdentity.same?(b_obj, a_obj) do
      {acc, removed}
    else
      {accumulate_in_place_object_diff(oid, b_obj, a_obj, acc), removed}
    end
  end

  defp accumulate_in_place_object_diff(oid, b_obj, a_obj, acc) do
    counters = diff_object_count_field(oid, b_obj.counters, a_obj.counters)
    acts = diff_object_count_field(oid, b_obj.activations, a_obj.activations)

    %{
      acc
      | tapped_changes: maybe_prepend_tapped(acc.tapped_changes, oid, b_obj, a_obj),
        counter_deltas: counters ++ acc.counter_deltas,
        counter_timestamps: maybe_prepend_timestamps(acc.counter_timestamps, oid, b_obj, a_obj),
        damage_deltas: maybe_prepend_damage(acc.damage_deltas, oid, b_obj, a_obj),
        activation_deltas: acts ++ acc.activation_deltas,
        attached_changes: maybe_prepend_attached(acc.attached_changes, oid, b_obj, a_obj),
        deathtouch_changes: maybe_prepend_deathtouch(acc.deathtouch_changes, oid, b_obj, a_obj),
        linked_exile_changes:
          maybe_prepend_linked_exile(acc.linked_exile_changes, oid, b_obj, a_obj),
        field_changes: diff_in_place_value_fields(acc.field_changes, oid, b_obj, a_obj)
    }
  end

  defp diff_in_place_value_fields(acc, oid, b_obj, a_obj) do
    acc =
      Enum.reduce(@in_place_value_fields, acc, fn field, list ->
        b_val = Map.fetch!(b_obj, field)
        a_val = Map.fetch!(a_obj, field)

        if TermIdentity.same?(b_val, a_val) or b_val == a_val,
          do: list,
          else: [{oid, field, b_val, a_val} | list]
      end)

    if TermIdentity.same?(b_obj.meta, a_obj.meta) or b_obj.meta == a_obj.meta do
      acc
    else
      Enum.reduce(@meta_fields, acc, fn field, list ->
        b_val = Map.get(b_obj.meta, field)
        a_val = Map.get(a_obj.meta, field)

        if TermIdentity.same?(b_val, a_val) or b_val == a_val,
          do: list,
          else: [{oid, {:meta, field}, b_val, a_val} | list]
      end)
    end
  end

  defp diff_object_count_field(oid, before_map, after_map) do
    diff_count_maps(before_map || %{}, after_map || %{})
    |> Enum.map(fn {kind, d} -> {oid, kind, d} end)
  end

  defp maybe_prepend_tapped(acc, oid, %{tapped?: b}, %{tapped?: a}) when b != a,
    do: [{oid, b, a} | acc]

  defp maybe_prepend_tapped(acc, _oid, _b, _a), do: acc

  defp maybe_prepend_damage(acc, oid, %{damage_marked: b}, %{damage_marked: a}) when a != b,
    do: [{oid, a - b} | acc]

  defp maybe_prepend_damage(acc, _oid, _b, _a), do: acc

  defp maybe_prepend_attached(acc, oid, %{attached_to: b}, %{attached_to: a}) when b != a,
    do: [{oid, b, a} | acc]

  defp maybe_prepend_attached(acc, _oid, _b, _a), do: acc

  defp maybe_prepend_deathtouch(
         acc,
         oid,
         %{damaged_by_deathtouch?: b},
         %{damaged_by_deathtouch?: a}
       )
       when b != a,
       do: [{oid, b} | acc]

  defp maybe_prepend_deathtouch(acc, _oid, _b, _a), do: acc

  defp maybe_prepend_linked_exile(acc, oid, %{linked_exiled_ids: b}, %{linked_exiled_ids: a}) do
    if TermIdentity.same?(b, a) or b == a, do: acc, else: [{oid, a -- b} | acc]
  end

  defp maybe_prepend_timestamps(acc, oid, b_obj, a_obj) do
    if TermIdentity.same?(b_obj.counter_timestamps, a_obj.counter_timestamps) and
         TermIdentity.same?(b_obj.counters, a_obj.counters) do
      acc
    else
      counter_timestamps(oid, b_obj, a_obj) ++ acc
    end
  end

  # CR 613.7c: another placement timestamps all counters of the kind,
  # even if the net count change is zero. A later retained removal could
  # also take the last counter after this activation removed only some.
  defp counter_timestamps(oid, before_obj, after_obj) do
    for {kind, stamp} <- before_obj.counter_timestamps,
        next = after_obj.counter_timestamps[kind] || :removed,
        stamp != next or before_obj.counters[kind] != after_obj.counters[kind],
        do: {oid, kind, stamp, next}
  end

  defp build_moved_and_created([], [], before_s, after_s) do
    {[], build_phased_in_records(before_s, after_s, %{}), []}
  end

  defp build_moved_and_created(removed_oids, added_oids, before_s, after_s) do
    by_prev =
      for new_oid <- added_oids,
          prev = Map.fetch!(after_s.objects, new_oid).previous_object_id,
          is_integer(prev),
          into: %{},
          do: {prev, new_oid}

    moved_objects =
      Enum.map(removed_oids, &build_moved_object_record(&1, before_s, after_s, by_prev))

    phased_in_objects = build_phased_in_records(before_s, after_s, by_prev)

    paired_new =
      MapSet.new(moved_objects, & &1.new_oid)
      |> MapSet.union(
        MapSet.new(phased_in_objects, fn
          {oid, _entry, nil, _zone} -> oid
          {_oid, _entry, new_oid, _zone} -> new_oid
        end)
      )

    created_objects =
      for new_oid <- added_oids,
          not MapSet.member?(paired_new, new_oid),
          do: {new_oid, Map.fetch!(after_s.objects, new_oid).zone}

    {moved_objects, phased_in_objects, created_objects}
  end

  defp build_phased_in_records(before_s, after_s, by_prev) do
    if TermIdentity.same?(before_s.phased_out, after_s.phased_out) do
      []
    else
      for {oid, entry} <- before_s.phased_out,
          not Map.has_key?(after_s.phased_out, oid) do
        case Map.fetch(after_s.objects, oid) do
          {:ok, live_obj} ->
            {oid, entry, nil, live_obj.zone}

          :error ->
            case Map.get(by_prev, oid) do
              new_oid when is_integer(new_oid) ->
                {oid, entry, new_oid, Map.fetch!(after_s.objects, new_oid).zone}

              nil ->
                {oid, entry, nil, :battlefield}
            end
        end
      end
    end
  end

  defp build_moved_object_record(old_oid, before_s, after_s, by_prev) do
    old_obj = Map.fetch!(before_s.objects, old_oid)
    new_oid = Map.get(by_prev, old_oid)
    new_zone = if new_oid, do: Map.fetch!(after_s.objects, new_oid).zone, else: nil

    old_zone_index =
      before_s.zones
      |> Map.get(old_obj.zone, [])
      |> Enum.find_index(&(&1 == old_oid))

    {had_lki?, prev_lki} =
      case Map.fetch(before_s.lki, old_oid) do
        {:ok, v} -> {true, v}
        :error -> {false, nil}
      end

    %{
      old_oid: old_oid,
      new_oid: new_oid,
      old_obj: old_obj,
      old_zone: old_obj.zone,
      original_order: before_s.zones[old_obj.zone],
      old_zone_index: old_zone_index,
      new_zone: new_zone,
      had_lki?: had_lki?,
      prev_lki: prev_lki
    }
  end

  # CR 734.1: earlier actions and later retained activations can contribute
  # to the same count. Capture and undo only this activation's contribution.
  # madness_graveyard_links maps object IDs to IDs, not counts.
  @history_count_fields [
    :permanent_departures,
    :ability_activations,
    :ability_resolutions,
    :ability_triggers,
    :damage_dealt_to_players,
    :attack_counts,
    :cards_drawn,
    :cards_discarded,
    :cards_cycled,
    :investigate_counts,
    :life_gained,
    :life_lost,
    :life_gain_events,
    :permission_uses
  ]

  @history_sets [
    :loyalty_activated_objects,
    :players_attacked,
    :combat_damage_to_players
  ]

  defp diff_turn_history(b_th, a_th) do
    b_th = TurnHistory.upgrade_departures(b_th)
    a_th = TurnHistory.upgrade_departures(a_th)

    diff = %{
      sets:
        for(
          field <- @history_sets,
          do: {field, set_change(Map.fetch!(b_th, field), Map.fetch!(a_th, field))}
        ),
      cast_entries: a_th.spells_cast -- b_th.spells_cast,
      madness_links:
        for(
          {key, value} <- a_th.madness_graveyard_links,
          prior = Map.get(b_th.madness_graveyard_links, key, :absent),
          prior != value,
          do: {key, prior, value}
        ),
      creatures_died: a_th.creatures_died - b_th.creatures_died,
      put_in_graveyard:
        MapSet.difference(a_th.put_in_graveyard_this_turn, b_th.put_in_graveyard_this_turn),
      damage_dealt: MapSet.difference(a_th.damage_dealt_this_turn, b_th.damage_dealt_this_turn)
    }

    Enum.reduce(@history_count_fields, diff, fn field, acc ->
      deltas = diff_count_maps(Map.fetch!(b_th, field), Map.fetch!(a_th, field))
      Map.put(acc, field, deltas)
    end)
  end

  defp diff_count_maps(before_map, after_map) do
    if TermIdentity.same?(before_map, after_map) or before_map == after_map do
      []
    else
      compute_count_map_deltas(before_map, after_map)
    end
  end

  defp compute_count_map_deltas(before_map, after_map) do
    keys = MapSet.union(MapSet.new(Map.keys(before_map)), MapSet.new(Map.keys(after_map)))

    Enum.reduce(keys, [], fn k, acc ->
      delta = Map.get(after_map, k, 0) - Map.get(before_map, k, 0)
      if delta != 0, do: [{k, delta} | acc], else: acc
    end)
  end

  # --- Spell rollback and retained-activation rebasing ---

  @doc """
  Reverses a spell announcement's move from `origin_id` (in `before`) to
  `spell_id` on `:stack` using the same zone-position, LKI, and `exile_links`
  restoration rules as a cost move, without emitting zone-change events.
  """
  def restore_spell(state, before, spell_id, origin_id) do
    if match?(%{zone: :stack}, state.objects[spell_id]) and
         Map.has_key?(before.objects, origin_id) do
      move = build_moved_object_record(origin_id, before, state, %{origin_id => spell_id})
      links = for link <- before.exile_links, link.exiled_object_id == origin_id, do: {link, nil}

      state
      |> undo_moved_objects([move])
      |> restore_records([{:exile_links, before.exile_links, links}])
    else
      state
    end
  end

  @doc """
  Rebases tap-state diffs against chronologically ordered later retained
  activations (`newer`), returning `{remaining_diff, updated_newer}`.

  When a later retained activation also toggled an object's tap state, its
  final value takes precedence and its undo baseline is rebased onto `diff`'s
  pre-activation tap state (or dropped if the round-trip cancels out) so a
  subsequent outer cancellation still restores the original state.
  """
  def transfer_taps(%{object_tapped_changes: []} = diff, newer), do: {diff, newer}
  def transfer_taps(diff, []), do: {diff, []}

  def transfer_taps(diff, newer) do
    {entries, remaining} =
      Enum.map_reduce(newer, diff.object_tapped_changes, fn
        %{undo_diff: %{object_tapped_changes: changes}} = entry, pending ->
          {rebased, rest} =
            Enum.flat_map_reduce(changes, pending, fn {id, _, current} = change, acc ->
              case List.keytake(acc, id, 0) do
                nil -> {[change], acc}
                {{_, ^current, _}, rest} -> {[], rest}
                {{_, original, _}, rest} -> {[{id, original, current}], rest}
              end
            end)

          {put_in(entry.undo_diff.object_tapped_changes, rebased), rest}

        entry, pending ->
          {entry, pending}
      end)

    {%{diff | object_tapped_changes: remaining}, entries}
  end

  @doc """
  Rebases `@in_place_value_fields` and `@meta_fields` changes against later
  retained activations (`newer`), returning `{remaining_diff, updated_newer}`.

  Mirrors `transfer_taps/2`: later retained writes to the same `{oid, field}`
  inherit `diff`'s earlier baseline (or cancel out when before and final values
  match) so both partial rollback and any later outer rollback stay exact.
  """
  def transfer_field_changes(diff, []), do: {diff, []}

  def transfer_field_changes(diff, newer) do
    case Map.get(diff, :object_field_changes, []) do
      [] ->
        {diff, newer}

      pending_changes ->
        {entries, remaining} =
          Enum.map_reduce(newer, pending_changes, fn
            %{undo_diff: %{object_field_changes: changes} = ud} = entry, pending
            when is_list(changes) ->
              {rebased, rest} =
                Enum.flat_map_reduce(changes, pending, fn {oid, field, _b, current} = change,
                                                          acc ->
                  case take_field_change(acc, oid, field) do
                    nil -> {[change], acc}
                    {{_, _, ^current, _}, rem} -> {[], rem}
                    {{_, _, original, _}, rem} -> {[{oid, field, original, current}], rem}
                  end
                end)

              {%{entry | undo_diff: Map.put(ud, :object_field_changes, rebased)}, rest}

            entry, pending ->
              {entry, pending}
          end)

        {Map.put(diff, :object_field_changes, remaining), entries}
    end
  end

  defp take_field_change(list, oid, field), do: do_take_field_change(list, oid, field, [])

  defp do_take_field_change([], _oid, _field, _seen), do: nil

  defp do_take_field_change([{oid, field, _, _} = match | rest], oid, field, seen) do
    {match, Enum.reverse(seen, rest)}
  end

  defp do_take_field_change([other | rest], oid, field, seen) do
    do_take_field_change(rest, oid, field, [other | seen])
  end

  @doc """
  Transfers ownership of first-hit `damage_dealt` pairs and `deathtouch_changes`
  flags to the earliest later retained activation in `newer` that also dealt a
  matching hit, returning `{remaining_diff, updated_newer}`.

  Because `TurnHistory.damage_dealt_this_turn` and `damaged_by_deathtouch?`
  only record a diff on the first hit, handing the undo entry forward preserves
  the surviving hit now and still allows a subsequent outer cancellation to
  reverse it later.
  """
  def transfer_damage(diff, []), do: {diff, []}

  def transfer_damage(diff, newer) do
    pairs = diff.history_diff.damage_dealt
    flags = Map.get(diff, :deathtouch_changes, [])

    if MapSet.size(pairs) == 0 and flags == [] do
      {diff, newer}
    else
      {entries, {remaining, changes}} = Enum.map_reduce(newer, {pairs, flags}, &inherit_damage/2)
      diff = put_in(diff.history_diff.damage_dealt, remaining)
      {Map.put(diff, :deathtouch_changes, changes), entries}
    end
  end

  defp inherit_damage(entry, {pairs, flags}) do
    shared = MapSet.intersection(pairs, Map.get(entry, :damage_pairs, MapSet.new()))
    hits = Map.get(entry, :deathtouch_hits, [])
    {taken, rest} = Enum.split_with(flags, fn {id, previous} -> not previous and id in hits end)

    entry =
      if entry.undo_diff && (MapSet.size(shared) > 0 or taken != []) do
        entry
        |> update_in([:undo_diff, :history_diff, :damage_dealt], &MapSet.union(&1, shared))
        |> update_in([:undo_diff, :deathtouch_changes], &(taken ++ (&1 || [])))
      else
        entry
      end

    {entry, {MapSet.difference(pairs, shared), rest}}
  end

  # --- State restoration ---

  @doc """
  Applies `diff` (or `nil` as a no-op) to `state`, reversing the activation's
  non-mana mutations in dependency order (extra phases, created objects,
  phased-in objects, moved objects, combat state, in-place object mutations,
  player fields, and collections/turn history).
  """
  def restore(state, diff), do: restore(state, diff, MapSet.new())

  @doc """
  Applies `diff` to `state` while preserving `damaged_by_deathtouch?` on any
  object ID listed in `retained_hits`.
  """
  def restore(state, nil, _hits), do: state

  def restore(state, diff, retained_hits) do
    state
    |> undo_extra_phases(diff)
    |> undo_created_objects(diff.created_objects)
    |> undo_phased_in_objects(Map.get(diff, :phased_in_objects, []))
    |> undo_moved_objects(diff.moved_objects)
    |> undo_combat_state(Map.get(diff, :combat_diff))
    |> undo_in_place_objects(diff, retained_hits)
    |> undo_player_fields(diff)
    |> undo_collections_and_history(diff)
  end

  defp undo_combat_state(state, nil), do: state
  defp undo_combat_state(%GameState{combat: nil} = state, _diff), do: state

  defp undo_combat_state(%GameState{combat: %CombatState{} = combat} = state, diff) do
    combat =
      combat
      |> restore_removed_attackers(state, diff.removed_attackers)
      |> restore_removed_blockers(state.objects, diff.removed_blockers)
      |> restore_cleared_attack_targets(state, diff.cleared_targets)

    %{state | combat: combat}
  end

  defp restore_removed_attackers(combat, state, removed) do
    Enum.reduce(removed, combat, fn entry, acc ->
      if Map.has_key?(state.objects, entry.oid) do
        restore_single_attacker(acc, state, entry)
      else
        acc
      end
    end)
  end

  defp restore_single_attacker(combat, state, entry) do
    live_blockers = Enum.filter(entry.blocked_by || [], &Map.has_key?(combat.blockers, &1))
    target = if attackable?(entry.target, state), do: entry.target
    blockers = insert_id_into_entries(combat.blockers, live_blockers, entry.oid)

    blocked_by =
      maybe_put_map(
        combat.blocked_by,
        live_blockers != [] or not is_nil(entry.blocked_by),
        entry.oid,
        live_blockers
      )

    %{
      combat
      | attackers: Map.put(combat.attackers, entry.oid, target),
        attacker_defenders:
          maybe_put_map(
            combat.attacker_defenders,
            attackable?({:player, entry.defender}, state),
            entry.oid,
            entry.defender
          ),
        blockers: blockers,
        blocked_by: blocked_by,
        unblocked_attackers:
          maybe_put_set(combat.unblocked_attackers, Map.get(entry, :unblocked?, false), entry.oid),
        blocked_attackers: maybe_put_set(combat.blocked_attackers, entry.blocked?, entry.oid),
        had_first_strike_at_start:
          maybe_put_set(combat.had_first_strike_at_start, entry.first_strike?, entry.oid)
    }
  end

  # CR 506.4, 800.4a: a departure may have taken what was attacked. The creature is then
  # still attacking, but nothing and nobody, as it would be had it never left combat.
  defp attackable?({:object, oid}, state), do: Map.has_key?(state.objects, oid)

  defp attackable?({:player, pid}, state),
    do: Player.live?(state.players, pid)

  defp attackable?(nil, _state), do: false

  defp restore_removed_blockers(combat, objects, removed) do
    Enum.reduce(removed, combat, fn entry, acc ->
      if Map.has_key?(objects, entry.oid) do
        restore_single_blocker(acc, entry)
      else
        acc
      end
    end)
  end

  defp restore_single_blocker(combat, entry) do
    live_aids = Enum.filter(entry.blocking, &Map.has_key?(combat.attackers, &1))

    %{
      combat
      | blockers: Map.put(combat.blockers, entry.oid, live_aids),
        blocked_by: insert_id_into_entries(combat.blocked_by, live_aids, entry.oid),
        had_first_strike_at_start:
          maybe_put_set(combat.had_first_strike_at_start, entry.first_strike?, entry.oid)
    }
  end

  defp insert_id_into_entries(map, keys, oid) do
    Enum.reduce(keys, map, fn k, acc ->
      Map.update(acc, k, [oid], &append_unique_id(&1, oid))
    end)
  end

  defp append_unique_id(ids, oid), do: if(oid in ids, do: ids, else: ids ++ [oid])
  defp maybe_put_map(map, true, k, v), do: Map.put(map, k, v)
  defp maybe_put_map(map, false, _k, _v), do: map
  defp maybe_put_set(set, true, val), do: MapSet.put(set, val)
  defp maybe_put_set(set, false, _val), do: set

  defp restore_cleared_attack_targets(combat, state, cleared) do
    Enum.reduce(cleared, combat, fn {aid, target}, acc ->
      if attackable?(target, state) and match?(%{^aid => nil}, acc.attackers) do
        %{acc | attackers: Map.put(acc.attackers, aid, target)}
      else
        acc
      end
    end)
  end

  defp undo_created_objects(state, []), do: state

  defp undo_created_objects(state, created_objects) do
    Enum.reduce(created_objects, state, fn {oid, zone}, acc ->
      zones = Map.update(acc.zones, zone, [], &List.delete(&1, oid))
      objects = Map.delete(acc.objects, oid)
      %{acc | zones: zones, objects: objects}
    end)
  end

  defp undo_phased_in_objects(state, []), do: state

  defp undo_phased_in_objects(state, phased_in_objects) do
    Enum.reduce(phased_in_objects, state, fn record, acc ->
      {oid, {return_pid, old_obj}, new_oid, after_zone} =
        case record do
          {o, entry, n_oid, zone} -> {o, entry, n_oid, zone}
          {o, entry, zone} -> {o, entry, nil, zone}
        end

      live_oid = new_oid || oid
      live_present? = Map.has_key?(acc.objects, live_oid)

      live_zone =
        case Map.fetch(acc.objects, live_oid) do
          {:ok, live_obj} -> live_obj.zone
          :error -> after_zone
        end

      zones = Map.update(acc.zones, live_zone, [], &List.delete(&1, live_oid))
      objects = Map.delete(acc.objects, live_oid)

      # Only restore into phased_out when the object is still represented on the live
      # board (e.g., do not duplicate a borrowed permanent already exiled on departure).
      phased_out =
        if live_present? and Player.live?(acc.players, old_obj.owner_id) do
          Map.put(acc.phased_out, oid, {adjust_phased_return(acc, return_pid), old_obj})
        else
          acc.phased_out
        end

      %{acc | zones: zones, objects: objects, phased_out: phased_out}
    end)
  end

  defp adjust_phased_return(_state, {:indirect, pid}), do: {:indirect, pid}

  defp adjust_phased_return(state, pid) do
    if Player.live?(state.players, pid), do: pid, else: GameState.next_player(state, pid)
  end

  # CR 800.4a: Shared departure guard used by `ManaRollback.index_restorations/3`
  # and `undo_moved_objects/2` so reversing a zone move never resurrects an
  # object owned by a player who has since left the game.
  @doc false
  def restorable_move?(state, move) do
    not match?(%{lost?: true}, state.players[move.old_obj.owner_id])
  end

  defp undo_moved_objects(state, []), do: state

  defp undo_moved_objects(state, moved_objects) do
    moved_objects
    |> Enum.filter(&restorable_move?(state, &1))
    |> Enum.sort_by(&(&1.old_zone_index || 0))
    |> Enum.reduce(state, &undo_single_moved_object/2)
  end

  defp undo_single_moved_object(
         %{
           old_oid: old_oid,
           new_oid: new_oid,
           old_obj: old_obj,
           old_zone: old_zone,
           old_zone_index: idx,
           new_zone: new_zone,
           had_lki?: had_lki?,
           prev_lki: prev_lki
         } = move,
         state
       ) do
    zones =
      state.zones
      |> maybe_delete_from_zone(new_zone, new_oid)
      |> Map.update!(
        old_zone,
        &restore_position(&1, old_zone, old_oid, Map.get(move, :original_order, idx))
      )

    objects =
      state.objects
      |> maybe_delete_object(new_oid)
      |> Map.put(old_oid, old_obj)

    lki =
      if had_lki?,
        do: Map.put(state.lki, old_oid, prev_lki),
        else: Map.delete(state.lki, old_oid)

    # Phasing removes an object from live lookups without changing its ID.
    # Cancel the scheduled return for the restored object and any attachments.
    %{
      state
      | zones: zones,
        objects: objects,
        lki: lki,
        phased_out: Map.delete(state.phased_out, old_oid)
    }
  end

  defp maybe_delete_from_zone(zones, nil, _oid), do: zones
  defp maybe_delete_from_zone(zones, _zone, nil), do: zones

  defp maybe_delete_from_zone(zones, zone, oid) do
    Map.update(zones, zone, [], &List.delete(&1, oid))
  end

  defp maybe_delete_object(objects, nil), do: objects
  defp maybe_delete_object(objects, oid), do: Map.delete(objects, oid)

  defp undo_in_place_objects(state, diff, retained_hits) do
    objects =
      state.objects
      |> undo_object_tapped_changes(diff.object_tapped_changes)
      |> undo_object_counter_deltas(diff.object_counter_deltas)
      |> restore_counter_timestamps(Map.get(diff, :object_counter_timestamps, []))
      |> undo_object_damage_deltas(diff.object_damage_deltas)
      |> undo_deathtouch(Map.get(diff, :deathtouch_changes, []), retained_hits)
      |> undo_object_activation_deltas(diff.object_activation_deltas)
      |> undo_object_attached_changes(diff.object_attached_changes)
      |> undo_linked_exile(Map.get(diff, :linked_exile_changes, []))
      |> undo_object_field_changes(Map.get(diff, :object_field_changes, []))

    %{state | objects: objects}
  end

  defp undo_object_field_changes(objects, []), do: objects

  defp undo_object_field_changes(objects, changes) do
    Enum.reduce(changes, objects, fn
      {oid, {:meta, field}, before_val, after_val}, acc ->
        update_existing_object(acc, oid, fn obj ->
          if Map.get(obj.meta, field) == after_val,
            do: %{obj | meta: Map.put(obj.meta, field, before_val)},
            else: obj
        end)

      {oid, field, before_val, after_val}, acc ->
        update_existing_object(acc, oid, fn obj ->
          if Map.get(obj, field) == after_val,
            do: Map.put(obj, field, before_val),
            else: obj
        end)
    end)
  end

  defp undo_object_tapped_changes(objects, changes) do
    Enum.reduce(changes, objects, fn {oid, before_tapped?, _after_tapped?}, acc ->
      update_existing_object(acc, oid, &%{&1 | tapped?: before_tapped?})
    end)
  end

  defp undo_object_counter_deltas(objects, deltas) do
    Enum.reduce(deltas, objects, fn {oid, kind, delta}, acc ->
      update_existing_object(acc, oid, &undo_single_object_counter_delta(&1, kind, delta))
    end)
  end

  defp undo_single_object_counter_delta(obj, kind, delta) do
    next_counters = subtract_count_map_key(obj.counters || %{}, kind, delta)

    next_ts =
      if Map.has_key?(next_counters, kind),
        do: obj.counter_timestamps || %{},
        else: Map.delete(obj.counter_timestamps || %{}, kind)

    %{obj | counters: next_counters, counter_timestamps: next_ts}
  end

  defp restore_counter_timestamps(objects, changes) do
    Enum.reduce(changes, objects, fn {oid, kind, stamp, after_stamp}, acc ->
      update_existing_object(acc, oid, &restore_counter_timestamp(&1, kind, stamp, after_stamp))
    end)
  end

  # A newer placement in a retained activation still takes precedence.
  defp restore_counter_timestamp(obj, kind, stamp, after_stamp) do
    if Map.has_key?(obj.counters, kind) and obj.counter_timestamps[kind] in [nil, after_stamp],
      do: put_in(obj.counter_timestamps[kind], stamp),
      else: obj
  end

  defp undo_deathtouch(objects, changes, retained_hits) do
    for {id, previous} <- changes, not MapSet.member?(retained_hits, id), reduce: objects do
      acc -> update_existing_object(acc, id, &%{&1 | damaged_by_deathtouch?: previous})
    end
  end

  defp undo_object_damage_deltas(objects, deltas) do
    Enum.reduce(deltas, objects, fn {oid, delta}, acc ->
      update_existing_object(acc, oid, &%{&1 | damage_marked: max(&1.damage_marked - delta, 0)})
    end)
  end

  defp undo_object_activation_deltas(objects, deltas) do
    Enum.reduce(deltas, objects, fn {oid, ab_id, delta}, acc ->
      update_existing_object(acc, oid, fn obj ->
        %{obj | activations: subtract_count_map_key(obj.activations || %{}, ab_id, delta)}
      end)
    end)
  end

  defp undo_object_attached_changes(objects, changes) do
    Enum.reduce(changes, objects, fn {oid, before_att, _after_att}, acc ->
      update_existing_object(acc, oid, &%{&1 | attached_to: before_att})
    end)
  end

  defp undo_linked_exile(objects, changes) do
    Enum.reduce(changes, objects, fn {oid, added}, acc ->
      update_existing_object(acc, oid, &%{&1 | linked_exiled_ids: &1.linked_exiled_ids -- added})
    end)
  end

  defp update_existing_object(objects, oid, fun) do
    case Map.fetch(objects, oid) do
      {:ok, obj} -> Map.put(objects, oid, fun.(obj))
      :error -> objects
    end
  end

  defp undo_player_fields(state, diff) do
    players =
      state.players
      |> undo_player_life_deltas(diff.player_life_deltas)
      |> undo_player_counter_deltas(diff.player_counter_deltas)

    %{state | players: players}
  end

  defp undo_player_life_deltas(players, deltas) do
    Enum.reduce(deltas, players, fn {pid, delta}, acc ->
      Map.update!(acc, pid, &%{&1 | life: &1.life - delta})
    end)
  end

  defp undo_player_counter_deltas(players, deltas) do
    Enum.reduce(deltas, players, fn {pid, kind, delta}, acc ->
      Map.update!(acc, pid, fn p ->
        %{p | counters: subtract_count_map_key(p.counters || %{}, kind, delta)}
      end)
    end)
  end

  defp undo_collections_and_history(state, diff) do
    %{
      state
      | lki: Map.drop(state.lki, Map.get(diff, :added_lki, [])),
        pending_triggers:
          Enum.reject(state.pending_triggers, &MapSet.member?(diff.added_trigger_ids, &1.id)),
        delayed_triggers: state.delayed_triggers -- diff.added_delayed_triggers,
        continuous_effects:
          Enum.reject(state.continuous_effects, &MapSet.member?(diff.added_ce_ids, &1.id)),
        replacement_effects: undo_replacements(state.replacement_effects, diff),
        exile_links: state.exile_links -- diff.added_exile_links,
        in_flight_state_triggers:
          restore_set(state.in_flight_state_triggers, Map.get(diff, :state_trigger_changes)),
        turn_history: undo_turn_history_diff(state.turn_history, diff.history_diff)
    }
    |> restore_records(Map.get(diff, :removed_records, []))
  end

  defp restore_records(state, changes) do
    Enum.reduce(changes, state, fn {field, original, removed}, acc ->
      records = Enum.filter(removed, fn {record, _} -> restorable?(acc, field, record) end)

      Map.update!(acc, field, fn current ->
        Enum.reduce(records, current, &restore_record(&2, field, &1, original))
      end)
    end)
  end

  defp restore_record(current, field, {item, nil}, original) do
    if item in current, do: current, else: restore_position(current, field, item, original)
  end

  defp restore_record(current, _field, {item, changed}, _original),
    do: Enum.map(current, fn record -> if record == changed, do: item, else: record end)

  defp restorable?(state, :exile_links, link) do
    match?(%{zone: :battlefield}, state.objects[link.source_object_id]) and
      match?(%{zone: :exile}, state.objects[link.exiled_object_id])
  end

  defp restorable?(state, field, record) when field in [:delayed_triggers, :pending_triggers],
    do: not match?(%{lost?: true}, state.players[record.controller_id])

  defp restorable?(_state, _field, _record), do: true

  defp undo_madness_link({key, prior, value}, links) do
    case links do
      %{^key => ^value} when prior == :absent -> Map.delete(links, key)
      %{^key => ^value} -> Map.put(links, key, prior)
      _ -> links
    end
  end

  defp undo_turn_history_diff(th, h_diff) do
    th = TurnHistory.upgrade_departures(th)

    history = %{
      th
      | madness_graveyard_links:
          Enum.reduce(
            Map.get(h_diff, :madness_links, []),
            th.madness_graveyard_links,
            &undo_madness_link/2
          ),
        spells_cast: th.spells_cast -- Map.get(h_diff, :cast_entries, []),
        creatures_died: max(th.creatures_died - h_diff.creatures_died, 0),
        put_in_graveyard_this_turn:
          MapSet.difference(th.put_in_graveyard_this_turn, h_diff.put_in_graveyard),
        damage_dealt_this_turn: MapSet.difference(th.damage_dealt_this_turn, h_diff.damage_dealt)
    }

    history =
      Enum.reduce(Map.get(h_diff, :sets, []), history, fn
        # Pre-count activation records stored the first departure as a set addition.
        {:permanent_departures, {added, _}}, acc ->
          deltas = Enum.map(added, &{&1, 1})
          Map.update!(acc, :permanent_departures, &subtract_count_map(&1, deltas))

        {field, changes}, acc ->
          Map.update!(acc, field, &restore_set(&1, changes))
      end)

    Enum.reduce(@history_count_fields, history, fn field, acc ->
      # Older saved prompts only contain a subset of the count fields.
      case Map.get(h_diff, field, []) do
        [] -> acc
        deltas -> Map.update!(acc, field, &subtract_count_map(&1, deltas))
      end
    end)
  end

  defp subtract_count_map(map, deltas) do
    Enum.reduce(deltas, map, fn {k, delta}, acc ->
      subtract_count_map_key(acc, k, delta)
    end)
  end

  defp subtract_count_map_key(map, key, delta) do
    next_val = Map.get(map, key, 0) - delta
    if next_val <= 0, do: Map.delete(map, key), else: Map.put(map, key, next_val)
  end

  defp restore_position(list, zone, item, original) when is_list(original) do
    # CR 404.2: Later arrivals go above the old graveyard. Elsewhere
    # insert relative to the nearest surviving original neighbor.
    {earlier, later} = Enum.split_while(original, &(&1 != item))
    positions = list |> Enum.with_index() |> Map.new()
    next = Enum.find_value(later, &Map.get(positions, &1))
    previous = Enum.find_value(Enum.reverse(earlier), &Map.get(positions, &1))

    cond do
      next -> List.insert_at(list, next, item)
      previous -> List.insert_at(list, previous + 1, item)
      match?({:graveyard, _}, zone) -> list ++ [item]
      true -> [item | list]
    end
  end

  # Older serialized activations stored only an index.
  defp restore_position(list, {:library, _}, origin_oid, nil), do: [origin_oid | list]

  defp restore_position(list, _origin_zone, origin_oid, idx) when is_integer(idx) do
    List.insert_at(list, min(idx, length(list)), origin_oid)
  end

  defp restore_position(list, _origin_zone, origin_oid, _idx), do: list ++ [origin_oid]
end
