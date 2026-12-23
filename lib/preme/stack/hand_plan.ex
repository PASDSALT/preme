defmodule Preme.Stack.HandPlan do
  @moduledoc """
  Plans joint feasibility, payment ordering, and prompt witness answers for
  hand-based non-mana costs: ordinary discards, random discards, and reveals
  from hand (CR 601.2h, CR 602.2b, CR 701.20b–c).

  Because reveals execute in-place before cards leave the hand, reveals may
  share cards with each other and with discards (while still requiring distinct
  cards within any single reveal demand), whereas discard demands reserve
  mutually distinct cards. Random discards are deferred until after
  interactive choices and resolved only when payment commits.

  Used by `Preme.Stack.CastCost`, `Preme.Stack.CostCandidates`,
  `Preme.Stack.CostFeasibility`, `Preme.Stack.CostAssignment`, and
  `Preme.PaymentPlanner`.
  """
  alias Preme.CostSolver.Matching

  @typedoc """
  A hand-cost demand `{kind, count, candidate_ids}` where `kind` is `:discard`
  (covering both chosen and random discards) or `:reveal_from_hand`.
  """
  @type demand :: {:discard | :reveal_from_hand, non_neg_integer(), [term()]}

  @doc """
  Returns `true` when `kind` is a reveal-from-hand cost whose chosen cards
  remain in hand and may be reused by other hand costs.
  """
  @spec reusable?(atom()) :: boolean()
  def reusable?(kind), do: kind == :reveal_from_hand

  @doc """
  Combines remaining unprompted `interactive` costs with any `:discard_random`
  elements from the `original` cost list so mid-payment checks keep reserving
  cards for deferred random discards.
  """
  @spec remaining(list(), list()) :: list()
  def remaining(interactive, original), do: interactive ++ Enum.filter(original, &random?/1)

  @doc """
  Orders non-mana `costs` so all non-random costs precede `:discard_random`
  costs while preserving relative order within each group.
  """
  @spec payment_order(list()) :: list()
  def payment_order(costs) do
    {random, ordinary} = Enum.split_with(costs, &random?/1)
    ordinary ++ random
  end

  defp random?({:discard_random, _, _}), do: true
  defp random?(_), do: false

  @doc """
  Returns `true` if all hand `demands` can be simultaneously satisfied (disjoint
  cards across discards; distinct cards within each reveal).
  """
  @spec feasible?([demand()]) :: boolean()
  def feasible?(demands), do: match?({:ok, _}, solve(demands))

  @doc """
  Finds a witness card ID list for the current demand `first` that keeps all
  remaining hand demands `rest` simultaneously satisfiable. Returns
  `{:ok, chosen_ids}` or `:error`.
  """
  @spec answer(demand(), [demand()]) :: {:ok, list()} | :error
  def answer(first, rest) do
    case solve([first | rest]) do
      {:ok, [chosen | _]} -> {:ok, Enum.map(chosen, &elem(&1, 1))}
      :error -> :error
    end
  end

  # Tagging each reveal demand with its own pool index enforces distinctness
  # within that reveal while allowing overlap with other reveals and discards.
  defp solve(demands) do
    pools =
      Enum.with_index(demands, fn {kind, n, ids}, i ->
        group = if reusable?(kind), do: i, else: :reserved
        {n, Enum.map(ids, &{group, &1})}
      end)

    Matching.find_disjoint_assignment(pools)
  end
end
