defmodule Preme.VintageConspireTest do
  use ExUnit.Case, async: true
  import Preme.Test.CopyCost
  alias Preme.Characteristics

  test "Burn Trail hits both players with a new target for the copy" do
    {s, ids} = board("Burn Trail", ["Raging Goblin", "Goblin Wardriver"], [])
    mid = copied(s, :conspire, ids, {:player, :b}, [{:player, :a}]) |> passes()
    assert {mid.players.a.life, mid.players.b.life} == {17, 20}
    assert passes(mid).players.b.life == 17
  end

  test "Barkshell Blessing accepts one creature of each hybrid color" do
    {s, [a, b] = ids} = board("Barkshell Blessing", ["Eager Cadet", "Bear Cub"], [])
    done = copied(s, :conspire, ids, {:object, a}, [{:object, b}]) |> passes() |> passes()
    assert %{power: 3, toughness: 3} = Characteristics.get!(done, a)
    assert %{power: 4, toughness: 4} = Characteristics.get!(done, b)
  end

  test "Memory Sluice mills four twice" do
    {s, ids} = board("Memory Sluice", ["Wind Drake", "Typhoid Rats"], [])
    mid = copied(s, :conspire, ids, {:player, :b}) |> passes()
    assert length(mid.zones[{:library, :b}]) == 6
    next = mid |> reply(mid.pending_prompt.options.cards) |> passes()
    done = reply(next, next.pending_prompt.options.cards)
    assert length(done.zones[{:library, :b}]) == 2
  end

  test "Gleeful Sabotage destroys two separate artifacts" do
    {s, [x, y, a, b]} =
      board("Gleeful Sabotage", ["Bear Cub", "Llanowar Elves"], ["Memnite", "Ornithopter"])

    done = copied(s, :conspire, [x, y], {:object, a}, [{:object, b}]) |> passes() |> passes()
    assert done.zones.battlefield == [x, y]
    assert length(done.zones[{:graveyard, :b}]) == 2
  end

  test "Traitor's Roar taps and uses each target's own power" do
    {s, [x, y, a, b]} =
      board("Traitor's Roar", ["Typhoid Rats", "Raging Goblin"], ["Bear Cub", "Hill Giant"])

    mid = copied(s, :conspire, [x, y], {:object, a}, [{:object, b}]) |> passes()
    assert mid.objects[b].tapped? and mid.players.b.life == 17
    done = passes(mid)
    assert done.objects[a].tapped? and done.players.b.life == 15
  end

  test "Rally the Galadhrim creates one copy of each helper" do
    {s, [a, b] = ids} = board("Rally the Galadhrim", ["Bear Cub", "Wind Drake"], [])
    done = copied(s, :conspire, ids, {:object, a}, [{:object, b}]) |> passes() |> passes()
    copies = done.zones.battlefield -- ids

    assert Enum.sort(Enum.map(copies, &Characteristics.get!(done, &1).name)) == [
             "Bear Cub",
             "Wind Drake"
           ]
  end

  test "Ghastly Discovery draws and discards separately on each resolution" do
    {s, ids} = board("Ghastly Discovery", ["Wind Drake", "Wind Drake"], [])

    done =
      Enum.reduce([2, 3], copied(s, :conspire, ids), fn n, acc ->
        ask = passes(acc)
        assert %{kind: :discard} = ask.pending_prompt
        assert length(ask.zones[{:hand, :a}]) == n
        reply(ask, [hd(ask.zones[{:hand, :a}])])
      end)

    assert length(done.zones[{:hand, :a}]) == 2
    assert length(done.zones[{:library, :a}]) == 6
  end

  test "Aethertow puts both attackers back in resolution order" do
    {s, [x, y, a, b]} =
      board("Aethertow", ["Eager Cadet", "Wind Drake", "Bear Cub", "Hill Giant"], [])

    declared = s |> passes() |> passes() |> reply(%{a => {:player, :b}, b => {:player, :b}})

    done =
      copied(declared, :conspire, [x, y], {:object, a}, [{:object, b}]) |> passes() |> passes()

    assert [top, next | _] = done.zones[{:library, :a}]
    assert done.objects[top].base.name == "Bear Cub"
    assert done.objects[next].base.name == "Hill Giant"
  end
end
