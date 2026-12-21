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

  test "a mandatory same-zone move repositions a card even when an optional move would be skipped" do
    entry = %{
      card_def: %Preme.CardDefinition{
        oracle_id: "one",
        name: "one",
        layout: "normal",
        types: [:land],
        supported?: true
      }
    }

    {:ok, state, _} =
      Engine.from_setup(%{turn_order: [:a, :b], players: %{a: %{hand: [entry, entry]}, b: %{}}})

    hand = {:hand, :a}
    [first, second] = Zones.ids(state, hand)
    ctx = %{controller_id: :a, targets: %{t: [object: first]}}
    refute Preme.Effects.OptionalAction.may_move_object_legal?(state, first, :hand, %{}, ctx)
    assert {:ok, done, _} = VM.run(state, {:move_zone, {:slot, :t}, :hand, %{}}, ctx)
    assert Zones.ids(done, hand) == [second, first]
  end
end
