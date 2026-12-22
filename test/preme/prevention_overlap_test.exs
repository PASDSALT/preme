Code.require_file("../support/prevention_helper.exs", __DIR__)

defmodule Preme.PreventionOverlapTest do
  use ExUnit.Case, async: true

  test "the affected player chooses which trigger survives, regardless of text or damage order" do
    for text <- [false, :equal, true], order <- [[1, 2], [2, 1]] do
      assert {:awaiting_input, :alice, %{kind: :choose_prevention_split}, paused, _} =
               PreventionProbe.apply_batch(text, order)

      for i <- 0..1 do
        allocation = %{i => 1, (1 - i) => 2}

        assert {:ok, after_damage, _} =
                 Preme.Engine.handle_action(paused, :alice, {:respond, allocation})

        gain = Enum.at(order, i)

        assert [%{effect: {:change_life, :gain, :controller, ^gain}}] =
                 after_damage.pending_triggers

        assert after_damage.players.alice.life == 19
        assert after_damage.replacement_effects == []
      end
    end
  end
end
