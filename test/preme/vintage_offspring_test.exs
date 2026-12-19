defmodule Preme.VintageOffspringTest do
  use ExUnit.Case, async: true
  import Preme.Test.EntryCopy
  alias Preme.Characteristics

  for {name, cost} <- [
        {"Agate Instigator", %{generic: 2, R: 2}},
        {"Coruscation Mage", %{generic: 3, R: 1}},
        {"Darkstar Augur", %{generic: 2, B: 2}},
        {"Finch Formation", %{generic: 5, U: 1}},
        {"Intrepid Rabbit", %{generic: 3, W: 1}},
        {"Iridescent Vinelasher", %{generic: 2, B: 1}},
        {"Rust-Shield Rampager", %{generic: 5, G: 1}},
        {"Splash Lasher", %{generic: 4, U: 2}},
        {"Starscape Cleric", %{generic: 3, B: 2}},
        {"Steampath Charger", %{generic: 3, R: 1}},
        {"Steelburr Champion", %{generic: 3, W: 2}},
        {"Tender Wildguide", %{generic: 3, G: 1}}
      ] do
    test "#{name} resolves with one 1/1 Offspring" do
      name = unquote(name)
      {done, _, _} = exercise(name, :offspring, unquote(Macro.escape(cost)), {1, 1})
      check_entry(name, done)
    end
  end

  defp check_entry("Agate Instigator", s), do: assert(s.players.b.life == 19)

  defp check_entry("Intrepid Rabbit", s) do
    assert Enum.count(s.zones.battlefield, &(Characteristics.get!(s, &1).power == 3)) == 3
  end

  defp check_entry("Finch Formation", s) do
    assert Enum.count(s.zones.battlefield, &(:flying in Characteristics.get!(s, &1).keywords)) ==
             4
  end

  defp check_entry("Splash Lasher", s) do
    assert Enum.count(
             s.zones.battlefield,
             &(s.objects[&1].tapped? and s.objects[&1].counters["stun"] == 1)
           ) == 2
  end

  defp check_entry(_, _), do: :ok
end
