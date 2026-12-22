defmodule Preme.Stack.DeparturePlan do
  @moduledoc """
  CR 601.2h. A permanent can leave the battlefield just once in a payment.
  The return prompt uses :return for both kinds of return cost.
  """
  alias Preme.CostSolver.Matching

  defguard battlefield(kind) when kind in [:sacrifice, :return, :return_to_hand, :exile_permanent]

  @spec requirements(list()) :: [{atom(), term(), pos_integer()}]
  def requirements(costs) do
    Enum.flat_map(costs, fn
      {kind, pred, n} when battlefield(kind) and is_integer(n) and n > 0 ->
        [{kind, pred, n}]

      {:return_unblocked_attacker, n} when is_integer(n) and n > 0 ->
        [{:return_unblocked_attacker, :any, n}]

      _ ->
        []
    end)
  end

  @spec answer(Matching.unit_demand(), [Matching.unit_demand()]) :: {:ok, list()} | :error
  def answer(first, rest) do
    case Matching.find_disjoint_assignment([first | rest]) do
      {:ok, [chosen | _]} -> {:ok, chosen}
      :error -> :error
    end
  end

  @spec viable([term()], [Matching.unit_demand()]) :: [term()]
  def viable(candidates, rest) do
    Enum.filter(candidates, fn id -> Matching.disjoint_assignable?([{1, [id]} | rest]) end)
  end
end
