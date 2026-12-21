defmodule Preme.VintagePowerReviewTest do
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

  @tag cycle: 28
  test "both sides grow and equal current power suffices" do
    {s, [wolf], [two, three, four]} =
      combat([larger("Wandering Wolf")], [
        entry("Bear Cub"),
        larger("Bear Cub"),
        entry("Rumbling Baloth")
      ])

    denied(s, %{two => wolf, four => wolf})
    allowed(s, %{three => wolf})
    allowed(s, %{four => wolf})
  end

  @tag cycle: 28
  test "skulk and the Wolf together leave only the equal-power block" do
    {s, [wolf, _], [one, two, three]} =
      combat([entry("Wandering Wolf"), entry("Behind the Scenes")], [
        entry("Memnite"),
        entry("Bear Cub"),
        larger("Bear Cub")
      ])

    denied(s, %{one => wolf})
    denied(s, %{three => wolf})
    allowed(s, %{two => wolf})
  end
end
