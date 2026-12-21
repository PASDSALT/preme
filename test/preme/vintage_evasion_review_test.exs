defmodule Preme.VintageEvasionReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  @moduletag :snapshot

  defp allowed(s, blocks) do
    assert {:ok, next, _} = checked_action(s, :b, {:respond, blocks})

    for {defender, attacker} <- blocks do
      assert next.combat.blockers[defender] == [attacker]
    end
  end

  defp denied(s, blocks) do
    assert {:error, _} = checked_action(s, :b, {:respond, blocks})
  end

  @tag cycle: 27
  test "a flying artifact passes the flight exception but fails the artifact prohibition" do
    {s, [scout, infiltrator], [flyer, reach]} =
      combat(
        [entry("Treetop Scout"), entry("Audacious Infiltrator")],
        [entry("Ornithopter"), entry("Giant Spider")],
        2
      )

    denied(s, %{flyer => infiltrator})
    denied(s, %{reach => scout})
    allowed(s, %{flyer => scout, reach => infiltrator})
  end

  @tag cycle: 27
  test "both roles of a Soul in a mixed combat" do
    side = [entry("Tormented Soul"), entry("Bear Cub")]
    {s, [ghost, bear], [other, blocker]} = combat(side, side, 2)
    denied(s, %{blocker => ghost})
    denied(s, %{other => bear})
    allowed(s, %{blocker => bear})
  end
end
