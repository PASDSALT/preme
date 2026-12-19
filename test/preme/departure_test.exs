defmodule Preme.DepartureTest do
  use ExUnit.Case, async: true
  alias Preme.CardStore
  alias Preme.Effects.Departure
  alias Preme.Oracle.Setup

  test "departed and already lost queued payers are appended in original order" do
    empty = %{"filler" => 0}

    {:ok, state, _} =
      Setup.build(%{"setup" => %{"alice" => empty, "bob" => empty}}, CardStore.new([]))

    state = put_in(state.players.bob.lost?, true)
    branch = %{more_pids: [:bob, :alice, :carol], unpaid_pids: [:dan], paid_pids: [:ed]}

    assert %{more_pids: [:alice], unpaid_pids: [:dan, :bob, :carol], paid_pids: [:ed]} =
             Departure.prune_branch(state, branch, :carol)
  end

  test "an interrupted payer is unpaid while a departed optional mover produces no decline event" do
    meta = %{frames: [], ctx: %{}, env: %{}, on_complete: nil}
    branch = %{paid_pids: [], unpaid_pids: [], payment_events: []}

    assert {:unpaid, :alice, ^branch} =
             Departure.owner(
               :alice,
               :handle_optional_named_cost,
               Map.put(meta, :branch_acc, branch)
             )

    move =
      Map.merge(meta, %{
        remaining_pids: [:bob],
        from_zone: :battlefield,
        pred: :any,
        dest: :hand,
        opts: %{},
        acc_oids: []
      })

    assert {:move, [:bob]} = Departure.owner(:alice, :handle_optional_named_move, move)

    assert {:declined, :move_zone, {:move, [:bob]}} =
             Departure.named_move(nil, move, [:bob], false)

    assert :fallback = Departure.owner(:alice, :handle_optional_named_move, %{})
  end
end
