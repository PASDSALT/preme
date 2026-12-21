defmodule Preme.Stack.ManaRollback do
  @moduledoc """
  Records mana activations and determines which ones can be reversed (CR 734.1).
  A partial rollback replays retained mana gains and spending, consuming the same
  classes of mana, tags and effects. The caller handles action cancellation.
  """

  alias Preme.Events
  alias Preme.GameState
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.Stack.PaymentResources
  alias Preme.Stack.UndoDiff

  def tap_gains(nil, _after_taps), do: []

  def tap_gains(before_s, after_taps) do
    before_pools = Map.new(before_s.players, fn {pid, p} -> {pid, p.mana_pool} end)
    {gains, _decreased?} = diff_mana_pools_checked(before_pools, after_taps.players)
    gains
  end

  # Two activations can each set the same flag before the next SBA.
  # Only the first changes its value, but either hit is sufficient (CR 704.5h).
  def deathtouch_hits(events) do
    for %Events.DealDamage{target: {:object, id}, deathtouch?: true} <- events, do: id
  end

  # Record even repeated hits. Only the first one appears in a set diff.
  def record_damage(log, events) do
    for %Events.DealDamage{source_id: src, target: {:object, target}, amount: amount} <- events,
        is_integer(src) and is_integer(target) and is_integer(amount) and amount > 0,
        reduce: log do
      acc ->
        Map.update(
          acc,
          :damage_pairs,
          MapSet.new([{src, target}]),
          &MapSet.put(&1, {src, target})
        )
    end
  end

  # A payment during resolution separates gains before the spend from
  # gains after it. Keep those boundaries across VM pauses (CR 608.2g).
  def record_batch(fin, before_players, state, events) do
    requirements =
      PaymentResources.record(
        Map.get(fin, :resource_requirements, %{}),
        fin.before_self_state,
        state,
        events
      )

    hits = deathtouch_hits(events) ++ Map.get(fin, :deathtouch_hits, [])

    fin =
      Map.merge(fin, %{resource_requirements: requirements, deathtouch_hits: hits})
      |> record_damage(events)

    spends = Enum.filter(events, &match?(%Events.SpendMana{}, &1))

    if spends == [] do
      fin
    else
      {gains, decreased?} = diff_mana_pools_checked(fin.after_cost_pools, before_players)
      pools = Map.new(before_players, fn {pid, player} -> {pid, player.mana_pool} end)
      {:ok, paid} = apply_spends(pools, spends)

      fin
      |> Map.update(:resolution_payments, [{gains, spends}], &[{gains, spends} | &1])
      |> Map.put(:after_cost_pools, paid)
      |> Map.update!(:effect_non_reversible?, &(&1 or decreased?))
    end
  end

  # The interrupted ability can change the board both before and after a
  # nested activation. Split at that boundary, so each diff and each mana
  # change belongs to exactly one activation, in execution order.
  def interrupt(fin, state, prompt_id) do
    group = Map.get(fin, :group, prompt_id)
    part = entry(state, fin.object_id, fin.ability_id, fin, [])
    prefix = Map.merge(part, %{prefix_of: group, after_state: nil})

    fin
    |> Map.put(:group, group)
    |> Map.put(:mana_abilities_activated, [prefix | fin.mana_abilities_activated])
    |> Map.put(:self_cost_non_reversible?, not part.reversible?)
    |> Map.put(:tap_mana_gains, [])
    |> Map.put(:mana_spend, nil)
    |> Map.put(:resolution_payments, [])
    |> Map.put(:resource_requirements, %{})
    |> Map.put(:deathtouch_hits, [])
    |> Map.delete(:cost_markers)
    |> Map.delete(:damage_pairs)
  end

  def resume(fin, state, children, irreversible?) do
    %{
      fin
      | before_self_state: %{state | pending_prompt: nil},
        after_cost_pools: Map.new(state.players, fn {pid, player} -> {pid, player.mana_pool} end),
        mana_abilities_activated: children ++ fin.mana_abilities_activated,
        nested_non_reversible?: fin.nested_non_reversible? or irreversible?
    }
  end

  def before_choice(%{group: group} = fin) do
    own_part? = &(Map.get(&1, :prefix_of) == group)

    parts = Enum.map(fin.mana_abilities_activated, &{&1, own_part?.(&1)})
    {state, children} = undo_entries(fin.before_self_state, parts)
    {state, Enum.map(children, &Map.put(&1, :after_state, nil))}
  end

  def before_choice(fin), do: {fin.before_self_state, fin.mana_abilities_activated}

  def entry(state, object_id, ability_id, fin_ctx, events) do
    before_s = fin_ctx.before_self_state

    {effect_mana_gains, effect_mana_decreased?} =
      diff_mana_pools_checked(fin_ctx.after_cost_pools, state.players)

    reversible? =
      not Map.get(fin_ctx, :self_cost_non_reversible?, false) and
        not Map.get(fin_ctx, :effect_non_reversible?, false) and
        not Events.non_reversible?(events) and
        not library_or_rng_changed?(before_s, state) and
        not effect_mana_decreased?

    {tapped_oids, removed_counter_keys} =
      compute_dependency_markers(before_s, state, Map.get(fin_ctx, :cost_markers))

    undo_diff = if reversible?, do: UndoDiff.between(before_s, state), else: nil

    %{
      group: Map.get(fin_ctx, :group),
      resource_requirements: Map.get(fin_ctx, :resource_requirements, %{}),
      resource_changes: PaymentResources.changes(before_s, state),
      deathtouch_hits: Map.get(fin_ctx, :deathtouch_hits, []),
      object_id: object_id,
      ability_id: ability_id,
      player_id: fin_ctx.player_id,
      reversible?: reversible?,
      tap_mana_gains: Map.get(fin_ctx, :tap_mana_gains, []),
      mana_spend: Map.get(fin_ctx, :mana_spend),
      resolution_payments: Enum.reverse(Map.get(fin_ctx, :resolution_payments, [])),
      effect_mana_gains: effect_mana_gains,
      tapped_oids: tapped_oids,
      removed_counter_keys: removed_counter_keys,
      undo_diff: undo_diff,
      after_state: if(reversible?, do: nil, else: state)
    }
    |> Map.merge(Map.take(fin_ctx, [:damage_pairs]))
  end

  defp public_reversed_entry(%{prefix_of: _}), do: []

  defp public_reversed_entry(%{object_id: oid, ability_id: ab_id}) do
    [%{object_id: oid, ability_id: ab_id, reversible?: true}]
  end

  @doc """
  Returns the restored state, reversed activations in chronological order and
  retained entries newest first, as expected by the enclosing payment prompt.
  """
  def reverse(state, pre_state, ctx) do
    activated = Map.get(ctx, :mana_abilities_activated, [])
    keep = Map.get(ctx, :keep_mana, [])
    retained? = Enum.any?(activated, &retain?(&1, keep))

    # CR 104.3a / 800.4a: a historical snapshot cannot undo another player's
    # departure. Reverse the action against the live game in that case.
    if not retained? and not Map.get(ctx, :non_reversible?, false) and
         not GameState.departure_since?(state, pre_state) do
      reversed_public = activated |> Enum.reverse() |> Enum.flat_map(&public_reversed_entry/1)
      {:full_rollback, pre_state, reversed_public, []}
    else
      partial_reverse(state, pre_state, Enum.reverse(activated), keep)
    end
  end

  defp retain?(entry, keep) do
    not Map.get(entry, :reversible?, true) or keep == :all or entry.object_id in keep
  end

  defp partial_reverse(state, pre_state, chron, keep) do
    indexed = Enum.with_index(chron)
    all_indices = MapSet.new(indexed, &elem(&1, 1))
    # A snapshot taken inside a parent includes its unfinished prefix.
    {base_state, snapshot_idx} =
      if Enum.any?(chron, &Map.has_key?(&1, :prefix_of)),
        do: {state, nil},
        else: rollback_base(state, indexed, keep)

    rev_ctx = %{
      chron: chron,
      pre_state: pre_state,
      base_state: base_state,
      snapshot_idx: snapshot_idx,
      restored_by: index_restorations(indexed, snapshot_idx, base_state),
      keep: keep
    }

    # Visit the newest entries first. Removing a later dependency can make
    # an earlier activation reversible.
    kept_indices =
      indexed
      |> Enum.reverse()
      |> Enum.reduce(all_indices, &try_reverse_activation(&1, &2, rev_ctx))

    {kept_indexed, reversed_indexed} =
      Enum.split_with(indexed, fn {_e, i} -> MapSet.member?(kept_indices, i) end)

    {restored, kept} = build_partially_restored_state(rev_ctx, kept_indices)

    reversed_public = Enum.flat_map(reversed_indexed, fn {e, _} -> public_reversed_entry(e) end)

    kept_newest_first =
      kept_indexed
      |> Enum.reverse()
      |> Enum.zip_with(kept, fn {_, index}, entry -> {entry, index} end)
      |> refresh_snapshots(reversed_indexed, restored)

    {:partial_rollback, restored, reversed_public, kept_newest_first}
  end

  # A snapshot excludes its entire suffix. Only use it if none of those
  # activations must survive and no player has since left the game.
  defp rollback_base(state, indexed, keep) do
    case Enum.find(Enum.reverse(indexed), fn {e, _} -> retain?(e, keep) end) do
      {%{after_state: %GameState{} = saved}, idx} ->
        if GameState.departure_since?(state, saved), do: {state, nil}, else: {saved, idx}

      _ ->
        {state, nil}
    end
  end

  # A parent can initially be blocked by an activation inside its own
  # payment. At each prefix we have already reconsidered the later children.
  # Retry only a still-retained parent, and always undo the group atomically.
  defp try_reverse_activation({%{prefix_of: group}, idx}, kept, ctx) do
    parent =
      Enum.find(Enum.with_index(ctx.chron), fn {entry, i} ->
        i > idx and Map.get(entry, :group) == group and not Map.has_key?(entry, :prefix_of)
      end)

    if parent && MapSet.member?(kept, elem(parent, 1)) do
      try_reverse_activation(parent, kept, ctx)
    else
      kept
    end
  end

  defp try_reverse_activation({entry, idx}, kept_indices, rev_ctx) do
    # The snapshot already excludes later activations. Undo earlier changes individually.
    in_suffix? = rev_ctx.snapshot_idx != nil and idx > rev_ctx.snapshot_idx
    can_undo? = in_suffix? or Map.get(entry, :undo_diff) != nil

    cond do
      retain?(entry, rev_ctx.keep) or not can_undo? ->
        kept_indices

      in_suffix? ->
        MapSet.delete(kept_indices, idx)

      true ->
        try_reverse_parts([{entry, idx} | prefixes(entry, rev_ctx.chron)], kept_indices, rev_ctx)
    end
  end

  defp try_reverse_parts(parts, kept, ctx) do
    candidate = Enum.reduce(parts, kept, fn {_, i}, acc -> MapSet.delete(acc, i) end)

    if PaymentResources.payable?(ctx.pre_state, ctx.chron, candidate) and
         match?({:ok, _}, replay_kept_mana_pools(ctx.pre_state, ctx.chron, candidate)) and
         Enum.all?(parts, fn {part, i} -> prefix_entry_independent?(part, i, candidate, ctx) end) do
      candidate
    else
      kept
    end
  end

  defp prefixes(%{group: group}, chron) when not is_nil(group) do
    Enum.filter(Enum.with_index(chron), fn {entry, _} -> Map.get(entry, :prefix_of) == group end)
  end

  defp prefixes(_entry, _chron), do: []

  # Each zone change gives an object a new ID. Index the activation that
  # can bring each old ID back, excluding moves already outside the snapshot.
  defp index_restorations(indexed, snapshot_idx, base_state) do
    for {%{undo_diff: %{moved_objects: moves}}, i} <- indexed,
        is_nil(snapshot_idx) or i <= snapshot_idx,
        move <- moves,
        UndoDiff.restorable_move?(base_state, move),
        into: %{},
        do: {move.old_oid, i}
  end

  # A later sacrifice may already be scheduled for reversal. Check the
  # proposed set here, including any parts of the same interrupted ability.
  defp available?(oid, idx, kept, ctx) do
    Map.has_key?(ctx.base_state.objects, oid) or
      case Map.fetch(ctx.restored_by, oid) do
        {:ok, i} -> i > idx and not MapSet.member?(kept, i)
        :error -> false
      end
  end

  defp prefix_entry_independent?(entry, idx, cand_kept, rev_ctx) do
    later_kept =
      rev_ctx.chron
      |> Enum.with_index()
      |> Enum.flat_map(fn {e, i} ->
        if i > idx and MapSet.member?(cand_kept, i), do: [e], else: []
      end)

    diff = entry.undo_diff

    independent? = fn oid ->
      available?(oid, idx, cand_kept, rev_ctx) and
        not Enum.any?(later_kept, &uses_object?(&1, oid))
    end

    Enum.all?(diff.moved_objects, &(is_nil(&1.new_oid) or independent?.(&1.new_oid))) and
      Enum.all?(diff.created_objects, fn {oid, _zone} -> independent?.(oid) end) and
      untaps_independent?(diff.object_tapped_changes, later_kept) and
      added_counters_independent?(diff.object_counter_deltas, later_kept)
  end

  # A cost may use an object other than the source of the ability.
  defp uses_object?(entry, oid) do
    entry.object_id == oid or
      MapSet.member?(Map.get(entry, :tapped_oids, MapSet.new()), oid) or
      Enum.any?(Map.get(entry, :removed_counter_keys, []), fn {id, _} -> id == oid end)
  end

  defp untaps_independent?(tapped_changes, later_kept) do
    Enum.all?(tapped_changes, fn
      {oid, true, false} ->
        not Enum.any?(later_kept, &MapSet.member?(Map.get(&1, :tapped_oids, MapSet.new()), oid))

      _ ->
        true
    end)
  end

  defp added_counters_independent?(counter_deltas, later_kept) do
    Enum.all?(counter_deltas, fn
      {oid, kind, delta} when delta > 0 ->
        not Enum.any?(
          later_kept,
          &MapSet.member?(Map.get(&1, :removed_counter_keys, MapSet.new()), {oid, kind})
        )

      _ ->
        true
    end)
  end

  # While undoing newest first, keep the surviving suffix in execution order.
  defp undo_entries(state, newest_first) do
    {restored, kept} =
      Enum.reduce(newest_first, {state, []}, fn
        {entry, true}, {acc, newer} ->
          {diff, newer} = UndoDiff.transfer_damage(entry.undo_diff, newer)
          {diff, newer} = UndoDiff.transfer_taps(diff, newer)
          {UndoDiff.restore(acc, diff), newer}

        {entry, false}, {acc, newer} ->
          {acc, [entry | newer]}
      end)

    {restore_legacy_departures(restored, newest_first), Enum.reverse(kept)}
  end

  # Cycle 35 prompts recorded only the first departure per controller.
  # If that one was reversed, a retained activation's own LKI can still
  # establish revolt. Never infer it from unrelated objects in the game.
  defp restore_legacy_departures(state, entries) do
    retained =
      for {%{undo_diff: %{history_diff: diff, added_lki: ids}}, false} <- entries,
          not is_map_key(diff, :permanent_departures),
          Keyword.has_key?(Map.get(diff, :sets, []), :permanent_departures),
          id <- ids,
          %Preme.LKI{zone: :battlefield, controller_id: player} <- [Map.get(state.lki, id)],
          do: player

    case retained do
      [] ->
        state

      players ->
        history = Preme.TurnHistory.upgrade_departures(state.turn_history)
        counts = Enum.reduce(players, history.permanent_departures, &Map.put_new(&2, &1, 1))
        %{state | turn_history: %{history | permanent_departures: counts}}
    end
  end

  defp build_partially_restored_state(rev_ctx, kept_indices) do
    # The saved state (if any) already excludes the reversed suffix.
    prefix =
      for {entry, i} <- Enum.with_index(rev_ctx.chron),
          is_nil(rev_ctx.snapshot_idx) or i <= rev_ctx.snapshot_idx,
          do: {entry, not MapSet.member?(kept_indices, i)}

    {after_diffs, kept} = undo_entries(rev_ctx.base_state, Enum.reverse(prefix))

    restored_pools =
      case replay_kept_mana_pools(rev_ctx.pre_state, rev_ctx.chron, kept_indices) do
        {:ok, final_pools} -> install_player_mana_pools(after_diffs, final_pools)
        :error -> after_diffs
      end

    {%{restored_pools | frozen_library_tops: rev_ctx.pre_state.frozen_library_tops}, kept}
  end

  defp install_player_mana_pools(state, final_pools) do
    players =
      Map.new(state.players, fn {pid, player} ->
        %{player | mana_pool: Map.get(final_pools, pid, player.mana_pool)}
        |> then(&{pid, &1})
      end)

    %{state | players: players}
  end

  # An enclosing payment may reverse the newest retained activation later.
  # Older snapshots that include any now-reversed entry are no longer usable.
  defp refresh_snapshots([], _, _), do: []

  defp refresh_snapshots([{last, _} | older], reversed, restored) do
    previous = Enum.map(older, &discard_stale_snapshot(&1, reversed))
    [Map.put(last, :after_state, restored) | previous]
  end

  defp discard_stale_snapshot({entry, idx}, [{_, first_reversed} | _]) when idx > first_reversed,
    do: Map.put(entry, :after_state, nil)

  defp discard_stale_snapshot({entry, _}, _), do: entry

  defp replay_kept_mana_pools(pre_state, chron, kept_indices) do
    init_pools = Map.new(pre_state.players, fn {pid, p} -> {pid, p.mana_pool} end)

    chron
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, init_pools}, fn {entry, idx}, {:ok, pools} ->
      if MapSet.member?(kept_indices, idx) do
        apply_entry_mana_to_pools(pools, entry)
      else
        {:cont, {:ok, pools}}
      end
    end)
  end

  defp apply_entry_mana_to_pools(pools, entry) do
    pools = apply_mana_gains_to_pools(pools, Map.get(entry, :tap_mana_gains, []))

    payments = [{[], [Map.get(entry, :mana_spend)]} | Map.get(entry, :resolution_payments, [])]

    result =
      Enum.reduce_while(payments, {:ok, pools}, fn {gains, spends}, {:ok, acc} ->
        apply_spends(apply_mana_gains_to_pools(acc, gains), spends) |> continue_replay()
      end)

    case result do
      {:ok, paid} ->
        next = apply_mana_gains_to_pools(paid, Map.get(entry, :effect_mana_gains, []))
        {:cont, {:ok, next}}

      :error ->
        {:halt, :error}
    end
  end

  defp apply_spends(pools, spends) do
    Enum.reduce_while(spends, {:ok, pools}, fn spend, {:ok, acc} ->
      apply_mana_spend_to_pools(acc, spend) |> continue_replay()
    end)
  end

  defp continue_replay(:error), do: {:halt, :error}
  defp continue_replay(result), do: {:cont, result}

  defp apply_mana_gains_to_pools(pools, gains) do
    Enum.reduce(gains, pools, fn %{player_id: pid, counts: counts, units: added_units}, acc ->
      Map.update!(acc, pid, &apply_mana_gain_to_pool(&1, counts, added_units))
    end)
  end

  defp apply_mana_gain_to_pool(%ManaPool{mana: mana, units: units}, counts, added_units) do
    next_mana =
      Enum.reduce(counts, mana, fn {mt, amt}, acc ->
        Map.update!(acc, mt, &(&1 + amt))
      end)

    %ManaPool{mana: next_mana, units: units ++ added_units}
  end

  defp apply_mana_spend_to_pools(pools, nil), do: {:ok, pools}

  defp apply_mana_spend_to_pools(pools, %Events.SpendMana{player_id: pid} = event) do
    case ManaPool.replay_spend(pools[pid], event.allocation, event.spent_units) do
      {:ok, next} -> {:ok, Map.put(pools, pid, next)}
      {:error, _} -> :error
    end
  end

  # Saved activations predating exact unit records.
  defp apply_mana_spend_to_pools(
         pools,
         %{
           player_id: pid,
           allocation: alloc,
           prefer_tags: prefer_tags,
           spend_context: spend_ctx,
           spent_tags: expected_tags
         } = spend
       ) do
    pool = Map.fetch!(pools, pid)
    expected_effects = Map.get(spend, :spent_effects, [])
    prefer_units = Map.get(spend, :prefer_units)

    case ManaPool.spend_tracked_with_effects(
           pool,
           alloc,
           prefer_tags,
           spend_ctx,
           prefer_units
         ) do
      {:ok, next_pool, actual_tags, actual_effects} ->
        if Enum.sort(actual_tags) == Enum.sort(expected_tags) and
             Enum.sort(actual_effects) == Enum.sort(expected_effects) do
          {:ok, Map.put(pools, pid, next_pool)}
        else
          :error
        end

      {:error, _} ->
        :error
    end
  end

  defp diff_mana_pools_checked(nil, _after_players), do: {[], false}

  defp diff_mana_pools_checked(before_pools, after_players) do
    Enum.reduce(after_players, {[], false}, fn {pid, after_p}, {gains_acc, dec_acc} ->
      before_pool = Map.fetch!(before_pools, pid)
      {counts, count_dec?} = diff_mana_counts(before_pool.mana, after_p.mana_pool.mana)
      added_units = after_p.mana_pool.units -- before_pool.units
      removed_units? = before_pool.units -- after_p.mana_pool.units != []
      next_dec? = dec_acc or count_dec? or removed_units?

      if map_size(counts) > 0 or added_units != [] do
        {[%{player_id: pid, counts: counts, units: added_units} | gains_acc], next_dec?}
      else
        {gains_acc, next_dec?}
      end
    end)
  end

  defp diff_mana_counts(before_mana, after_mana) do
    Enum.reduce(ManaCost.mana_types(), {%{}, false}, fn mt, {acc, dec?} ->
      delta = Map.fetch!(after_mana, mt) - Map.fetch!(before_mana, mt)

      cond do
        delta > 0 -> {Map.put(acc, mt, delta), dec?}
        delta < 0 -> {acc, true}
        true -> {acc, dec?}
      end
    end)
  end

  defp library_or_rng_changed?(nil, _after_s), do: false

  defp library_or_rng_changed?(before_s, after_s) do
    before_s.rng != after_s.rng or
      Enum.any?(before_s.turn_order, fn pid ->
        Map.get(before_s.zones, {:library, pid}) != Map.get(after_s.zones, {:library, pid})
      end)
  end

  # Keep the cost boundary even when resolution immediately undoes a tap
  # or restores a counter. Net changes still capture uses during resolution.
  # The tap batch may already have been returned to the driver at a
  # graveyard ordering prompt. The pre-effect state still contains it.
  def record_costs(fin, after_costs, events) do
    {taps, removed} = compute_dependency_markers(fin.before_self_state, after_costs, nil)

    keys =
      for %Events.RemoveCounter{object_id: id, kind: kind, amount: n} <- events,
          is_integer(n) and n > 0,
          into: removed,
          do: {id, kind}

    if MapSet.size(taps) + MapSet.size(keys) == 0,
      do: fin,
      else: Map.put(fin, :cost_markers, {taps, keys})
  end

  defp empty_markers, do: {MapSet.new(), MapSet.new()}

  defp compute_dependency_markers(nil, _after_s, initial), do: initial || empty_markers()

  defp compute_dependency_markers(before_s, after_s, initial) do
    Enum.reduce(before_s.objects, initial || empty_markers(), fn {oid, b_obj}, acc ->
      case Map.fetch(after_s.objects, oid) do
        {:ok, a_obj} -> accumulate_dependency_markers(oid, b_obj, a_obj, acc)
        :error -> acc
      end
    end)
  end

  defp accumulate_dependency_markers(oid, b_obj, a_obj, {tapped_acc, rem_acc}) do
    next_tapped =
      if not b_obj.tapped? and a_obj.tapped?, do: MapSet.put(tapped_acc, oid), else: tapped_acc

    next_rem =
      Enum.reduce(b_obj.counters || %{}, rem_acc, fn {kind, b_n}, r_acc ->
        if Map.get(a_obj.counters || %{}, kind, 0) < b_n do
          MapSet.put(r_acc, {oid, kind})
        else
          r_acc
        end
      end)

    {next_tapped, next_rem}
  end
end
