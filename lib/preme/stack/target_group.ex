defmodule Preme.Stack.TargetGroup do
  @moduledoc """
  Evaluates per-slot group constraints (`:same_zone` and
  `:different_controllers`) over extracted group keys — zone tuples or
  controller IDs — for `Preme.Targeting` (CR 115.1, CR 601.2c, CR 608.2b).

  During target selection, missing (`nil`) keys cannot be chosen. At
  resolution, `survives?/3` checks one surviving target's key individually
  against its peers while ignoring peers whose last-known key is unavailable.
  """

  @typedoc """
  Group constraint within a single target slot: `:same_zone` requires all
  selected targets to share one key; `:different_controllers` requires pairwise
  distinct keys.
  """
  @type constraint :: :same_zone | :different_controllers

  @doc """
  Computes the maximum number of targets selectable from `keys` under
  `constraint`, ignoring `nil` entries: the largest single-key frequency for
  `:same_zone`, or the number of distinct non-`nil` keys for
  `:different_controllers`.
  """
  @spec maximum(constraint(), [term()]) :: non_neg_integer()
  def maximum(constraint, keys) do
    counts = keys |> Enum.frequencies() |> Map.delete(nil)

    case constraint do
      :same_zone -> counts |> Map.values() |> Enum.max(fn -> 0 end)
      :different_controllers -> map_size(counts)
    end
  end

  @doc """
  Attempts to add `key` to the `used` key set under `constraint` during target
  selection or satisfiability search.

  Returns `:error` when `key` is `nil`, when `:different_controllers` encounters
  a duplicate key, or when `:same_zone` encounters a key different from the
  already-established key; otherwise returns `{:ok, updated_used}`.
  """
  @spec advance(constraint(), term(), map()) :: {:ok, map()} | :error
  def advance(_, nil, _), do: :error
  def advance(:different_controllers, key, used) when is_map_key(used, key), do: :error

  def advance(:same_zone, key, used) when map_size(used) > 0 and not is_map_key(used, key),
    do: :error

  def advance(_, key, used), do: {:ok, Map.put(used, key, true)}

  @doc """
  Checks at resolution (CR 608.2b) whether a surviving target with group `key`
  remains compatible with every peer in `peers`.

  Returns `false` if `key` itself is `nil`. Compares `key` individually against
  each non-`nil` peer (ignoring peers with unavailable last-known keys) so a
  conflict between two other peers does not invalidate a target that differs
  from both.
  """
  @spec survives?(constraint(), term(), [term()]) :: boolean()
  def survives?(_, nil, _), do: false

  def survives?(constraint, key, peers) do
    used = %{key => true}
    Enum.all?(peers, fn peer -> is_nil(peer) or advance(constraint, peer, used) != :error end)
  end
end
