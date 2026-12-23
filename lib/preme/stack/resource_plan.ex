defmodule Preme.Stack.ResourcePlan do
  @moduledoc """
  Pure life- and energy-balance verifier for partial CR 734.1 rollback
  (CR 119.4, CR 107.14), called by `Preme.Stack.ManaRollback` and
  `Preme.Stack.PaymentResources`.

  Each activation entry carries a `:resource_requirements` watermark map and a
  net `:resource_changes` map keyed by `{player_id, :life | :energy}`. Checking
  requirements before applying net deltas ensures a cost refunded during
  resolution still required enough balance up front.
  """

  @typedoc "Map from `{player_id, :life | :energy}` keys to integer balances, minimums, or deltas."
  @type balances :: %{{term(), :life | :energy} => integer()}

  @doc """
  Records that `key` needs a starting balance of at least `amount`, preserving
  the greatest requirement already recorded in `acc`.
  """
  @spec require_balance(balances(), {term(), :life | :energy}, integer()) :: balances()
  def require_balance(acc, key, amount), do: Map.update(acc, key, amount, &max(&1, amount))

  @doc """
  Simulates `entries` in chronological order from starting `balances`, applying
  only entries whose 0-based index is in `kept`.

  Returns `true` if every retained entry's `:resource_requirements` are met
  before its `:resource_changes` are applied, or `false` otherwise.
  """
  @spec payable?(balances(), [map()], MapSet.t(non_neg_integer())) :: boolean()
  def payable?(balances, entries, kept) do
    entries
    |> Enum.with_index()
    |> Enum.reduce_while(balances, fn {entry, i}, current ->
      if MapSet.member?(kept, i), do: apply_entry(current, entry), else: {:cont, current}
    end)
    |> is_map()
  end

  defp apply_entry(current, entry) do
    needs = Map.get(entry, :resource_requirements, %{})

    if Enum.all?(needs, fn {key, need} -> Map.fetch!(current, key) >= need end) do
      changes = Map.get(entry, :resource_changes, %{})
      {:cont, Map.merge(current, changes, fn _, a, b -> a + b end)}
    else
      {:halt, :unpayable}
    end
  end
end
