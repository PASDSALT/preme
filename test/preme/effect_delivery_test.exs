defmodule Preme.EffectDeliveryTest do
  use ExUnit.Case, async: true

  alias Preme.{Engine, EventPipeline, Events, TestCardStore}
  alias Preme.Effects.VM
  alias Preme.Triggers.Collection

  @ctx %{controller_id: :a, source_object_id: nil}
  @upkeep %Events.StepChanged{phase: :beginning, step: :upkeep}

  setup do
    cards = TestCardStore.default!().by_name
    bear = %{card_def: Map.fetch!(cards, "Bear Cub")}

    {:ok, state, _} =
      Engine.from_setup(%{
        active_player_id: :a,
        turn_order: [:a, :b],
        step: :precombat_main,
        players: %{
          a: %{library: [bear, bear], hand: [bear], battlefield: [bear, bear], graveyard: [bear]},
          b: %{}
        }
      })

    %{state: state, cards: cards}
  end

  test "each face-down move follows the prior events exactly once", %{state: state} do
    [first, second] = state.zones[{:library, :a}]

    for effect <- [
          {:manifest, :controller, {:library_top, 2}, %{}},
          {:cloak, :controller, {:library_top, 2}}
        ] do
      {:ok, _, events} =
        VM.run(
          state,
          effect,
          Map.put(@ctx, :prior_events, [@upkeep])
        )

      assert [
               @upkeep,
               %Events.MoveZone{object_id: ^first, to: :battlefield},
               %Events.MoveZone{object_id: ^second, to: :battlefield}
             ] = events
    end
  end

  test "manifest counters use the new object ID and appear once", %{state: state} do
    effect = {:manifest, :controller, {:library_top, 1}, %{then_put_counters: {"+1/+1", 2}}}

    assert {:ok, _,
            [
              %Events.MoveZone{new_object_id: moved},
              %Events.AddCounter{object_id: moved, amount: 2}
            ]} = VM.run(state, effect, @ctx)
  end

  test "cloaking from hand emits the selected move only after the choice", %{state: state} do
    [card] = state.zones[{:hand, :a}]
    {:awaiting_input, :a, prompt, paused, []} = VM.run(state, {:cloak, :controller, :hand}, @ctx)
    {VM, :handle_choose_manifest_or_cloak_from_hand, ctx} = prompt.continuation

    assert {:ok, _, [%Events.MoveZone{object_id: ^card, to: :battlefield}]} =
             VM.handle_choose_manifest_or_cloak_from_hand(paused, prompt, [card], ctx)
  end

  test "manifest dread emits the look before the choice and both moves after it", %{state: state} do
    [other, chosen] = state.zones[{:library, :a}]

    {:awaiting_input, :a, prompt, paused, [%Events.CardsShown{}]} =
      VM.run(state, {:manifest_dread, :controller, %{}}, @ctx)

    {VM, :handle_choose_manifest_dread, ctx} = prompt.continuation

    assert {:ok, _,
            [
              %Events.MoveZone{object_id: ^chosen, to: :battlefield},
              %Events.MoveZone{object_id: ^other, to: {:graveyard, :a}}
            ]} =
             VM.handle_choose_manifest_dread(paused, prompt, [chosen], ctx)
  end

  test "suspend delivers one exile followed by counters and the ability grant", %{state: state} do
    [oid | _] = state.zones.battlefield

    {:ok, _, events} =
      VM.run(state, {:exile_and_suspend, :self, 2}, %{@ctx | source_object_id: oid})

    assert [
             %Events.MoveZone{object_id: ^oid, to: :exile, new_object_id: moved},
             %Events.AddCounter{object_id: moved, kind: "time", amount: 2},
             %Events.RegisterContinuousEffect{}
           ] = events
  end

  test "living swap never replays a move across the graveyard ordering prompt", %{state: state} do
    {:awaiting_input, :a, prompt, paused, events} = VM.run(state, {:living_swap, :creature}, @ctx)
    assert prompt.kind == :order_graveyard_cards

    assert [
             %Events.MoveZone{to: :exile},
             %Events.MoveZone{to: {:graveyard, :a}, object_id: x},
             %Events.MoveZone{to: {:graveyard, :a}, object_id: y}
           ] = events

    assert x != y
    {EventPipeline, :handle_graveyard_order, ctx} = prompt.continuation

    assert {:ok, _, [%Events.MoveZone{to: :battlefield}]} =
             EventPipeline.handle_graveyard_order(paused, prompt, prompt.options.cards, ctx)
  end

  test "Enervate waits through this turn and fires only on the first upkeep next turn", context do
    state = enervate(context) |> upkeep()
    assert state.pending_triggers == []
    next = next_turn(state, :b) |> upkeep()
    assert [_] = next.pending_triggers
    assert next.delayed_triggers == []
    assert upkeep(next).pending_triggers == next.pending_triggers
  end

  test "skipping the next turn's upkeep loses Enervate but preserves your next upkeep", context do
    state = enervate(context)
    [draw] = state.delayed_triggers
    personal = %{draw | filter: :controller, min_turn: nil, expires: :never}
    later = %{state | delayed_triggers: [draw, personal]} |> next_turn(:a) |> next_turn(:b)
    assert later.delayed_triggers == [personal]
    assert upkeep(later).pending_triggers == []
    assert [_] = later |> next_turn(:a) |> upkeep() |> Map.fetch!(:pending_triggers)
  end

  defp enervate(%{state: state, cards: cards}) do
    [%{effect: {:create_delayed_trigger, _} = effect}] =
      Enum.filter(cards["Enervate"].abilities, &match?({:create_delayed_trigger, _}, &1.effect))

    {:ok, state, _} = VM.run(state, effect, @ctx)
    state
  end

  defp upkeep(state) do
    {state, _} = Collection.collect(state, [@upkeep], state)
    state
  end

  defp next_turn(state, pid) do
    {state, _} =
      EventPipeline.apply_event(state, %Events.ExpireContinuousEffects{
        duration: :until_end_of_turn
      })

    %{state | active_player_id: pid, turn_number: state.turn_number + 1}
  end
end
