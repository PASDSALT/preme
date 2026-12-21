defmodule Preme.Stack.RollbackPlan do
  @moduledoc """
  CR 734.1. Select the activation indices to retain. Walk newest first so
  removing a consumer can free its producer. When two producers suffice
  independently this order favors the earlier one.

  An interrupted activation has a final entry and one or more prefixes.
  Retry the whole group at each prefix, after reconsidering its children.
  The caller decides whether a proposed history is still playable.
  """
  alias Preme.Stack.PaymentRecovery

  @type indexed :: {map(), non_neg_integer()}
  @type indices :: MapSet.t(non_neg_integer())
  @type validator :: ([indexed()], indices() -> boolean())

  @spec retained([indexed()], :all | list(), non_neg_integer() | nil, validator()) :: indices()
  def retained(indexed, keep, snapshot_idx, valid?) do
    all = MapSet.new(indexed, &elem(&1, 1))

    prefixes =
      indexed
      |> Enum.filter(fn {entry, _} -> Map.has_key?(entry, :prefix_of) end)
      |> Enum.group_by(fn {part, _} -> part.prefix_of end)

    Enum.reduce(Enum.reverse(indexed), all, fn pair, kept ->
      case parent(pair, indexed) do
        nil ->
          kept

        {entry, i} = whole ->
          cond do
            not MapSet.member?(kept, i) or PaymentRecovery.retain?(entry, keep) ->
              kept

            # A saved board already excludes this suffix.
            snapshot_idx != nil and i > snapshot_idx ->
              MapSet.delete(kept, i)

            is_nil(entry[:undo_diff]) ->
              kept

            true ->
              earlier = Map.get(prefixes, entry[:group], [])
              try_remove([whole | earlier], kept, valid?)
          end
      end
    end)
  end

  defp try_remove(parts, kept, valid?) do
    candidate = Enum.reduce(parts, kept, fn {_, idx}, acc -> MapSet.delete(acc, idx) end)
    if valid?.(parts, candidate), do: candidate, else: kept
  end

  # An open parent can have a prefix but no final entry yet.
  defp parent({%{prefix_of: group}, idx}, indexed) do
    Enum.find(indexed, fn {entry, i} ->
      i > idx and entry[:group] == group and not Map.has_key?(entry, :prefix_of)
    end)
  end

  defp parent(pair, _), do: pair
end
