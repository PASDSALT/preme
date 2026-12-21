defmodule Preme.VintageDamageHistoryReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  alias Preme.{Engine, PaymentPlanner, Projection}

  # Blind faults for 32, each applied separately
  # A. Use current damage marks for eligibility. Both armor and wither lose legal targets.
  # B. Retain eligibility by entity across a zone change. The Displacer case admits the returnee.

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  defp board(creatures, spells) do
    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        step: :precombat_main,
        players: %{a: %{battlefield: creatures, hand: Enum.map(spells, &free/1)}, b: %{}}
      })

    {s, s.zones.battlefield}
  end

  defp cast(s) do
    [spell | _] = s.zones[{:hand, :a}]
    act(s, {:cast_spell, spell})
  end

  defp hit(s, id), do: s |> cast() |> reply([{:object, id}]) |> passes()

  defp finish(s, id, other) do
    choose = cast(s)

    assert %{kind: :choose_targets, options: %{legal_targets: [{:object, ^id}]}} =
             Projection.for_player(choose, :a).pending_prompt

    assert {:error, _} = checked_action(choose, :a, {:respond, [{:object, other}]})
    out = choose |> reply([{:object, id}]) |> passes()
    refute id in out.zones.battlefield
    assert other in out.zones.battlefield
  end

  # CR 120.4b–c, 702.89a
  test "armor erased lethal marks but the same creature was dealt damage" do
    bear = Map.put(entry("Bear Cub"), :label, "cub")
    armor = Map.put(entry("Hyena Umbra"), :attached_to_label, "cub")

    {s, [cub, aura, twin]} =
      board([bear, armor, entry("Bear Cub")], ["Lightning Bolt", "Crushing Pain"])

    survived = hit(s, cub)
    refute aura in survived.zones.battlefield
    assert survived.objects[cub].damage_marked == 0
    finish(survived, cub, twin)
  end

  # CR 120.3d, 510.2
  test "wither leaves a legal target with only counters" do
    {s, [giant], [ripper, spare]} =
      combat([entry("Hill Giant")], [entry("Sickle Ripper"), entry("Hill Giant")], 1, [
        free("Crushing Pain")
      ])

    damaged = s |> reply(%{ripper => giant}) |> passes()
    assert damaged.objects[giant].counters == %{"-1/-1" => 2}
    assert damaged.objects[giant].damage_marked == 0
    finish(damaged, giant, spare)
  end

  # CR 400.7, 601.2c
  test "blinking one of two damaged creatures preserves only the other's eligibility" do
    field = [
      entry("Hill Giant"),
      entry("Hill Giant"),
      entry("Eldrazi Displacer") | List.duplicate(entry("Wastes"), 3)
    ]

    {s, [one, two, source | _]} = board(field, ["Shock", "Shock", "Crushing Pain"])

    pay =
      s
      |> hit(one)
      |> hit(two)
      |> act({:activate_ability, source, {:line, 2}})
      |> reply([{:object, one}])

    assert {:ok, stack, _} = PaymentPlanner.auto_pay(pay, :a, sources: :lands_only)
    out = passes(stack)
    [fresh] = out.zones.battlefield -- s.zones.battlefield
    assert out.objects[fresh].entity_id == s.objects[one].entity_id
    finish(out, two, fresh)
  end

  # CR 615.6
  test "after Fog only the creature later hit by Shock qualifies" do
    {s, [a], [b]} =
      combat(
        [entry("Hill Giant")],
        [entry("Hill Giant")],
        1,
        Enum.map(["Fog", "Shock", "Crushing Pain"], &free/1)
      )

    fogged = s |> reply(%{b => a}) |> cast() |> passes() |> passes()
    assert fogged.step == :combat_damage
    fogged |> hit(b) |> finish(b, a)
  end
end
