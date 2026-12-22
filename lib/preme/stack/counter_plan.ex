defmodule Preme.Stack.CounterPlan do
  @moduledoc """
  CR 122.1 and 601.2h. Each object and counter kind has one remaining
  capacity shared by all removal costs, including unrestricted costs.
  """
  alias Preme.CostSolver.Capacity
  @type offer :: {non_neg_integer(), [map()]}
  @type t :: {[Capacity.unit_demand()], map()}

  @spec new([offer()]) :: t()
  def new(offers) do
    Enum.map_reduce(offers, %{}, fn {total, candidates}, caps ->
      {keys, next} = buckets(candidates, caps)
      {{total, keys}, next}
    end)
  end

  @spec feasible?(t()) :: boolean()
  def feasible?({demands, caps}), do: Capacity.capacitated_assignable?(demands, caps)

  @spec answer(offer(), t()) :: {:ok, map()} | :error
  def answer({total, candidates}, {rest, caps}) do
    {keys, all} = buckets(candidates, caps)

    case Capacity.find_capacitated_assignment([{total, keys} | rest], all) do
      {:ok, [first | _]} -> {:ok, counter_buckets_to_prompt_answer(first)}
      :error -> :error
    end
  end

  defp counter_buckets_to_prompt_answer(bucket_alloc) do
    Enum.reduce(bucket_alloc, %{}, fn {{oid, kind}, amt}, acc ->
      Map.update(acc, oid, %{kind => amt}, &Map.put(&1, kind, amt))
    end)
  end

  def validate(allocation, candidates, counter_kind) do
    cands_by_oid = Map.new(candidates, fn c -> {c.object_id, c} end)

    Enum.reduce_while(allocation, {:ok, 0, []}, fn {oid, spec}, {:ok, sum, triples} ->
      accumulate_counter_removal_entry(oid, spec, cands_by_oid, counter_kind, sum, triples)
    end)
  end

  defp accumulate_counter_removal_entry(oid, spec, cands_by_oid, counter_kind, sum, triples) do
    with %{counters: avail_map} <- Map.get(cands_by_oid, oid),
         {:ok, kind_pairs} <- normalize_object_counter_removal(spec, avail_map, counter_kind) do
      added_sum = Enum.reduce(kind_pairs, 0, fn {_k, a}, acc -> acc + a end)
      new_triples = Enum.map(kind_pairs, fn {k, a} -> {oid, k, a} end)
      {:cont, {:ok, sum + added_sum, new_triples ++ triples}}
    else
      _ -> {:halt, :error}
    end
  end

  defp normalize_object_counter_removal(kind_map, avail_map, _counter_kind)
       when is_map(kind_map) and not is_struct(kind_map) do
    Enum.reduce_while(kind_map, {:ok, []}, fn {k, amt}, {:ok, acc} ->
      avail = Map.get(avail_map, k, 0)

      cond do
        not is_binary(k) -> {:halt, :error}
        not (is_integer(amt) and amt >= 0 and amt <= avail) -> {:halt, :error}
        amt == 0 -> {:cont, {:ok, acc}}
        true -> {:cont, {:ok, [{k, amt} | acc]}}
      end
    end)
  end

  defp normalize_object_counter_removal(amt, avail_map, counter_kind)
       when is_integer(amt) and amt >= 0 do
    cond do
      amt == 0 ->
        {:ok, []}

      is_binary(counter_kind) and amt <= Map.get(avail_map, counter_kind, 0) ->
        {:ok, [{counter_kind, amt}]}

      counter_kind == :any and map_size(avail_map) == 1 ->
        [{only_k, avail}] = Map.to_list(avail_map)
        if amt <= avail, do: {:ok, [{only_k, amt}]}, else: :error

      true ->
        :error
    end
  end

  defp normalize_object_counter_removal(_other, _avail_map, _counter_kind), do: :error

  def buckets(cands, cap_acc \\ %{}) do
    {buckets_rev, next_caps} =
      Enum.reduce(cands, {[], cap_acc}, fn %{object_id: oid, counters: c_map}, acc ->
        add_object_counter_buckets(oid, c_map, acc)
      end)

    {Enum.reverse(buckets_rev), next_caps}
  end

  defp add_object_counter_buckets(oid, c_map, {bs, caps}) do
    Enum.reduce(c_map, {bs, caps}, fn {k, avail}, {b_in, c_in} ->
      key = {oid, k}
      {[key | b_in], Map.put(c_in, key, avail)}
    end)
  end
end
