defmodule Preme.NoncombatDamageTest do
  use ExUnit.Case, async: true

  alias Preme.{CardDefinition, Effects.VM, Engine, Events}

  setup do
    [one, two, land] =
      for id <- 1..3 do
        %{
          card_def: %CardDefinition{
            oracle_id: "card#{id}",
            name: "card#{id}",
            layout: "normal",
            types: if(id == 3, do: [:land], else: [:creature]),
            power: id,
            toughness: 8,
            supported?: true
          }
        }
      end

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b, :c],
        active_player_id: :b,
        players: %{a: %{battlefield: [one]}, b: %{battlefield: [two, land]}, c: %{}}
      })

    [first, second, other] = state.zones.battlefield

    ctx = %{
      controller_id: :a,
      source_object_id: first,
      targets: %{
        sources: [object: second, object: first],
        first: [object: first],
        second: [object: second],
        refs: [object: second, player: :a, object: other, player: :b]
      },
      divisions: %{
        refs: %{
          {:object, second} => 1,
          {:player, :a} => 2,
          {:object, other} => 3,
          {:player, :b} => 4
        }
      }
    }

    %{state: state, ctx: ctx, first: first, second: second}
  end

  defp hits(c, op) do
    assert {:ok, _, events} = VM.run(c.state, op, c.ctx)

    for %Events.DealDamage{source_id: id, target: target, amount: n, combat?: false} <- events,
        do: {id, target, n}
  end

  test "original target order and amounts survive an ineligible divided recipient", c do
    assert hits(c, {:deal_damage, {:slot, :refs}, {:divided, :refs}}) == [
             {c.first, {:object, c.second}, 1},
             {c.first, {:player, :a}, 2},
             {c.first, {:player, :b}, 4}
           ]
  end

  test "each explicit source deals its own damage in active player order", c do
    assert hits(c, {:deal_damage_from, {:slot, :sources}, {:slot, :refs}, 1}) ==
             for(
               source <- [c.second, c.first],
               target <- [player: :b, player: :a, object: c.second],
               do: {source, target, 1}
             )
  end

  test "batch preserves overlapping groups and skips a zero group", c do
    assert hits(
             c,
             {:deal_damage_batch,
              [{{:slot, :first}, 1}, {{:slot, :second}, 0}, {{:slot, :first}, 2}]}
           ) ==
             [{c.first, {:object, c.first}, 1}, {c.first, {:object, c.first}, 2}]
  end

  test "fight requires two live creatures and self-fight emits one hit", c do
    assert hits(c, {:fight, {:slot, :first}, {:slot, :first}}) == [
             {c.first, {:object, c.first}, 2}
           ]

    assert hits(c, {:fight, {:slot, :first}, {:slot, :second}}) ==
             [{c.first, {:object, c.second}, 1}, {c.second, {:object, c.first}, 2}]

    assert hits(c, {:fight, {:slot, :first}, {:slot, :missing}}) == []
  end
end
