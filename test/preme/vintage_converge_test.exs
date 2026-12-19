defmodule Preme.VintageConvergeTest do
  use ExUnit.Case, async: true
  import Preme.Test.ColorEntry

  for {name, payment, n, size} <- [
        {"Crystalline Crawler", %{U: 1, B: 2, C: 1}, 2, {3, 3}},
        {"Rancorous Archaic", %{C: 5}, 0, {2, 2}},
        {"Springmantle Cleric", %{W: 1, U: 1, B: 1, R: 1, G: 1}, 5, {7, 8}},
        {"Tajuru Stalwart", %{G: 3}, 1, {1, 2}},
        {"Woodland Wanderer", %{G: 1, R: 1, W: 1, C: 1}, 3, {5, 5}}
      ] do
    test "#{name} counts the colors spent on the entire cost" do
      expected = if unquote(n) == 0, do: %{}, else: %{"+1/+1" => unquote(n)}
      cast(unquote(name), unquote(Macro.escape(payment)), expected, unquote(size))
    end
  end

  test "Skyrider Elf counts the colors spent on X together with green and blue" do
    cast("Skyrider Elf", %{G: 2, U: 1, B: 1, R: 1}, %{"+1/+1" => 4}, {4, 4}, 3)
  end
end
