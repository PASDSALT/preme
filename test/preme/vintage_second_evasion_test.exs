defmodule Preme.VintageSecondEvasionTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  alias Preme.Engine

  # CR 509.1b, 702.118b. Each proposed block must pass all restrictions.
  defp board(attackers, blockers, count) do
    combat(Enum.map(attackers, &entry/1), Enum.map(blockers, &entry/1), count)
  end

  defp illegal(s, blocks), do: assert({:error, _} = checked_action(s, :b, {:respond, blocks}))

  defp legal(s, blocks) do
    assert {:ok, next, _} = checked_action(s, :b, {:respond, blocks})
    next
  end

  test "granted skulk intersects the minimum power restriction at exactly equal power" do
    {s, [pit, wurm, den, _], [zero, one, two, four]} =
      board(
        ["Skarrgan Pit-Skulk", "Battering Wurm", "Den Protector", "Behind the Scenes"],
        ["Ornithopter", "Memnite", "Bear Cub", "Battering Wurm"],
        3
      )

    illegal(s, %{zero => pit})
    illegal(s, %{two => pit})
    illegal(s, %{two => wurm})
    illegal(s, %{four => den})
    legal(s, %{one => pit, two => den, four => wurm})
  end

  test "reach does not satisfy Scout and flying does not override granted skulk" do
    {s, [scout, _], [spider, drake, thopter]} =
      board(
        ["Treetop Scout", "Behind the Scenes"],
        ["Giant Spider", "Wind Drake", "Ornithopter"],
        1
      )

    illegal(s, %{spider => scout})
    illegal(s, %{drake => scout})
    legal(s, %{thopter => scout})
    {s, [scout], [spider]} = board(["Treetop Scout"], ["Giant Spider"], 1)
    illegal(s, %{spider => scout})
    legal(s, %{})
  end

  test "artifact restrictions follow each attacker even in a mixed declaration" do
    {s, [sprite, hauler, bear], [sable, a, b]} =
      board(
        ["Argothian Sprite", "Fen Hauler", "Bear Cub"],
        ["Bronze Sable", "Bear Cub", "Bear Cub"],
        3
      )

    illegal(s, %{sable => sprite, a => hauler, b => bear})
    illegal(s, %{sable => hauler, a => sprite, b => bear})
    legal(s, %{sable => bear, a => hauler, b => sprite})
  end

  test "Outcasts on opposite sides impose independent restrictions" do
    {s, [out, rats], [other, mem]} =
      board(["Changeling Outcast", "Rancid Rats"], ["Changeling Outcast", "Memnite"], 2)

    illegal(s, %{other => rats})
    illegal(s, %{mem => out})
    legal(s, %{mem => rats})
  end

  defp pump(s, target) do
    [spell] = s.zones[{:hand, :a}]
    s |> act({:cast_spell, spell, %{using: :normal}}) |> reply([{:object, target}]) |> passes()
  end

  test "a pump after attacks opens an equal-power block on Cutthroat only" do
    lib = List.duplicate(entry("Island"), 6)

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :beginning_of_combat,
        players: %{
          a: %{
            battlefield: [entry("Vampire Cutthroat"), entry("Rancid Rats")],
            hand: [stat_test_spell(1)],
            library: lib
          },
          b: %{battlefield: [entry("Bear Cub")], library: lib}
        }
      })

    [cut, rats, bear] = s.zones.battlefield
    s = s |> passes() |> reply(%{cut => {:player, :b}, rats => {:player, :b}})
    illegal(passes(s), %{bear => cut})
    s = s |> pump(cut) |> passes()
    illegal(s, %{bear => rats})
    legal(s, %{bear => cut})
  end

  test "pumping a legal blocker past skulk after blocks keeps it in combat (CR 509.1g-h)" do
    {s, [rev], [mem]} =
      combat([entry("Farbog Revenant")], [entry("Memnite")], 1, [stat_test_spell(1)])

    s = s |> legal(%{mem => rev}) |> pump(mem) |> passes()
    assert s.players.a.life == 21
    assert s.players.b.life == 20
    assert s.objects[rev].damage_marked == 2
    assert s.objects[mem].damage_marked == 1
  end
end
