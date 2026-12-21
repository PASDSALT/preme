defmodule Preme.ManaUnitsTest do
  use ExUnit.Case, async: true
  alias Preme.ManaUnits

  test "each recorded unit must exist and ordinary spending cannot consume an unspent unit" do
    red = %{type: :R, tag: :first}
    blue = %{type: :U, tag: :second}
    units = [red, blue, red]

    for r <- 0..3, u <- 0..2, remaining_r <- 0..3, remaining_u <- 0..2 do
      spent = List.duplicate(red, r) ++ List.duplicate(blue, u)
      result = ManaUnits.remaining(units, spent, %{R: remaining_r, U: remaining_u})

      if r <= 2 and u <= 1 and remaining_r >= 2 - r and remaining_u >= 1 - u do
        expect = List.duplicate(blue, 1 - u) ++ List.duplicate(red, 2 - r)
        assert {:ok, left} = result
        assert Enum.frequencies(left) == Enum.frequencies(expect)
      else
        assert result == :error
      end
    end

    assert {:ok, [^blue, ^red]} = ManaUnits.remaining(units, [red], %{U: 1, R: 1})
  end

  test "same-color mana with different restrictions, tags or snow status cannot substitute" do
    unit = %{type: :R, restriction: :artifact, tag: :first, snow_source?: true}

    for change <- [tag: :second, restriction: nil, snow_source?: false] do
      different = Map.merge(unit, Map.new([change]))
      assert :error = ManaUnits.remaining([unit], [different], %{R: 0})
    end
  end
end
