defmodule Preme.Stack.ObjectDependencies do
  @moduledoc """
  CR 734.1. Can this part of an activation be undone without invalidating
  later retained activations? Indices are chronological. A zone move
  produces a new ID, which may itself have moved again. Undo runs newest
  first, so an absent ID can be supplied by a later reversal.

  Preserve the recorded dependency even if the cost was refunded during
  resolution. Counter dependencies distinguish the kind on each object.
  """

  @type id :: pos_integer()
  @type index :: non_neg_integer()
  @type availability :: :present | :missing | {:restored_by, index()}
  @type changes :: %{
          introduced: [{id(), availability()}],
          taps: [{id(), boolean(), boolean()}],
          counters: [{id(), term(), integer()}]
        }
  @type use_facts :: %{source: id(), tapped: MapSet.t(id()), removed: MapSet.t({id(), term()})}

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
