defmodule Preme.VintageUmbraArmorTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Characteristics, Engine, Events, ManaPool, PaymentPlanner, Projection}
  alias Preme.Oracle.PlainDataCheck

  for {name, power, toughness, ability} <- [
        {"Bear Umbra", 4, 4, nil},
        {"Boar Umbra", 5, 5, nil},
        {"Crab Umbra", 2, 2, nil},
        {"Drake Umbra", 5, 5, :flying},
        {"Eel Umbra", 3, 3, nil},
        {"Eland Umbra", 2, 6, nil},
        {"Felidar Umbra", 2, 2, :lifelink},
        {"Hyena Umbra", 3, 3, :first_strike},
        {"Mammoth Umbra", 5, 5, :vigilance},
        {"Spider Umbra", 3, 3, :reach}
      ] do
    test "cast #{name}, protect the enchanted creature exactly once and lose the grant" do
      {s, cub, other} = setup_board([unquote(name), "Terror", "Murder"])
      [card | _] = s.zones[{:hand, :a}]
      {attached, _} = cast(s, cub)
      [aura] = attached.zones.battlefield -- [cub, other]
      assert attached.objects[aura].entity_id == s.objects[card].entity_id
      assert attached.objects[aura].attached_to == cub
      assert :umbra_armor in Characteristics.get!(attached, aura).keywords
      assert :ok == PlainDataCheck.check_projection(Projection.for_player(attached, :b), :b)
      chars = Characteristics.get!(attached, cub)
      assert {chars.power, chars.toughness} == {unquote(power), unquote(toughness)}
      check_ability(chars, unquote(ability))

      {saved, events} = cast(attached, cub)

      assert %{object_id: ^aura, new_object_id: gone} =
               single_event!(events, Events.DestroyPermanent)

      assert saved.objects[gone].zone == {:graveyard, :a}
      assert saved.objects[gone].entity_id == s.objects[card].entity_id
      assert saved.objects[cub].zone == :battlefield
      refute saved.objects[cub].tapped?
      assert %{power: 2, toughness: 2, keywords: kws} = Characteristics.get!(saved, cub)
      refute unquote(ability) in kws

      {done, events} = cast(saved, cub)

      assert %{object_id: ^cub, new_object_id: dead} =
               single_event!(events, Events.DestroyPermanent)

      assert done.objects[dead].zone == {:graveyard, :a}
      assert done.objects[other].zone == :battlefield
    end
  end

  test "a lethal hit clears the host's damage alone, even after the Aura's toughness goes away" do
    {s, cub, giant} = setup_board(["Spider Umbra", "Shock", "Shock", "Shock"])
    {attached, _} = cast(s, cub)
    {marked, _} = cast(attached, giant)
    {hurt, _} = cast(marked, cub)
    assert hurt.objects[cub].damage_marked == 2
    {saved, events} = cast(hurt, cub)
    assert %{cleared_ids: [^cub]} = single_event!(events, Events.ClearDamage)
    assert %{zone: :battlefield, damage_marked: 0} = saved.objects[cub]
    assert saved.objects[giant].damage_marked == 2
    assert Characteristics.get!(saved, cub).toughness == 2
  end

  test "destroying the Aura itself leaves existing nonlethal damage on the host" do
    {s, _, giant} = setup_board(["Crab Umbra", "Shock", "Disenchant"])
    {attached, _} = cast(s, giant)
    [aura] = attached.zones.battlefield -- s.zones.battlefield
    {hurt, _} = cast(attached, giant)
    {out, events} = cast(hurt, aura)
    assert %{object_id: ^aura} = single_event!(events, Events.DestroyPermanent)
    assert out.objects[giant].damage_marked == 2
  end

  test "moving Felidar Umbra transfers both lifelink and protection to the new host" do
    {s, cub, giant} = setup_board(["Felidar Umbra", "Murder", "Murder"])
    {attached, _} = cast(s, cub)
    [aura] = attached.zones.battlefield -- s.zones.battlefield
    {moved, _} = target_and_resolve(attached, {:activate_ability, aura, {:line, 3}}, giant)
    assert moved.objects[aura].attached_to == giant
    refute :lifelink in Characteristics.get!(moved, cub).keywords
    assert :lifelink in Characteristics.get!(moved, giant).keywords
    {lost, events} = cast(moved, cub)
    assert %{object_id: ^cub} = single_event!(events, Events.DestroyPermanent)
    {out, events} = cast(lost, giant)
    assert %{object_id: ^aura} = single_event!(events, Events.DestroyPermanent)
    assert out.objects[giant].zone == :battlefield
    refute :lifelink in Characteristics.get!(out, giant).keywords
  end

  defp check_ability(_, nil), do: :ok
  defp check_ability(chars, kw), do: assert(kw in chars.keywords)

  defp setup_board(names) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               step: :precombat_main,
               players: %{
                 a: %{
                   hand: Enum.map(names, &entry/1),
                   battlefield: [entry("Bear Cub"), entry("Hill Giant")]
                 },
                 b: %{}
               }
             })

    [cub, other] = s.zones.battlefield
    mana = Enum.reduce([:W, :U, :B, :R, :G], ManaPool.new(), &ManaPool.add(&2, &1, 10))
    {put_in(s.players.a.mana_pool, mana), cub, other}
  end

  defp cast(s, id) do
    [spell | _] = s.zones[{:hand, :a}]
    target_and_resolve(s, {:cast_spell, spell}, id)
  end

  defp target_and_resolve(s, action, id) do
    assert {:awaiting_input, :a, %{kind: :choose_targets}, target, _} =
             checked_action(s, :a, action)

    assert {:awaiting_input, :a, %{kind: :pay_mana}, pay, _} =
             checked_action(target, :a, {:respond, [{:object, id}]})

    assert {:ok, stack, _} = PaymentPlanner.auto_pay(pay, :a, [])
    assert {:ok, passed, _} = checked_action(stack, :a, :pass_priority)
    assert {:ok, done, events} = checked_action(passed, :b, :pass_priority)
    assert done.zones.stack == []
    {done, events}
  end
end
