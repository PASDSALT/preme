defmodule Preme.Stack.ManaReplay do
  @moduledoc """
  Replay mana from a chronological activation log without running effects
  or choosing new units. Tap gains precede the initial payment. Each
  resolution payment is preceded by its own gains. Only after the last
  spend may the remaining effect gains be used.
  """
  alias Preme.{Events, ManaPool, ManaCost}

  def pools(players), do: Map.new(players, fn {pid, p} -> {pid, p.mana_pool} end)

  def replay(init_pools, chron, kept_indices) do
    chron
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, init_pools}, fn {entry, idx}, {:ok, pools} ->
      if MapSet.member?(kept_indices, idx) do
        apply_entry(pools, entry)
      else
        {:cont, {:ok, pools}}
      end
    end)
  end

  defp apply_entry(pools, entry) do
    pools = add_gains(pools, Map.get(entry, :tap_mana_gains, []))

    payments = [{[], [Map.get(entry, :mana_spend)]} | Map.get(entry, :resolution_payments, [])]

    result =
      Enum.reduce_while(payments, {:ok, pools}, fn {gains, spends}, {:ok, acc} ->
        spend(add_gains(acc, gains), spends) |> continue_replay()
      end)

    case result do
      {:ok, paid} ->
        next = add_gains(paid, Map.get(entry, :effect_mana_gains, []))
        {:cont, {:ok, next}}

      :error ->
        {:halt, :error}
    end
  end

  def spend(pools, spends) do
    Enum.reduce_while(spends, {:ok, pools}, fn spend, {:ok, acc} ->
      spend_one(acc, spend) |> continue_replay()
    end)
  end

  defp continue_replay(:error), do: {:halt, :error}
  defp continue_replay(result), do: {:cont, result}

  defp add_gains(pools, gains) do
    Enum.reduce(gains, pools, fn %{player_id: pid, counts: counts, units: added_units}, acc ->
      Map.update!(acc, pid, &add_gain(&1, counts, added_units))
    end)
  end

  defp add_gain(%ManaPool{mana: mana, units: units}, counts, added_units) do
    next_mana =
      Enum.reduce(counts, mana, fn {mt, amt}, acc ->
        Map.update!(acc, mt, &(&1 + amt))
      end)

    %ManaPool{mana: next_mana, units: units ++ added_units}
  end

  defp spend_one(pools, nil), do: {:ok, pools}

  defp spend_one(pools, %Events.SpendMana{player_id: pid} = event) do
    case ManaPool.replay_spend(pools[pid], event.allocation, event.spent_units) do
      {:ok, next} -> {:ok, Map.put(pools, pid, next)}
      {:error, _} -> :error
    end
  end

  # Saved activations predating exact unit records.
  defp spend_one(
         pools,
         %{
           player_id: pid,
           allocation: alloc,
           prefer_tags: prefer_tags,
           spend_context: spend_ctx,
           spent_tags: expected_tags
         } = spend
       ) do
    pool = Map.fetch!(pools, pid)
    expected_effects = Map.get(spend, :spent_effects, [])
    prefer_units = Map.get(spend, :prefer_units)

    case ManaPool.spend_tracked_with_effects(
           pool,
           alloc,
           prefer_tags,
           spend_ctx,
           prefer_units
         ) do
      {:ok, next_pool, actual_tags, actual_effects} ->
        if Enum.sort(actual_tags) == Enum.sort(expected_tags) and
             Enum.sort(actual_effects) == Enum.sort(expected_effects) do
          {:ok, Map.put(pools, pid, next_pool)}
        else
          :error
        end

      {:error, _} ->
        :error
    end
  end

  def gains(nil, _after_players), do: {[], false}

  def gains(before_pools, after_players) do
    Enum.reduce(after_players, {[], false}, fn {pid, after_p}, {gains_acc, dec_acc} ->
      before_pool = Map.fetch!(before_pools, pid)
      {counts, count_dec?} = diff_mana_counts(before_pool.mana, after_p.mana_pool.mana)
      added_units = after_p.mana_pool.units -- before_pool.units
      removed_units? = before_pool.units -- after_p.mana_pool.units != []
      next_dec? = dec_acc or count_dec? or removed_units?

      if map_size(counts) > 0 or added_units != [] do
        {[%{player_id: pid, counts: counts, units: added_units} | gains_acc], next_dec?}
      else
        {gains_acc, next_dec?}
      end
    end)
  end

  defp diff_mana_counts(before_mana, after_mana) do
    Enum.reduce(ManaCost.mana_types(), {%{}, false}, fn mt, {acc, dec?} ->
      delta = Map.fetch!(after_mana, mt) - Map.fetch!(before_mana, mt)

      cond do
        delta > 0 -> {Map.put(acc, mt, delta), dec?}
        delta < 0 -> {acc, true}
        true -> {acc, dec?}
      end
    end)
  end
end
