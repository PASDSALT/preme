defmodule Preme.VintageHurtTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  alias Preme.Engine

  defp hit(name, spell, chosen) do
    burn = %{card_def: %{card(spell) | mana_cost: %{}, mana_value: 0}}

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        step: :precombat_main,
        players: %{
          a: %{hand: [burn]},
          b: %{
            battlefield: [entry(name), entry("Hill Giant")],
            library: [entry("Island"), entry("Forest")]
          }
        }
      })

    [id] = s.zones[{:hand, :a}]
    target = Enum.at(s.zones.battlefield, chosen)
    s |> act({:cast_spell, id}) |> reply([{:object, target}]) |> passes()
  end

  for {name, life} <- [
        {"Dromad Purebred", 1},
        {"Imperial Ceratops", 2},
        {"Ravenous Daggertooth", 2}
      ] do
    test "#{name} triggers once under the recipient's controller" do
      s = hit(unquote(name), "Shock", 0)
      assert [_] = s.zones.stack
      out = passes(s)
      assert out.players.a.life == 20
      assert out.players.b.life == 20 + unquote(life)
    end

    test "#{name} ignores damage to a neighbor" do
      assert hit(unquote(name), "Shock", 1).zones.stack == []
    end
  end

  test "a lethal hit produces its trigger before the victim leaves" do
    s = hit("Ravenous Daggertooth", "Lightning Bolt", 0)
    assert [_] = s.zones[{:graveyard, :b}]
    assert passes(s).players.b.life == 22
  end

  test "a draw trigger counts hits rather than points" do
    out = hit("Ripjaw Raptor", "Shock", 0) |> passes()
    assert [_] = out.zones[{:hand, :b}]
  end

  test "Saber Ants creates one token per point on acceptance" do
    out = hit("Saber Ants", "Shock", 0) |> passes() |> reply(true)
    assert length(out.zones.battlefield) == 4
  end
end
