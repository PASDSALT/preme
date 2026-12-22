defmodule Preme.Stack.TargetGroup do
  @moduledoc """
  Group keys for one target slot. Each key is a zone or a controller.
  A missing key cannot be selected. At resolution we test one surviving
  target against its peers, whose last known keys may be unavailable.
  """
  @type constraint :: :same_zone | :different_controllers

  @spec maximum(constraint(), [term()]) :: non_neg_integer()
  def maximum(constraint, keys) do
    counts = keys |> Enum.frequencies() |> Map.delete(nil)

    case constraint do
      :same_zone -> counts |> Map.values() |> Enum.max(fn -> 0 end)
      :different_controllers -> map_size(counts)
    end
  end

  @spec advance(constraint(), term(), map()) :: {:ok, map()} | :error
  def advance(_, nil, _), do: :error
  def advance(:different_controllers, key, used) when is_map_key(used, key), do: :error

  def advance(:same_zone, key, used) when map_size(used) > 0 and not is_map_key(used, key),
    do: :error

  def advance(_, key, used), do: {:ok, Map.put(used, key, true)}

  @spec survives?(constraint(), term(), [term()]) :: boolean()
  def survives?(_, nil, _), do: false

  def survives?(constraint, key, peers) do
    used = %{key => true}
    Enum.all?(peers, fn peer -> is_nil(peer) or advance(constraint, peer, used) != :error end)
  end
end
