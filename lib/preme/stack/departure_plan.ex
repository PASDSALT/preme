defmodule Preme.Stack.DeparturePlan do
  @moduledoc """
  Coordinates disjoint permanent selection for battlefield-leaving costs within
  a single payment (CR 601.2h, CR 602.2b).

  Because a permanent can leave the battlefield at most once during a payment,
  sacrifice, return-to-hand, permanent-exile, and return-unblocked-attacker
  costs share one disjoint matching problem via `Preme.CostSolver.Matching`.
  Interactive return prompts use `:return` for both return-to-hand and
  return-unblocked-attacker costs. Used by `Preme.Stack.CostDemands`,
  `Preme.Stack.CostFeasibility`, and `Preme.Stack.CostAssignment`.
  """
  alias Preme.CostSolver.Matching

  @doc """
  Guard matching battlefield-leaving cost tags (sacrifice, return, return to
  hand, and permanent exile).
  """
  defguard battlefield(kind) when kind in [:sacrifice, :return, :return_to_hand, :exile_permanent]

  @doc """
  Extracts positive-count battlefield-leaving cost elements from `costs`,
  normalizing `{:return_unblocked_attacker, n}` to
  `{:return_unblocked_attacker, :any, n}` and dropping unrelated cost elements.
  """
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

  @doc """
  Finds a witness selection for the current demand `first` such that all
  remaining battlefield-leaving demands `rest` still admit a disjoint
  assignment. Returns `{:ok, chosen}` or `:error`.
  """
  @spec answer(Matching.unit_demand(), [Matching.unit_demand()]) :: {:ok, list()} | :error
  def answer(first, rest) do
    case Matching.find_disjoint_assignment([first | rest]) do
      {:ok, [chosen | _]} -> {:ok, chosen}
      :error -> :error
    end
  end

  @doc """
  Filters single-object `candidates` to those that can satisfy a 1-permanent
  selection while still leaving a disjoint assignment for all remaining demands
  in `rest`.
  """
  @spec viable([term()], [Matching.unit_demand()]) :: [term()]
  def viable(candidates, rest) do
    Enum.filter(candidates, fn id -> Matching.disjoint_assignable?([{1, [id]} | rest]) end)
  end
end
