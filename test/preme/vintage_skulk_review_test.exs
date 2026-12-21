defmodule Preme.VintageSkulkReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  @moduletag :snapshot

  defp larger(name), do: Map.put(entry(name), :counters, %{"+1/+1" => 1})

  defp allowed(s, blocks) do
    assert {:ok, next, _} = checked_action(s, :b, {:respond, blocks})

    for {defender, attacker} <- blocks do
      assert next.combat.blockers[defender] == [attacker]
    end
  end

  defp denied(s, blocks) do
    assert {:error, _} = checked_action(s, :b, {:respond, blocks})
  end

  @tag cycle: 26
  test "printed skulk compares both current powers and restricts only its own attack" do
    {s, [rat, bear], [two, three]} =
      combat(
        [larger("Rancid Rats"), entry("Bear Cub")],
        [entry("Bear Cub"), larger("Bear Cub")],
        2
      )

    denied(s, %{two => rat, three => rat})
    allowed(s, %{two => rat, three => bear})
  end

  @tag cycle: 26
  test "a team grant restricts a vanilla attacker, including when the blocker grew" do
    {s, [bear, _], [two, three]} =
      combat([entry("Bear Cub"), entry("Behind the Scenes")], [
        entry("Bear Cub"),
        larger("Bear Cub")
      ])

    denied(s, %{three => bear})
    allowed(s, %{two => bear})
  end
end
