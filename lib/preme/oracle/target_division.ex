defmodule Preme.Oracle.TargetDivision do
  @moduledoc """
  Handles target-division computations, label translation, and `trigger_targets.divide`
  strictness checks (CR 601.2d, CR 603.3d).

  Called by `Preme.Oracle.StepExecutor`, `Preme.Oracle.TriggerAnswers`, and
  `Preme.Oracle.TriggerModes` to auto-answer unambiguous divisions, enumerate
  bounded positive-integer compositions when probing `illegal` actions, and
  ensure trigger division maps match their entry and divided-slot targets before
  the engine is called.
  """

  alias Preme.Oracle.ChoicePool
  alias Preme.Oracle.TargetRefs

  @max_illegal_division_branches 256

  @doc """
  Returns the unique legal positive-integer division when only one exists
  (either a single target receiving all of `total`, or `total` distinct targets
  each receiving `1`), or `:ambiguous` otherwise (CR 601.2d).
  """
  def single([only_ref], total) when is_integer(total) and total >= 1 do
    {:ok, %{only_ref => total}}
  end

  def single(targets, total)
      when is_list(targets) and is_integer(total) and total >= 1 do
    if length(targets) == total and length(Enum.uniq(targets)) == total do
      {:ok, Map.new(targets, &{&1, 1})}
    else
      :ambiguous
    end
  end

  def single(_targets, _total), do: :ambiguous

  @doc """
  Enumerates all positive-integer division maps assigning at least `1` to each
  distinct target in `targets` summing to `total` (CR 601.2d).

  Returns `{:ok, maps}` (empty list when `targets` is empty, contains
  duplicates, or has more targets than `total`), or `:unsupported` when the
  number of compositions `C(total - 1, length(targets) - 1)` exceeds 256.
  """
  def enumerate(targets, total)
      when is_list(targets) and is_integer(total) and total >= 1 do
    k = length(targets)

    cond do
      k == 0 or total < k ->
        {:ok, []}

      length(Enum.uniq(targets)) != k ->
        {:ok, []}

      division_composition_count(total - 1, k - 1) > @max_illegal_division_branches ->
        :unsupported

      true ->
        {:ok, positive_division_maps(targets, total)}
    end
  end

  def enumerate(_targets, _total), do: {:ok, []}

  defp division_composition_count(_n, 0), do: 1
  defp division_composition_count(n, k) when k == n, do: 1

  defp division_composition_count(n, k) do
    m = min(k, n - k)
    Enum.reduce(1..m, 1, fn i, acc -> div(acc * (n - m + i), i) end)
  end

  @doc """
  Translates a label-keyed `divide` map into a target-ref-keyed map via
  `Preme.Oracle.TargetRefs.one/3`.

  Returns `{:ok, ref_map}` or `{:fail, reason}`.
  """
  def translate(view, labels, map) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {lbl, amt}, {:ok, acc} ->
      case TargetRefs.one(view, labels, lbl) do
        {:ok, ref} -> {:cont, {:ok, Map.put(acc, ref, amt)}}
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end

  # --- Trigger division strictness (CR 601.2d, 603.3d) ---
  #
  # A `divide` on a `trigger_targets` entry must name a subset of the entry's
  # targets and match the exact targets of the divided slot it belongs to. These
  # checks run before the engine is called so a malformed `divide` never passes
  # as an engine refusal under `illegal`.

  defp flatten_trigger_entry_targets(targets) when is_list(targets) do
    Enum.flat_map(targets, fn
      inner when is_list(inner) -> inner
      other -> [other]
    end)
  end

  defp flatten_trigger_entry_targets(_), do: []

  defp validate_divide_subset_of_targets(divide_map, raw_targets, pid, where) do
    named = MapSet.new(Map.keys(divide_map))
    allowed = MapSet.new(flatten_trigger_entry_targets(raw_targets))

    if MapSet.subset?(named, allowed) do
      :ok
    else
      {:fail,
       "#{pid}.#{where} divide names #{inspect(MapSet.to_list(MapSet.difference(named, allowed)))}, which are not among its targets #{inspect(raw_targets)}"}
    end
  end

  @doc """
  Verifies that `divide_map` keys match `slot_labels` as a set for the divided
  slot described by `opts`.

  Returns `:ok` or `{:fail, reason}`.
  """
  def validate_slot_labels(opts, slot_labels, divide_map, pid) do
    named = MapSet.new(Map.keys(divide_map))
    slot = MapSet.new(slot_labels)

    if MapSet.equal?(named, slot) do
      :ok
    else
      {:fail,
       "#{pid}.trigger_targets divide #{inspect(divide_map)} does not match the targets of divided slot #{opts.slot_id} (#{inspect(slot_labels)})"}
    end
  end

  @doc """
  Verifies that the translated target refs in `div_map` match the engine's
  `prompt_targets` set for a `:divide_among_targets` prompt.

  Returns `:ok` or `{:fail, reason}`.
  """
  def verify_prompt_keys(div_map, prompt_targets, raw_div, pid) do
    if MapSet.new(Map.keys(div_map)) == MapSet.new(prompt_targets || []) do
      :ok
    else
      {:fail,
       "#{pid}.trigger_targets divide #{inspect(raw_div)} does not match the division prompt's targets #{inspect(prompt_targets)}"}
    end
  end

  defp require_trigger_id(trigger_id, _where) when is_integer(trigger_id), do: :ok

  defp require_trigger_id(_trigger_id, where),
    do: {:fail, "#{where} entry carries a divide but its trigger has no instance id"}

  @doc """
  Validates and binds a legal `trigger_targets` entry's `divide` map to
  `{pid, trigger_id}` in `pool`.

  A `nil` `divide_map` leaves `pool` unchanged. When present, every key in
  `divide_map` must appear in `entry_targets` and `trigger_id` must be an
  integer; returns `{:ok, next_pool}` or `{:fail, reason}`.
  """
  def bind(pool, _pid, _trigger_id, _entry_targets, nil, _where), do: {:ok, pool}

  def bind(pool, pid, trigger_id, entry_targets, divide_map, where)
      when is_map(divide_map) do
    with :ok <- validate_divide_subset_of_targets(divide_map, entry_targets, pid, where),
         :ok <- require_trigger_id(trigger_id, where) do
      {:ok, ChoicePool.put_trigger_divide(pool, pid, trigger_id, divide_map)}
    end
  end

  @doc """
  Validates an optional `"divide"` map on an `illegal.trigger_targets` entry
  without stashing it in the choice pool (since illegal probes are submitted
  directly to the engine).

  Returns `{:ok, divide_map | nil}` or `{:fail, reason}` if `"divide"` is not a
  map, lacks a sibling `"targets"` key, or names labels outside `"targets"`.
  """
  def check_illegal_entry(entry, pid) do
    case Map.fetch(entry, "divide") do
      :error ->
        {:ok, nil}

      {:ok, %{} = divide_map} ->
        check_illegal_divide(entry, divide_map, pid)

      {:ok, other} ->
        {:fail, "unsupported #{pid}.illegal.trigger_targets divide value: #{inspect(other)}"}
    end
  end

  # A `divide` splits an amount among the entry's targets; with no `targets` there is nothing to
  # split, and an empty-vs-empty subset check would pass tautologically.
  defp check_illegal_divide(entry, divide_map, pid) do
    if Map.has_key?(entry, "targets") do
      with :ok <-
             validate_divide_subset_of_targets(
               divide_map,
               entry["targets"],
               pid,
               "illegal.trigger_targets"
             ) do
        {:ok, divide_map}
      end
    else
      {:fail,
       "#{pid}.illegal.trigger_targets entry with divide but no targets: #{inspect(entry)}"}
    end
  end

  defp positive_division_maps([last], total) when total >= 1, do: [%{last => total}]
  defp positive_division_maps([], _total), do: []

  defp positive_division_maps([h | t], total) do
    max_for_h = total - length(t)

    if max_for_h < 1 do
      []
    else
      for amt <- 1..max_for_h,
          tail_map <- positive_division_maps(t, total - amt) do
        Map.put(tail_map, h, amt)
      end
    end
  end
end
