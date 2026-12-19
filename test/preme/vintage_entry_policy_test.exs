defmodule Preme.VintageEntryPolicyTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Engine, PaymentPlanner, Projection}
  alias Preme.Playtest.Policy.Heuristic
  alias Preme.Playtest.Runner

  for {card_name, lands, expected} <- [
        {"Starscape Cleric", ~w(Swamp Forest Forest Forest Forest), :decline},
        {"Starscape Cleric", ~w(Swamp Swamp Forest Forest Forest), 0},
        {"Galadhrim Brigade", ~w(Forest Forest Plains Plains Plains Plains Plains), 1},
        {"Galadhrim Brigade", ~w(Forest Forest Forest Plains Plains Plains Plains), 2}
      ] do
    test "#{card_name} with #{inspect(lands)} keeps a payable cast" do
      assert {:ok, s, _} =
               Engine.from_setup(%{
                 turn_order: [:a, :b],
                 step: :precombat_main,
                 players: %{
                   a: %{
                     hand: [entry(unquote(card_name))],
                     battlefield: Enum.map(unquote(lands), &entry/1)
                   },
                   b: %{}
                 }
               })

      [id] = s.zones[{:hand, :a}]
      assert {:awaiting_input, :a, prompt, pick, _} = checked_action(s, :a, {:cast_spell, id})
      view = Projection.for_player(pick, :a)
      {answer, _} = Heuristic.answer_prompt(view, view.pending_prompt, [], %{})
      choice = Runner.affordable_entry_answer(pick, prompt, answer)
      assert choice == unquote(expected)

      assert {:awaiting_input, :a, %{kind: :pay_mana}, pay, _} =
               checked_action(pick, :a, {:respond, choice})

      assert {:ok, cast, _} = PaymentPlanner.auto_pay(pay, :a, sources: :all_sources)
      assert [_] = cast.zones.stack
    end
  end
end
