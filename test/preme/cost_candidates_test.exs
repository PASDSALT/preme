defmodule Preme.Stack.CostCandidatesTest do
  use ExUnit.Case, async: true

  alias Preme.Characteristics
  alias Preme.CostSolver
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.Stack.CostCandidates
  alias Preme.Stack.CounterRemoval

  setup do
    objects =
      Map.new(1..5, fn id ->
        {id,
         struct(GameObject,
           object_id: id,
           entity_id: 10 + id,
           tapped?: id == 2,
           counters: %{"charge" => 3}
         )}
      end)

    chars =
      Map.new(1..5, fn id ->
        {id, struct(Characteristics, controller_id: if(id == 3, do: 2, else: 1))}
      end)

    state =
      struct(Preme.GameState,
        objects: objects,
        zones: %{:battlefield => [3, 2, 1], {:hand, 1} => [5, 4]}
      )

    cast = %{spell_id: 1, selected_cost_oids: MapSet.new([2, 5])}
    %{state: state, chars: chars, cast: cast}
  end

  test "spell and activation reveals reuse a selected hand card", %{
    state: state,
    chars: chars,
    cast: cast
  } do
    assert [5, 4] == CostCandidates.spell(state, 1, :reveal_from_hand, :any, cast, chars)

    assert [5, 4] ==
             CostCandidates.activation(
               state,
               1,
               state.objects[1],
               :reveal_from_hand,
               :any,
               cast.selected_cost_oids,
               chars
             )

    assert [4] ==
             CostCandidates.discard(
               state,
               1,
               state.objects[1],
               :any,
               cast.selected_cost_oids,
               chars
             )
  end

  test "adding counters allows an already selected permanent in battlefield order", %{
    state: state,
    chars: chars,
    cast: cast
  } do
    assert [1] == CostCandidates.spell(state, 1, :sacrifice, :any, cast, chars)
    assert [2, 1] == CostCandidates.spell(state, 1, :add_counters_other, :any, cast, chars)
    assert [1] == CostCandidates.tap(state, 1, state.objects[1], :any, MapSet.new(), chars)
  end

  test "overlapping counter costs share the capacity left after staged removals", %{
    state: state,
    chars: chars
  } do
    event = %Events.RemoveCounter{object_id: 1, kind: "charge", amount: 1}
    removed = CounterRemoval.already_removed([event, event])

    costs = [
      {:remove_counters_among, :self, :any, 1},
      {:remove_counters_among, :self, "charge", 1}
    ]

    {demands, capacities} = CounterRemoval.flow_inputs(state, 1, 1, costs, removed, chars)
    assert capacities == %{{1, "charge"} => 1}
    refute CostSolver.capacitated_assignable?(demands, capacities)
    assert CostSolver.capacitated_assignable?(demands, %{{1, "charge"} => 2})
  end

  test "an untyped positive amount needs one available kind or an explicit breakdown" do
    choices = [%{object_id: 1, counters: %{"a" => 1, "b" => 2}}]
    assert :error == CounterRemoval.validate(%{1 => 1}, choices, :any)
    assert {:ok, 0, []} == CounterRemoval.validate(%{1 => 0}, choices, :any)
    assert {:ok, 2, [{1, "b", 2}]} == CounterRemoval.validate(%{1 => %{"b" => 2}}, choices, :any)
    assert :error == CounterRemoval.validate(%{1 => %{"b" => 3}}, choices, :any)
  end
end
