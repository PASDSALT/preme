defmodule Preme.Stack.CastChoiceTest do
  use ExUnit.Case, async: true
  alias Preme.Stack.CastChoice

  test "positions disambiguate plans and tagged answers must agree with the position" do
    for a <- [:normal, :alternate], b <- [:normal, :alternate], c <- [:normal, :alternate] do
      plans = Enum.with_index([a, b, c], &%{using: &1, source: &2})

      for {plan, index} <- Enum.with_index(plans) do
        assert CastChoice.plan(plans, index) == {:ok, plan}
        assert CastChoice.plan(plans, {plan.using, index}) == {:ok, plan}
        assert CastChoice.plan(plans, {:other, index}) == {:error, :invalid_cast_plan}

        if Enum.count([a, b, c], &(&1 == plan.using)) == 1 do
          assert CastChoice.plan(plans, plan.using) == {:ok, plan}
        else
          assert CastChoice.plan(plans, plan.using) == {:error, :ambiguous_cast_plan}
        end
      end

      for bad <- [-1, 3, :other, 1.0, {c, -1}, {a, 0.0}, [a]] do
        assert CastChoice.plan(plans, bad) == {:error, :invalid_cast_plan}
      end
    end
  end

  test "repeated refresh never retargets retired positions or conflates duplicates" do
    a = %{using: :alternative, life: 1}
    b = %{using: :alternative, life: 4}
    c = %{using: :normal}
    slots = CastChoice.refresh([a, b, a], [c, a, b])
    assert slots == [a, b, nil, c]
    assert CastChoice.plan(slots, :alternative) == {:error, :ambiguous_cast_plan}
    slots = CastChoice.refresh(slots, [c, b])
    assert slots == [nil, b, nil, c]
    assert CastChoice.plan(slots, :alternative) == {:ok, b}
    slots = CastChoice.refresh(slots, [b, a, c])
    assert slots == [nil, b, nil, c, a]

    for reply <- [0, 2, {:alternative, 0}, {:alternative, 2}] do
      assert CastChoice.plan(slots, reply) == {:error, :invalid_cast_plan}
    end

    assert CastChoice.plan(slots, 4) == {:ok, a}
  end

  test "filtered additional options retain original indices and first matching names" do
    all = [%{id: :decline, index: 0}, %{id: :pay, index: 1}, %{id: :pay, index: 2}]

    for a <- [[], [0]], b <- [[], [1]], c <- [[], [2]] do
      indices = a ++ b ++ c
      options = Enum.map(indices, &Enum.at(all, &1))

      for index <- 0..2 do
        expected =
          if index in indices,
            do: {:ok, Enum.at(all, index)},
            else: {:error, :invalid_additional_cost_choice}

        assert CastChoice.additional(options, index) == expected
      end

      for option <- Enum.uniq_by(options, & &1.id) do
        assert CastChoice.additional(options, option.id) == {:ok, option}
      end

      for bad <- [-1, 3, :other, 1.0, {:pay, 1}] do
        assert CastChoice.additional(options, bad) == {:error, :invalid_additional_cost_choice}
      end
    end
  end
end
