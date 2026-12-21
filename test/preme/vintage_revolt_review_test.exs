defmodule Preme.VintageDepartureHistoryReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  alias Preme.{Characteristics, Engine}

  @air "Airdrop Aeronauts"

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

  defp gain(s) do
    entered = passes(s)
    assert [_] = entered.zones.stack
    assert entered.players.a.life == 20
    done = passes(entered)
    assert done.players.a.life == 25
    assert done.players.b.life == 20
  end

  describe "a permanent left this turn" do
    test "credit goes to the last controller when a borrowed creature returns home" do
      s = start([free("Act of Treason"), free("Unsummon"), free(@air)], [], ["Bear Cub"])
      [id] = s.zones.battlefield
      stolen = targeted(s, id)
      assert Characteristics.get!(stolen, id).controller_id == :a
      bounced = targeted(stolen, id)
      assert [_] = bounced.zones[{:hand, :b}]
      bounced |> cast() |> gain()
    end

    test "a Soldier token counts even after ceasing to exist" do
      s = start([free("Raise the Alarm"), free("Unsummon"), free(@air)], [], [])
      soldiers = s |> cast() |> passes()
      [id, _] = soldiers.zones.battlefield
      bounced = targeted(soldiers, id)
      assert [_] = bounced.zones[{:hand, :a}]
      bounced |> cast() |> gain()
    end

    test "bouncing only the opponent's creature gives no life trigger" do
      s = start([free("Unsummon"), free(@air)], [], ["Bear Cub"])
      [id] = s.zones.battlefield
      entered = s |> targeted(id) |> cast() |> passes()
      assert entered.zones.stack == []
      assert entered.players.a.life == 20
    end

    test "a departure in response to the creature spell is early enough" do
      s = start([free(@air), free("Unsummon")], ["Bear Cub"], [])
      [id] = s.zones.battlefield
      s |> cast() |> targeted(id) |> gain()
    end
  end
end
