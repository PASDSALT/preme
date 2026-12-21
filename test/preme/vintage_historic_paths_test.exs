defmodule Preme.VintageHistoricPathsTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Engine, Events}

  for name <- [
        "Artificer's Assistant",
        "Basim Ibn Ishaq",
        "Cabal Paladin",
        "D'Avenant Trapper",
        "Daring Archaeologist",
        "Diligent Excavator",
        "Jhoira, Weatherlight Captain",
        "Lingering Phantom",
        "Mishra's Self-Replicator",
        "Serra Disciple",
        "Surtr, Fiery Jötun",
        "Teshar, Ancestor's Apostle"
      ] do
    test "#{name} distinguishes artifacts from ordinary creatures at cast time" do
      name = unquote(name)
      zone = if name == "Lingering Phantom", do: :graveyard, else: :battlefield

      hand =
        for spell <- ["Ornithopter", "Bear Cub"],
            do: %{card_def: %{card(spell) | mana_cost: %{}, mana_value: 0}}

      a = Map.put(%{hand: hand}, zone, [entry(name)])

      {:ok, s, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b],
          step: :precombat_main,
          players: %{a: a, b: %{battlefield: [entry("Hill Giant")]}}
        })

      [artifact, cub] = s.zones[{:hand, :a}]
      assert [^name] = triggers(s, artifact)
      assert [] = triggers(s, cub)
    end
  end

  defp triggers(s, id) do
    result = checked_action(s, :a, {:cast_spell, id})
    assert elem(result, 0) in [:ok, :awaiting_input]
    for %Events.TriggerQueued{source_name: name} <- elem(result, tuple_size(result) - 1), do: name
  end
end
