defmodule Preme.DepartureTest do
  use ExUnit.Case, async: true
  alias Preme.CardStore
  alias Preme.Effects.Departure
  alias Preme.Effects.EachPlayer
  alias Preme.Effects.EachPlayer.ChooseAndMove
  alias Preme.Events
  alias Preme.Oracle.Setup
  alias Preme.Prompt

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
    empty = %{"filler" => 0}

    {:ok, state, _} =
      Setup.build(%{"setup" => %{"alice" => empty, "bob" => empty}}, CardStore.new([]))

    meta = %{frames: [], ctx: %{}, env: %{}, on_complete: nil}
    branch = %{paid_pids: [], unpaid_pids: [], payment_events: []}

    assert {:unpaid, :alice, ^branch} =
             Departure.owner(
               :alice,
               :handle_optional_named_cost,
               Map.put(meta, :branch_acc, branch)
             )

    move_meta =
      Map.merge(meta, %{
        question: ChooseAndMove,
        current: {:alice, nil},
        waiting: [],
        answers: [],
        params: %{from_zone: :battlefield, pred: :self, dest: :hand, opts: %{min: 0, max: 1}}
      })

    prompt = %Prompt{
      id: 1,
      player_id: :alice,
      kind: :confirm_may,
      message: "Choose",
      options: %{action: :move_zone, object_id: 1},
      continuation: {EachPlayer, :handle_answer, move_meta}
    }

    alice_lost = put_in(state.players.alice.lost?, true)

    assert {:ok, _final, events} =
             EachPlayer.handle_player_departed(alice_lost, prompt, :handle_answer, move_meta, [])

    refute Enum.any?(events, &match?(%Events.OptionalActionDeclined{}, &1))
  end
end
