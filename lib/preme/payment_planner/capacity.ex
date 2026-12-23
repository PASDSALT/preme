defmodule Preme.PaymentPlanner.Capacity do
  @moduledoc """
  Optimistic mana-supply upper bound for `Preme.PaymentPlanner.Helpers.shortage?/5`.

  Computes a sound over-approximation of total and per-mana-type supply from
  the player's current mana pool plus probed mana abilities so impossible search
  branches can be pruned without missing a valid payment:

    * Ignores activation conditions, CR 106.6 spending restrictions, and
      competition across unrelated costs.
    * Credits each ability's maximum yield across all producible colors
      simultaneously, subtracting only the minimum mana input from `:total`
      (because filters can convert colors).
    * Requires `Preme.PaymentPlanner.Independence.stable_inventory?/4` and
      unchanging delve graveyard supply before returning a finite bound;
      returns `:unknown` whenever any ability cannot be bounded safely.
  """

  alias Preme.Effects.VM
  alias Preme.IR.Eval
  alias Preme.ManaPool
  alias Preme.PaymentPlanner.Independence
  alias Preme.Zones

  @doc """
  Returns an optimistic supply map (`%{total: n, :W => ..., ...}`) for `pid`
  from the current mana pool and `entries`, or `:unknown` if any source cannot
  be safely upper-bounded.

  Non-tap abilities are processed before tap abilities so `tap_bonus` can avoid
  double-counting objects already credited to standalone sacrifice or discard
  abilities.
  """
  def upper(state, pid, spec, entries) do
    if entries == [] or
         (Independence.stable_inventory?(state, pid, spec.snapshot, entries) and
            fixed_helpers?(spec, entries)) do
      entries
      |> Enum.sort_by(fn {_, entry} -> :tap in entry.ability.cost end)
      |> Enum.reduce_while(%{}, &collect(&1, &2, state, pid, spec.snapshot))
      |> total(state.players[pid].mana_pool)
    else
      :unknown
    end
  end

  # Under delve (CR 702.66), a sacrifice or discard can move another card into
  # the graveyard and increase available delve payments.
  defp fixed_helpers?(%{helpers: %{has_delve?: true}}, entries),
    do: Enum.all?(entries, fn {_, entry} -> entry.ability.cost == [:tap] end)

  defp fixed_helpers?(_, _), do: true

  defp collect({{id, _}, entry}, acc, state, pid, snapshot) do
    ab = entry.ability

    case production(state, pid, id, snapshot.chars[id], ab.effect) do
      {:ok, [_ | _] = production} ->
        bound =
          Enum.reduce(production, %{}, fn {_, pool}, found -> maxima(found, supply(pool)) end)

        {mana, costs} = Enum.split_with(ab.cost, &match?({:mana, _}, &1))
        net = Map.update!(bound, :total, &max(0, &1 - minimum_input(mana)))
        charge(acc, id, costs, net, %{state: state, pid: pid, entry: entry})

      _ ->
        {:halt, :unknown}
    end
  end

  # Count at most one unit per input symbol, including `{2/X}` (CR 107.4e).
  # Filters can convert colors, so subtract minimum input only from `:total`.
  defp minimum_input([{:mana, cost}]) when is_map(cost) do
    cost |> Map.delete(:X) |> Map.values() |> Enum.sum()
  end

  defp minimum_input(_), do: 0

  defp charge(acc, id, costs, bound, ctx) do
    cond do
      :tap not in costs ->
        consume(acc, id, costs, bound, ctx)

      ctx.state.objects[id].tapped? ->
        {:cont, acc}

      true ->
        case tap_bonus(acc, List.delete(costs, :tap), bound, ctx) do
          :unknown -> {:halt, :unknown}
          extra -> {:cont, credit(acc, {:tap, id}, extra)}
        end
    end
  end

  defp consume(acc, id, [{kind, :self}], bound, _) when kind in [:sacrifice, :discard],
    do: {:cont, credit(acc, {:leave, id}, bound)}

  defp consume(acc, _, [{kind, pred, n}], bound, ctx)
       when kind in [:sacrifice, :discard] and is_integer(n) and n > 0 do
    ids = candidates(ctx, kind, pred)

    if n == 1 do
      {:cont, Enum.reduce(ids, acc, &credit(&2, {:leave, &1}, bound))}
    else
      uses = div(length(ids), n)
      scaled = Map.new(bound, fn {k, v} -> {k, v * uses} end)
      {:cont, credit(acc, {:consume, Enum.sort(ids), n}, scaled)}
    end
  end

  defp consume(_, _, _, _, _), do: {:halt, :unknown}

  # Non-tap sacrifice/discard abilities already credited each eligible object
  # once under `{:leave, id}`. A tap that also consumes one of those objects
  # can add at most the surplus over the least valuable eligible object, per
  # color and total.
  defp tap_bonus(acc, [{kind, pred, 1}], bound, ctx) when kind in [:sacrifice, :discard] do
    ids = candidates(ctx, kind, pred)

    Map.new(bound, fn {key, amount} ->
      minimum =
        Enum.reduce(ids, amount, fn id, n ->
          min(n, get_in(acc, [{:leave, id}, key]) || 0)
        end)

      {key, amount - minimum}
    end)
  end

  defp tap_bonus(_, [], bound, _), do: bound
  defp tap_bonus(_, [{:remove_counters, :self, _, _}], bound, _), do: bound
  defp tap_bonus(_, _, _, _), do: :unknown

  defp credit(acc, key, bound), do: Map.update(acc, key, bound, &maxima(&1, bound))

  defp candidates(ctx, kind, pred) do
    zone = if kind == :discard, do: {:hand, ctx.pid}, else: :battlefield

    case ctx.entry.outcomes do
      [%{object_costs: [%{candidates: ids}]} | _] ->
        if Independence.fixed_predicate?(pred), do: ids, else: Zones.ids(ctx.state, zone)

      _ ->
        Zones.ids(ctx.state, zone)
    end
  end

  defp production(state, pid, id, chars, {:seq, ops}) do
    case Enum.reject(ops, &life_effect?/1) do
      [op] -> production(state, pid, id, chars, op)
      _ -> :unknown
    end
  end

  defp production(
         state,
         pid,
         id,
         chars,
         {op, types, {:count, {:objects_in, :battlefield, pred}} = expr}
       ) do
    with true <- Independence.fixed_predicate?(pred),
         {:ok, n} <-
           Eval.eval_int_checked(state, expr, %{controller_id: pid, source_object_id: id}) do
      VM.tap_production(state, pid, id, chars, {op, types, n})
    end
  end

  defp production(state, pid, id, chars, effect),
    do: VM.tap_production(state, pid, id, chars, effect)

  @doc """
  Returns `true` if `op` is a constant controller-only damage or life-change
  instruction that can accompany a mana-producing tap without altering mana
  production or battlefield permanents.
  """
  def life_effect?({:deal_damage, :controller, n}), do: is_integer(n)
  def life_effect?({:change_life, _, :controller, n}), do: is_integer(n)
  def life_effect?(_), do: false

  defp supply(pool), do: Map.put(ManaPool.non_zero_map(pool), :total, ManaPool.total(pool))
  defp maxima(a, b), do: Map.merge(a, b, fn _, x, y -> max(x, y) end)
  defp total(:unknown, _), do: :unknown

  defp total(bounds, pool) do
    initial = supply(pool)

    Enum.reduce(Map.values(bounds), initial, fn supply, acc ->
      Map.merge(acc, supply, fn _, x, y -> x + y end)
    end)
  end
end
