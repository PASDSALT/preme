defmodule Preme.PlayerStatusTest do
  use ExUnit.Case, async: true
  alias Preme.{Player, Effects.ExecutionContext, Triggers.Queue}

  test "skipping departed players differs from requiring a live recipient" do
    players = %{a: %Player{id: :a, name: "A"}, b: %Player{id: :b, name: "B", lost?: true}}
    state = %{players: players}

    for {id, status} <- [a: :live, b: :lost, c: :missing] do
      assert Player.status(players, id) == status
      assert Player.live?(players, id) == (status == :live)
      assert Player.lost?(players, id) == (status == :lost)
      assert ExecutionContext.live_player?(state, id) == (status == :live)
      assert Queue.player_lost?(state, id) == (status == :lost)
    end
  end
end
