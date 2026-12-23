defmodule Preme.Stack.RollbackPlan do
  @moduledoc """
  Greedy activation-retention planner for partial CR 734.1 rollback, invoked by
  `Preme.Stack.ManaRollback`.

  Walks the chronological activation log from newest to oldest so reversing a
  later consumer can free its earlier producer; when two independent producers
  each suffice for a retained consumer, this order reverses the later one and
  retains the earlier one.

  An interrupted mana activation is split into one or more `:prefix_of` parts
  followed by a final entry sharing `:group`. All parts of a group are tested
  and removed atomically; visiting an earlier prefix retries the whole group
  after nested child activations between the prefix and final entry have been
  reconsidered. Domain feasibility (resources, mana replay, object
  dependencies) is delegated to the caller's `t:validator/0`.
  """
  alias Preme.Stack.PaymentRecovery

  @typedoc "Activation log entry paired with its 0-based chronological index."
  @type indexed :: {map(), non_neg_integer()}

  @typedoc "Set of 0-based chronological indices retained after partial rollback."
  @type indices :: MapSet.t(non_neg_integer())

  @typedoc """
  Caller predicate `(parts_to_remove, candidate_kept_indices -> boolean())`
  confirming that removing `parts_to_remove` leaves `candidate_kept_indices`
  playable and dependency-free.
  """
  @type validator :: ([indexed()], indices() -> boolean())

  @doc """
  Selects the subset of chronological indices from `indexed` that must remain
  after partial CR 734.1 rollback.

  Entries forced to stay by `Preme.Stack.PaymentRecovery.retain?/2` (given
  `keep`) or lacking an `:undo_diff` are never removed. When `snapshot_idx` is
  non-nil, entries past that saved snapshot boundary are dropped directly
  because the base board already excludes that suffix.
  """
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
