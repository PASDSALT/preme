defmodule Preme.Combat.TrampleTest do
  use ExUnit.Case, async: true
  alias Preme.Combat.Trample

  test "first lethal allocation agrees with enumerating every possible additional hit" do
    for toughness <- -1..6,
        marked <- 0..6,
        a <- 0..4,
        b <- 0..4,
        da <- [false, true],
        db <- [false, true],
        dt <- [false, true] do
      expected =
        Enum.find(0..6, fn n ->
          marked + a + b + n >= toughness or
            (da and a > 0) or (db and b > 0) or (dt and n > 0)
        end)

      assert Trample.required(toughness, marked, [{a, da}, {b, db}], dt) == expected
    end
  end
end
