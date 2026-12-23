defmodule Preme.Stack.ObjectDependencies do
  @moduledoc """
  Pure object-dependency check for partial CR 734.1 rollback, invoked by
  `Preme.Stack.ManaRollback` inside `Preme.Stack.RollbackPlan.retained/4`.

  Determines whether undoing one activation part at chronological `index`
  leaves all later retained activations valid. Zone changes assign fresh object
  IDs, and undo applies diffs newest-first, so an object ID absent from the
  current board can still be restored when a later activation that moved it is
  also reversed.

  Dependencies recorded from costs remain enforced even if resolution later
  refunded the tap or counter, and counter dependencies are tracked per
  `{object_id, counter_kind}` pair.
  """

  @typedoc "Object ID referenced by activation diffs and dependency facts."
  @type id :: pos_integer()

  @typedoc "0-based chronological index of an entry in the activation log."
  @type index :: non_neg_integer()

  @typedoc """
  Availability of an object ID introduced by an activation relative to the
  rollback base board: `:present` on the board, `:missing` permanently, or
  `{:restored_by, index}` if a later activation at `index` moved it and can
  supply it when reversed.
  """
  @type availability :: :present | :missing | {:restored_by, index()}

  @typedoc """
  Object-level changes produced by an activation part: introduced object IDs
  with their availability, tap transitions `{id, before_tapped?, after_tapped?}`,
  and net counter deltas `{id, kind, delta}`.
  """
  @type changes :: %{
          introduced: [{id(), availability()}],
          taps: [{id(), boolean(), boolean()}],
          counters: [{id(), term(), integer()}]
        }

  @typedoc """
  Objects and counters relied upon by an activation: its `source` object ID,
  permanents it `tapped`, and `{object_id, counter_kind}` pairs it `removed`.
  """
  @type use_facts :: %{source: id(), tapped: MapSet.t(id()), removed: MapSet.t({id(), term()})}

  @doc """
  Returns `true` if the activation part at `index` can be undone without
  breaking any later activation in `kept`.

  Verifies that:
    * every object ID introduced by `changes.introduced` is available on the
      undo path and is not used as a source, tapped permanent, or counter
      source by a later retained activation;
    * no permanent untapped by this part (`{id, true, false}`) is tapped by a
      later retained activation; and
    * no counter kind with a positive net gain (`n > 0`) is removed by a later
      retained activation.
  """
  @spec independent?(changes(), index(), [{index(), use_facts()}], MapSet.t(index())) :: boolean()
  def independent?(changes, index, uses, kept) do
    later = for {i, use} <- uses, i > index, i in kept, do: use

    Enum.all?(changes.introduced, fn {id, status} ->
      available?(status, index, kept) and not Enum.any?(later, &uses?(&1, id))
    end) and
      Enum.all?(changes.taps, fn
        {id, true, false} -> not Enum.any?(later, &(id in &1.tapped))
        _ -> true
      end) and
      Enum.all?(changes.counters, fn
        {id, kind, n} when n > 0 -> not Enum.any?(later, &({id, kind} in &1.removed))
        _ -> true
      end)
  end

  defp available?(:present, _, _), do: true
  defp available?(:missing, _, _), do: false
  defp available?({:restored_by, i}, index, kept), do: i > index and i not in kept

  defp uses?(use, id) do
    use.source == id or id in use.tapped or Enum.any?(use.removed, fn {oid, _} -> oid == id end)
  end
end
