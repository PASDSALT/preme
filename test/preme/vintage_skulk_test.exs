defmodule Preme.VintageSkulkTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.Characteristics

  for {name, power} <- [
        {"Gregor, Shrewd Magistrate", 1},
        {"Vampire Cutthroat", 1},
        {"Furtive Homunculus", 2},
        {"Pale Rider of Trostad", 3},
        {"Farbog Revenant", 1},
        {"Fogwalker", 1},
        {"Rancid Rats", 1},
        {"Behind the Scenes", 2}
      ] do
    test "#{name} permits an equal or smaller blocker only" do
      name = unquote(name)
      power = unquote(power)

      attackers =
        if name == "Behind the Scenes", do: [entry("Bear Cub"), entry(name)], else: [entry(name)]

      for p <- 0..4 do
        {s, [a | _], [b]} = combat(attackers, [%{card_def: %{card("Hill Giant") | power: p}}])
        assert :skulk in Characteristics.get!(s, a).keywords
        refute :skulk in Characteristics.get!(s, b).keywords
        result = checked_action(s, :b, {:respond, %{b => a}})

        if p > power do
          assert {:error, {:cannot_block_skulk, ^b, ^a}} = result
          assert {:ok, _, _} = checked_action(s, :b, {:respond, %{}})
        else
          assert {:ok, out, _} = result
          assert a in out.combat.blocked_attackers
        end
      end
    end
  end

  test "a single illegal blocker invalidates the declaration" do
    {s, [a], [b, c]} =
      combat([entry("Furtive Homunculus")], [entry("Bear Cub"), entry("Hill Giant")])

    assert {:error, {:cannot_block_skulk, ^c, ^a}} =
             checked_action(s, :b, {:respond, %{b => a, c => a}})

    assert {:ok, _, _} = checked_action(s, :b, {:respond, %{b => a}})
  end
end
