defmodule Preme.TriggerCollectionTest do
  use ExUnit.Case, async: true
  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.Oracle.Setup

  test "a madness move queues its trigger only after the new object exists" do
    card = %CardDefinition{
      oracle_id: "sample",
      name: "Sample",
      types: [:instant],
      layout: "normal",
      supported?: true,
      abilities: []
    }

    setup = %{"alice" => %{"hand" => ["Sample"], "filler" => 0}, "bob" => %{"filler" => 0}}
    {:ok, state, _} = Setup.build(%{"setup" => setup}, CardStore.new([card]))
    [oid] = state.zones[{:hand, :alice}]

    move = %Events.MoveZone{
      object_id: oid,
      to: :exile,
      reason: :madness_exile,
      meta: %{madness_cost: %{G: 1}}
    }

    {after_move, events} = EventPipeline.apply_event(state, move)

    assert [
             %Events.MoveZone{new_object_id: new_id},
             %Events.TriggerQueued{source_object_id: new_id, trigger_id: id}
           ] = events

    assert [%{id: ^id, source_zone: :exile, effect: {:madness_trigger, ^new_id, ^oid, %{G: 1}}}] =
             after_move.pending_triggers

    assert after_move.zones.stack == []
  end
end
