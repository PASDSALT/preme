defmodule Preme.LibraryChoiceTest do
  use ExUnit.Case, async: true

  alias Preme.CardStore
  alias Preme.Effects.LibraryActions
  alias Preme.Effects.LibraryChoice
  alias Preme.Effects.VM
  alias Preme.Events
  alias Preme.Oracle.Setup

  test "a partition accepts arbitrary order and empty piles but uses each displayed ID once" do
    assert LibraryChoice.partition?([], [], [])

    for order <- [[1, 2, 3], [3, 1, 2], [2, 3, 1]], at <- 0..3 do
      {first, second} = Enum.split(order, at)
      assert LibraryChoice.partition?(first, second, [1, 2, 3])
      refute LibraryChoice.partition?(first, second ++ [1], [1, 2, 3])
    end

    refute LibraryChoice.partition?([1, 1], [], [1, 2])
    refute LibraryChoice.partition?([1], [3], [1, 2])
    refute LibraryChoice.partition?([1 | :bad], [2], [1, 2])
    refute LibraryChoice.partition?([1], [2 | :bad], [1, 2])
  end

  test "an empty library records a choice before the next prompt and keeps the original callback" do
    empty = %{"filler" => 0}

    {:ok, state, _} =
      Setup.build(%{"setup" => %{"alice" => empty, "bob" => empty}}, CardStore.new([]))

    resume = %{frames: [], ctx: %{controller_id: :alice}, env: %{}, on_complete: nil}

    for {kind, owner, callback, key, destination, event} <- [
          {:scry, VM, :handle_scry, :chosen_scries, :bottom, Events.ScryCompleted},
          {:surveil, LibraryActions, :handle_surveil, :chosen_surveils, :graveyard,
           Events.SurveilCompleted}
        ] do
      assert {:awaiting_input, :bob, prompt, paused, []} =
               LibraryChoice.collect(
                 state,
                 kind,
                 [alice: [], bob: [7]],
                 [],
                 resume,
                 {owner, callback},
                 []
               )

      assert paused.pending_prompt == prompt
      assert prompt.kind == kind
      assert prompt.options == %{cards: [7], count: 1}
      assert {^owner, ^callback, data} = prompt.continuation
      choice = %{destination => [], player_id: :alice, top: [], looked_count: 0}
      assert data == Map.merge(resume, %{key => [choice], pending_players: []})

      assert {:complete, [completed]} =
               LibraryChoice.collect(state, kind, [], [choice], resume, {owner, callback}, [])

      assert completed == struct!(event, choice)
      departed = put_in(state.players.alice.lost?, true)

      assert {:complete, []} =
               LibraryChoice.collect(departed, kind, [], [choice], resume, {owner, callback}, [])

      assert {:complete, []} =
               LibraryChoice.collect(
                 departed,
                 kind,
                 [alice: [7]],
                 [],
                 resume,
                 {owner, callback},
                 []
               )
    end
  end
end
