defmodule Preme.VintageBeforeAttackersTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, passes: 1, reply: 2]
  alias Preme.{Engine, GameState}

  @sources [
    {"Hua Tuo, Honored Physician", 1},
    {"Stern Marshal", 1},
    {"Capricious Sorcerer", 1},
    {"Shu Farmer", 1},
    {"Goblin Firestarter", 1},
    {"Talas Researcher", 1},
    {"Fire Bowman", 1},
    {"King's Assassin", 1},
    {"Loyal Retainers", 1},
    {"Lu Su, Wu Advisor", 1},
    {"Wu Longbowman", 1},
    {"Pang Tong, \"Young Phoenix\"", 1},
    {"Alaborn Veteran", 1},
    {"Cao Cao, Lord of Wei", 1},
    {"Norwood Priestess", 1},
    {"Xiahou Dun, the One-Eyed", 2},
    {"Temple Elder", 1},
    {"Steam Catapult", 1},
    {"Cunning Advisor", 1},
    {"Stone Catapult", 1},
    {"Zhuge Jin, Wu Strategist", 1},
    {"Apprentice Sorcerer", 1},
    {"Xun Yu, Wei Advisor", 1}
  ]

  defp board(name, step, active) do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b],
               active_player_id: active,
               step: step,
               players: %{
                 a: %{
                   battlefield: [entry(name), entry("Bear Cub")],
                   hand: [entry("Bear Cub")],
                   graveyard: [entry("Krenko, Mob Boss"), entry("Black Knight")],
                   library: [entry("Island")]
                 },
                 b: %{
                   battlefield: [Map.put(entry("Hill Giant"), :tapped?, true)],
                   hand: [entry("Island"), entry("Swamp")]
                 }
               }
             })

    if active == :a, do: s, else: act(s, :pass_priority)
  end

  for {name, line} <- @sources do
    test "#{name} opens on its controller's turn and closes at declaration" do
      for {step, active} <- [
            {:upkeep, :a},
            {:draw, :a},
            {:precombat_main, :a},
            {:beginning_of_combat, :a},
            {:declare_attackers, :a},
            {:end_of_combat, :a},
            {:postcombat_main, :a},
            {:upkeep, :b},
            {:beginning_of_combat, :b}
          ] do
        s = board(unquote(name), step, active)
        action = {:activate_ability, hd(s.zones.battlefield), {:line, unquote(line)}}

        if active == :a and step in [:upkeep, :draw, :precombat_main, :beginning_of_combat] do
          assert action in Engine.legal_actions(s, :a)
          act(s, action)
        else
          refute action in Engine.legal_actions(s, :a)
          assert {:error, :activation_condition_not_met} = checked_action(s, :a, action)
        end
      end
    end
  end

  test "a second combat after an empty attack does not reopen the window" do
    s = board("Shu Farmer", :beginning_of_combat, :a)
    action = {:activate_ability, hd(s.zones.battlefield), {:line, 1}}
    s = put_in(s.turn_schedule.extra_phases_after, %{combat: [:combat]})
    assert action in Engine.legal_actions(s, :a)
    declared = s |> passes() |> reply(%{})
    refute action in Engine.legal_actions(declared, :a)
    second = declared |> passes() |> passes()
    assert second.step == :beginning_of_combat
    assert {:ok, saved} = GameState.from_binary(GameState.to_binary(second))
    assert {:error, :activation_condition_not_met} = checked_action(saved, :a, action)
  end

  test "skipping combat closes the window after precombat main" do
    s = board("Temple Elder", :precombat_main, :a)
    action = {:activate_ability, hd(s.zones.battlefield), {:line, 1}}
    assert action in Engine.legal_actions(s, :a)

    next =
      s
      |> put_in([Access.key(:turn_schedule), Access.key(:pending_phase_queue)], [:postcombat_main])
      |> passes()

    assert next.phase == :postcombat_main
    refute action in Engine.legal_actions(next, :a)
  end
end
