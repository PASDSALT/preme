defmodule Preme.Stack.UndoCounterTest do
  use ExUnit.Case, async: true

  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events.AddCounter
  alias Preme.Events.RemoveCounter
  alias Preme.Oracle.Setup
  alias Preme.Stack.UndoDiff
  alias Preme.TestCardStore

  setup_all do
    setup = %{
      "alice" => %{
        "battlefield" => [
          %{"card" => "Morselhoarder", "counters" => %{"-1/-1" => 1, "flying" => 2}},
          "Phyrexian Altar",
          "Darksteel Colossus",
          "Jayemdae Tome"
        ],
        "hand" => ["Serra Angel"]
      },
      "bob" => %{}
    }

    {:ok, state, _} = Setup.build(%{"setup" => setup}, TestCardStore.default!())
    [id, altar, creature, tome] = state.zones.battlefield
    [spell] = state.zones[{:hand, :alice}]
    %{state: state, id: id, altar: altar, creature: creature, tome: tome, spell: spell}
  end

  defp step(state, answer) do
    case Engine.handle_action(state, :alice, answer) do
      {:awaiting_input, :alice, _, next, _} -> next
      {:ok, next, _} -> next
    end
  end

  test "CR 734.1 partial cast and activation rollback restore the last removed counter", ctx do
    for action <- [{:cast_spell, ctx.spell}, {:activate_ability, ctx.tome, {:line, 1}}] do
      restored =
        ctx.state
        |> step(action)
        |> step({:activate_mana_ability, ctx.id, {:line, 2}})
        |> step({:respond, :G})
        |> step({:activate_mana_ability, ctx.altar, {:line, 1}})
        |> step({:respond, [ctx.creature]})
        |> step({:respond, :R})
        |> step({:respond, :cancel})

      refute ctx.creature in restored.zones.battlefield
      assert restored.objects[ctx.id].counters == ctx.state.objects[ctx.id].counters

      assert restored.objects[ctx.id].counter_timestamps ==
               ctx.state.objects[ctx.id].counter_timestamps
    end
  end

  test "CR 613.7c reversing a placement restores the old timestamp even at equal count", %{
    state: state,
    id: id
  } do
    add = %AddCounter{object_id: id, kind: "flying"}
    remove = %RemoveCounter{object_id: id, kind: "flying"}

    for events <- [
          [add],
          [remove, add],
          [remove],
          [%{remove | amount: 2}],
          [%{add | kind: "trample"}]
        ] do
      {changed, _} = EventPipeline.apply_all(state, events)
      restored = UndoDiff.restore(changed, UndoDiff.between(state, changed))
      assert restored.objects[id] == state.objects[id]
    end
  end

  test "later retained additions win for the same and other kinds", %{state: state, id: id} do
    remove = %RemoveCounter{object_id: id, kind: "-1/-1"}
    {removed, _} = EventPipeline.apply_event(state, remove)

    for kind <- ["-1/-1", "flying"] do
      add = %AddCounter{object_id: id, kind: kind}
      {later, _} = EventPipeline.apply_event(removed, add)
      {expected, _} = EventPipeline.apply_event(state, add)
      restored = UndoDiff.restore(later, UndoDiff.between(state, removed))
      assert restored.objects[id] == expected.objects[id]
    end
  end
end
