defmodule Preme.VintageDevourTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, reply: 2, passes: 1]
  alias Preme.{Characteristics, Engine, ManaPool}

  for {name, payment, n, size} <- [
        {"Caldera Hellion", %{R: 5}, 2, {5, 5}},
        {"Feaster of Fools", %{B: 4}, 4, {7, 7}},
        {"Gluttonous Slime", %{G: 3}, 2, {4, 4}},
        {"Gorger Wurm", %{G: 4, R: 1}, 2, {7, 7}},
        {"Predator Dragon", %{R: 6}, 4, {8, 8}},
        {"Thorn-Thrash Viashino", %{R: 4}, 4, {6, 6}},
        {"Thunder-Thrash Elder", %{R: 3}, 6, {7, 7}}
      ] do
    test "#{name} devours two creatures during resolution" do
      name = unquote(name)
      payment = unquote(Macro.escape(payment))

      assert {:ok, s, _} =
               Engine.from_setup(%{
                 turn_order: [:a, :b],
                 step: :precombat_main,
                 players: %{
                   a: %{hand: [entry(name)], battlefield: [entry("Bear Cub"), entry("Memnite")]},
                   b: %{}
                 }
               })

      pool =
        Enum.reduce(payment, ManaPool.new(), fn {type, n}, acc -> ManaPool.add(acc, type, n) end)

      [id] = s.zones[{:hand, :a}]
      meal = s.zones.battlefield

      cost =
        if name == "Feaster of Fools", do: %{pay: payment, convoke: meal}, else: %{pay: payment}

      stack = put_in(s.players.a.mana_pool, pool) |> act({:cast_spell, id}) |> reply(cost)
      if name == "Feaster of Fools", do: assert(Enum.all?(meal, &stack.objects[&1].tapped?))
      choose = passes(stack)

      assert %{kind: :choose_objects, options: %{reason: :devour, source_name: ^name}} =
               choose.pending_prompt

      order = reply(choose, meal)
      assert %{kind: :order_graveyard_cards, options: %{cards: cards}} = order.pending_prompt
      entered = reply(order, cards)
      assert [creature] = entered.zones.battlefield
      assert length(entered.zones[{:graveyard, :a}]) == 2
      assert entered.objects[creature].counters == %{"+1/+1" => unquote(n)}
      chars = Characteristics.get!(entered, creature)
      assert {chars.power, chars.toughness} == unquote(size)

      if name == "Caldera Hellion" do
        done = passes(entered)
        assert done.objects[creature].damage_marked == 3
        assert done.zones.stack == []
      else
        assert entered.zones.stack == []
      end
    end
  end
end
