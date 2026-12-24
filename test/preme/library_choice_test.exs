defmodule Preme.LibraryChoiceTest do
  use ExUnit.Case, async: true

  alias Preme.CardStore
  alias Preme.Effects.EachPlayer
  alias Preme.Effects.EachPlayer.Scry
  alias Preme.Effects.EachPlayer.Surveil
  alias Preme.Effects.LibraryChoice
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

  test "an empty library records an automatic choice before the next prompt and omits departed seats" do
    empty = %{"filler" => 0}

    {:ok, state, _} =
      Setup.build(%{"setup" => %{"alice" => empty, "bob" => empty}}, CardStore.new([]))

    resume = %{frames: [], ctx: %{controller_id: :alice}, env: %{}, on_complete: nil}

    for {kind, question, destination, event} <- [
          {:scry, Scry, :bottom, Events.ScryCompleted},
          {:surveil, Surveil, :graveyard, Events.SurveilCompleted}
        ] do
      assert {:awaiting_input, :bob, prompt, paused, []} =
               EachPlayer.start_items(state, question, [alice: [], bob: [7]], %{}, [], resume)

      assert paused.pending_prompt == prompt
      assert prompt.kind == kind
      assert prompt.options == %{cards: [7], count: 1, earlier_choices: []}
      assert {EachPlayer, :handle_answer, data} = prompt.continuation

      auto_val = %{destination => [], top: [], looked_count: 0}

      assert data ==
               Map.merge(resume, %{
                 question: question,
                 current: {:bob, [7]},
                 waiting: [],
                 answers: [%{player_id: :alice, subject: [], value: auto_val, auto?: true}],
                 params: %{}
               })

      assert {:ok, _done, [completed]} =
               EachPlayer.start_items(state, question, [alice: []], %{}, [], resume)

      assert completed == struct!(event, Map.put(auto_val, :player_id, :alice))

      departed = put_in(state.players.alice.lost?, true)

      assert {:ok, _done, []} =
               EachPlayer.start_items(departed, question, [alice: []], %{}, [], resume)

      assert {:ok, _done, []} =
               EachPlayer.start_items(departed, question, [alice: [7]], %{}, [], resume)
    end
  end
end
