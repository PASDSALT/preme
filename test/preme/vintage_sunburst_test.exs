defmodule Preme.VintageSunburstTest do
  use ExUnit.Case, async: true
  import Preme.Test.ColorEntry

  for {name, payment, counters, size} <- [
        {"Baton of Courage", %{U: 2, C: 1}, %{"charge" => 1}, {nil, nil}},
        {"Pentad Prism", %{W: 1, B: 1}, %{"charge" => 2}, {nil, nil}},
        {"Suntouched Myr", %{B: 3}, %{"+1/+1" => 1}, {1, 1}},
        {"Etched Oracle", %{W: 1, U: 1, R: 1, G: 1}, %{"+1/+1" => 4}, {4, 4}},
        {"Skyreach Manta", %{W: 1, U: 1, B: 1, R: 1, G: 1}, %{"+1/+1" => 5}, {5, 5}},
        {"Sawtooth Thresher", %{C: 6}, %{}, {1, 1}},
        {"Solarion", %{C: 2, G: 3, R: 2}, %{"+1/+1" => 2}, {2, 2}},
        {"Suncrusher", %{U: 2, B: 3, R: 4}, %{"+1/+1" => 3}, {6, 6}}
      ] do
    test "#{name} enters with the Sunburst counters from its payment" do
      cast(
        unquote(name),
        unquote(Macro.escape(payment)),
        unquote(Macro.escape(counters)),
        unquote(size)
      )
    end
  end
end
