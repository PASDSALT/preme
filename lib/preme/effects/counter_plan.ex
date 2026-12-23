defmodule Preme.Effects.CounterPlan do
  @moduledoc """
  Pure pre-replacement counter quantity calculations for `Preme.Effects.Counters`.

  Computes counter quantities from existing counts before replacement effects apply (CR 122.6):
  doubling adds the existing quantity of each selected kind (CR 701.9e), proliferation adds one
  of each kind present (CR 701.34a), and entering-with-counters sums positive amounts of the
  same kind. All multi-kind results are sorted deterministically by kind name.
  """

  @typedoc "Counter type name (for example, `\"+1/+1\"` or `\"loyalty\"`)."
  @type kind :: String.t()

  @typedoc "Map from counter kind name to non-negative counter count."
  @type counts :: %{optional(kind()) => non_neg_integer()}

  @doc """
  Returns `[{kind, count}]` pairs for positive counts matching `:each` (sorted by kind name)
  or a single counter `kind`.
  """
  @spec existing(counts(), :each | kind()) :: [{kind(), pos_integer()}]
  def existing(counts, :each) do
    counts |> Enum.filter(fn {_, n} -> positive?(n) end) |> Enum.sort_by(&elem(&1, 0))
  end

  def existing(counts, kind) do
    n = Map.get(counts, kind)
    if positive?(n), do: [{kind, n}], else: []
  end

  @doc "Returns the deterministically sorted list of counter kinds with positive counts."
  @spec kinds(counts()) :: [kind()]
  def kinds(counts), do: Enum.map(existing(counts, :each), &elem(&1, 0))

  @doc "Combines positive evaluated entry-counter amounts of the same kind before zone entry."
  @spec entering([{kind(), {:ok, integer()} | :no_information}]) :: counts()
  def entering(evaluated) do
    Enum.reduce(evaluated, %{}, fn
      {kind, {:ok, n}}, acc when is_integer(n) and n > 0 -> Map.update(acc, kind, n, &(&1 + n))
      _, acc -> acc
    end)
  end

  defp positive?(n), do: is_integer(n) and n > 0
end
