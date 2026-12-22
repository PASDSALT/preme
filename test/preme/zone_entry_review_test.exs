defmodule Preme.ZoneEntryReviewTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, Engine, EventPipeline, Events.MoveZone}
  alias Preme.EventPipeline.Entry

  test "a lost controller stops entry but a missing controller does not count as lost" do
    live = %Preme.Player{id: :a, name: "A"}
    obj = %{zone: :exile, owner_id: :a, object_id: 1, base: nil}
    event = %MoveZone{object_id: 1, to: :battlefield}
    lookup = fn _ -> %{types: [:land]} end
    assert ^event = Entry.check(%{players: %{}}, obj, event, lookup)
    assert ^event = Entry.check(%{players: %{a: live}}, obj, event, lookup)
    assert :drop = Entry.check(%{players: %{a: %{live | lost?: true}}}, obj, event, lookup)
  end

  test "a replacement changes the proposed destination and execution observes the current types" do
    state = %{players: %{}}
    obj = %{owner_id: :a, zone: :stack, object_id: 1, base: nil}
    move = %MoveZone{object_id: 1, to: :battlefield}
    assert ^move = Entry.check(state, obj, move, fn _ -> %{types: [:creature]} end)

    assert %{to: {:graveyard, :a}} =
             Entry.check(state, obj, move, fn _ -> %{types: [:instant]} end)

    skip = fn _ -> flunk("unexpected characteristics lookup") end
    changed = %{move | to: :exile}
    assert ^changed = Entry.check(state, obj, changed, skip)
    face = %CardDefinition{name: "Front", oracle_id: "front", layout: "normal", types: [:instant]}
    card = %{face | layout: "modal_dfc", faces: [face, %{face | types: [:land]}]}
    obj = %{obj | base: card}
    assert %{to: {:graveyard, :a}} = Entry.check(state, obj, move, skip)

    for meta <- [%{active_face: 2}, %{face_down?: true}] do
      assert %{to: :battlefield} = Entry.check(state, obj, %{move | meta: meta}, skip)
    end
  end

  test "owner normalization can turn a move into repositioning without changing identity" do
    card = %CardDefinition{
      name: "Card",
      oracle_id: "card",
      layout: "normal",
      types: [:land],
      supported?: true
    }

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :precombat_main,
        players: %{a: %{library: [%{card_def: card}, %{card_def: card}]}, b: %{}}
      })

    [one, two] = state.zones[{:library, :a}]
    mv = %MoveZone{object_id: two, to: {:library, :b}, position: :top}
    {done, [%MoveZone{new_object_id: ^two}]} = EventPipeline.apply_all(state, [mv])
    assert done.zones[{:library, :a}] == [two, one]
    assert done.objects[two].entity_id == state.objects[two].entity_id
    assert is_integer(done.objects[two].meta.move_batch_id)
    assert done.objects[one] == state.objects[one]
  end

  test "replacements normalize foreign private zones before checking departed tokens" do
    token_card = %CardDefinition{
      name: "Soldier",
      oracle_id: "soldier-token",
      layout: "token",
      types: [:creature],
      subtypes: ["Soldier"],
      supported?: true
    }

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :precombat_main,
        players: %{a: %{graveyard: [%{card_def: token_card, kind: :token}]}, b: %{}}
      })

    [tok] = state.zones[{:graveyard, :a}]
    mv = %MoveZone{object_id: tok, to: {:graveyard, :b}}

    assert {:done, [%MoveZone{object_id: ^tok, to: {:graveyard, :a}}]} =
             Preme.Replacements.plan_batch(state, [mv])

    # Moving to a genuinely different zone is still dropped at planning.
    diff = %MoveZone{object_id: tok, to: {:hand, :b}}
    assert {:done, []} = Preme.Replacements.plan_batch(state, [diff])
  end
end
