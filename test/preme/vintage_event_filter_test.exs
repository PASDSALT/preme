defmodule Preme.VintageEventFilterTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  alias Preme.{Engine, Projection}

  test "a shared transition keeps each draw private in any viewing order" do
    {:ok, s, _} =
      Engine.from_setup(%{
        step: :upkeep,
        turn_order: [:a, :b, :c, :d],
        players: %{a: %{library: [entry("Forest")]}, b: %{}, c: %{}, d: %{}}
      })

    before =
      Enum.reduce([:a, :b, :c], s, fn pid, acc ->
        assert {:ok, next, _} = checked_action(acc, pid, :pass_priority)
        next
      end)

    assert {:ok, after_draw, events} = checked_action(before, :d, :pass_priority)
    assert [id] = after_draw.zones[{:hand, :a}]
    filter = Projection.event_filter(events, before, after_draw)

    for viewer <- [:a, :b, :spectator, :c, :a, :d, :spectator] do
      filtered = filter.(viewer)
      assert filtered == Projection.filter_events(events, before, after_draw, viewer)
      assert [card] = for(%{type: :draw_card, card: card} <- filtered, do: card)
      assert card == if(viewer == :a, do: %{object_id: id, name: "Forest"}, else: nil)
    end

    assert Projection.event_filter([], before, after_draw).(:spectator) == []
  end
end
