defmodule Preme.CancelledActionTest do
  use ExUnit.Case, async: false
  alias Preme.Engine
  alias Preme.Events
  alias Preme.LegalActions
  alias Preme.ManaPool
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.PaymentPlanner
  alias Preme.ReplacementEffect
  alias Preme.TestCardStore

  setup_all do
    %{store: TestCardStore.default!()}
  end

  # CR 701.9c, 734.1. Both an announcement and an activation can fail
  # after the engine has taken the final answer.
  defp game(store, kind, pred \\ {:type, :creature}, reveal \\ false) do
    cost = {kind, pred, 1}

    activated = %{
      kind: :activated,
      id: {:line, 1},
      line: 1,
      source_zones: [:battlefield],
      targets: [],
      cost: [cost],
      effect: {:change_life, :gain, :controller, 1}
    }

    extra = %{kind: :additional_cost, line: 2, id: {:line, 2}, cost: [cost]}
    card = %{store.by_name["Mind Stone"] | abilities: [activated, extra]}

    store = %{
      store
      | by_name: Map.put(store.by_name, card.name, card),
        by_oracle_id: Map.put(store.by_oracle_id, card.oracle_id, card)
    }

    setup = %{
      "alice" => %{
        "hand" => [%{"spell" => card.name}, %{"cub" => "Bear Cub"}],
        "battlefield" => [%{"source" => card.name}]
      },
      "bob" => %{}
    }

    {:ok, state, labels} = Setup.build(%{"setup" => setup}, store)

    ids =
      Map.new(labels, fn {name, eid} ->
        {name, Enum.find_value(state.objects, fn {id, obj} -> obj.entity_id == eid && id end)}
      end)

    replacement = %ReplacementEffect{
      id: 50,
      controller_id: :alice,
      source_object_id: ids["source"],
      text: "Redirect",
      timestamp: 5,
      kind: :replacement,
      duration: :permanent,
      pattern: {:zone_move, %{object: :any, from: :any, to: :graveyard}},
      modification: {:redirect, :owner_library, %{position: :bottom, reveal?: reveal}}
    }

    state = update_in(state.players.alice.mana_pool, &ManaPool.add(&1, :C, 2))
    {%{state | replacement_effects: [replacement]}, labels, ids}
  end

  defp cast(ids), do: {:cast_spell, ids["spell"], %{using: :normal}}
  defp activate(ids), do: {:activate_ability, ids["source"], {:line, 1}}

  test "a rollback in response to payment supplies no verified plan", %{store: store} do
    {state, _, ids} = game(store, :discard_random)
    {:awaiting_input, :alice, _, pay, _} = Engine.handle_action(state, :alice, cast(ids))

    assert {:ok, _, [%Events.ActionCancelled{} | _]} =
             Engine.handle_action(pay, :alice, {:respond, %{pay: %{C: 2}}})

    assert {:error, _} = PaymentPlanner.plan_and_verify(pay, :alice)
    refute PaymentPlanner.can_pay?(pay, :alice)
  end

  test "cancelled actions after automatic and chosen discards are absent", %{store: store} do
    for kind <- [:discard, :discard_random] do
      {state, _, ids} = game(store, kind)
      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      refute cast(ids) in actions
      refute activate(ids) in actions
      assert stats.unsure_count == 0
    end
  end

  for {name, step} <- [
        {"activate", %{"activate" => %{"card" => "source", "line" => 1}}},
        {"cast", %{"cast" => %{"card" => "spell"}}}
      ] do
    test "oracle rejects a cancelled #{name} step and accepts an illegal assertion", %{
      store: store
    } do
      {state, labels, _} = game(store, :discard)
      step = unquote(Macro.escape(step))
      assert {:fail, msg} = StepExecutor.run_steps(state, [step], labels)
      assert msg =~ "cancel"
      assert :ok = StepExecutor.run_steps(state, [%{"illegal" => step}], labels)
    end
  end

  test "revealed or unfiltered redirects complete normally", %{store: store} do
    for {pred, reveal} <- [{{:type, :creature}, true}, {:card, false}] do
      {state, labels, ids} = game(store, :discard_random, pred, reveal)
      actions = LegalActions.for_player(state, :alice)
      assert cast(ids) in actions
      assert activate(ids) in actions
      assert :ok = StepExecutor.run_steps(state, [%{"cast" => %{"card" => "spell"}}], labels)
    end
  end
end
