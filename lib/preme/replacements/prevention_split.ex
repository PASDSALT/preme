defmodule Preme.Replacements.PreventionSplit do
  @moduledoc """
  Allocation analysis and answer validation for a finite prevention shield
  covering simultaneous damage events (CR 615.7), used by `Preme.Replacements`.

  When a finite shield has less capacity than the combined simultaneous damage
  it applies to, the affected player normally chooses how to divide the
  prevented points across those hits. Two provably outcome-equivalent cases are
  automated without prompting:

  - Identical 1-point hits with no other competing replacement effects (any
    permutation leaves the same remaining hits; note that larger identical hits
    still require a choice because different splits leave different numbers of
    hits intact).
  - Exactly 1 unprevented point remaining across plain noncombat player hits
    with indistinguishable public sources and no active observers.
  """

  @typedoc """
  One simultaneous damage hit matched by a finite prevention shield:
  `{item_idx, sub, remaining_candidates}` where `item_idx` is its index in the
  plan, `sub` carries the `DealDamage` event, and `remaining_candidates` lists
  any other applicable replacement or prevention effects on that hit.
  """
  @type item :: {non_neg_integer(), %{event: %{amount: pos_integer()}}, [term()]}

  @doc """
  Decides whether a finite shield with `remaining` points covering `items`
  needs a player split choice (`:choose`), can be assigned deterministically in
  hit order (`:automatic`), or does not require splitting (`:skip`, when fewer
  than two hits match or total damage is at most `remaining`).

  When provided, `plain_sources` maps object IDs to public characteristic tuples
  only if no hidden cards or active observers can distinguish which source dealt
  the single unprevented point.
  """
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

  # Player damage history records combat damage sources, and object damage
  # history records every source. Only plain noncombat damage to a player can
  # discard source identity, and only when no observer exists and 1 point remains.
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

  @doc """
  Validates a `:choose_prevention_split` answer map (`%{entry_index => amount}`)
  against `meta` (`:eff_id`, `:total_to_prevent`, `:entries`).

  Verifies that every key is a valid entry index, every allocation is a
  non-negative integer bounded by its hit's damage, and all allocations sum to
  the shield's required prevention total. Returns
  `{:ok, %{{eff_id, item_idx} => prevented_amount}}` or
  `{:error, {:invalid_prevention_split, answer}}`.
  """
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
