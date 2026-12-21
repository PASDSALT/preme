defmodule Preme.VintagePowerTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.Characteristics

  for name <- [
        "Wandering Wolf",
        "Den Protector",
        "Howlgeist",
        "Skarrgan Pit-Skulk",
        "Battering Wurm"
      ] do
    test "#{name} rejects only weaker blockers after counters" do
      name = unquote(name)

      for boost <- [0, 2], delta <- -1..1 do
        base = card(name).power
        attacker = Map.put(entry(name), :counters, %{"+1/+1" => boost})
        blocker = %{card_def: %{card("Bear Cub") | power: base + boost + delta}}
        {s, [a], [b]} = combat([attacker], [blocker])
        assert Characteristics.get!(s, a).power == base + boost
        result = checked_action(s, :b, {:respond, %{b => a}})

        if delta < 0 do
          assert {:error, {:cant_be_blocked_by, ^b, ^a}} = result
          assert {:ok, _, _} = checked_action(s, :b, {:respond, %{}})
        else
          assert {:ok, out, _} = result
          assert a in out.combat.blocked_attackers
        end
      end
    end
  end

  test "two wolves use their own powers on the same battlefield" do
    big = Map.put(entry("Wandering Wolf"), :counters, %{"+1/+1" => 1})
    {s, [a, c], [b]} = combat([big, entry("Wandering Wolf")], [entry("Bear Cub")], 2)
    assert {:error, {:cant_be_blocked_by, ^b, ^a}} = checked_action(s, :b, {:respond, %{b => a}})
    assert {:ok, _, _} = checked_action(s, :b, {:respond, %{b => c}})
  end
end
