defmodule Preme.VintageDamageTriggerReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]

  # Blind faults for 33, each applied separately
  # A. Trigger per damage source. Two blockers create two gains in one damage step.
  # B. Require the source to survive state-based actions. Lethal Shock loses the second gain.

  defp free(name), do: %{card_def: %{card(name) | mana_cost: %{}, mana_value: 0}}

  defp gain(s, player, amount) do
    assert [id] = s.zones.stack
    assert s.objects[id].controller_id == player
    assert s.players[player].life == amount - 1
    out = passes(s)
    assert out.zones.stack == []
    assert out.players[player].life == amount
    out
  end

  # CR 510.2, 603.2c, 700.1
  test "two blockers hit one Dromad simultaneously for one gain" do
    {s, [d], [x, y]} = combat([entry("Dromad Purebred")], List.duplicate(entry("Bear Cub"), 2))
    pick = s |> reply(%{x => d, y => d}) |> passes()
    damaged = reply(pick, %{d => %{x => 1, y => 0}})
    assert damaged.objects[d].damage_marked == 4
    gain(damaged, :a, 21)
  end

  # CR 120.4b, 117.5, 603.3, 704.5g
  test "successive hits trigger separately for the defender, even the lethal hit" do
    {s, _, [d, twin]} =
      combat([entry("Bear Cub")], List.duplicate(entry("Dromad Purebred"), 2), 1, [
        free("Lightning Bolt"),
        free("Shock")
      ])

    hit = fn state ->
      [id | _] = state.zones[{:hand, :a}]
      state |> act({:cast_spell, id}) |> reply([{:object, d}]) |> passes()
    end

    first = s |> reply(%{}) |> hit.() |> gain(:b, 21)
    assert first.objects[d].damage_marked == 3
    second = hit.(first)
    refute d in second.zones.battlefield
    assert twin in second.zones.battlefield
    gain(second, :b, 22)
  end

  # CR 120.3d, 120.4b–c
  test "a blocker hit by wither triggers without marks" do
    {s, [x], [d]} = combat([entry("Sickle Ripper")], [entry("Dromad Purebred")])
    damaged = s |> reply(%{d => x}) |> passes()
    assert damaged.objects[d].counters == %{"-1/-1" => 2}
    assert damaged.objects[d].damage_marked == 0
    gain(damaged, :b, 21)
  end

  # CR 615.6
  test "prevented combat damage leaves both Dromads silent" do
    {s, [a], [b]} =
      combat([entry("Dromad Purebred")], [entry("Dromad Purebred")], 1, [free("Fog")])

    [fog] = s.zones[{:hand, :a}]
    out = s |> reply(%{b => a}) |> act({:cast_spell, fog}) |> passes() |> passes()
    assert out.step == :combat_damage
    assert out.pending_prompt == nil
    assert out.zones.stack == []
    assert out.players.a.life == 20 and out.players.b.life == 20
  end
end
