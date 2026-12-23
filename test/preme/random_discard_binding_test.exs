defmodule Preme.RandomDiscardBindingTest do
  use ExUnit.Case, async: true

  test "the consenting opponent discards at random" do
    for source <- [:controller, :may_player, :each_opponent] do
      op = {:discard_cards_random, source, 1}

      assert {:discard_cards_random, {:player, :bob}, 1} =
               Preme.Effects.PlayerBinding.bind(op, {:player, :bob}, :each_opponent, :may)
    end
  end
end
