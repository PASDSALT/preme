defmodule Preme.VintageActivationTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, reply: 2, passes: 1]
  alias Preme.{Engine, ManaPool, TurnHistory}

  @threshold [
    "Barbarian Ring",
    "Cabal Pit",
    "Cabal Torturer",
    "Centaur Garden",
    "Cephalid Coliseum",
    "Chainflinger",
    "Hallowed Healer",
    "Infected Vermin",
    "Krosan Avenger",
    "Krosan Restorer",
    "Nantuko Monastery",
    "Nomad Decoy",
    "Nomad Stadium"
  ]
  @death ["Caged Zombie", "Skirsdag High Priest", "Undercity Scrounger", "Vengeful Devil"]
  @raid ["Bloodsoaked Champion", "Repeating Barrage"]
  @power ["Whisperer of the Wilds", "Bonders' Enclave"]

  defp board(name, n, helper \\ "Bear Cub") do
    lands = List.duplicate(entry("Island"), n)
    {field, gy} = if name in @raid, do: {[], [entry(name)]}, else: {[entry(name)], lands}

    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :precombat_main,
               players: %{
                 a: %{
                   battlefield:
                     field ++
                       [
                         entry(helper),
                         entry("Bear Cub"),
                         Map.put(entry("Forest"), :tapped?, true)
                       ],
                   graveyard: gy,
                   library: List.duplicate(entry("Forest"), 6)
                 },
                 b: %{
                   battlefield: [entry("Serra Angel")],
                   graveyard: List.duplicate(entry("Island"), 8)
                 }
               }
             })

    pool = Enum.reduce([:W, :U, :B, :R, :G], ManaPool.new(), &ManaPool.add(&2, &1, 6))
    id = if name in @raid, do: hd(s.zones[{:graveyard, :a}]), else: hd(s.zones.battlefield)

    line =
      if name in ["Caged Zombie", "Skirsdag High Priest", "Undercity Scrounger"], do: 1, else: 2

    kind =
      if name == "Whisperer of the Wilds", do: :activate_mana_ability, else: :activate_ability

    {put_in(s.players.a.mana_pool, pool), {kind, id, {:line, line}}}
  end

  defp forbidden(s, action) do
    refute action in Engine.legal_actions(s, :a)
    assert {:error, :activation_condition_not_met} = checked_action(s, :a, action)
  end

  defp allowed(s, action) do
    assert action in Engine.legal_actions(s, :a)
    act(s, action)
  end

  for name <- @threshold do
    test "#{name} needs seven cards before paying, regardless of opposing graveyard" do
      for n <- [6, 7, 8] do
        {s, action} = board(unquote(name), n)
        if n < 7, do: forbidden(s, action), else: allowed(s, action)
      end
    end
  end

  for name <- @death do
    test "#{name} checks deaths this turn, not cards already in a graveyard" do
      {s, action} = board(unquote(name), 8)
      forbidden(s, action)
      ready = put_in(s.turn_history.creatures_died, 1)
      allowed(ready, action)
      forbidden(%{ready | turn_history: TurnHistory.new()}, action)
    end
  end

  for name <- @raid do
    test "#{name} checks its controller's attack history from the graveyard" do
      {s, action} = board(unquote(name), 0)
      forbidden(put_in(s.turn_history.players_attacked, MapSet.new([:b])), action)
      ready = put_in(s.turn_history.players_attacked, MapSet.new([:a]))
      pay = allowed(ready, action)
      cost = if unquote(name) == "Repeating Barrage", do: %{R: 5}, else: %{B: 2}
      done = pay |> reply(%{pay: cost}) |> passes()
      zone = if unquote(name) == "Repeating Barrage", do: {:hand, :a}, else: :battlefield
      assert Enum.any?(done.zones[zone], &(done.objects[&1].base.name == unquote(name)))
      assert done.zones[{:graveyard, :a}] == []
    end
  end

  for name <- @power do
    test "#{name} requires one controlled creature with sufficient power" do
      {s, action} = board(unquote(name), 0)
      forbidden(s, action)
      {ready, action} = board(unquote(name), 0, "Serra Angel")
      out = allowed(ready, action)

      if unquote(name) == "Whisperer of the Wilds" do
        assert out.zones.stack == []
        assert out.players.a.mana_pool == ManaPool.add(ready.players.a.mana_pool, :G, 2)
      else
        done = out |> reply(%{pay: %{G: 3}}) |> passes()
        assert [_] = done.zones[{:hand, :a}]
      end
    end
  end

  test "the sacrifice cannot contribute its own seventh card" do
    {s, action} = board("Nomad Stadium", 6)
    forbidden(s, action)
    {ready, action} = board("Nomad Stadium", 7)
    paid = ready |> allowed(action) |> reply(%{pay: %{W: 1}})
    assert length(paid.zones[{:graveyard, :a}]) == 8
    assert paid.players.a.life == 20
    assert passes(paid).players.a.life == 24
  end

  test "a creature can lose power after activation without countering the draw" do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :precombat_main,
               players: %{
                 a: %{
                   battlefield: [entry("Bonders' Enclave"), entry("Serra Angel")],
                   library: [entry("Forest")],
                   hand: [stat_test_spell(-1)]
                 },
                 b: %{}
               }
             })

    [land, angel] = s.zones.battlefield
    [spell] = s.zones[{:hand, :a}]
    ready = put_in(s.players.a.mana_pool, ManaPool.add(ManaPool.new(), :G, 3))
    stack = ready |> allowed({:activate_ability, land, {:line, 2}}) |> reply(%{pay: %{G: 3}})
    reduced = stack |> act({:cast_spell, spell}) |> reply([{:object, angel}]) |> passes()
    assert Preme.Characteristics.get!(reduced, angel).power == 3
    assert [_] = reduced.zones.stack
    done = passes(reduced)
    assert [drawn] = done.zones[{:hand, :a}]
    assert done.objects[drawn].base.name == "Forest"
  end

  test "an attack cannot substitute for a death and vice versa" do
    {s, action} = board("Caged Zombie", 0)
    forbidden(put_in(s.turn_history.players_attacked, MapSet.new([:a])), action)
    {s, action} = board("Bloodsoaked Champion", 0)
    forbidden(put_in(s.turn_history.creatures_died, 1), action)
  end
end
