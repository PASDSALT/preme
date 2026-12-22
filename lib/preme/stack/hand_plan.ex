defmodule Preme.Stack.HandPlan do
  @moduledoc """
  CR 601.2h, 602.2b and 701.20b–c. Reveals can share cards with each
  other and with discards. Reserve distinct cards for discards. Only
  payment performs random selection.
  """
  alias Preme.CostSolver.Matching
  @type demand :: {:discard | :reveal_from_hand, non_neg_integer(), [term()]}

  # Separately valid additional costs can combine at spell cost lock.
  def check_random_limit(costs) do
    if Enum.count(costs, &random?/1) > 1,
      do: {:error, {:duplicate_discard_random_cost, costs}},
      else: :ok
  end

  @spec remaining(list(), list()) :: list()
  def remaining(interactive, original), do: interactive ++ Enum.filter(original, &random?/1)

  @spec payment_order(list()) :: list()
  def payment_order(costs) do
    {random, ordinary} = Enum.split_with(costs, &random?/1)
    ordinary ++ random
  end

  defp random?({:discard_random, _, _}), do: true
  defp random?(_), do: false

  @spec feasible?([demand()]) :: boolean()
  def feasible?(demands), do: match?({:ok, _}, solve(demands))

  @spec answer(demand(), [demand()]) :: {:ok, list()} | :error
  def answer(first, rest) do
    case solve([first | rest]) do
      {:ok, [chosen | _]} -> {:ok, Enum.map(chosen, &elem(&1, 1))}
      :error -> :error
    end
  end

  # A unique pool per reveal keeps distinctness within a single demand.
  defp solve(demands) do
    pools =
      Enum.with_index(demands, fn {kind, n, ids}, i ->
        group = if kind == :reveal_from_hand, do: i, else: :reserved
        {n, Enum.map(ids, &{group, &1})}
      end)

    Matching.find_disjoint_assignment(pools)
  end
end
