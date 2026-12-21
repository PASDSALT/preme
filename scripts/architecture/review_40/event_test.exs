defmodule Preme.Review.Event40 do
  use ExUnit.Case

  alias Preme.{
    CardDefinition,
    Engine,
    EventPipeline,
    Events,
    IR.Validator,
    Zones
  }

  defp board(event, filter, effect) do
    ab = %{kind: :triggered, id: :watch, line: 1, event: event, filter: filter, effect: effect}
    assert :ok = Validator.validate_ability(ab)

    [a, b, c, d] =
      for i <- 1..4,
          do: %{
            card_def: %CardDefinition{
              oracle_id: "id#{i}",
              name: "card#{i}",
              layout: "normal",
              types: [:creature],
              power: 5,
              toughness: 5,
              abilities: if(i == 1, do: [ab], else: []),
              supported?: true
            }
          }

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        players: %{a: %{battlefield: [a], hand: [d]}, b: %{battlefield: [b, c]}}
      })

    assert [1, 2, 3] = s.zones.battlefield
    assert [4] = Zones.ids(s, {:hand, :a})
    s
  end

  # The expected grouping for simultaneous noncombat hits needs rules adjudication.
  @tag :interpretation
  test "simultaneous split damage and sequential control" do
    s = board(:deals_damage, :self, {:change_life, :gain, :controller, :triggering_damage_amount})

    events =
      for i <- [2, 3], do: %Events.DealDamage{source_id: 1, target: {:object, i}, amount: i}

    amounts = fn t -> Enum.map(t.pending_triggers, & &1.triggering_event.amount) end
    seq = Enum.reduce(events, s, fn e, t -> elem(EventPipeline.apply_event(t, e), 0) end)
    assert amounts.(seq) == [2, 3]
    {combat, _} = EventPipeline.apply_all(s, Enum.map(events, &%{&1 | combat?: true}))
    assert amounts.(combat) == [5]
    {split, _} = EventPipeline.apply_all(s, events)
    assert amounts.(split) == [5]
  end
end
