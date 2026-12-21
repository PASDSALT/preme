defmodule Preme.Stack.ResourcePlan do
  @moduledoc """
  Each life or energy payment needs a minimum balance at the start of
  its activation. Check that minimum before applying net changes, even
  when the cost is refunded during resolution. Keys identify both the
  player and the resource.
  """
  @type balances :: %{{term(), :life | :energy} => integer()}

  @spec require_balance(balances(), {term(), :life | :energy}, integer()) :: balances()
  def require_balance(acc, key, amount), do: Map.update(acc, key, amount, &max(&1, amount))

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
