defmodule Preme.Stack.ManaRollback do
  @moduledoc """
  Records mana ability activations during payment windows and executes CR 734.1
  rollback on cancellation.

  Collaborators and pipeline:

    * Cost and resolution recording — `tap_gains/2`, `record_taps/2`,
      `record_costs/4`, `deathtouch_hits/1`, `record_damage/2`, and
      `record_batch/4` capture mana-pool, tap, counter, resource, and damage
      metadata across `Preme.Stack` and `Preme.Effects.VM` pauses (CR 608.2g).
    * Nested interruption splitting — `interrupt/3`, `resume/4`, and
      `before_choice/1` partition an interrupted mana ability around nested
      actions so each diff and mana boundary belongs to one entry in execution
      order (called by `Preme.Prompt.PaymentResume` and
      `Preme.Stack.Cancellation`).
    * Entry finalization — `entry/5` classifies reversibility (CR 734.1) and
      captures `Preme.Stack.UndoDiff.between/2` (or an `:after_state` snapshot
      when irreversible).
    * Rollback — `reverse/3` chooses whole-snapshot vs. selective reversal via
      `Preme.Stack.PaymentRecovery`, plans retained indices via
      `Preme.Stack.RollbackPlan` (validated against `Preme.Stack.ResourcePlan`,
      `Preme.Stack.ManaReplay`, and `Preme.Stack.ObjectDependencies`), rebases
      and undoes reversed diffs via `Preme.Stack.UndoDiff`, replays retained
      mana pools via `Preme.Stack.ManaReplay`, and refreshes snapshots on
      surviving entries. Action cancellation itself is owned by
      `Preme.Stack.Cancellation`.
  """

  alias Preme.Events
  alias Preme.GameState
  alias Preme.Stack.ManaReplay
  alias Preme.Stack.ObjectDependencies
  alias Preme.Stack.PaymentRecovery
  alias Preme.Stack.PaymentResources
  alias Preme.Stack.ResourcePlan
  alias Preme.Stack.RollbackPlan
  alias Preme.Stack.UndoDiff

  @doc """
  Computes mana-pool gains produced between `before_s` and `after_taps` during
  tap costs (before any initial mana spend runs).
  """
  def tap_gains(nil, _after_taps), do: []

  def tap_gains(before_s, after_taps) do
    before_pools = ManaReplay.pools(before_s.players)
    {gains, _decreased?} = ManaReplay.gains(before_pools, after_taps.players)
    gains
  end

  @doc """
  Returns object IDs dealt deathtouch damage in `events` (CR 704.5h).

  Recorded on every hit even when the flag was already set, so
  `Preme.Stack.UndoDiff.transfer_damage/2` can hand off the undo entry if an
  earlier hit is reversed before the next state-based action check.
  """
  def deathtouch_hits(events) do
    for %Events.DealDamage{target: {:object, id}, deathtouch?: true} <- events, do: id
  end

  @doc """
  Appends positive `{source_id, target_id}` object-damage pairs from `events`
  to `log[:damage_pairs]`.

  Tracks repeated hits (which do not appear in a set diff of
  `TurnHistory.damage_dealt_this_turn`) so `Preme.Stack.UndoDiff.transfer_damage/2`
  can transfer ownership when the first hit is reversed.
  """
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

  @doc """
  Updates mana-ability completion context `fin` after a `Preme.Effects.VM`
  event batch finishes.

  Records life/energy requirements, deathtouch hits, and damage pairs. Whenever
  `events` includes `%Preme.Events.SpendMana{}` (CR 608.2g), splits mana gains
  before the spend from gains after it by prepending `{gains, spends}` onto
  `fin[:resolution_payments]`, advancing `fin[:after_cost_pools]`, and marking
  `:effect_non_reversible?` if mana decreased unexpectedly beforehand.
  """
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
      {gains, decreased?} = ManaReplay.gains(fin.after_cost_pools, before_players)
      pools = ManaReplay.pools(before_players)
      {:ok, paid} = ManaReplay.spend(pools, spends)

      fin
      |> Map.update(:resolution_payments, [{gains, spends}], &[{gains, spends} | &1])
      |> Map.put(:after_cost_pools, paid)
      |> Map.update!(:effect_non_reversible?, &(&1 or decreased?))
    end
  end

  @doc """
  Splits an in-progress mana ability's completion context `fin` when a nested
  action interrupts it at `prompt_id`.

  Seals the work done so far into a `:prefix_of` entry (grouped by `group`),
  prepends it to `fin.mana_abilities_activated`, propagates irreversibility to
  `:self_cost_non_reversible?`, and resets per-segment accumulators so each
  diff and mana transition belongs to exactly one chunk in execution order.
  """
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

  @doc """
  Resumes an interrupted mana ability's completion context `fin` after nested
  child activations (`children`, newest-first) complete on `state`.

  Rebases `before_self_state` and `after_cost_pools` to `state`, prepends
  `children`, and propagates `irreversible?` to `:nested_non_reversible?`.
  """
  def resume(fin, state, children, irreversible?) do
    %{
      fin
      | before_self_state: %{state | pending_prompt: nil},
        after_cost_pools: ManaReplay.pools(state.players),
        mana_abilities_activated: children ++ fin.mana_abilities_activated,
        nested_non_reversible?: fin.nested_non_reversible? or irreversible?
    }
  end

  @doc """
  Undoes an interrupted mana ability's own `:prefix_of` parts when its choice
  prompt is cancelled (CR 734.1), returning `{state_before_own_costs, children}`.

  Nested child activations remain in `children` (with cleared `:after_state`
  snapshots) so `Preme.Stack.Cancellation.cancel_mana_choice/3` can roll them
  back under normal retention rules.
  """
  def before_choice(%{group: group} = fin) do
    own_part? = &(Map.get(&1, :prefix_of) == group)

    parts = Enum.map(fin.mana_abilities_activated, &{&1, own_part?.(&1)})
    {state, children} = undo_entries(fin.before_self_state, parts)
    {state, Enum.map(children, &Map.put(&1, :after_state, nil))}
  end

  def before_choice(fin), do: {fin.before_self_state, fin.mana_abilities_activated}

  @doc """
  Builds a finalized rollback log entry for a completed mana ability (or prefix
  segment) transitioning from `fin_ctx.before_self_state` to `state`.

  Evaluates CR 734.1 reversibility (checking cost/effect flags, emitted events,
  library/RNG mutations, and unexpected mana decreases). Stores an
  `Preme.Stack.UndoDiff` when reversible, or saves `state` as `:after_state`
  when irreversible.
  """
  def entry(state, object_id, ability_id, fin_ctx, events) do
    before_s = fin_ctx.before_self_state

    {effect_mana_gains, effect_mana_decreased?} =
      ManaReplay.gains(fin_ctx.after_cost_pools, state.players)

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
    |> Map.put(:activation_id, activation_id(fin_ctx))
    |> Map.merge(Map.take(fin_ctx, [:damage_pairs]))
  end

  defp activation_id(%{mode: {:prompt, outer}}),
    do: Preme.Prompt.StackContext.next_activation_id(outer)

  defp activation_id(_), do: nil

  # Emit one public cancellation entry per grouped activation (from its final
  # record), omitting internal `:prefix_of` split segments.
  defp public_reversed_entry(%{prefix_of: _}), do: []

  defp public_reversed_entry(%{object_id: oid, ability_id: ab_id} = entry) do
    [
      Map.merge(
        %{object_id: oid, ability_id: ab_id, reversible?: true},
        Map.take(entry, [:activation_id])
      )
    ]
  end

  @doc """
  Executes CR 734.1 mana-activation rollback for a cancelled action.

  Returns `{:full_rollback | :partial_rollback, restored_state, reversed_public, kept_newest_first}`:
    * `reversed_public` — chronologically ordered summary maps of reversed
      activations for `%Preme.Events.ActionCancelled{}`.
    * `kept_newest_first` — surviving log entries ordered newest-first, matching
      the format expected by enclosing payment prompts.
  """
  def reverse(state, pre_state, ctx) do
    activated = Map.get(ctx, :mana_abilities_activated, [])
    keep = Map.get(ctx, :keep_mana, [])

    if PaymentRecovery.restore_snapshot?(
         activated,
         keep,
         Map.get(ctx, :non_reversible?, false),
         GameState.departure_since?(state, pre_state)
       ) do
      reversed_public = activated |> Enum.reverse() |> Enum.flat_map(&public_reversed_entry/1)
      {:full_rollback, pre_state, reversed_public, []}
    else
      partial_reverse(state, pre_state, Enum.reverse(activated), keep)
    end
  end

  defp partial_reverse(state, pre_state, chron, keep) do
    indexed = Enum.with_index(chron)
    # A snapshot taken inside an interrupted parent includes its unfinished
    # prefix; fall back to diff-based reversal on `state` whenever prefixes exist.
    {base_state, snapshot_idx} =
      if Enum.any?(chron, &Map.has_key?(&1, :prefix_of)),
        do: {state, nil},
        else: rollback_base(state, indexed, keep)

    rev_ctx = %{
      chron: chron,
      pre_state: pre_state,
      base_state: base_state,
      snapshot_idx: snapshot_idx,
      balances: PaymentResources.balances(pre_state),
      pools: ManaReplay.pools(pre_state.players)
    }

    restored_by = index_restorations(indexed, snapshot_idx, base_state)
    uses = for {entry, i} <- indexed, do: {i, object_uses(entry)}

    kept_indices =
      RollbackPlan.retained(indexed, keep, snapshot_idx, fn parts, candidate ->
        ResourcePlan.payable?(rev_ctx.balances, chron, candidate) and
          match?({:ok, _}, ManaReplay.replay(rev_ctx.pools, chron, candidate)) and
          Enum.all?(parts, fn {part, i} ->
            changes = object_changes(part.undo_diff, base_state, restored_by)
            ObjectDependencies.independent?(changes, i, uses, candidate)
          end)
      end)

    {kept_indexed, reversed_indexed} =
      Enum.split_with(indexed, fn {_e, i} -> MapSet.member?(kept_indices, i) end)

    {restored, kept} = build_partially_restored_state(rev_ctx, kept_indices)

    reversed_public = reversed_activations(indexed, kept_indices)

    kept_newest_first =
      kept_indexed
      |> Enum.reverse()
      |> Enum.zip_with(kept, fn {_, index}, entry -> {entry, index} end)
      |> refresh_snapshots(reversed_indexed, restored)

    {:partial_rollback, restored, reversed_public, kept_newest_first}
  end

  defp reversed_activations(indexed, kept_indices) do
    for {entry, index} <- indexed,
        not MapSet.member?(kept_indices, index),
        activation <- public_reversed_entry(entry),
        do: activation
  end

  # A snapshot excludes its entire suffix. Only use it if none of those
  # activations must survive and no player has since left the game.
  defp rollback_base(state, indexed, keep) do
    case Enum.find(Enum.reverse(indexed), fn {e, _} -> PaymentRecovery.retain?(e, keep) end) do
      {%{after_state: %GameState{} = saved}, idx} ->
        if GameState.departure_since?(state, saved), do: {state, nil}, else: {saved, idx}

      _ ->
        {state, nil}
    end
  end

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

  # Read only the affected IDs from the chosen board. The rule never sees
  # the board, an activation checkpoint or a saved continuation.
  defp object_changes(diff, base, restored_by) do
    moved = for %{new_oid: id} <- diff.moved_objects, not is_nil(id), do: id
    created = for {id, _} <- diff.created_objects, do: id

    phased_in =
      for rec <- Map.get(diff, :phased_in_objects, []) do
        case rec do
          {_oid, _entry, new_oid, _zone} when is_integer(new_oid) -> new_oid
          {oid, _entry, nil, _zone} -> oid
          # Backwards-compatible 3-tuple shape from older serialized diffs.
          {oid, _entry, _zone} -> oid
        end
      end

    introduced =
      for id <- moved ++ created ++ phased_in do
        status =
          cond do
            Map.has_key?(base.objects, id) -> :present
            Map.has_key?(restored_by, id) -> {:restored_by, restored_by[id]}
            true -> :missing
          end

        {id, status}
      end

    %{
      introduced: introduced,
      taps: diff.object_tapped_changes,
      counters: diff.object_counter_deltas
    }
  end

  defp object_uses(entry) do
    %{
      source: entry.object_id,
      tapped: Map.get(entry, :tapped_oids, MapSet.new()),
      removed: Map.get(entry, :removed_counter_keys, MapSet.new())
    }
  end

  # While undoing newest first, keep the surviving suffix in execution order.
  defp undo_entries(state, newest_first) do
    {restored, kept} =
      Enum.reduce(newest_first, {state, []}, fn
        {entry, true}, {acc, newer} ->
          {diff, newer} = UndoDiff.transfer_damage(entry.undo_diff, newer)
          {diff, newer} = UndoDiff.transfer_taps(diff, newer)
          {diff, newer} = UndoDiff.transfer_field_changes(diff, newer)
          {UndoDiff.restore(acc, diff), newer}

        {entry, false}, {acc, newer} ->
          {acc, [entry | newer]}
      end)

    {restore_legacy_departures(restored, newest_first), Enum.reverse(kept)}
  end

  # Legacy serialized prompts recorded permanent departures as a set (only the
  # first departure per controller). If that departure is reversed, a retained
  # activation's own LKI can still establish that a permanent left the
  # battlefield this turn without inferring it from unrelated game objects.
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
      case ManaReplay.replay(rev_ctx.pools, rev_ctx.chron, kept_indices) do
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

  defp library_or_rng_changed?(nil, _after_s), do: false

  defp library_or_rng_changed?(before_s, after_s) do
    before_s.rng != after_s.rng or
      Enum.any?(before_s.turn_order, fn pid ->
        Map.get(before_s.zones, {:library, pid}) != Map.get(after_s.zones, {:library, pid})
      end)
  end

  @doc """
  Records permanent IDs that transitioned from untapped to tapped in `events`
  on `context[:cost_taps]`.

  Captured immediately after tap costs run — before sacrifice costs remove the
  object or a CR 404.3 graveyard-order prompt consumes the event list. No-op
  outside an enclosing payment prompt (`mode: :priority`).
  """
  def record_taps(%{mode: :priority} = context, _events), do: context

  def record_taps(context, events) do
    ids =
      for %Events.TapPermanent{changed?: true, object_id: id} <- events,
          into: MapSet.new(),
          do: id

    if MapSet.size(ids) == 0, do: context, else: Map.put(context, :cost_taps, ids)
  end

  @doc """
  Records cost-phase tap and counter-removal dependency markers on
  `fin[:cost_markers]`.

  Preserves the cost boundary even if resolution immediately untaps the
  permanent or restores the removed counters; net diffs at `entry/5` still
  capture additional uses occurring during resolution.
  """
  def record_costs(fin, after_costs, events, cost_context \\ %{}) do
    initial = {Map.get(cost_context, :cost_taps, MapSet.new()), MapSet.new()}
    {taps, removed} = compute_dependency_markers(fin.before_self_state, after_costs, initial)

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
