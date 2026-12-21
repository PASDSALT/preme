defmodule Preme.Stack.ResourcePlanTest do
  use ExUnit.Case, async: true
  alias Preme.Stack.ResourcePlan

  @key {:a, :energy}
  @histories [[1], [-1], [-2, 2], [1, -2], [-1, 1, -2], [-1, 2, -1]]

  defp summarize(steps) do
    {needs, delta} =
      Enum.reduce(steps, {%{}, 0}, fn change, {needs, net} ->
        next = net + change
        needs = if change < 0, do: ResourcePlan.require_balance(needs, @key, -next), else: needs
        {needs, next}
      end)

    %{resource_requirements: needs, resource_changes: %{@key => delta}}
  end

  test "summaries preserve every intermediate payment even if refunded" do
    for a <- @histories, b <- @histories, c <- @histories, initial <- 0..4, mask <- 0..7 do
      entries = [a, b, c]
      kept = for i <- 0..2, Bitwise.band(mask, Bitwise.bsl(1, i)) != 0, into: MapSet.new(), do: i
      steps = for {part, i} <- Enum.with_index(entries), i in kept, step <- part, do: step
      expected = Enum.all?(Enum.scan(steps, initial, &+/2), &(&1 >= 0))

      assert ResourcePlan.payable?(%{@key => initial}, Enum.map(entries, &summarize/1), kept) ==
               expected
    end
  end

  test "neither life nor another player's energy can pay an energy requirement" do
    balances = %{@key => 0, {:a, :life} => 3, {:b, :energy} => 3}
    refute ResourcePlan.payable?(balances, [summarize([-1, 1])], MapSet.new([0]))
  end
end
