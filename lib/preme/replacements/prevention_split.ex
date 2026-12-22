defmodule Preme.Replacements.PreventionSplit do
  @moduledoc """
  CR 615.7. A finite shield over simultaneous damage. Identical single
  points with no competing replacement admit a trivial permutation.
  Even identical larger hits can leave different numbers of hits intact.
  """
  @type item :: {non_neg_integer(), %{event: %{amount: pos_integer()}}, [term()]}

  @spec decision([item()], pos_integer(), map() | nil) :: :skip | :automatic | :choose
  def decision(items, remaining, plain_sources \\ nil) do
    damage = Enum.sum_by(items, fn {_, sub, _} -> sub.event.amount end)

    cond do
      length(items) < 2 or damage <= remaining ->
        :skip

      interchangeable?(items) or (damage - remaining == 1 and plain_point?(items, plain_sources)) ->
        :automatic

      true ->
        :choose
    end
  end

  defp interchangeable?([{_, %{event: %{amount: 1}} = sub, []} | rest]),
    do: Enum.all?(rest, &match?({_, ^sub, []}, &1))

  defp interchangeable?(_), do: false

  # Player history records the source of combat damage. Object history
  # records every source. Only plain noncombat player damage can lose
  # source identity, and only with no observer and one point left.
  defp plain_point?(_, nil), do: false

  defp plain_point?(items, sources) do
    keys =
      for {_,
           %{
             event: %{
               target: {:player, pid},
               combat?: false,
               source_id: id,
               excess: 0,
               deathtouch?: false
             },
             applied: []
           }, []} <- items,
          {:ok, key} <- [Map.fetch(sources, id)],
          do: {pid, key}

    length(keys) == length(items) and length(Enum.uniq(keys)) == 1
  end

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
