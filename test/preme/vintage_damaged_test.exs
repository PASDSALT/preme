defmodule Preme.VintageDamagedTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  alias Preme.Engine

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  defp board(name) do
    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        step: :precombat_main,
        players: %{
          a: %{hand: [free("Shock"), free(name)], library: [entry("Island")]},
          b: %{battlefield: [entry("Hill Giant"), entry("Hill Giant")]}
        }
      })

    [bolt, spell] = s.zones[{:hand, :a}]
    [first, second] = s.zones.battlefield
    {s, bolt, spell, first, second}
  end

  for name <- ["You Are Already Dead", "Mirrodin Avenged", "Crushing Pain"] do
    test "#{name} needs a victim this turn, not merely a creature" do
      {s, _, spell, _, _} = board(unquote(name))
      assert {:error, _} = checked_action(s, :a, {:cast_spell, spell})
    end

    test "#{name} distinguishes two identical creatures after a spell deals damage" do
      {s, bolt, spell, first, second} = board(unquote(name))
      after_hit = s |> act({:cast_spell, bolt}) |> reply([{:object, first}]) |> passes()
      choosing = act(after_hit, {:cast_spell, spell})
      assert {:error, _} = checked_action(choosing, :a, {:respond, [{:object, second}]})
      done = choosing |> reply([{:object, first}]) |> passes()
      assert done.zones.battlefield == [second]
      assert [_] = done.zones[{:graveyard, :b}]
    end
  end
end
