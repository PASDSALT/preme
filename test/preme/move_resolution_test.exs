defmodule Preme.MoveResolutionTest do
  use ExUnit.Case, async: true
  alias Preme.{Effects.VM, Engine, Events, Zones}

  @token {:create_token, :controller,
          {:custom, %{colors: [], types: [:creature], subtypes: ["Cat"], power: 1, toughness: 1},
           []}, 1, %{}}

  test "a token still on the battlefield offers the position and resumes the sequence once" do
    {:ok, state, _} = Engine.from_setup(%{turn_order: [:a, :b], players: %{a: %{}, b: %{}}})

    op =
      {:seq,
       [
         @token,
         {:move_zone, {:objects_in, :battlefield, :any}, :library, %{position: :owner_choice}},
         {:change_life, :gain, :controller, 1}
       ]}

    assert {:awaiting_input, :a, prompt, paused, _} = VM.run(state, op, %{controller_id: :a})
    assert prompt.options.reason == :library_position
    assert {:ok, done, events} = Engine.handle_action(paused, :a, {:respond, prompt.id, :bottom})
    assert done.players.a.life == 21

    assert [%Events.MoveZone{to: {:library, :a}, position: :bottom}] =
             Enum.filter(events, &is_struct(&1, Events.MoveZone))
  end

  test "a token already in exile cannot prompt for a second move before state-based actions" do
    {:ok, state, _} = Engine.from_setup(%{turn_order: [:a, :b], players: %{a: %{}, b: %{}}})

    op =
      {:seq,
       [
         @token,
         {:move_zone, {:objects_in, :battlefield, :any}, :exile, %{}},
         {:move_zone, {:objects_in, :exile, :any}, :library, %{position: :owner_choice}},
         {:change_life, :gain, :controller, 1}
       ]}

    assert {:ok, after_move, events} = VM.run(state, op, %{controller_id: :a})
    assert after_move.players.a.life == 21
    assert Zones.count(after_move, {:library, :a}) == 0
    assert [%Events.MoveZone{to: :exile}] = Enum.filter(events, &is_struct(&1, Events.MoveZone))
  end
end
