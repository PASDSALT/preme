defmodule Preme.Effects.CounterPlan do
  @moduledoc """
  Counter quantities before replacements. Doubling adds the existing
  quantity of each selected kind. Proliferation adds one of each kind
  present. Both read the original counts, in deterministic kind order.
  """
  @type kind :: String.t()
  @type counts :: %{optional(kind()) => non_neg_integer()}

  @spec existing(counts(), :each | kind()) :: [{kind(), pos_integer()}]
  def existing(counts, :each) do
    counts |> Enum.filter(fn {_, n} -> positive?(n) end) |> Enum.sort_by(&elem(&1, 0))
  end

  def existing(counts, kind) do
    n = Map.get(counts, kind)
    if positive?(n), do: [{kind, n}], else: []
  end

  @spec kinds(counts()) :: [kind()]
  def kinds(counts), do: Enum.map(existing(counts, :each), &elem(&1, 0))

  @doc "Combine positive entry amounts of the same kind before applying the move."
  @spec entering([{kind(), {:ok, integer()} | :no_information}]) :: counts()
  def entering(evaluated) do
    Enum.reduce(evaluated, %{}, fn
      {kind, {:ok, n}}, acc when is_integer(n) and n > 0 -> Map.update(acc, kind, n, &(&1 + n))
      _, acc -> acc
    end)
  end

  defp positive?(n), do: is_integer(n) and n > 0
end
