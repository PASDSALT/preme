defmodule Preme.VintageDamageChoicesTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, reply: 2, passes: 1]
  alias Preme.Engine

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  @abilities ["Ogre Siegebreaker", "Witch's Mist", "Opportunist"]
  @spells ["Crushing Pain", "Fatal Blow", "Mirrodin Avenged", "You Are Already Dead"]
  @entries [
    "Downwind Ambusher",
    "Fathom Fleet Cutthroat",
    "Final-Sting Faerie",
    "Hooded Assassin",
    "Jarl of the Forsaken",
    "Lurking Deadeye",
    "Manticore",
    "Rooftop Assassin",
    "Stingblade Assassin",
    "Unsparing Boltcaster",
    "Vraska's Finisher"
  ]

  for name <- @abilities ++ @spells ++ @entries do
    test "#{name} offers only the damaged object" do
      name = unquote(name)
      lands = Enum.map(["Mountain", "Swamp", "Swamp", "Swamp"], &entry/1)

      {hand, field} =
        if name in @abilities, do: {[], [entry(name) | lands]}, else: {[free(name)], lands}

      {:ok, s, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b],
          step: :precombat_main,
          players: %{
            a: %{hand: [free("Shock") | hand], battlefield: field},
            b: %{battlefield: [entry("Hill Giant"), entry("Hill Giant")]}
          }
        })

      [burn | other] = s.zones[{:hand, :a}]
      [victim, idle] = Enum.take(s.zones.battlefield, -2)
      setup = s |> act({:cast_spell, burn}) |> reply([{:object, victim}]) |> passes()
      choosing = target(setup, name, other)

      assert %{kind: :choose_targets, options: %{legal_targets: [{:object, ^victim}]}} =
               choosing.pending_prompt

      assert {:error, _} = checked_action(choosing, :a, {:respond, [{:object, idle}]})
      reply(choosing, [{:object, victim}])
    end
  end

  defp target(s, _, []), do: act(s, {:activate_ability, hd(s.zones.battlefield), {:line, 1}})
  defp target(s, name, [id]) when name in @spells, do: act(s, {:cast_spell, id})

  defp target(s, name, [id]) do
    out = s |> act({:cast_spell, id}) |> passes()
    if name in ["Downwind Ambusher", "Hooded Assassin"], do: reply(out, [2]), else: out
  end
end
