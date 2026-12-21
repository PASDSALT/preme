defmodule Preme.VintageHistoricTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1]
  alias Preme.Engine

  defp cast(source, spell, controller) do
    free = %{card_def: %{spell | mana_cost: %{}, mana_value: 0}}

    players =
      Map.put(%{a: %{hand: [free]}, b: %{}}, controller, %{
        battlefield: [entry(source)],
        hand: if(controller == :a, do: [free], else: []),
        library: [entry("Island")]
      })

    {:ok, s, _} =
      Engine.from_setup(%{turn_order: [:a, :b], step: :precombat_main, players: players})

    [id] = s.zones[{:hand, :a}]
    act(s, {:cast_spell, id})
  end

  for mask <- 0..7 do
    test "historic characteristic combination #{mask} triggers at most once" do
      # Vary the printed characteristics independently, keeping the spell free of abilities.
      base = card("Bear Cub")
      types = if Bitwise.band(unquote(mask), 1) > 0, do: [:artifact, :creature], else: [:creature]
      sup = if Bitwise.band(unquote(mask), 2) > 0, do: [:legendary], else: []
      sub = if Bitwise.band(unquote(mask), 4) > 0, do: ["Saga"], else: []
      spell = %{base | types: types, supertypes: sup, subtypes: sub}
      s = cast("Cabal Paladin", spell, :a)
      expected = if unquote(mask) == 0, do: 1, else: 2
      assert length(s.zones.stack) == expected
      assert passes(s).players.b.life == 20 - 2 * (expected - 1)
    end
  end

  test "opposing casts do not trigger the Paladin" do
    assert [_] = cast("Cabal Paladin", card("Ornithopter"), :b).zones.stack
  end

  test "Jhoira draws before the cast artifact resolves" do
    s = cast("Jhoira, Weatherlight Captain", card("Ornithopter"), :a) |> passes()
    assert [_] = s.zones.stack
    assert [_] = s.zones[{:hand, :a}]
  end

  test "a legendary creature gives Serra Disciple its temporary bonus" do
    s = cast("Serra Disciple", card("Krenko, Mob Boss"), :a) |> passes()
    assert Preme.Characteristics.get!(s, hd(s.zones.battlefield)).power == 2
  end
end
