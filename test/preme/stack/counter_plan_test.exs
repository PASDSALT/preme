defmodule Preme.Stack.CounterPlanTest do
  use ExUnit.Case, async: true
  alias Preme.Stack.CounterPlan

  defp offer(pool, capacities, count) do
    ids = for {key, n} <- capacities, key in pool, n > 0, do: {key, n}

    candidates =
      ids
      |> Enum.group_by(fn {{id, _}, _} -> id end, fn {{_, kind}, n} -> {kind, n} end)
      |> Enum.map(fn {id, kinds} -> %{object_id: id, counters: Map.new(kinds)} end)

    {count, candidates}
  end

  test "a first answer spends exactly its share and leaves enough for the next demand" do
    a = {1, "a"}
    b = {1, "b"}
    c = {2, "a"}
    pools = [[], [a], [b], [c], [a, b], [a, c], [b, c], [a, b, c]]

    for x <- 0..2, y <- 0..2, z <- 0..2 do
      caps = %{a => x, b => y, c => z}
      allocations = for i <- 0..x, j <- 0..y, k <- 0..z, do: %{a => i, b => j, c => k}

      for p <- pools, q <- pools, n <- 1..2, m <- 1..2 do
        legal =
          for alloc <- allocations,
              Enum.sum(Map.values(alloc)) == n,
              Enum.all?(alloc, fn {id, v} -> v == 0 or id in p end),
              Enum.sum_by(q, &(caps[&1] - alloc[&1])) >= m,
              do: alloc

        {_, candidates} = first = offer(p, caps, n)
        last = offer(q, caps, m)
        assert CounterPlan.feasible?(CounterPlan.new([first, last])) == (legal != [])

        case CounterPlan.answer(first, CounterPlan.new([last])) do
          :error ->
            assert legal == []

          {:ok, answer} ->
            assert {:ok, ^n, triples} = CounterPlan.validate(answer, candidates, :any)

            spent =
              Map.new([a, b, c], fn {id, kind} = key -> {key, get_in(answer, [id, kind]) || 0} end)

            assert spent in legal
            assert length(triples) == Enum.count(spent, fn {_, v} -> v > 0 end)
        end
      end
    end
  end
end
