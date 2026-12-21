defmodule Preme.VintageActivationResolutionTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, reply: 2, passes: 1]
  alias Preme.{Characteristics, Engine, ManaPool}

  defp start(name, line, mana) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               predefined_tokens:
                 Preme.CardStore.predefined_tokens(Preme.TestCardStore.default!()),
               step: :precombat_main,
               players: %{
                 a: %{
                   battlefield: [
                     entry(name),
                     entry("Serra Angel"),
                     entry("Serra Angel"),
                     Map.put(entry("Forest"), :tapped?, true)
                   ],
                   graveyard: List.duplicate(entry("Mountain"), 7),
                   library: List.duplicate(entry("Island"), 5)
                 },
                 b: %{}
               }
             })

    [source | _] = ids = s.zones.battlefield

    pool =
      Enum.reduce(mana, ManaPool.new(), fn {color, n}, acc -> ManaPool.add(acc, color, n) end)

    ready = put_in(s.players.a.mana_pool, pool)
    ready = put_in(ready.turn_history.creatures_died, 1)
    {act(ready, {:activate_ability, source, {:line, line}}), ids}
  end

  defp resolve(s, mana) do
    stack = if mana == %{}, do: s, else: reply(s, %{pay: mana})
    assert [_] = stack.zones.stack
    assert ManaPool.empty?(stack.players.a.mana_pool)
    passes(stack)
  end

  for {name, mana, delta} <- [
        {"Cabal Pit", %{B: 1}, -2},
        {"Cabal Torturer", %{B: 5}, -2},
        {"Centaur Garden", %{G: 1}, 3}
      ] do
    test "#{name} changes only the chosen creature" do
      cost = unquote(Macro.escape(mana))
      {s, [_, target, other, _]} = start(unquote(name), 2, cost)
      done = s |> reply([{:object, target}]) |> resolve(cost)
      assert Characteristics.get!(done, target).power == 4 + unquote(delta)
      assert Characteristics.get!(done, target).toughness == 4 + unquote(delta)
      assert Characteristics.get!(done, other).power == 4
    end
  end

  for {name, mana, damage} <- [
        {"Barbarian Ring", %{R: 1}, 2},
        {"Chainflinger", %{R: 3}, 2},
        {"Vengeful Devil", %{}, 1}
      ] do
    test "#{name} damages the selected player" do
      cost = unquote(Macro.escape(mana))
      {s, _} = start(unquote(name), 2, cost)
      done = s |> reply([{:player, :b}]) |> resolve(cost)
      assert done.players.b.life == 20 - unquote(damage)
      assert done.players.a.life == 20
    end
  end

  test "the Healer shields the selected player" do
    {s, _} = start("Hallowed Healer", 2, %{})
    done = s |> reply([{:player, :b}]) |> resolve(%{})

    assert [%{remaining: 4, pattern: {:damage, %{recipient: {:player, :b}}}}] =
             done.replacement_effects
  end

  test "the Avenger creates a single regeneration shield on itself" do
    {s, [id | _]} = start("Krosan Avenger", 2, %{G: 2})
    done = resolve(s, %{G: 2})
    assert [%{modification: :regenerate, affected_object_ids: ids}] = done.replacement_effects
    assert ids == MapSet.new([id])
  end

  test "the Decoy taps two creatures" do
    {s, [_, first, second, _]} = start("Nomad Decoy", 2, %{W: 2})
    done = s |> reply([{:object, first}, {:object, second}]) |> resolve(%{W: 2})
    assert done.objects[first].tapped? and done.objects[second].tapped?
  end

  test "the Restorer can choose just one tapped land" do
    {s, [_, _, _, land]} = start("Krosan Restorer", 2, %{})
    done = s |> reply([{:object, land}]) |> resolve(%{})
    refute done.objects[land].tapped?
  end

  test "the Monastery remains a land while animated" do
    {s, [id | _]} = start("Nantuko Monastery", 2, %{G: 1, W: 1})
    done = resolve(s, %{G: 1, W: 1})
    chars = Characteristics.get!(done, id)
    assert :creature in chars.types and :land in chars.types
    assert {chars.power, chars.toughness} == {4, 4}
    assert :first_strike in chars.keywords
  end

  test "the Coliseum draws before discarding" do
    {s, _} = start("Cephalid Coliseum", 2, %{U: 1})
    choose = s |> reply([{:player, :a}]) |> resolve(%{U: 1})
    assert [_, _] = choose.zones[{:library, :a}]
    assert [_, _, _] = hand = choose.zones[{:hand, :a}]
    done = reply(choose, hand)
    assert [] == done.zones[{:hand, :a}]
    assert length(done.zones[{:graveyard, :a}]) == 11
  end

  test "the Vermin deals three damage to both players and other creatures" do
    {s, [id, angel | _]} = start("Infected Vermin", 2, %{B: 4})
    done = resolve(s, %{B: 4})
    assert done.players.a.life == 17 and done.players.b.life == 17
    assert done.objects[angel].damage_marked == 3
    refute id in done.zones.battlefield
  end

  test "the Zombie takes life from the opponent" do
    {s, _} = start("Caged Zombie", 1, %{B: 2})
    done = resolve(s, %{B: 2})
    assert done.players.a.life == 20 and done.players.b.life == 18
  end

  test "the Scrounger creates a Treasure" do
    {s, ids} = start("Undercity Scrounger", 1, %{})
    done = resolve(s, %{})
    assert [token] = done.zones.battlefield -- ids
    assert "Treasure" in Characteristics.get!(done, token).subtypes
  end

  test "the Priest taps both helpers and creates a flying Demon" do
    {s, [_, one, two, _] = ids} = start("Skirsdag High Priest", 1, %{})
    done = s |> reply([one, two]) |> resolve(%{})
    assert done.objects[one].tapped? and done.objects[two].tapped?
    assert [token] = done.zones.battlefield -- ids
    demon = Characteristics.get!(done, token)
    assert "Demon" in demon.subtypes and :flying in demon.keywords
    assert {demon.power, demon.toughness} == {5, 5}
  end
end
