defmodule Preme.Stack.HandPlan do
  @moduledoc """
  Joint costs in hand. Activation reveals can precede discards and share
  cards. Casting currently reserves every selected card. Random demands
  reserve capacity only, leaving selection to payment.
  """
  alias Preme.CostSolver.Matching
  @type route :: :activation | :spell
  @type demand :: {:discard | :reveal_from_hand, non_neg_integer(), [term()]}

  @spec remaining(list(), list()) :: list()
  def remaining(interactive, original) do
    interactive ++ Enum.filter(original, &match?({:discard_random, _, _}, &1))
  end

  @spec feasible?(route(), [demand()]) :: boolean()
  def feasible?(route, demands), do: match?({:ok, _}, solve(route, demands))

  @spec answer(route(), demand(), [demand()]) :: {:ok, list()} | :error
  def answer(route, first, rest) do
    case solve(route, [first | rest]) do
      {:ok, [chosen | _]} -> {:ok, chosen}
      :error -> :error
    end
  end

  # Separate reveal pools by demand so each card counts once per reveal.
  defp solve(route, demands) do
    pools =
      Enum.with_index(demands, fn {kind, n, ids}, i ->
        group = if route == :activation and kind == :reveal_from_hand, do: i, else: :reserved
        {n, Enum.map(ids, &{group, &1})}
      end)

    case Matching.find_disjoint_assignment(pools) do
      {:ok, groups} -> {:ok, Enum.map(groups, fn group -> Enum.map(group, &elem(&1, 1)) end)}
      :error -> :error
    end
  end
end
