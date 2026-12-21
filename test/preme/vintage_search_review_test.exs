defmodule Preme.VintageSearchReviewTest do
  use ExUnit.Case, async: true
  import Preme.Test.Vintage
  import Preme.Test.CopyCost, only: [act: 2, reply: 2]
  alias Preme.{Engine, Events, Projection}

  @others [:a, :c, :spectator]
  @library ["Bear Cub", "Island", "Bear Cub"]

  defp stacked do
    assert {:ok, s, _} =
             Engine.from_setup(%{
               turn_order: [:a, :b, :c],
               players: %{
                 a: %{library: [entry("Plains")]},
                 b: %{
                   battlefield:
                     Enum.map(["Razaketh, the Foulblooded", "Hill Giant", "Bear Cub"], &entry/1),
                   library: Enum.map(@library, &entry/1)
                 },
                 c: %{library: [entry("Forest")]}
               }
             })

    [source, first, second] = s.zones.battlefield
    activate = {:activate_ability, source, {:line, 2}}

    stack =
      s
      |> act(:pass_priority)
      |> act(activate)
      |> reply([first])
      |> act(activate)
      |> reply([second])

    assert stack.players.b.life == 16
    assert [_, _] = stack.zones.stack
    stack
  end

  defp ask(stack) do
    before = stack |> act(:pass_priority) |> act(:pass_priority)

    assert {:awaiting_input, :b, %{kind: :search_library}, s, events} =
             checked_action(before, before.priority_player_id, :pass_priority)

    ids = s.zones[{:library, :b}]
    assert %{min: 1, max: 1, candidates: ^ids} = s.pending_prompt.options

    for viewer <- [:b | @others] do
      log = Projection.filter_events(events, before, s, viewer)

      assert %{cards: cards, viewers: [:b], count: count} =
               Enum.find(log, &(&1.type == :cards_shown))

      assert count == length(ids)

      if viewer == :b do
        assert Enum.map(cards, & &1.name) == Enum.map(ids, &s.objects[&1].base.name)
      else
        assert is_nil(cards)
        assert {:error, _} = checked_action(s, viewer, {:respond, s.pending_prompt.id, [hd(ids)]})
      end
    end

    s
  end

  defp take(s, id) do
    assert {:ok, out, events} = checked_action(s, :b, {:respond, s.pending_prompt.id, [id]})
    assert %{object_id: ^id, new_object_id: new} = single_event!(events, Events.MoveZone)
    assert out.objects[new].entity_id == s.objects[id].entity_id
    assert new in out.zones[{:hand, :b}]
    assert Enum.sort(out.zones[{:library, :b}]) == Enum.sort(s.zones[{:library, :b}] -- [id])

    public =
      for viewer <- @others do
        log = Projection.filter_events(events, s, out, viewer)

        assert [
                 %{
                   type: :move_zone,
                   reason: :search,
                   card: nil,
                   previous_object_id: nil,
                   new_object_id: nil
                 },
                 %{type: :shuffle_library, player_id: :b}
               ] = Enum.filter(log, &(&1.type in [:move_zone, :shuffle_library]))

        {log, Projection.for_player(out, viewer)}
      end

    {out, public}
  end

  test "two nonactive searches keep identical copies distinct and hide both decisions" do
    first = stacked() |> ask()

    outcomes =
      for id <- first.zones[{:library, :b}] do
        {one, public} = take(first, id)
        second = ask(one)
        remaining = second.zones[{:library, :b}]

        assert {:error, _} =
                 checked_action(second, :b, {:respond, first.pending_prompt.id, [hd(remaining)]})

        assert {:error, :invalid_search_choice} = checked_action(second, :b, {:respond, [id]})

        branches =
          for next <- remaining do
            {out, log} = take(second, next)
            assert out.zones.stack == []
            assert length(out.zones[{:hand, :b}]) == 2
            log
          end

        {public, Enum.uniq(branches)}
      end

    assert [{_, [_]}] = Enum.uniq(outcomes)
  end
end
