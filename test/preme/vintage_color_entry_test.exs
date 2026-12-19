defmodule Preme.VintageColorEntryTest do
  use ExUnit.Case, async: true
  import Preme.Test.CopyCost, only: [act: 2, board: 4, passes: 1, reply: 2]
  alias Preme.ManaPool

  test "Pentad Prism converts its charge counters into new colors for Tajuru Stalwart" do
    {s, []} = board("Pentad Prism", [], [], ["Tajuru Stalwart"])
    [prism, elf] = s.zones[{:hand, :a}]
    pool = ManaPool.new() |> ManaPool.add(:R, 1) |> ManaPool.add(:U, 1) |> ManaPool.add(:C, 1)

    ready =
      put_in(s.players.a.mana_pool, pool)
      |> act({:cast_spell, prism})
      |> reply(%{pay: %{R: 1, U: 1}})
      |> passes()

    [id] = ready.zones.battlefield
    assert ready.objects[id].counters == %{"charge" => 2}
    activate = {:activate_mana_ability, id, {:line, 2}}

    paid =
      ready
      |> act({:cast_spell, elf})
      |> act(activate)
      |> reply(:G)
      |> act(activate)
      |> reply(:W)

    assert paid.objects[id].counters == %{}
    assert reply(paid, :cancel) == ready
    done = paid |> reply(%{pay: %{C: 1, G: 1, W: 1}}) |> passes()
    [stalwart] = done.zones.battlefield -- [id]
    assert done.objects[stalwart].counters == %{"+1/+1" => 2}
    assert done.objects[id].counters == %{}
  end

  test "CR 118.14 Vizier of the Menagerie permits payment without changing the colors spent" do
    {s, [vizier]} = board("Springmantle Cleric", ["Vizier of the Menagerie"], [], [])
    [spell] = s.zones[{:hand, :a}]
    pool = ManaPool.new() |> ManaPool.add(:R, 2) |> ManaPool.add(:U, 2) |> ManaPool.add(:C, 5)
    ready = put_in(s.players.a.mana_pool, pool) |> act({:cast_spell, spell})

    for {payment, expected} <- [{%{C: 5}, %{}}, {%{C: 1, U: 2, R: 2}, %{"+1/+1" => 2}}] do
      done = ready |> reply(%{pay: payment}) |> passes()
      [cleric] = done.zones.battlefield -- [vizier]
      assert done.objects[cleric].counters == expected
    end
  end
end
