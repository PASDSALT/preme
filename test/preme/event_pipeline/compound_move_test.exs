defmodule Preme.EventPipeline.CompoundMoveTest do
  use ExUnit.Case, async: true

  alias Preme.EventPipeline.CompoundMove
  alias Preme.Events

  test "for_play_land preserves active_face and defaults nil to 1" do
    assert %Events.MoveZone{
             object_id: 5,
             to: :battlefield,
             controller_id: :alice,
             reason: :play_land,
             position: :bottom,
             meta: %{active_face: 2}
           } =
             CompoundMove.for_play_land(%Events.PlayLand{
               player_id: :alice,
               object_id: 5,
               active_face: 2
             })

    assert %Events.MoveZone{meta: %{active_face: 1}} =
             CompoundMove.for_play_land(%Events.PlayLand{
               player_id: :alice,
               object_id: 5,
               active_face: nil
             })
  end

  test "for_destroy routes to owner graveyard and defaults reason to :destroy" do
    assert %Events.MoveZone{
             object_id: 7,
             to: {:graveyard, :bob},
             controller_id: :bob,
             reason: :destroy,
             position: :top
           } = CompoundMove.for_destroy(%Events.DestroyPermanent{object_id: 7}, :bob)

    assert %Events.MoveZone{reason: :sba_lethal} =
             CompoundMove.for_destroy(
               %Events.DestroyPermanent{object_id: 7, reason: :sba_lethal},
               :bob
             )
  end

  test "for_discard marks discard? and preserves reason and caused_by_controller_id" do
    assert %Events.MoveZone{
             object_id: 9,
             to: {:graveyard, :alice},
             controller_id: :alice,
             reason: :cycling,
             position: :top,
             discard?: true,
             caused_by_controller_id: :bob
           } =
             CompoundMove.for_discard(%Events.DiscardCard{
               player_id: :alice,
               object_id: 9,
               reason: :cycling,
               caused_by_controller_id: :bob
             })
  end

  test "for_counter preserves explicit move or builds default countered move" do
    custom = %Events.MoveZone{object_id: 4, to: :exile, controller_id: :alice, reason: :countered}

    assert ^custom =
             CompoundMove.for_counter(
               %Events.CounterStackObject{object_id: 4, move: custom},
               :alice
             )

    assert %Events.MoveZone{
             object_id: 4,
             to: {:graveyard, :alice},
             controller_id: :alice,
             reason: :countered,
             position: :top
           } = CompoundMove.for_counter(%Events.CounterStackObject{object_id: 4}, :alice)
  end

  test "for_surveil and for_draw build expected MoveZone structs" do
    assert %Events.MoveZone{
             object_id: 11,
             to: {:graveyard, :alice},
             controller_id: :alice,
             reason: :surveil,
             position: :top
           } = CompoundMove.for_surveil(:alice, 11)

    assert %Events.MoveZone{
             object_id: 12,
             to: {:hand, :bob},
             controller_id: :bob,
             reason: :draw,
             position: :bottom
           } = CompoundMove.for_draw(:bob, 12)
  end
end
