defmodule Preme.RandomDiscardBindingTest do
  use ExUnit.Case, async: true

  test "each child is traversed and each consenting player's branch is bound" do
    a = {:discard_cards_random, :controller, 1}
    b = {:discard_cards_random, :controller, 2}

    for wrapper <- [
          fn x, y -> {:seq, [x, y]} end,
          fn x, y -> {:let, :answer, x, y} end,
          fn x, y -> {:if, true, x, y} end,
          fn x, y -> {:let_objects, :cards, :self, {:seq, [x, y]}} end,
          fn x, y -> {:let_int, :n, 1, {:seq, [x, y]}} end
        ] do
      op = wrapper.(a, b)
      assert Preme.IR.Op.reachable_ops(op) == [a, b]
      bound = Preme.Effects.PlayerBinding.bind(op, {:player, :bob}, :each_opponent, :may)
      assert bound == wrapper.(put_elem(a, 1, {:player, :bob}), put_elem(b, 1, {:player, :bob}))
    end

    for op <- [
          {:may, :controller, a},
          {:may_pay_cost, :controller, [], %{if_paid: a, if_not_paid: b}},
          {:remove_counter_if_you_do, :self, "+1/+1", 1, a}
        ] do
      assert a in Preme.IR.Op.reachable_ops(op)
      if elem(op, 0) == :may_pay_cost, do: assert(b in Preme.IR.Op.reachable_ops(op))
    end
  end

  test "the consenting opponent discards at random" do
    for source <- [:controller, :may_player, :each_opponent] do
      op = {:discard_cards_random, source, 1}

      assert {:discard_cards_random, {:player, :bob}, 1} =
               Preme.Effects.PlayerBinding.bind(op, {:player, :bob}, :each_opponent, :may)
    end
  end

  test "a consenting opponent cannot discard randomly from an empty hand" do
    {:ok, state, _} =
      Preme.Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 9,
        players: %{alice: %{}, bob: %{}}
      })

    refute Preme.Effects.OptionalAction.may_option_legal?(
             state,
             :bob,
             {:discard_cards_random, :controller, 1},
             {true, :each_opponent},
             %{controller_id: :alice},
             %{}
           )
  end
end
