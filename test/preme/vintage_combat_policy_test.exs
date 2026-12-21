defmodule Preme.VintageCombatPolicyTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Projection, Playtest.Policy.Heuristic}

  for {runner, refused, allowed} <- [
        {"Furtive Homunculus", "Hill Giant", "Bear Cub"},
        {"Wandering Wolf", "Kraken Hatchling", "Bear Cub"},
        {"Silhana Ledgewalker", "Giant Spider", "Wind Drake"},
        {"Argothian Sprite", "Bronze Sable", "Bear Cub"}
      ] do
    test "the heuristic chooses the legal blocker against #{runner}" do
      {s, [a], [_, b]} =
        combat([entry(unquote(runner))], [entry(unquote(refused)), entry(unquote(allowed))])

      assert %{^b => [^a]} = answer(s, :b)
    end
  end

  test "the heuristic cannot send a restricted creature alone" do
    {s, _, _} = combat([entry("Bear Cub")], [entry("Mogg Flunkies")])
    assert answer(s, :b) == %{}
  end

  test "an outmatched companion cannot leave the only selected attacker alone" do
    {:ok, s, _} =
      Preme.Engine.from_setup(%{
        turn_order: [:a, :b],
        step: :beginning_of_combat,
        players: %{
          a: %{battlefield: [entry("Mogg Flunkies"), entry("Bear Cub")]},
          b: %{battlefield: [entry("Hill Giant")]}
        }
      })

    s = Preme.Test.CopyCost.passes(s)
    assert answer(s, :a) == %{}
  end

  test "a power ceiling on an older attacker also rejects a large blocker" do
    {s, [a], [_, b]} = combat([entry("Amrou Kithkin")], [entry("Hill Giant"), entry("Bear Cub")])
    assert %{^b => [^a]} = answer(s, :b)
  end

  defp answer(s, p) do
    proj = Projection.for_player(s, p)
    {answer, _} = Heuristic.default_prompt_answer(proj, proj.pending_prompt, %{})
    assert {:ok, _, _} = checked_action(s, p, {:respond, answer})
    answer
  end
end
