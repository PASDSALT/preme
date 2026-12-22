defmodule Preme.Stack.TapPlanTest do
  use ExUnit.Case, async: true

  alias Preme.Stack.TapPlan

  defp subsets([]), do: [[]]

  defp subsets([id | rest]) do
    smaller = subsets(rest)
    smaller ++ Enum.map(smaller, &[id | &1])
  end

  defp inventories do
    values = [nil, -1, 0, 1, 2]

    for a <- values, b <- values, c <- values do
      for {id, p} <- [{1, a}, {2, b}, {3, c}], not is_nil(p), do: %{object_id: id, power: p}
    end
  end

  test "offers allow exactly the distinct subsets whose signed powers meet the threshold" do
    for candidates <- inventories(), minimum <- 0..5 do
      offer = TapPlan.crew(candidates, minimum)

      legal =
        for chosen <- subsets(candidates),
            Enum.sum_by(chosen, & &1.power) >= minimum,
            do: Enum.map(chosen, & &1.object_id)

      assert TapPlan.check_crew(offer) == :ok == (legal != [])

      for ids <- subsets([1, 2, 3]) do
        assert TapPlan.valid_crew?(offer, Enum.reverse(ids)) == ids in legal
      end

      for bad <- [[1, 1], [4], [1 | :tail], nil, :cancel],
          do: refute(TapPlan.valid_crew?(offer, bad))
    end
  end

  test "two fixed taps and crew agree with exhaustive assignment in either prompt order" do
    pools = subsets([1, 2, 3])

    for candidates <- inventories(), minimum <- 0..3 do
      offer = TapPlan.crew(candidates, minimum)

      crews =
        for chosen <- subsets(candidates),
            Enum.sum_by(chosen, & &1.power) >= minimum,
            do: Enum.map(chosen, & &1.object_id)

      for a <- pools, b <- pools do
        solutions =
          for x <- a,
              y <- b,
              x != y,
              crew <- crews,
              x not in crew,
              y not in crew,
              do: {x, y, crew}

        first = {1, a}
        rest = [{1, b}]
        taps = [first | rest]
        assert TapPlan.feasible?(TapPlan.new(taps, offer, nil)) == (solutions != [])
        tap_answer = TapPlan.answer(TapPlan.new(rest, offer, first))
        crew_answer = TapPlan.answer(TapPlan.new(taps, nil, offer))

        if solutions == [] do
          assert {tap_answer, crew_answer} == {:error, :error}
        else
          assert {:ok, [chosen]} = tap_answer
          assert {:ok, crew} = crew_answer

          assert Enum.any?(solutions, fn {x, _, ids} -> x == chosen and ids == Enum.sort(crew) end)
        end
      end
    end
  end

  test "candidate order breaks ties for fixed taps and a second crew is unsupported" do
    assert TapPlan.answer(TapPlan.new([], nil, {1, [3, 1]})) == {:ok, [3]}
    offer = TapPlan.crew([%{object_id: 1, power: 3}], 1)
    assert TapPlan.new([], offer, offer) == :multiple
  end
end
