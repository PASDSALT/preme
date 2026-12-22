defmodule Preme.Stack.CostEventsTest do
  use ExUnit.Case, async: true

  alias Preme.{CardDefinition, CardStore, Events, GameState}
  alias Preme.Oracle.Setup
  alias Preme.Stack.CostEvents

  setup do
    card = %CardDefinition{
      oracle_id: "c",
      name: "Creature",
      layout: "normal",
      types: [:creature],
      power: 1,
      toughness: 1,
      abilities: [],
      supported?: true
    }

    alice = %{"filler" => 0, "hand" => List.duplicate("Creature", 5)}
    scenario = %{"seed" => 17, "setup" => %{"alice" => alice, "bob" => %{"filler" => 0}}}
    {:ok, state, _} = Setup.build(scenario, CardStore.new([card]))
    [source | cards] = state.zones[{:hand, :alice}]
    %{state: state, obj: state.objects[source], cards: cards}
  end

  defp discard_costs(ctx, costs, selected) do
    ability = %{cost: costs, cycling?: true}

    CostEvents.activation(ctx.state, :alice, ctx.obj, ability, selected, fn cost, _, _, _, _ ->
      flunk("unexpected fixed cost #{inspect(cost)}")
    end)
  end

  test "self and selected cards are reserved before random and whole-hand discards", ctx do
    [reserved | available] = ctx.cards
    selected = CostEvents.discards([reserved], :alice, false)
    costs = [:discard_hand, {:discard_random, {:type, :creature}, 1}, {:discard, :self}]
    {[picked], expected} = GameState.pick_random(ctx.state, available, 1)
    {state, [], events} = discard_costs(ctx, costs, selected)
    assert state == expected
    refute state.rng == ctx.state.rng

    assert [%Events.DiscardCard{reason: :cycling}, %Events.DiscardCard{filtered_cost?: true} | _] =
             events

    assert Enum.map(events, & &1.object_id) ==
             [ctx.obj.object_id, picked] ++ (available -- [picked]) ++ [reserved]
  end

  test "choosing the entire eligible hand consumes no randomness", ctx do
    costs = [{:discard_random, :any, 4}, {:discard, :self}]
    {state, [], events} = discard_costs(ctx, costs, [])
    assert state == ctx.state
    assert Enum.map(events, & &1.object_id) == [ctx.obj.object_id | ctx.cards]
  end

  test "successive random discards draw from the remaining cards", ctx do
    costs = [{:discard, :self}, {:discard_random, :any, 1}, {:discard_random, :any, 1}]
    {[first], step} = GameState.pick_random(ctx.state, ctx.cards, 1)
    {[second], expected} = GameState.pick_random(step, ctx.cards -- [first], 1)
    {state, [], events} = discard_costs(ctx, costs, [])
    assert state == expected
    assert Enum.map(events, & &1.object_id) == [ctx.obj.object_id, first, second]
  end

  test "taps are separate and each group keeps built events ahead of selected ones", ctx do
    [other | _] = ctx.cards
    fixed_tap = %Events.TapPermanent{object_id: ctx.obj.object_id, player_id: :alice}
    fixed_move = CostEvents.move(ctx.obj, :sacrifice)
    fixed_counter = CostEvents.add_counter(ctx.obj.object_id, :alice, "a", 1)
    [tap] = CostEvents.selected(ctx.state, :alice, :tap, [other], %{})
    [move] = CostEvents.selected(ctx.state, :alice, :return, [other], %{})

    [counter] =
      CostEvents.selected(ctx.state, :alice, :add_counters_other, [other], %{counter_kind: "b"})

    {state, taps, rest} =
      CostEvents.activation(
        ctx.state,
        :alice,
        ctx.obj,
        %{cost: [:tap]},
        [move, tap, counter],
        fn :tap, _, _, _, _ -> [fixed_move, fixed_tap, fixed_counter] end
      )

    assert state == ctx.state
    assert taps == [fixed_tap, tap]
    assert rest == [fixed_counter, counter, fixed_move, move]
    refute counter.from_effect?
  end

  test "life reservations count only this player's earlier cost losses", %{state: state} do
    life = state.players.alice.life

    previous = [
      %Events.LifeChange{player_id: :bob, delta: -4, reason: :cost, new_life: 16},
      %Events.LifeChange{player_id: :alice, delta: -2, reason: :damage, new_life: 18}
    ]

    ctx = %{selected_cost_events: previous, other: :preserved}
    assert {:ok, first} = CostEvents.reserve_life(state, :alice, ctx, 3)
    assert {:error, :unpayable_cost} = CostEvents.reserve_life(state, :alice, first, life - 2)
    assert {:ok, last} = CostEvents.reserve_life(state, :alice, first, life - 3)
    assert last.other == :preserved

    assert last.selected_cost_events ==
             previous ++
               [
                 %Events.LifeChange{
                   player_id: :alice,
                   delta: -3,
                   reason: :cost,
                   new_life: life - 3
                 },
                 %Events.LifeChange{
                   player_id: :alice,
                   delta: 3 - life,
                   reason: :cost,
                   new_life: 0
                 }
               ]
  end
end
