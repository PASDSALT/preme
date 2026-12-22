defmodule Preme.Replacements.PreventionSplit do
  @moduledoc """
  CR 615.7. A finite shield over simultaneous damage. Only identical
  single points with no competing replacement admit a trivial permutation.
  Even identical larger hits can leave different numbers of hits intact.
  """
  @type item :: {non_neg_integer(), %{event: %{amount: pos_integer()}}, [term()]}

  @spec decision([item()], pos_integer()) :: :skip | :automatic | :choose
  def decision(items, remaining) do
    cond do
      length(items) < 2 or Enum.sum_by(items, fn {_, sub, _} -> sub.event.amount end) <= remaining ->
        :skip

      interchangeable?(items) ->
        :automatic

      true ->
        :choose
    end
  end

  defp interchangeable?([{_, %{event: %{amount: 1}} = sub, []} | rest]),
    do: Enum.all?(rest, &match?({_, ^sub, []}, &1))

  defp interchangeable?(_), do: false

  @spec validate(map(), term()) :: {:ok, map()} | {:error, {:invalid_prevention_split, term()}}
  def validate(
        %{eff_id: eff_id, total_to_prevent: expected_total, entries: entries},
        answer
      )
      when is_map(answer) do
    valid_indices = MapSet.new(entries, & &1.index)

    with true <- Enum.all?(Map.keys(answer), &MapSet.member?(valid_indices, &1)),
         {:ok, splits, sum} <- collect_prevention_split_allocations(entries, eff_id, answer),
         true <- sum == expected_total do
      {:ok, splits}
    else
      _ -> {:error, {:invalid_prevention_split, answer}}
    end
  end

  def validate(_meta, answer),
    do: {:error, {:invalid_prevention_split, answer}}

  defp collect_prevention_split_allocations(entries, eff_id, answer) do
    Enum.reduce_while(entries, {:ok, %{}, 0}, fn entry, {:ok, acc, sum} ->
      val = Map.get(answer, entry.index, 0)

      if is_integer(val) and val >= 0 and val <= entry.amount do
        {:cont, {:ok, Map.put(acc, {eff_id, entry.item_idx}, val), sum + val}}
      else
        {:halt, :error}
      end
    end)
  end
end
