defmodule Preme.VintageSquadTest do
  use ExUnit.Case, async: true
  import Preme.Test.EntryCopy

  for {name, cost, size} <- [
        {"Arco-Flagellant", %{generic: 6, B: 1}, {3, 1}},
        {"Galadhrim Brigade", %{generic: 4, G: 3}, {4, 4}},
        {"Imperial Hullbreachers", %{generic: 6, W: 1}, {2, 2}},
        {"Powder Ganger", %{generic: 6, R: 1}, {2, 2}},
        {"Roadkill Rodney", %{generic: 8}, {2, 1}},
        {"Sicarian Infiltrator", %{generic: 6, U: 1}, {1, 2}},
        {"Space Marine Devastator", %{generic: 7, W: 1}, {3, 3}},
        {"Ultramarines Honour Guard", %{generic: 7, W: 1}, {4, 4}},
        {"Vanguard Suppressor", %{generic: 7, U: 1}, {3, 2}},
        {"Wasteland Raider", %{generic: 6, B: 2}, {4, 3}}
      ] do
    test "#{name} resolves with two Squad payments" do
      name = unquote(name)
      {done, _, _} = exercise(name, :squad, unquote(Macro.escape(cost)), unquote(size))
      check_entry(name, done)
    end
  end

  defp check_entry("Sicarian Infiltrator", s), do: assert(length(s.zones[{:hand, :a}]) == 3)

  defp check_entry("Wasteland Raider", s) do
    for p <- [:a, :b], do: assert(length(s.zones[{:graveyard, p}]) == 3)
  end

  defp check_entry(name, s) when name in ["Space Marine Devastator", "Powder Ganger"],
    do: assert(length(s.zones[{:graveyard, :b}]) == 3)

  defp check_entry(_, _), do: :ok
end
