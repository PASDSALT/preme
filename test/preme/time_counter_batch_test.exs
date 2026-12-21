defmodule Preme.TimeCounterBatchTest do
  use ExUnit.Case
  alias Preme.{Engine, Events, EventPipeline}
  import Preme.Test.Vintage, only: [entry: 1]

  test "Riftmarked Knight sees one last time counter in a simultaneous batch" do
    knight = Map.put(entry("Riftmarked Knight"), :counters, %{"time" => 2})

    {:ok, s, _} =
      Engine.from_setup(%{turn_order: [:a, :b], players: %{a: %{exile: [knight]}, b: %{}}})

    [id] = s.zones.exile
    assert s.objects[id].counters["time"] == 2

    for amounts <- [[2], [1, 1]] do
      events = for n <- amounts, do: %Events.RemoveCounter{object_id: id, kind: "time", amount: n}
      {t, _} = EventPipeline.apply_all(s, events)
      assert Map.get(t.objects[id].counters, "time", 0) == 0

      effects =
        for %{source_object_id: ^id, event: :last_time_counter_removed, effect: effect} <-
              t.pending_triggers,
            do: elem(effect, 0)

      assert {amounts, Enum.sort(effects)} == {amounts, [:create_token, :suspend_cast_trigger]}
    end
  end
end
