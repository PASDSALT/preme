defmodule Preme.Effects.ZonePlanTest do
  use ExUnit.Case, async: true
  alias Preme.Effects.ZonePlan

  test "explicit control overrides the chooser, direct moves default to the effect controller" do
    for owner <- [:a, :b, :c], chooser <- [nil, :a, :b, :c], effect <- [:a, :b, :c] do
      assert ZonePlan.controller(owner, chooser, effect, :owner) == owner
      assert ZonePlan.controller(owner, chooser, effect, :controller) == effect
      assert ZonePlan.controller(owner, chooser, effect, nil) == (chooser || effect)
    end
  end

  test "departed tokens cannot move, library placement can reorder cards" do
    zones = [:battlefield, :exile, {:hand, :a}, {:library, :a}, {:graveyard, :a}]

    for from <- zones, to <- zones do
      assert ZonePlan.offer?(:token, from, to) == (from == :battlefield and to != from)
      assert ZonePlan.offer?(:card, from, to) == (from != to or to == {:library, :a})
    end
  end

  test "turn order groups the choices without reordering an owner's cards" do
    items = [a: 5, b: 1, c: 4, b: 3, a: 2]

    for order <- [[:a, :b, :c], [:b, :c, :a], [:c, :a, :b]] do
      assert ZonePlan.owner_order(items, order) ==
               for(pid <- order, {^pid, id} <- items, do: {pid, id})
    end
  end
end
