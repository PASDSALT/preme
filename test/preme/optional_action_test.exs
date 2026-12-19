defmodule Preme.Effects.OptionalActionTest do
  use ExUnit.Case, async: true

  alias Preme.Effects.OptionalAction

  test "only the leading named move for the same decider becomes mandatory" do
    move = {:choose_and_move, :may_player, :hand, :self, :exile, %{min: 0}}
    required = put_elem(move, 5, %{min: 1})
    wrapped = {:seq, [{:let, :card, move, move}, move]}

    assert OptionalAction.maybe_force_may_named_move_min(:controller, wrapped) ==
             {:seq, [{:let, :card, required, move}, move]}

    for other <- [
          put_elem(move, 1, :opponent),
          put_elem(move, 3, :card),
          put_elem(move, 5, %{min: 2})
        ] do
      assert OptionalAction.maybe_force_may_named_move_min(:controller, other) == other
    end
  end
end
