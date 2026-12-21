defmodule Preme.VintageRevoltPathsTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  alias Preme.Engine

  defp after_death(name, step) do
    free = fn n -> %{card_def: %{card(n) | mana_cost: %{}, mana_value: 0}} end
    opponent = Map.put(entry("Hill Giant"), :tapped?, true)

    players = %{
      a: %{
        hand: [free.("Shock"), free.(name)],
        battlefield: [entry("Bear Cub")],
        library: [entry("Island")]
      },
      b: %{battlefield: [opponent]}
    }

    {:ok, s, _} = Engine.from_setup(%{turn_order: [:a, :b], step: step, players: players})
    [shock, spell] = s.zones[{:hand, :a}]
    cub = Enum.find(s.zones.battlefield, &(s.objects[&1].controller_id == :a))

    s
    |> act({:cast_spell, shock})
    |> reply([{:object, cub}])
    |> passes()
    |> act({:cast_spell, spell})
    |> passes()
  end

  for {name, count} <- [
        {"Gravetiller Wurm", 4},
        {"Somberwald Spider", 2},
        {"Night Market Aeronaut", 1},
        {"Putrid Pals", 2}
      ] do
    test "#{name} enters with the printed number of counters" do
      s = after_death(unquote(name), :precombat_main)
      id = Enum.find(s.zones.battlefield, &(s.objects[&1].controller_id == :a))
      assert s.objects[id].counters["+1/+1"] == unquote(count)
    end
  end

  for name <- [
        "Foot Mystic",
        "Countless Gears Renegade",
        "Hidden Herbalists",
        "Airdrop Aeronauts",
        "Vengeful Rebel",
        "Deadeye Harpooner",
        "Renegade Rallier"
      ] do
    test "#{name} queues its entry ability after a death" do
      s = after_death(unquote(name), :precombat_main)
      assert s.zones.stack != [] or s.pending_prompt != nil
    end
  end

  for name <- [
        "Call for Unity",
        "Hidden Stockpile",
        "Insectoid Exterminator",
        "Lord Dregg, Insect Invader",
        "Michelangelo, Game Master",
        "Solemn Recruit"
      ] do
    test "#{name} triggers in the end step after a death" do
      s = after_death(unquote(name), :postcombat_main)
      assert s.zones.stack == []
      s = passes(s)
      assert s.step == :end_step
      assert [_] = s.zones.stack
    end
  end
end
