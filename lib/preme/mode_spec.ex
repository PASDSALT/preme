defmodule Preme.ModeSpec do
  @moduledoc """
  Declarative mode specification for modal spells and activated or triggered
  abilities (CR 700.2a–d, CR 601.2b, CR 603.3c).

  Modes are identified by 1-based positive integers matching printed bullet order
  under CR 700.2 (avoiding dynamic atom creation). Selected modes are validated,
  sorted into printed order, composed sequentially via `{:seq, effects}`, and
  assigned fresh positional target slots (`:t1`..`:t4`) whenever chosen modes
  declare targets.
  """

  alias Preme.TargetSpec

  @typedoc """
  How many modes a player chooses: `nil` (exactly 1), a positive integer `n`
  (exactly `n`), `{:up_to, n}` (1 to `n`), or `{:range, min, max}` (`min` to
  `max`).
  """
  @type mode_count ::
          pos_integer()
          | {:up_to, pos_integer()}
          | {:range, pos_integer(), pos_integer()}
          | nil

  @typedoc """
  Specification for a single printed mode, containing its 1-based `id`, display
  `label`, target slot specifications, and IR `effect`.
  """
  @type t :: %__MODULE__{
          id: pos_integer(),
          label: String.t(),
          targets: [TargetSpec.t()],
          effect: term()
        }

  @enforce_keys [:id, :label, :effect]
  defstruct [
    :id,
    :label,
    :effect,
    targets: []
  ]

  @doc """
  Returns `{min_modes, max_modes}` bounds for a modal spell or ability.

  When `allow_repeat?` is `false`, bounds are capped at `max(length(modes), 1)`.
  `nil` defaults to `{1, 1}` and `{:up_to, n}` yields a lower bound of `1`.
  """
  @spec count_bounds(mode_count(), [t()], boolean()) :: {pos_integer(), pos_integer()}
  def count_bounds(nil, _modes, _allow_repeat?), do: {1, 1}

  def count_bounds(n, modes, allow_repeat?) when is_integer(n) and n > 0 do
    max_possible = if allow_repeat?, do: n, else: min(n, max(length(modes), 1))
    {min(n, max_possible), max_possible}
  end

  def count_bounds({:up_to, n}, modes, allow_repeat?) when is_integer(n) and n > 0 do
    max_possible = if allow_repeat?, do: n, else: min(n, max(length(modes), 1))
    {1, max_possible}
  end

  def count_bounds({:range, min_n, max_n}, modes, allow_repeat?)
      when is_integer(min_n) and is_integer(max_n) and min_n >= 1 and max_n >= min_n do
    max_possible = if allow_repeat?, do: max_n, else: min(max_n, max(length(modes), 1))
    {min(min_n, max_possible), max_possible}
  end

  @doc """
  Determines whether a mode prompt has at least one valid answer (CR 700.2a).

  Pass each eligible, targetable mode once in `legal_modes`. Returns
  `{:ok, min_modes, max_modes}` when enough legal modes exist to satisfy the
  minimum count (or when `allow_repeat?` is `true` and `legal_modes` is
  non-empty), or `:none` otherwise. Returned bounds describe the printed `modes`
  even when fewer modes are currently legal.
  """
  @spec offer(mode_count(), [t()], boolean(), [t()]) ::
          :none | {:ok, pos_integer(), pos_integer()}
  def offer(count, modes, allow_repeat?, legal_modes) do
    {minimum, maximum} = count_bounds(count, modes, allow_repeat?)

    if legal_modes != [] and (allow_repeat? or length(legal_modes) >= minimum),
      do: {:ok, minimum, maximum},
      else: :none
  end

  @doc """
  Orders `chosen_ids` into canonical printed order matching `mode_specs`
  (CR 700.2d).

  Preserves repeated IDs when modes are chosen more than once, and sorts any
  ID absent from `mode_specs` to the end.
  """
  @spec canonical_order([t()], [pos_integer()]) :: [pos_integer()]
  def canonical_order(mode_specs, chosen_ids)
      when is_list(mode_specs) and is_list(chosen_ids) do
    rank =
      mode_specs
      |> Enum.with_index()
      |> Map.new(fn {%__MODULE__{id: id}, idx} -> {id, idx} end)

    Enum.sort_by(chosen_ids, &Map.get(rank, &1, 999_999))
  end

  @doc """
  Validates a player's chosen mode ID(s) against `mode_specs`, `legal_ids`,
  `mode_count`, and `allow_repeat?` (CR 700.2a–d).

  Accepts either a single integer or a proper list of integers. Verifies count
  bounds, legality against `legal_ids`, and uniqueness when `allow_repeat?` is
  `false`. Returns `{:ok, ordered_ids}` in canonical printed order or
  `{:error, :invalid_modes}`.
  """
  @spec validate_selection([t()], [pos_integer()], term(), mode_count(), boolean()) ::
          {:ok, [pos_integer()]} | {:error, :invalid_modes}
  def validate_selection(mode_specs, legal_ids, chosen, mode_count, allow_repeat?)
      when is_integer(chosen) do
    validate_selection(mode_specs, legal_ids, [chosen], mode_count, allow_repeat?)
  end

  def validate_selection(mode_specs, legal_ids, chosen, mode_count, allow_repeat?)
      when is_list(chosen) do
    if List.improper?(chosen) do
      {:error, :invalid_modes}
    else
      {min_m, max_m} = count_bounds(mode_count, mode_specs, allow_repeat?)
      legal_set = MapSet.new(legal_ids)
      len = length(chosen)
      all_legal? = Enum.all?(chosen, &MapSet.member?(legal_set, &1))
      unique_ok? = allow_repeat? or length(Enum.uniq(chosen)) == len

      if len >= min_m and len <= max_m and all_legal? and unique_ok? do
        {:ok, canonical_order(mode_specs, chosen)}
      else
        {:error, :invalid_modes}
      end
    end
  end

  def validate_selection(_mode_specs, _legal_ids, _chosen, _mode_count, _allow_repeat?),
    do: {:error, :invalid_modes}

  @doc """
  Combines the targets and effects of `chosen_ids` in printed order
  (CR 700.2c–d).

  Target slots across chosen modes are remapped sequentially from
  `Preme.TargetSpec.slot_ids/0` (`:t1`..`:t4`), rewriting slot references inside
  both each mode's `effect` and each remapped `%Preme.TargetSpec{}` filter.
  Returns a map with:
    * `:targets` — combined list of remapped `%Preme.TargetSpec{}` structs
    * `:effect` — `nil`, the single mode effect, or `{:seq, effects}` in printed order
    * `:mode_slots` — list of `%{mode_id: id, slot_ids: [slot_id, ...]}` entries per
      chosen mode occurrence in printed order

  Raises `ArgumentError` if total target slots across chosen modes exceed the
  positional slot pool size.
  """
  @spec compile_chosen([t()], [pos_integer()]) :: %{
          targets: [TargetSpec.t()],
          effect: term(),
          mode_slots: [%{mode_id: pos_integer(), slot_ids: [TargetSpec.slot_id()]}]
        }
  def compile_chosen(mode_specs, chosen_ids) do
    by_id = Map.new(mode_specs, &{&1.id, &1})
    ordered = canonical_order(mode_specs, chosen_ids)
    slot_pool = TargetSpec.slot_ids()

    {targets_rev, effects_rev, mode_slots_rev, _next_idx} =
      Enum.reduce(ordered, {[], [], [], 0}, fn mid, acc ->
        accumulate_mode_spec(Map.fetch!(by_id, mid), slot_pool, acc)
      end)

    effects = Enum.reverse(effects_rev)

    combined_effect =
      case effects do
        [] -> nil
        [single] -> single
        many -> {:seq, many}
      end

    %{
      targets: Enum.reverse(targets_rev),
      effect: combined_effect,
      mode_slots: Enum.reverse(mode_slots_rev)
    }
  end

  defp accumulate_mode_spec(spec, slot_pool, {t_acc, e_acc, ms_acc, slot_idx}) do
    case spec.targets || [] do
      [] ->
        {t_acc, [spec.effect | e_acc], [%{mode_id: spec.id, slot_ids: []} | ms_acc], slot_idx}

      mode_targets ->
        {remapped_targets, mapping, next_idx} =
          remap_mode_targets(mode_targets, slot_pool, slot_idx)

        remapped_effect = TargetSpec.remap_slots(spec.effect, mapping)
        slot_ids = remapped_targets |> Enum.reverse() |> Enum.map(& &1.id)

        {remapped_targets ++ t_acc, [remapped_effect | e_acc],
         [%{mode_id: spec.id, slot_ids: slot_ids} | ms_acc], next_idx}
    end
  end

  # Returns `remapped_targets` in reverse order so `accumulate_mode_spec/3` can
  # prepend it onto `t_acc` before the single final `Enum.reverse/1`.
  defp remap_mode_targets(mode_targets, slot_pool, slot_idx) do
    {remapped_targets, mapping, next_idx} =
      Enum.reduce(mode_targets, {[], %{}, slot_idx}, fn %TargetSpec{id: old_id} = ts,
                                                        {ts_rev, m, idx} ->
        case Enum.at(slot_pool, idx) do
          nil ->
            raise ArgumentError,
                  "modal target count exceeds maximum slot pool size (#{length(slot_pool)})"

          new_id ->
            {[%TargetSpec{ts | id: new_id} | ts_rev], Map.put(m, old_id, new_id), idx + 1}
        end
      end)

    remapped_targets =
      Enum.map(remapped_targets, fn %TargetSpec{filter: filter} = ts ->
        %TargetSpec{ts | filter: TargetSpec.remap_slots(filter, mapping)}
      end)

    {remapped_targets, mapping, next_idx}
  end
end
