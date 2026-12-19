defmodule Preme.Stack.ActivationCostTest do
  use ExUnit.Case, async: true

  alias Preme.{CardDefinition, CardStore, Characteristics}
  alias Preme.Oracle.Setup
  alias Preme.Stack.ActivationCost

  setup do
    card = %CardDefinition{
      oracle_id: "source",
      name: "Source",
      layout: "normal",
      types: [:artifact],
      abilities: [],
      supported?: true
    }

    alice = %{"filler" => 0, "battlefield" => ["Source"], "hand" => ["Source"]}
    bob = %{"filler" => 0, "battlefield" => ["Source"]}

    {:ok, state, _} =
      Setup.build(%{"setup" => %{"alice" => alice, "bob" => bob}}, CardStore.new([card]))

    source = Enum.find(state.zones.battlefield, &(state.objects[&1].controller_id == :alice))
    [grantor] = state.zones.battlefield -- [source]
    %{state: state, source: source, grantor: grantor}
  end

  defp validate(%{state: state, source: id}, cost, grantor \\ nil) do
    {:ok, chars} = Characteristics.get(state, id)

    ActivationCost.validate(state, :alice, state.objects[id], chars, %{
      cost: cost,
      from_object_id: grantor
    })
  end

  test "the first individual failure wins in either order", ctx do
    costs = [{:pay_energy, 1}, {:pay_life, 21}]
    assert {:error, :insufficient_energy} == validate(ctx, costs)
    assert {:error, :insufficient_life} == validate(ctx, Enum.reverse(costs))
  end

  test "later individual errors precede a joint shortage", ctx do
    costs = [{:pay_life, 11}, {:pay_life, 11}]
    assert {:error, :insufficient_life} == validate(ctx, costs)
    assert {:error, :insufficient_loyalty} == validate(ctx, costs ++ [{:loyalty, -1}])
  end

  test "grantor availability depends on zone and tap status even under another controller", ctx do
    grantor = ctx.grantor
    cost = [{:tap_object, :grantor}]
    assert :ok == validate(ctx, cost, grantor)
    tapped = put_in(ctx.state.objects[grantor].tapped?, true)
    assert {:error, :grantor_already_tapped} == validate(tapped, cost, grantor)
    assert {:error, :grantor_unavailable} == validate(ctx, cost)
  end

  test "self sacrifice retains its distinct zone error", ctx do
    [id] = ctx.state.zones[{:hand, :alice}]
    hand = %{ctx | source: id}
    assert {:error, :cannot_sacrifice_not_on_battlefield} == validate(hand, [{:sacrifice, :self}])

    for kind <- [:exile, :return_to_hand] do
      assert {:error, :not_on_battlefield} == validate(hand, [{kind, :self}])
    end
  end

  test "discard and random discard both exclude the card used for a self discard", ctx do
    [id] = ctx.state.zones[{:hand, :alice}]
    hand = %{ctx | source: id}

    for kind <- [:discard, :discard_random] do
      assert :ok == validate(hand, [{kind, :any, 1}])
      assert {:error, :unpayable_cost} == validate(hand, [{:discard, :self}, {kind, :any, 1}])
    end
  end
end
