defmodule Preme.Layers.ObjectCache do
  @moduledoc """
  Process-local incremental summary cache over `%Preme.GameState{}.objects`, used by
  `Preme.Layers`, `Preme.Triggers.Collection`, and `Preme.Triggers.StateTriggers`.

  A live game holds ~120 `%Preme.GameObject{}` entries (most sitting untouched in
  libraries), while each state transition updates only one or two entries. Because Erlang
  maps preserve pointer sharing for unmodified values, diffing `state.objects` against a
  cached snapshot via `Preme.TermIdentity.same?/2` skips `Preme.Layers.CardMeta.fetch/3`,
  `Preme.GameObject.effective_copy_base/1`, and `Preme.Layers.Base.fast_characteristics/1`
  for unchanged objects, and avoids modifying `fast_chars` when only non-characteristic
  fields (`tapped?`, `damage_marked`, `activations`, `observed_controller_id`, etc.) change.

  ## Cache structure

  Stores a 4-slot LRU ring of `t:summary/0` maps in the process dictionary under
  `:preme_layers_object_cache`. Each summary caches per-object fast characteristics plus
  six incrementally maintained bitmask aggregates used to short-circuit layer evaluation,
  control reconciliation, off-board evaluation, state triggers, and library-trigger scans.
  """

  import Bitwise, only: [band: 2, bor: 2]

  alias Preme.CardDefinition
  alias Preme.GameObject
  alias Preme.Layers.Base
  alias Preme.Layers.CardMeta
  alias Preme.TermIdentity
  alias Preme.Zones

  @cache_key :preme_layers_object_cache
  @cache_limit 4

  # Exhaustive partition of `%Preme.GameObject{}` fields verified by
  # `test/preme/engine_cache_ratchets_test.exs`. Any new field added to `%GameObject{}`
  # must be classified here (and checked in `same_char_inputs?/2` if it affects
  # `Base.fast_characteristics/1` or object static/trigger flags).
  @char_input_fields [
    :object_id,
    :zone,
    :controller_id,
    :owner_id,
    :kind,
    :face_down?,
    :bestowed?,
    :active_face,
    :timestamp,
    :base,
    :counters,
    :counter_timestamps,
    :meta,
    :stack_data
  ]

  # Fields that do not affect `Base.fast_characteristics/1` or cached static/trigger flags.
  # Note: `:choices` is read by Layer 4/7c continuous effects in `run_layers/3`, not by
  # `fast_characteristics/1`; updating `:choices` produces a new `state.objects` pointer so
  # `Layers.evaluate_snapshot/1` still re-runs `run_layers/3`.
  @non_char_fields [
    :activations,
    :attached_to,
    :choices,
    :chosen_modes,
    :control_acquired_at_upkeep,
    :controlled_since_turn_start,
    :damage_marked,
    :damaged_by_deathtouch?,
    :definition_id,
    :entered_turn,
    :entity_id,
    :kicked?,
    :linked_exiled_ids,
    :observed_controller_id,
    :previous_object_id,
    :tapped?,
    :unearthed?
  ]

  # Ratchet accessors verified by `test/preme/engine_cache_ratchets_test.exs`.
  @doc false
  def char_input_fields, do: @char_input_fields

  @doc false
  def non_char_fields, do: @non_char_fields

  # Clears the process-local ring; invoked by `Preme.Layers.clear_caches/0`.
  @doc false
  def clear_cache do
    Process.delete(@cache_key)
    :ok
  end

  # Bitmask positions stored per cached entry and aggregated into `summary()` counts/sets.
  @flag_active_static 1
  @flag_off_board_filter 2
  @flag_layer2_static 4
  @flag_off_board_active 8
  @flag_state_trigger 16
  @flag_library_trigger 32

  @typedoc """
  Incrementally maintained summary of a `state.objects` map.

  * `:objects` — the exact `state.objects` map reference used for O(1) pointer hits.
  * `:entries` — per-object `{obj, fast_chars, flag_bits}` records used for diffing.
  * `:fast_chars` — map of `object_id => %Preme.Characteristics{}` from
    `Preme.Layers.Base.fast_characteristics/1`.
  * `:active_static_count` — count of face-up objects that are bestowed or have a printed
    static ability (or `:unleash`) active in their current zone kind.
  * `:off_board_filter_count` — count of face-up objects with an active static ability
    whose filter can match off-board objects or that can grant one.
  * `:layer2_static_count` — count of face-up objects whose printed metadata indicates a
    possible Layer 2 control-changing static ability.
  * `:state_trigger_count` — count of objects whose printed metadata indicates a possible
    `:state_trigger` ability.
  * `:off_board_active_oids` — OID set (`%{oid => true}`) of non-battlefield/stack/command
    objects (excluding face-down exiled cards) with an active static ability or counters.
  * `:library_trigger_oids` — OID set (`%{oid => true}`) of face-up library objects with
    a printed triggered ability that functions in `:library`.
  """
  @type summary :: %{
          objects: map(),
          entries: %{
            optional(GameObject.object_id()) => {GameObject.t(), map(), non_neg_integer()}
          },
          fast_chars: %{optional(GameObject.object_id()) => map()},
          active_static_count: non_neg_integer(),
          off_board_filter_count: non_neg_integer(),
          layer2_static_count: non_neg_integer(),
          state_trigger_count: non_neg_integer(),
          off_board_active_oids: %{optional(GameObject.object_id()) => true},
          library_trigger_oids: %{optional(GameObject.object_id()) => true}
        }

  @doc """
  Returns an up-to-date `t:summary/0` for `objects` (`state.objects`).

  Promotes and returns an existing ring slot on an exact map-pointer hit via
  `Preme.TermIdentity.same?/2`. On a miss, diffs incrementally against a ring slot that
  shares sampled object IDs (pruning removed entries), or builds a fresh summary when no
  cached slot overlaps.
  """
  @spec sync(map()) :: summary()
  def sync(objects) when is_map(objects) do
    ring = Process.get(@cache_key) || []

    case find_exact_slot(ring, objects, []) do
      {:hit, summary, promoted_ring} ->
        Process.put(@cache_key, promoted_ring)
        summary

      :miss ->
        summary =
          case pick_diff_base(ring, objects) do
            {:ok, base_summary} -> diff_from_base(base_summary, objects)
            :none -> build_fresh(objects)
          end

        next_ring = [summary | Enum.take(ring, @cache_limit - 1)]
        Process.put(@cache_key, next_ring)
        summary
    end
  end

  defp find_exact_slot([], _objects, _rev_seen), do: :miss

  defp find_exact_slot([slot | rest], objects, rev_seen) do
    if TermIdentity.same?(slot.objects, objects) do
      promoted =
        case rev_seen do
          [] -> [slot | rest]
          _ -> [slot | Enum.reverse(rev_seen, rest)]
        end

      {:hit, slot, promoted}
    else
      find_exact_slot(rest, objects, [slot | rev_seen])
    end
  end

  defp pick_diff_base([], _objects), do: :none
  defp pick_diff_base(_ring, objects) when map_size(objects) == 0, do: :none

  defp pick_diff_base([first | _rest] = ring, objects) do
    keys = sample_keys(objects)

    case find_matching_slot(ring, keys) do
      {:ok, _} = ok -> ok
      :none -> if map_size(first.entries) <= 8, do: {:ok, first}, else: :none
    end
  end

  defp find_matching_slot(ring, keys) do
    Enum.find_value(ring, :none, fn slot ->
      if map_size(slot.entries) > 0 and Enum.any?(keys, &Map.has_key?(slot.entries, &1)),
        do: {:ok, slot},
        else: nil
    end)
  end

  defp sample_keys(objects) do
    case :maps.next(:maps.iterator(objects)) do
      {k1, _v1, iter1} ->
        case :maps.next(iter1) do
          {k2, _v2, _iter2} -> [k1, k2]
          :none -> [k1]
        end

      :none ->
        []
    end
  end

  defp build_fresh(objects) do
    acc = %{
      objects: objects,
      entries: %{},
      fast_chars: %{},
      active_static_count: 0,
      off_board_filter_count: 0,
      layer2_static_count: 0,
      state_trigger_count: 0,
      off_board_active_oids: %{},
      library_trigger_oids: %{}
    }

    build_fresh_loop(:maps.iterator(objects), acc)
  end

  defp build_fresh_loop(iter, acc) do
    case :maps.next(iter) do
      {oid, obj, next_iter} ->
        {fc, flags} = compute_object_entry(obj)

        next_acc =
          acc
          |> Map.put(:entries, Map.put(acc.entries, oid, {obj, fc, flags}))
          |> Map.put(:fast_chars, Map.put(acc.fast_chars, oid, fc))
          |> apply_flag_delta(oid, 0, flags)

        build_fresh_loop(next_iter, next_acc)

      :none ->
        acc
    end
  end

  defp diff_from_base(base, objects) do
    prev_entries = base.entries

    {updated, kept} =
      diff_loop(:maps.iterator(objects), prev_entries, %{base | objects: objects}, 0)

    if kept < map_size(prev_entries) do
      prune_removed(:maps.iterator(prev_entries), objects, updated)
    else
      updated
    end
  end

  defp diff_loop(iter, prev_entries, acc, kept) do
    case :maps.next(iter) do
      {oid, obj, next_iter} ->
        {next_acc, next_kept} = diff_entry(oid, obj, Map.get(prev_entries, oid), acc, kept)
        diff_loop(next_iter, prev_entries, next_acc, next_kept)

      :none ->
        {acc, kept}
    end
  end

  defp diff_entry(oid, obj, nil, acc, kept) do
    {new_fc, new_flags} = compute_object_entry(obj)

    next_acc =
      %{
        acc
        | entries: Map.put(acc.entries, oid, {obj, new_fc, new_flags}),
          fast_chars: Map.put(acc.fast_chars, oid, new_fc)
      }
      |> apply_flag_delta(oid, 0, new_flags)

    {next_acc, kept}
  end

  defp diff_entry(oid, obj, {prev_obj, prev_fc, prev_flags}, acc, kept) do
    cond do
      TermIdentity.same?(prev_obj, obj) ->
        {acc, kept + 1}

      same_char_inputs?(prev_obj, obj) ->
        {%{acc | entries: Map.put(acc.entries, oid, {obj, prev_fc, prev_flags})}, kept + 1}

      true ->
        {new_fc, new_flags} = compute_object_entry(obj)

        next_acc =
          %{
            acc
            | entries: Map.put(acc.entries, oid, {obj, new_fc, new_flags}),
              fast_chars: Map.put(acc.fast_chars, oid, new_fc)
          }
          |> apply_flag_delta(oid, prev_flags, new_flags)

        {next_acc, kept + 1}
    end
  end

  defp prune_removed(iter, objects, acc) do
    case :maps.next(iter) do
      {oid, {_prev_obj, _prev_fc, prev_flags}, next_iter} ->
        if Map.has_key?(objects, oid) do
          prune_removed(next_iter, objects, acc)
        else
          next_acc =
            %{
              acc
              | entries: Map.delete(acc.entries, oid),
                fast_chars: Map.delete(acc.fast_chars, oid)
            }
            |> apply_flag_delta(oid, prev_flags, 0)

          prune_removed(next_iter, objects, next_acc)
        end

      :none ->
        acc
    end
  end

  # True when every field of `%GameObject{}` read by `Base.fast_characteristics/1`,
  # static-ability zone checks, layer-2 checks, off-board active checks, or trigger
  # pre-checks is unchanged. Fields like `tapped?`, `damage_marked`, `activations`,
  # `observed_controller_id`, `controlled_since_turn_start`, `attached_to`, `choices`,
  # `kicked?`, etc. are intentionally ignored.
  defp same_char_inputs?(%GameObject{} = a, %GameObject{} = b) do
    same_char_scalars?(a, b) and same_char_refs?(a, b)
  end

  defp same_char_scalars?(a, b) do
    a.zone == b.zone and a.controller_id == b.controller_id and a.owner_id == b.owner_id and
      a.kind == b.kind and a.face_down? == b.face_down? and a.bestowed? == b.bestowed? and
      a.active_face == b.active_face and a.timestamp == b.timestamp
  end

  defp same_char_refs?(a, b) do
    TermIdentity.same?(a.base, b.base) and
      TermIdentity.same?(a.counters, b.counters) and
      TermIdentity.same?(a.counter_timestamps, b.counter_timestamps) and
      TermIdentity.same?(a.meta, b.meta) and
      TermIdentity.same?(a.stack_data, b.stack_data)
  end

  defp compute_object_entry(%GameObject{} = obj) do
    fc = Base.fast_characteristics(obj)
    flags = compute_flags(obj)
    {fc, flags}
  end

  # Computes the 6-bit summary flag mask for `obj` from its zone, status, counters, and
  # cached `CardMeta` flags.
  defp compute_flags(%GameObject{zone: zone, face_down?: face_down?, bestowed?: bestowed?} = obj) do
    zone_kind = Zones.zone_kind(zone)
    meta = fetch_object_meta(obj, zone)
    has_zone_static? = face_up_zone_static?(face_down?, meta, zone_kind)

    0
    |> maybe_bit(not face_down? and (bestowed? or has_zone_static?), @flag_active_static)
    |> maybe_bit(face_up_off_board_filter?(face_down?, meta, zone_kind), @flag_off_board_filter)
    |> maybe_bit(not face_down? and meta_flag?(meta, :has_layer2_static?), @flag_layer2_static)
    |> maybe_bit(
      off_board_active?(obj, zone, face_down?, has_zone_static?),
      @flag_off_board_active
    )
    |> maybe_bit(meta_flag?(meta, :has_state_trigger?), @flag_state_trigger)
    |> maybe_bit(library_trigger?(zone_kind, face_down?, meta), @flag_library_trigger)
  end

  defp fetch_object_meta(obj, zone) do
    case GameObject.effective_copy_base(obj) do
      %CardDefinition{} = base -> CardMeta.fetch(base, zone, obj.active_face)
      _ -> nil
    end
  end

  defp face_up_zone_static?(false, %{} = meta, zone_kind),
    do: CardMeta.static_active_in_zone?(meta, zone_kind)

  defp face_up_zone_static?(_, _, _), do: false

  defp face_up_off_board_filter?(false, %{} = meta, zone_kind),
    do: CardMeta.off_board_filter_in_zone?(meta, zone_kind)

  defp face_up_off_board_filter?(_, _, _), do: false

  defp meta_flag?(%{} = meta, field), do: Map.get(meta, field, false) == true
  defp meta_flag?(_, _), do: false

  defp off_board_active?(obj, zone, face_down?, has_zone_static?) do
    zone not in [:battlefield, :stack, :command] and
      not (zone == :exile and face_down?) and
      (has_zone_static? or card_has_counters?(obj))
  end

  defp card_has_counters?(%GameObject{kind: :card, counters: counters})
       when is_map(counters) and map_size(counters) > 0,
       do: true

  defp card_has_counters?(_), do: false

  defp library_trigger?(:library, false, %{} = meta), do: meta.has_library_trigger?
  defp library_trigger?(_, _, _), do: false

  defp maybe_bit(flags, true, bit), do: bor(flags, bit)
  defp maybe_bit(flags, false, _bit), do: flags

  defp apply_flag_delta(acc, _oid, same, same), do: acc

  defp apply_flag_delta(acc, oid, old_flags, new_flags) do
    acc = update_count(acc, :active_static_count, old_flags, new_flags, @flag_active_static)
    acc = update_count(acc, :off_board_filter_count, old_flags, new_flags, @flag_off_board_filter)
    acc = update_count(acc, :layer2_static_count, old_flags, new_flags, @flag_layer2_static)
    acc = update_count(acc, :state_trigger_count, old_flags, new_flags, @flag_state_trigger)

    acc =
      update_oid_set(
        acc,
        :off_board_active_oids,
        oid,
        old_flags,
        new_flags,
        @flag_off_board_active
      )

    update_oid_set(acc, :library_trigger_oids, oid, old_flags, new_flags, @flag_library_trigger)
  end

  defp update_count(acc, field, old_flags, new_flags, bit) do
    old_on? = band(old_flags, bit) != 0
    new_on? = band(new_flags, bit) != 0

    cond do
      old_on? == new_on? -> acc
      new_on? -> Map.update!(acc, field, &(&1 + 1))
      true -> Map.update!(acc, field, &(&1 - 1))
    end
  end

  defp update_oid_set(acc, field, oid, old_flags, new_flags, bit) do
    old_on? = band(old_flags, bit) != 0
    new_on? = band(new_flags, bit) != 0

    cond do
      old_on? == new_on? -> acc
      new_on? -> Map.update!(acc, field, &Map.put(&1, oid, true))
      true -> Map.update!(acc, field, &Map.delete(&1, oid))
    end
  end
end
