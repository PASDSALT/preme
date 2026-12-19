defmodule Preme.AnnouncementRepairTest do
  use ExUnit.Case, async: false

  alias Preme.Engine
  alias Preme.LegalActions
  alias Preme.ManaPool
  alias Preme.ModeSpec
  alias Preme.Oracle.Setup
  alias Preme.PaymentPlanner
  alias Preme.Prompt.ActionFacts
  alias Preme.TargetSpec
  alias Preme.TestCardStore

  setup_all do
    %{store: TestCardStore.default!()}
  end

  defp game(store, hand, bf, other) do
    setup = %{
      "alice" => %{"hand" => hand, "battlefield" => bf},
      "bob" => %{"battlefield" => other}
    }

    {:ok, state, labels} = Setup.build(%{"setup" => setup}, store, nil)
    {state, oid(state, labels["test"])}
  end

  defp oid(state, eid),
    do: Enum.find_value(state.objects, fn {id, obj} -> obj.entity_id == eid && id end)

  defp install(store, card) do
    %{
      store
      | by_name: Map.put(store.by_name, card.name, card),
        by_oracle_id: Map.put(store.by_oracle_id, card.oracle_id, card)
    }
  end

  defp object_target(extra) do
    %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature} | extra]}}
  end

  defp definition(store, cost, abs) do
    %{
      store.by_name["Divination"]
      | oracle_id: "test-announcement",
        name: "Test Announcement",
        mana_cost: cost,
        mana_value: Preme.ManaCost.mana_value(cost),
        abilities: abs
    }
  end

  defp act(state, action) do
    case Engine.handle_action(state, state.priority_player_id || :alice, action) do
      {:ok, next, _} -> next
      {:awaiting_input, _, _, next, _} -> next
    end
  end

  test "D12 self-tap X costs and the strict successor of a visible mana value", %{store: store} do
    target = object_target([{:mana_value_cmp, :lt, :x}])

    mana = %{
      id: {:line, 1},
      line: 1,
      kind: :activated,
      source_zones: [:battlefield],
      cost: [:tap],
      targets: [],
      effect: {:add_mana, :G, 1}
    }

    destroy = %{
      mana
      | line: 2,
        id: {:line, 2},
        cost: [{:mana, %{X: 1}}, :tap],
        targets: [target],
        effect: {:destroy, {:slot, :t1}}
    }

    dork = %{store.by_name["Mind Stone"] | abilities: [mana, destroy]}

    spell =
      definition(store, %{X: 1}, [
        %{kind: :spell, line: 1, id: {:line, 1}, targets: [target], effect: destroy.effect}
      ])

    for n <- [5, 6] do
      lands = List.duplicate("Forest", n)

      {st, id} =
        game(install(store, dork), ["Llanowar Elves"], [%{"test" => dork.name} | lands], [
          "Serra Angel"
        ])

      action = {:activate_ability, id, {:line, 2}}
      assert action in Engine.legal_actions(st, :alice) == (n == 6)

      if n == 6 do
        pay =
          act(st, action)
          |> act({:respond, 6})
          |> act({:respond, [{:object, List.last(st.zones.battlefield)}]})

        assert {:ok, 6, %{exact?: true}} = PaymentPlanner.max_payable_x(pay, :alice, %{X: 1})
      end

      {st, id} = game(install(store, spell), [%{"test" => spell.name}], lands, ["Serra Angel"])
      assert {:cast_spell, id, %{using: :normal}} in Engine.legal_actions(st, :alice) == (n == 6)
    end
  end

  test "D12 mana values beyond the first 24 and their neighbors remain reachable", %{store: store} do
    {custom, rocks} =
      Enum.reduce(1..28, {store, []}, fn n, {acc, cards} ->
        name = "Test Rock #{n}"

        rock = %{
          store.by_name["Mind Stone"]
          | name: name,
            oracle_id: name,
            abilities: [],
            mana_cost: %{generic: n},
            mana_value: n
        }

        {install(acc, rock), [name | cards]}
      end)

    target = object_target([{:mana_value_cmp, :lt, :x}])

    spell =
      definition(store, %{X: 1}, [
        %{
          kind: :spell,
          line: 1,
          id: {:line, 1},
          targets: [target],
          effect: {:destroy, {:slot, :t1}}
        }
      ])

    big = %{store.by_name["Bear Cub"] | mana_cost: %{generic: 29}, mana_value: 29}

    {st, id} =
      game(custom |> install(spell) |> install(big), [%{"test" => spell.name}], rocks, [
        "Bear Cub"
      ])

    st = update_in(st.players[:alice].mana_pool, &ManaPool.add(&1, :C, 30))
    assert {:cast_spell, id, %{using: :normal}} in Engine.legal_actions(st, :alice)
  end

  test "D33 alternative base reductions apply after choosing X", %{store: store} do
    for n <- [1, 2] do
      {st, id} =
        game(
          store,
          [%{"test" => "Repeal"}, "Swab Goblin"],
          ["Dream Devourer" | List.duplicate("Island", n)],
          []
        )

      ready = update_in(st.players[:alice].mana_pool, &ManaPool.add(&1, :C, 2))

      after_ft =
        ready
        |> act({:special_action, id, :foretell})
        |> act({:respond, :auto_pay})
        |> act(:pass_priority)
        |> act(:pass_priority)

      later = %{after_ft | turn_number: after_ft.turn_number + 2}
      [exiled] = later.zones.exile
      chooser = act(later, {:cast_spell, exiled, %{using: :foretell}})

      assert {:spell, %{base_cost_reduction: %{generic: 2}}, _} =
               ActionFacts.x_payment(chooser.pending_prompt)

      assert {:cast_spell, exiled, %{using: :foretell}} in Engine.legal_actions(later, :alice)
    end
  end

  test "D34 expensive preferred targets cannot hide an affordable ground creature", %{
    store: store
  } do
    for n <- [3, 5, 9] do
      other = [
        "Bear Cub",
        "Jubilant Skybonder",
        %{"card" => "Boreal Elemental", "count" => n, "tapped" => true},
        %{"card" => "Sphinx of New Prahv", "count" => 2, "tapped" => true}
      ]

      {state, id} =
        game(store, [%{"test" => "Luminous Rebuke"}], List.duplicate("Plains", 5), other)

      assert {:cast_spell, id, %{using: :normal}} in Engine.legal_actions(state, :alice)
    end
  end

  test "D59 cycling uses the actual reduced activation cost", %{store: store} do
    for generic <- 1..3 do
      ability = %{
        kind: :activated,
        line: 1,
        id: {:line, 1},
        cycling?: true,
        targets: [],
        cost: [{:mana, %{X: 1, generic: generic, U: 1}}, {:discard, :self}],
        effect: {:draw_cards, :controller, 1},
        source_zones: [:hand]
      }

      card = definition(store, %{generic: 3}, [ability])

      {st, id} =
        game(install(store, card), ["Opt", %{"test" => card.name}], ["Fluctuator", "Island"], [])

      assert {:activate_ability, id, ability.id} in Engine.legal_actions(st, :alice) ==
               generic <= 2
    end
  end

  test "D62 a mode and target independent shortage is checked once", %{store: store} do
    for n <- [4, 16] do
      modes =
        for i <- 1..4,
            do: %ModeSpec{
              id: i,
              label: "Pick #{i}",
              targets: [object_target([])],
              effect: {:destroy, {:slot, :t1}}
            }

      ability = %{
        kind: :spell,
        line: 1,
        id: {:line, 1},
        modes: modes,
        mode_count: {:range, 1, 4},
        targets: [],
        effect: nil
      }

      card = definition(store, %{generic: 4, B: 2}, [ability])

      {st, id} =
        game(
          install(store, card),
          [%{"test" => card.name}],
          ["Forest" | List.duplicate("Bear Cub", n)],
          []
        )

      {actions, stats} = LegalActions.for_player_with_stats(st, :alice)
      refute {:cast_spell, id, %{using: :normal}} in actions
      assert stats.payment_attempts == 1
      assert {actions, stats} == Engine.legal_actions_with_stats(st, :alice)
    end
  end

  test "a fixed ability shortage covers every legal target", %{store: store} do
    for cost <- [[{:mana, %{generic: 4}}], [:tap, {:mana, %{B: 1}}]] do
      ability = %{
        kind: :activated,
        id: {:line, 1},
        line: 1,
        source_zones: [:battlefield],
        cost: cost,
        targets: [object_target([])],
        effect: {:destroy, {:slot, :t1}}
      }

      card = %{store.by_name["Mind Stone"] | abilities: [ability]}

      {state, id} =
        game(
          install(store, card),
          [],
          [%{"test" => card.name}, "Forest"],
          List.duplicate("Bear Cub", 12)
        )

      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      refute {:activate_ability, id, ability.id} in actions
      assert stats.payment_attempts == 1
    end
  end
end
