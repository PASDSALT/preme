defmodule Preme.Oracle.TargetSlots do
  @moduledoc """
  Partitions flat and nested scenario target lists into per-slot target label
  slices for modal spells and triggers, fused split spells, and multi-slot
  abilities.

  Called by `Preme.Oracle.StepExecutor`, `Preme.Oracle.TriggerModes`, and
  `Preme.Oracle.TriggerAnswers`. When a slot carries a `divide` map (CR 601.2d),
  a matching prefix of remaining targets determines the slot boundary before
  falling back to static slot count bounds.
  """

  alias Preme.TargetSpec

  @doc """
  Pairs each chosen mode in `mode_list` with its corresponding target sublist in
  `targets_list`, reorders pairs stably into printed mode order (CR 700.2d),
  rejects non-empty target lists on targetless modes, and returns per-mode
  target queues for modes that require targets.

  Returns `{:ok, queues}` or `{:error, {tag, reason}}`.
  """
  def mode_queues(mode_specs, mode_list, targets_list)
      when is_list(mode_specs) and is_list(mode_list) and is_list(targets_list) and
             length(mode_list) == length(targets_list) do
    rank =
      mode_specs
      |> Enum.with_index()
      |> Map.new(fn {spec, idx} -> {spec.id, idx} end)

    by_id = Map.new(mode_specs, &{&1.id, &1})

    mode_list
    |> Enum.zip(targets_list)
    |> Enum.sort_by(fn {mid, _} -> Map.get(rank, mid, 999_999) end)
    |> Enum.reduce_while({:ok, []}, fn {mid, per_mode_targets}, {:ok, acc} ->
      append_mode_target_queue(by_id, mid, per_mode_targets, acc)
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      {:error, _} = err -> err
    end
  end

  def mode_queues(_mode_specs, mode_list, targets_list) do
    {:error,
     {:malformed,
      "targets list #{inspect(targets_list)} does not match mode list #{inspect(mode_list)}"}}
  end

  defp append_mode_target_queue(by_id, mid, per_mode_targets, acc) do
    case Map.get(by_id, mid) do
      nil ->
        {:halt, {:error, {:malformed, "unknown mode #{inspect(mid)}"}}}

      spec ->
        slot_count = length(spec.targets || [])

        cond do
          slot_count == 0 and per_mode_targets == [] ->
            {:cont, {:ok, acc}}

          slot_count == 0 ->
            {:halt,
             {:error,
              {:targets_for_targetless_mode,
               "targets #{inspect(per_mode_targets)} provided for targetless mode #{mid}"}}}

          true ->
            {:cont, {:ok, [%{remaining_slots: slot_count, targets: per_mode_targets} | acc]}}
        end
    end
  end

  @doc """
  Pairs each fused split-spell half in `face_slots` with its corresponding
  target sublist in `raw_targets`, rejecting non-empty target lists for
  targetless halves.

  Returns `{:ok, queues}` or `{:fail, reason}`.
  """
  def face_queues(face_slots, raw_targets, where) do
    if valid_nested_target_list?(raw_targets, face_slots) do
      collect_face_target_queues(face_slots, raw_targets, where)
    else
      {:fail,
       "fused spell on #{where} requires nested targets list of length #{length(face_slots)}, got #{inspect(raw_targets)}"}
    end
  end

  defp valid_nested_target_list?(raw_targets, face_slots) do
    is_list(raw_targets) and length(raw_targets) == length(face_slots) and
      Enum.all?(raw_targets, &is_list/1)
  end

  defp collect_face_target_queues(face_slots, raw_targets, where) do
    face_slots
    |> Enum.zip(raw_targets)
    |> Enum.reduce_while({:ok, []}, &push_face_target_queue(&1, &2, where))
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      {:fail, _} = f -> f
    end
  end

  defp push_face_target_queue({%{slot_ids: []}, []}, {:ok, acc}, _where),
    do: {:cont, {:ok, acc}}

  defp push_face_target_queue({%{face: f, slot_ids: []}, half_targets}, _acc, where) do
    {:halt, {:fail, "fused half #{f} on #{where} takes no targets, got #{inspect(half_targets)}"}}
  end

  defp push_face_target_queue({%{slot_ids: sids}, half_targets}, {:ok, acc}, _where) do
    {:cont, {:ok, [%{remaining_slots: length(sids), targets: half_targets} | acc]}}
  end

  @doc """
  Pops the next target slot's labels from the head of a modal or fused
  `queues` list, partitioning within the head entry when a mode or half has
  multiple target slots remaining.

  Returns `{:ok, slot_labels, remaining_queues}` or `{:fail, reason}`.
  """
  def pop_mode_slot(queues, max, opts, where, divide_map)

  def pop_mode_slot([], _max, opts, where, _divide_map) do
    {:fail, "missing mode targets for slot #{opts.slot_id} on #{where}"}
  end

  def pop_mode_slot(
        [%{remaining_slots: rem_s, targets: mode_targets} | rest],
        _max,
        opts,
        where,
        divide_map
      ) do
    if rem_s <= 1 do
      {:ok, mode_targets, rest}
    else
      mode_rest_bounds = Enum.take(Map.get(opts, :remaining_slot_bounds, []), rem_s - 1)

      with {:ok, take, leftover} <-
             partition_targets_for_slot(
               mode_targets,
               opts.spec,
               mode_rest_bounds,
               divide_map,
               "mode targets list on #{where}"
             ) do
        {:ok, take, [%{remaining_slots: rem_s - 1, targets: leftover} | rest]}
      end
    end
  end

  @doc """
  Slices the next target slot's labels from a flat `act.spec["targets"]` list
  starting at `act.target_cursor`, taking all remaining targets on the final
  slot.

  Returns `{:ok, slot_labels}` or `{:fail, reason}`.
  """
  def partition(act, opts, _max) do
    rem_targets = Enum.drop(act.spec["targets"], act.target_cursor)
    slot_idx = Map.get(opts, :slot_index, 1)
    total_slots = Map.get(opts, :total_slots, 1)

    if slot_idx >= total_slots do
      {:ok, rem_targets}
    else
      rest_bounds = Map.get(opts, :remaining_slot_bounds, [])

      with {:ok, take, _leftover} <-
             partition_targets_for_slot(
               rem_targets,
               opts.spec,
               rest_bounds,
               Map.get(act.spec, "divide"),
               "flat targets list on #{act.name}"
             ) do
        {:ok, take}
      end
    end
  end

  # CR 601.2d: a `divide` map on a divided slot names every target of that slot, so when
  # the map is present and its keys match a prefix of the remaining targets (unless fixed
  # slot counts already determine the exact cut), its size decides the slot boundary. Any
  # subsequent slot shortage is then checked by the engine (which is expected under
  # `illegal` probes). Otherwise, the current slot's declared bounds and any fixed trailing
  # slot counts decide the cut.
  defp partition_targets_for_slot(rem_targets, spec, rest_bounds, divide_map, where) do
    {cur_min, cur_max} = TargetSpec.count_bounds(spec)

    # Every slot involved has a fixed count and the targets given fill them exactly, so the cut is
    # decided by structure alone and a `divide` cannot move it.
    if exactly_fixed_total?(rem_targets, cur_min, cur_max, rest_bounds) do
      split_target_slot(rem_targets, cur_max)
    else
      case divide_slot_size(rem_targets, spec, divide_map) do
        nil ->
          partition_undivided_target_slot(
            rem_targets,
            spec,
            cur_min,
            cur_max,
            rest_bounds,
            where
          )

        k ->
          split_target_slot(rem_targets, k)
      end
    end
  end

  defp exactly_fixed_total?(rem_targets, cur_min, cur_max, rest_bounds) do
    cur_min == cur_max and all_rest_fixed?(rest_bounds) and
      length(rem_targets) == cur_max + fixed_rest_total(rest_bounds)
  end

  defp fixed_rest_total(rest_bounds),
    do: Enum.reduce(rest_bounds, 0, fn %{max: mx}, acc -> acc + mx end)

  defp partition_undivided_target_slot(rem_targets, spec, cur_min, cur_max, rest_bounds, where) do
    cond do
      cur_min == cur_max ->
        split_target_slot(rem_targets, cur_max)

      all_rest_fixed?(rest_bounds) ->
        split_target_slot(
          rem_targets,
          max(length(rem_targets) - fixed_rest_total(rest_bounds), 0)
        )

      is_integer(cur_max) ->
        split_target_slot(rem_targets, cur_max)

      true ->
        {:fail,
         "cannot partition #{where}: non-final slot #{spec.id} has unbounded max count #{inspect(cur_max)} alongside non-fixed remaining slot(s)"}
    end
  end

  defp split_target_slot(rem_targets, k) do
    {take, leftover} = Enum.split(rem_targets, k)
    {:ok, take, leftover}
  end

  defp all_rest_fixed?(rest_bounds),
    do: rest_bounds != [] and Enum.all?(rest_bounds, &fixed_slot_bound?/1)

  defp fixed_slot_bound?(%{min: mn, max: mx}) when is_integer(mn) and mn == mx, do: true
  defp fixed_slot_bound?(_), do: false

  # The size of a `divide` map is the divided slot's target count, usable only when its keys
  # really are the first `map_size(divide_map)` remaining targets; `nil` otherwise.
  defp divide_slot_size(rem_targets, %{divide: divide}, divide_map)
       when not is_nil(divide) and is_map(divide_map) and map_size(divide_map) > 0 do
    k = map_size(divide_map)
    prefix = Enum.take(rem_targets, k)

    if length(prefix) == k and MapSet.new(prefix) == MapSet.new(Map.keys(divide_map)) do
      k
    end
  end

  defp divide_slot_size(_rem_targets, _spec, _divide_map), do: nil

  @doc """
  Pops the current slot's target labels for a legal `trigger_targets` entry
  from either `{:mode_queues, queues}` or a flat remaining targets list.

  Returns `{:ok, slot_labels, next_rest}` or `{:fail, reason}`.
  """
  def trigger_slot(
        {:mode_queues, queues},
        _slot_idx,
        _total_slots,
        max,
        opts,
        divide_map
      ) do
    with {:ok, slot_labels, next_queues} <-
           pop_mode_slot(queues, max, opts, "trigger_targets", divide_map) do
      {:ok, slot_labels, {:mode_queues, next_queues}}
    end
  end

  def trigger_slot(rem_targets, slot_idx, total_slots, _max, opts, divide_map) do
    if slot_idx >= total_slots do
      {:ok, rem_targets, []}
    else
      rest_bounds = Map.get(opts, :remaining_slot_bounds, [])

      partition_targets_for_slot(
        rem_targets,
        opts.spec,
        rest_bounds,
        divide_map,
        "flat trigger targets list"
      )
    end
  end

  @doc """
  Pops the current slot's target labels for an `illegal.trigger_targets` probe
  from either `{:mode_queues, queues}` or a flat remaining targets list.

  Returns `{:ok, slot_labels, next_rest}` or `{:fail, reason}`.
  """
  def illegal_trigger_slot(
        {:mode_queues, queues},
        _slot_idx,
        _total_slots,
        max,
        opts,
        bad_divide
      ) do
    with {:ok, slot_labels, next_queues} <-
           pop_mode_slot(queues, max, opts, "illegal.trigger_targets", bad_divide) do
      {:ok, slot_labels, {:mode_queues, next_queues}}
    end
  end

  def illegal_trigger_slot(
        rem_targets,
        slot_idx,
        total_slots,
        _max,
        opts,
        bad_divide
      ) do
    if slot_idx >= total_slots do
      {:ok, rem_targets, []}
    else
      rest_bounds = Map.get(opts, :remaining_slot_bounds, [])

      partition_targets_for_slot(
        rem_targets,
        opts.spec,
        rest_bounds,
        bad_divide,
        "flat illegal trigger targets list"
      )
    end
  end
end
