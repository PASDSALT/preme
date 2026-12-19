defmodule Preme.Oracle.TargetDivision do
  @moduledoc "Enumerates legal divisions and checks the binding of trigger division entries."

  alias Preme.Oracle.ChoicePool
  alias Preme.Oracle.TargetRefs

  @max_illegal_division_branches 256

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

  def translate(view, labels, map) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {lbl, amt}, {:ok, acc} ->
      case TargetRefs.one(view, labels, lbl) do
        {:ok, ref} -> {:cont, {:ok, Map.put(acc, ref, amt)}}
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end

  # --- SCENARIOS.md `trigger_targets.divide` strictness (CR 601.2d, 603.3d) ---
  #
  # A `divide` on a `trigger_targets` entry must name exactly the targets of the entry, and
  # exactly the targets of the divided slot it belongs to. Every check below runs before the
  # engine is called, so a malformed `divide` can never pass as an engine refusal under
  # `illegal`.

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

  # Binds a legal `trigger_targets` entry's `divide` to its trigger instance. `nil` (no
  # `divide`) leaves the pool untouched; anything else is validated and bound, or fails.
  def bind(pool, _pid, _trigger_id, _entry_targets, nil, _where), do: {:ok, pool}

  def bind(pool, pid, trigger_id, entry_targets, divide_map, where)
      when is_map(divide_map) do
    with :ok <- validate_divide_subset_of_targets(divide_map, entry_targets, pid, where),
         :ok <- require_trigger_id(trigger_id, where) do
      {:ok, ChoicePool.put_trigger_divide(pool, pid, trigger_id, divide_map)}
    end
  end

  # The same validation for an `illegal.trigger_targets` entry, whose division is offered to
  # the engine directly and so is never stashed in the pool.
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
