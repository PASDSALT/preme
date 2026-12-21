defmodule Preme.VintageRevoltTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  alias Preme.{Engine, GameState}

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  defp leave(name, controller, removal) do
    players = %{a: %{hand: [free(removal), free(name)], library: [entry("Forest")]}, b: %{}}
    players = Map.update!(players, controller, &Map.put(&1, :battlefield, [entry("Bear Cub")]))

    {:ok, s, _} =
      Engine.from_setup(%{turn_order: [:a, :b], step: :precombat_main, players: players})

    [id, permanent] = s.zones[{:hand, :a}]
    [cub] = s.zones.battlefield
    s = s |> act({:cast_spell, id}) |> reply([{:object, cub}]) |> passes()
    assert {:ok, s} = GameState.from_binary(GameState.to_binary(s))
    s |> act({:cast_spell, permanent}) |> passes()
  end

  for {name, count} <- [
        {"Greenwheel Liberator", 2},
        {"Lifecraft Cavalry", 2},
        {"Narnam Renegade", 1}
      ],
      {player, spell} <- [{:a, "Unsummon"}, {:a, "Shock"}, {:b, "Shock"}, {:b, "Unsummon"}] do
    test "#{name} after #{spell} on #{player}'s creature" do
      s = leave(unquote(name), unquote(player), unquote(spell))
      [id] = s.zones.battlefield

      assert Map.get(s.objects[id].counters, "+1/+1", 0) ==
               unquote(if player == :a, do: count, else: 0)
    end
  end

  test "a bounce enables the draw trigger" do
    s = leave("Silkweaver Elite", :a, "Unsummon")
    assert [_] = s.zones.stack
    assert length(passes(s).zones[{:hand, :a}]) == 2
  end

  test "an opposing death does not enable a life trigger" do
    s = leave("Airdrop Aeronauts", :b, "Shock")
    assert s.zones.stack == []
    assert s.players.a.life == 20
  end

  test "morbid still cares about death on either side" do
    s = leave("Festerhide Boar", :b, "Shock")
    [id] = s.zones.battlefield
    assert s.objects[id].counters["+1/+1"] == 2
  end
end
