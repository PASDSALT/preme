defmodule Preme.VintageHistoricReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  alias Preme.{Characteristics, Engine}

  @paladin "Cabal Paladin"

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  defp start(hand, mine, theirs) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :precombat_main,
               players: %{
                 a: %{hand: hand, battlefield: Enum.map(mine, &entry/1)},
                 b: %{battlefield: Enum.map(theirs, &entry/1)}
               }
             })

    s
  end

  defp cast(s), do: act(s, {:cast_spell, hd(s.zones[{:hand, :a}])})
  defp targeted(s, id), do: s |> cast() |> reply([{:object, id}]) |> passes()

  defp damage(s) do
    assert [_, spell] = s.zones.stack
    assert s.players.b.life == 20
    done = passes(s)
    assert done.zones.stack == [spell]
    assert done.players.b.life == 18
    assert done.players.a.life == 20
  end

  describe "historic casts" do
    test "one trigger for a legendary artifact survives the source leaving" do
      s = start([free("Mox Opal"), free("Unsummon")], [@paladin], [])
      [id] = s.zones.battlefield
      after_bounce = s |> cast() |> targeted(id)
      refute id in after_bounce.zones.battlefield
      damage(after_bounce)
    end

    test "Saga subtype alone qualifies at cast time" do
      saga = %{
        card_def: %Preme.CardDefinition{
          name: "Test Saga",
          oracle_id: "test-saga",
          layout: "normal",
          supported?: true,
          types: [:enchantment],
          subtypes: ["Saga"],
          mana_cost: %{},
          mana_value: 0,
          abilities: []
        }
      }

      start([saga], [@paladin], []) |> cast() |> damage()
    end

    test "only the borrowed Paladin watches the new controller's legendary creature" do
      s =
        start([free("Act of Treason"), free("Isamaru, Hound of Konda")], [], [@paladin, @paladin])

      [id, _] = s.zones.battlefield
      stolen = targeted(s, id)
      assert Characteristics.get!(stolen, id).controller_id == :a
      stolen |> cast() |> damage()
    end

    test "artifact land play and artifact creature cast are distinct events" do
      s = start([entry("Great Furnace"), free("Ornithopter")], [@paladin], [])
      played = act(s, {:play_land, hd(s.zones[{:hand, :a}])})
      assert played.zones.stack == []
      played |> cast() |> damage()
    end
  end
end
