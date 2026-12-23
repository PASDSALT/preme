defmodule Preme.RandomDiscardBindingTest do
  use ExUnit.Case, async: true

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
