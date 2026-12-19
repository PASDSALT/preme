defmodule Preme.VintageAttackedTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, PaymentPlanner, Projection}
  alias Preme.Oracle.PlainDataCheck

  for {name, land, mana, effect} <- [
        {"Defiant Stand", "Plains", 2, :boost},
        {"Warrior's Stand", "Plains", 2, :team},
        {"Just Fate", "Plains", 3, :destroy},
        {"Rally the Troops", "Plains", 1, :untap},
        {"Assassin's Blade", "Swamp", 2, :destroy},
        {"Champion's Victory", "Island", 1, :bounce},
        {"Eightfold Maze", "Plains", 3, :destroy},
        {"Remove", "Island", 1, :bounce},
        {"Scorching Winds", "Mountain", 1, :damage},
        {"Treetop Defense", "Forest", 2, :reach}
      ] do
    test "#{name} is legal only after the attack and resolves its printed effect" do
      guard = Map.put(entry("Bear Cub"), :tapped?, true)

      assert {:ok, s, _} =
               Engine.from_setup(%{
                 turn_order: [:a, :b],
                 step: :beginning_of_combat,
                 players: %{
                   a: %{battlefield: [entry("Hill Giant"), entry("Bear Cub"), entry("Bear Cub")]},
                   b: %{
                     battlefield: [guard | List.duplicate(entry(unquote(land)), unquote(mana))],
                     hand: [entry(unquote(name))]
                   }
                 }
               })

      [first, second, idle, body | lands] = s.zones.battlefield
      [spell] = s.zones[{:hand, :b}]
      action = {:cast_spell, spell, %{using: :normal}}
      early = pass(s)
      refute action in Engine.legal_actions(early, :b)
      assert {:error, _} = checked_action(early, :b, {:cast_spell, spell})
      attack = pass(early)

      assert {:ok, declared, _} =
               checked_action(
                 attack,
                 :a,
                 {:respond, %{first => {:player, :b}, second => {:player, :b}}}
               )

      ready = pass(declared)
      assert action in Engine.legal_actions(ready, :b)
      assert :ok == PlainDataCheck.check_projection(Projection.for_player(ready, :b), :b)
      effect = unquote(effect)
      {:awaiting_input, :b, _, choice, _} = checked_action(ready, :b, action)
      pay = choose(choice, effect, body, first)
      assert %{kind: :pay_mana} = pay.pending_prompt
      assert {:ok, stack, _} = PaymentPlanner.auto_pay(pay, :b, sources: :auto)
      assert Enum.all?(lands, &stack.objects[&1].tapped?)
      done = stack |> pass() |> pass()
      assert done.zones.stack == []
      assert [gone] = done.zones[{:graveyard, :b}]
      assert done.objects[gone].entity_id == s.objects[spell].entity_id
      verify(effect, s, done, body, first, second)
      assert %{zone: :battlefield, damage_marked: 0, tapped?: false} = done.objects[idle]
      assert %{power: 2, toughness: 2} = Characteristics.get!(done, idle)
    end
  end

  defp pass(s) do
    case checked_action(s, s.priority_player_id, :pass_priority) do
      {:ok, out, _} -> out
      {:awaiting_input, _, _, out, _} -> out
    end
  end

  defp choose(s, effect, body, first) when effect in [:boost, :destroy, :bounce] do
    id = if effect == :boost, do: body, else: first
    assert %{kind: :choose_targets} = s.pending_prompt
    assert {:awaiting_input, :b, _, pay, _} = checked_action(s, :b, {:respond, [{:object, id}]})
    pay
  end

  defp choose(s, _, _, _), do: s

  defp verify(kind, s, done, _, first, second) when kind in [:destroy, :bounce] do
    zone = if kind == :destroy, do: :graveyard, else: :hand
    assert [moved] = done.zones[{zone, :a}]
    assert done.objects[moved].entity_id == s.objects[first].entity_id
    assert Map.has_key?(done.combat.attackers, second)
    refute Map.has_key?(done.combat.attackers, first)
  end

  defp verify(:damage, _, s, _, one, two) do
    for id <- [one, two], do: assert(%{damage_marked: 1} = s.objects[id])
  end

  defp verify(:boost, _, s, body, _, _) do
    assert %{power: 3, toughness: 5} = Characteristics.get!(s, body)
    refute s.objects[body].tapped?
  end

  defp verify(:team, _, s, body, one, _) do
    assert %{power: 4, toughness: 4} = Characteristics.get!(s, body)
    assert Characteristics.get!(s, one).power == 3
  end

  defp verify(:untap, _, s, body, one, _) do
    refute s.objects[body].tapped?
    assert s.objects[one].tapped?
  end

  defp verify(:reach, _, s, body, one, _) do
    assert :reach in Characteristics.get!(s, body).keywords
    refute :reach in Characteristics.get!(s, one).keywords
  end
end
