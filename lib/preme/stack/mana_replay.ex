defmodule Preme.Stack.ManaReplay do
  @moduledoc """
  Deterministic mana-pool replay for partial CR 734.1 rollback, invoked by
  `Preme.Stack.ManaRollback`.

  Replays mana gains and spends directly from a chronological activation log
  without re-running effects or substituting different mana units. Within each
  retained activation entry, replay enforces four ordered stages:

    1. Tap-cost mana gains (`:tap_mana_gains`) are added before the initial
       cost payment.
    2. The initial cost spend (`:mana_spend`) is applied.
    3. Each resolution-time `{gains, spends}` pair (`:resolution_payments`)
       adds the mana produced before that payment and then applies its spends
       (CR 608.2g).
    4. Remaining post-spend gains (`:effect_mana_gains`) are added only after
       all spends in the entry succeed, so later gains cannot retroactively fund
       earlier spends.
  """
  alias Preme.{Events, ManaPool, ManaCost}

  @doc "Extracts a `%{player_id => Preme.ManaPool.t()}` snapshot from `players`."
  def pools(players), do: Map.new(players, fn {pid, p} -> {pid, p.mana_pool} end)

  @doc """
  Replays the entries in chronological log `chron` whose 0-based indices belong
  to `kept_indices`, starting from `init_pools`.

  Returns `{:ok, final_pools}` if every retained spend succeeds with its exact
  recorded units, tags, and on-spend effects, or `:error` if any spend fails.
  """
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
        # Only expose post-spend effect mana after every spend in this entry succeeds.
        next = add_gains(paid, Map.get(entry, :effect_mana_gains, []))
        {:cont, {:ok, next}}

      :error ->
        {:halt, :error}
    end
  end

  @doc """
  Applies a sequence of spend records (`nil`, `%Preme.Events.SpendMana{}`, or
  legacy serialized spend maps) to `pools`, halting with `:error` on the first
  unsatisfied spend.
  """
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

  # Legacy serialized activations predating exact unit lists; fall back to
  # tracked spending and verify that both spent tags and spent effects match.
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

  @doc """
  Diffs `before_pools` (or `nil`) against `after_players`, returning
  `{gains, decreased?}`.

  Each element of `gains` records positive mana-type count increases and added
  tracked units for one player (`%{player_id: pid, counts: map, units: list}`).
  `decreased?` is `true` if any mana count fell or any unit disappeared, which
  `Preme.Stack.ManaRollback` uses to flag unexpected non-spend mana loss as
  non-reversible.
  """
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
