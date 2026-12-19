defmodule Preme.PaymentRepairTest do
  use ExUnit.Case, async: false

  alias Preme.Engine
  alias Preme.ManaPool
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.PaymentPlanner
  alias Preme.PaymentPlanner.Result
  alias Preme.TestCardStore

  setup_all do
    %{store: TestCardStore.default!()}
  end

  defp board(store, spell, sources, extra \\ %{}) do
    alice = Map.merge(%{"hand" => [%{"test" => spell}], "battlefield" => sources}, extra)

    {:ok, state, labels} =
      Setup.build(%{"setup" => %{"alice" => alice, "bob" => %{}}}, store, nil)

    {state, oid(state, labels["test"])}
  end

  defp oid(state, eid),
    do: Enum.find_value(state.objects, fn {id, obj} -> obj.entity_id == eid && id end)

  defp cast({state, id}) do
    {:awaiting_input, :alice, _, pay, _} =
      Engine.handle_action(state, :alice, {:cast_spell, id, %{using: :normal}})

    pay
  end

  test "payment alternatives share work, including across nested choices" do
    work = %{remaining: 3, visited: []}
    attempt = fn answer, w -> {answer, %{w | visited: [answer | w.visited]}} end
    unknown = {:unknown, :verification_failed}
    no = {:no, :cannot_pay, :branch}
    yes = {:yes, :verified}
    assert {^unknown, %{remaining: 1}} = Result.alternatives([unknown, no], work, attempt)

    assert {^yes, %{remaining: 1, visited: [^yes, ^unknown]}} =
             Result.alternatives([unknown, yes, no], work, attempt)

    assert {{:unknown, _}, %{remaining: 0, visited: [^no, ^no]}} =
             Result.alternatives([[no, no], [yes]], work, &Result.alternatives(&1, &2, attempt))

    assert {^no, %{remaining: 0}} = Result.alternatives([no, no, no], work, attempt)
    assert {{:no, _, _}, ^work} = Result.alternatives([], work, attempt)
  end

  test "generated forest boards agree with exhaustive manual engine answers and replay", %{
    store: store
  } do
    for n <- 0..4, floating <- 0..2 do
      {state, id} = board(store, "Bear Cub", List.duplicate("Forest", n))

      pay =
        cast(
          {update_in(state.players[:alice].mana_pool, fn pool ->
             if floating == 0, do: pool, else: ManaPool.add(pool, :G, floating)
           end), id}
        )

      case PaymentPlanner.plan_and_verify(pay, :alice) do
        {:ok, plan, result} ->
          assert manual_green?(pay)
          assert {:ok, ready, events} = PaymentPlanner.execute_plan(pay, :alice, plan)

          assert result ==
                   PaymentPlanner.prepend_events(
                     events,
                     Engine.handle_action(ready, :alice, {:respond, %{pay: plan.unit_allocation}})
                   )

        {:error, :cannot_pay} ->
          refute manual_green?(pay)
      end
    end
  end

  defp manual_green?(state) do
    match?({:ok, _, _}, Engine.handle_action(state, :alice, {:respond, %{pay: %{G: 2}}})) or
      Enum.any?(state.objects, fn {id, obj} ->
        obj.zone == :battlefield and not obj.tapped? and activate_green?(state, id)
      end)
  end

  defp activate_green?(state, id) do
    Enum.any?(Preme.Layers.evaluate_snapshot(state).chars[id].abilities, fn ab ->
      case Engine.handle_action(state, :alice, {:activate_mana_ability, id, ab.id}) do
        {:awaiting_input, _, _, next, _} -> manual_green?(next)
        _ -> false
      end
    end)
  end

  test "D13 nil costs, finite nonmonotone and unbounded callbacks", %{store: store} do
    pay = cast(board(store, "Bear Cub", []))
    assert {:ok, 0, %{exact?: true}} = PaymentPlanner.max_payable_x(pay, :alice, nil)

    assert {:ok, 7, %{exact?: true}} =
             PaymentPlanner.max_payable_x(pay, :alice, fn _ -> nil end, max: 7)

    assert {:ok, 6, %{exact?: true}} =
             PaymentPlanner.max_payable_x(pay, :alice, fn x -> if x != 6, do: %{G: 1} end,
               max: 10
             )

    assert {:ok, _, %{exact?: false}} = PaymentPlanner.max_payable_x(pay, :alice, fn _ -> nil end)
  end

  test "D16 successful pool payment discovers no sources", %{store: store} do
    for n <- [0, 40, 160] do
      {st, id} = board(store, "Llanowar Elves", List.duplicate("Forest", n))
      pay = cast({update_in(st.players[:alice].mana_pool, &ManaPool.add(&1, :G, 1)), id})

      assert {{:ok, %{activations: []}, _}, nil} =
               PaymentPlanner.plan_with_catalog(pay, :alice, [])
    end
  end

  test "D43 existing mana is used ahead of cheaper bundle units", %{store: store} do
    for {spell, source} <- [
          {"Mind Stone", "Sol Ring"},
          {"Mind Stone", "Temple of the False God"},
          {"Darksteel Ingot", "Sol Ring"}
        ] do
      {st, id} =
        board(store, spell, [source, %{"card" => "Forest", "count" => 4, "tapped" => true}])

      pay = cast({update_in(st.players[:alice].mana_pool, &ManaPool.add(&1, :G, 1)), id})
      assert {:ok, %{allocation: %{G: 1}}} = PaymentPlanner.plan(pay, :alice, sources: :auto)
    end
  end

  test "D57 self-triggered damage is never volunteered", %{store: store} do
    for sources <- [
          ["City of Brass"],
          ["City of Brass", "Llanowar Elves"],
          ["City of Brass", "Forest"]
        ] do
      pay = cast(board(store, "Elvish Mystic", sources, %{"life" => 1}))
      assert {:ok, _} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)

      case PaymentPlanner.plan(pay, :alice) do
        {:ok, %{activations: [{id, _, _}]}} -> refute pay.objects[id].base.name == "City of Brass"
        {:error, :cannot_pay} -> assert length(sources) == 1
      end
    end
  end

  test "D40 inner lock expires on cancel; siblings survive", %{store: store} do
    for land <- ["Forest", "Mountain"] do
      pay = cast(board(store, "Savannah Lions", [land, "Three Tree Mascot"]))
      id = source_id(pay, "Three Tree Mascot")

      {:awaiting_input, _, _, inner, _} =
        Engine.handle_action(pay, :alice, {:activate_mana_ability, id, {:line, 2}})

      cat = PaymentPlanner.probe_sources(inner, :alice)
      {:awaiting_input, _, _, outer, _} = Engine.handle_action(inner, :alice, {:respond, :cancel})
      refute PaymentPlanner.probes_complete_for_state?(cat, outer, :alice)
      assert {:ok, _} = PaymentPlanner.plan(outer, :alice, sources: :all_sources, probes: cat)
    end
  end

  defp source_id(state, name),
    do:
      Enum.find_value(state.objects, fn {id, obj} ->
        (obj.zone == :battlefield and obj.base.name == name) && id
      end)

  test "D09 D41 measured yield follows other permanents and lost abilities disappear", %{
    store: store
  } do
    pay = cast(board(store, "Bear Cub", ["Elvish Archdruid", "Llanowar Elves", "Ornithopter"]))
    cat = PaymentPlanner.probe_sources(pay, :alice)
    elf = source_id(pay, "Llanowar Elves")
    other = source_id(pay, "Ornithopter")
    changed = put_in(pay.objects[other].base.subtypes, ["Elf"])
    refute PaymentPlanner.probes_complete_for_state?(cat, changed, :alice)

    assert {:ok, 4, %{exact?: true}} =
             PaymentPlanner.max_payable_x(changed, :alice, %{X: 1}, probes: cat)

    lost = put_in(pay.objects[elf].base.abilities, [])
    refute PaymentPlanner.probes_complete_for_state?(cat, lost, :alice)
    updated = PaymentPlanner.probe_missing(cat, lost, :alice)
    refute Map.has_key?(updated.outcomes_by_oid, elf)
    assert updated.outcomes_by_oid == PaymentPlanner.probe_sources(lost, :alice).outcomes_by_oid
  end

  test "D61 battlefield conditions survive unrelated hand and stack changes", %{store: store} do
    for land <- ["Gloomlake Verge", "Floodfarm Verge"] do
      {st, id} =
        board(store, "Opt", ["Island", land], %{
          "hand" => [%{"test" => "Opt"}, "Wildwood Scourge"]
        })

      cat = PaymentPlanner.probe_sources(cast({st, id}), :alice)
      [xid] = st.zones[{:hand, :alice}] -- [id]
      chooser = cast({st, xid})
      assert PaymentPlanner.probes_complete_for_state?(cat, chooser, :alice)
    end
  end

  test "D17 D61 entry events cannot fire from simple tap production", %{store: store} do
    lands = ["Tranquil Cove", "Wind-Scarred Crag", "Thornwood Falls"]
    pay = cast(board(store, "Mind Stone", lands))
    fast = PaymentPlanner.probe_sources(pay, :alice)
    slow = PaymentPlanner.probe_sources(pay, :alice, force_engine: true)
    assert fast.outcomes_by_oid == slow.outcomes_by_oid
    assert fast.engine_probes == 0
    assert slow.engine_probes == 3
  end

  test "D15 D17 nested catalogs reuse unlocked abilities; ordinary production matches engine probes",
       %{store: store} do
    pay =
      cast(
        board(store, "Mind Stone", [
          "Chromatic Lantern",
          "Snow-Covered Island",
          %{"card" => "Forest", "count" => 8}
        ])
      )

    fast = PaymentPlanner.probe_sources(pay, :alice)
    slow = PaymentPlanner.probe_sources(pay, :alice, force_engine: true)
    assert fast.outcomes_by_oid == slow.outcomes_by_oid
    assert fast.engine_probes == 0
    assert slow.engine_probes > 8

    pay =
      cast(board(store, "Mind Stone", ["Crystal Grotto", "Unknown Shores", "Shimmering Grotto"]))

    [first, second | _] =
      for {:activate_mana_ability, id, ab} <- Engine.legal_actions(pay, :alice),
          {:awaiting_input, _, %{id: pr}, next, _} =
            Engine.handle_action(pay, :alice, {:activate_mana_ability, id, ab}),
          pr != pay.pending_prompt.id,
          do: next

    cat = PaymentPlanner.probe_sources(first, :alice)
    refreshed = PaymentPlanner.probe_missing(cat, second, :alice)
    assert refreshed.engine_probes <= 1
  end

  defp assert_replay(pay, opts \\ []) do
    assert {:ok, plan, result} =
             PaymentPlanner.plan_and_verify(pay, :alice, [sources: :all_sources] ++ opts)

    assert {:ok, ready, events} = PaymentPlanner.execute_plan(pay, :alice, plan)

    answer =
      Map.put(
        Map.take(plan, [:convoke, :improvise, :delve]),
        :pay,
        plan[:unit_allocation] || plan.allocation
      )

    replay = Engine.handle_action(ready, :alice, {:respond, answer})
    assert result == PaymentPlanner.prepend_events(events, replay)
  end

  defp custom_source(store, cost, effect) do
    ab = %{
      id: {:line, 1},
      line: 1,
      kind: :activated,
      source_zones: [:battlefield],
      targets: [],
      cost: cost,
      effect: effect
    }

    custom = %{
      store.by_name["Mind Stone"]
      | name: "Test Source",
        oracle_id: "test-source",
        abilities: [ab]
    }

    %{
      store
      | by_name: Map.put(store.by_name, custom.name, custom),
        by_oracle_id: Map.put(store.by_oracle_id, custom.oracle_id, custom)
    }
  end

  test "D04 a counter cost enables a previously unavailable source", %{store: store} do
    for spell <- ["Juggernaut", "Darksteel Ingot"] do
      pay =
        cast(
          board(store, spell, [
            "Circle of Elders",
            %{"card" => "Morselhoarder", "counters" => %{"-1/-1" => 1}}
          ])
        )

      cat = PaymentPlanner.probe_sources(pay, :alice)
      assert_replay(pay)
      assert {source_id(pay, "Circle of Elders"), {:line, 2}} in cat.set_aside_abilities

      refute PaymentPlanner.max_payable_x(pay, :alice, %{X: 1}, probes: cat) ==
               {:ok, 1, %{exact?: true}}
    end
  end

  test "D07 zero-yield sacrifice keeps other assignments available", %{store: store} do
    cost = [{:sacrifice, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, 1}]
    effect = {:add_mana, :R, {:count, {:objects_in, :battlefield, {:subtype, "Goblin"}}}}
    custom = custom_source(store, cost, effect)

    for others <- [["Swab Goblin", "Bear Cub"], ["Bear Cub", "Swab Goblin"]] do
      pay = cast(board(custom, "Shock", ["Test Source" | others]))

      pay =
        if pay.pending_prompt.kind == :choose_targets,
          do: respond(pay, [{:player, :bob}]),
          else: pay

      cat = PaymentPlanner.probe_sources(pay, :alice)
      assert cat.entries[{source_id(pay, "Test Source"), {:line, 1}}].incomplete?
      assert_replay(pay)
    end
  end

  defp respond(state, answer) do
    {:awaiting_input, _, _, next, _} = Engine.handle_action(state, :alice, {:respond, answer})
    next
  end

  test "D23 a tap effect does not limit repeated counter payments", %{store: store} do
    custom =
      custom_source(
        store,
        [{:remove_counters, :self, "+1/+1", 1}],
        {:seq, [{:tap, :self}, {:add_mana, :G, 1}]}
      )

    for n <- [2, 3] do
      pay =
        cast(
          board(custom, "Bear Cub", [%{"card" => "Test Source", "counters" => %{"+1/+1" => n}}])
        )

      refute PaymentPlanner.can_pay?(pay, :alice, sources: :auto)
      assert_replay(pay)
      refute PaymentPlanner.max_payable_x(pay, :alice, %{X: 1}) == {:ok, 1, %{exact?: true}}
    end
  end

  test "D39 discard after an inner payment depends on the current hand", %{store: store} do
    for spell <- ["Grizzly Bears", "Bear Cub"] do
      {st, id} = board(store, spell, ["Bog Witch", "Swamp", "Book of Rass"])
      cat = PaymentPlanner.probe_sources(cast({st, id}), :alice)
      action = {:activate_ability, source_id(st, "Book of Rass"), {:line, 1}}
      {:awaiting_input, _, _, pay, _} = Engine.handle_action(st, :alice, action)
      refute PaymentPlanner.probes_complete_for_state?(cat, pay, :alice)
      assert_replay(pay, probes: cat)
    end
  end

  test "repeatable choices meet outstanding colors before spending the search budget", %{
    store: store
  } do
    sources = ["Phyrexian Altar" | List.duplicate("Bear Cub", 8)]

    for cost <- [%{R: 2}, %{G: 1, U: 1}, %{W: 2}] do
      pay = cast(board(with_cost(store, cost), "Mind Stone", sources))

      assert {:ok, plan} =
               PaymentPlanner.plan(pay, :alice, sources: :all_sources, search_budget: 7)

      assert length(plan.activations) == 2
    end
  end

  defp with_cost(store, cost) do
    spell = %{
      store.by_name["Mind Stone"]
      | mana_cost: cost,
        mana_value: Preme.ManaCost.mana_value(cost)
    }

    %{
      store
      | by_name: Map.put(store.by_name, spell.name, spell),
        by_oracle_id: Map.put(store.by_oracle_id, spell.oracle_id, spell)
    }
  end

  test "D44 additional same-color bundles preserve feasibility", %{store: store} do
    for n <- 3..6, cost <- [%{W: 1, U: 1, B: 1}, %{W: 2, U: 2}] do
      pay = cast(board(with_cost(store, cost), "Mind Stone", List.duplicate("Gilded Lotus", n)))
      assert {:ok, plan} = PaymentPlanner.plan(pay, :alice)
      assert length(plan.activations) == map_size(cost)
    end
  end

  test "D44 granted choices compete with the intrinsic tap on each permanent", %{store: store} do
    for aura <- ["Weirding Wood", "New Horizons"] do
      lands = for i <- 1..3, do: %{"land#{i}" => "Forest"}
      grants = for i <- 1..3, do: %{"card" => aura, "attached_to" => "land#{i}"}
      pay = cast(board(with_cost(store, %{W: 1, U: 1, B: 1}), "Mind Stone", lands ++ grants))
      assert {:ok, %{activations: acts}} = PaymentPlanner.plan(pay, :alice, sources: :lands_only)
      assert length(acts) == 3
    end
  end

  test "D60 any-combination production has one capacity and a full replayable color list", %{
    store: store
  } do
    effect =
      {:add_mana_choice, [:W, :U, :B, :R, :G],
       {:count, {:objects_in, :battlefield, {:type, :creature}}}, %{any_combination?: true}}

    custom = custom_source(store, [:tap], effect)

    for {n, cost} <- [{14, %{generic: 1}}, {20, %{W: 7, U: 13}}, {3, %{G: 1, R: 1}}] do
      pay =
        cast(
          board(with_cost(custom, cost), "Mind Stone", [
            "Test Source",
            %{"card" => "Bear Cub", "count" => n}
          ])
        )

      cat = PaymentPlanner.probe_sources(pay, :alice)
      assert [_] = cat.outcomes_by_oid[source_id(pay, "Test Source")]

      assert {:ok, %{activations: [{_, _, choices}]}} =
               PaymentPlanner.plan(pay, :alice, probes: cat)

      assert length(choices) == n

      assert {:ok, ^n, %{exact?: true}} =
               PaymentPlanner.max_payable_x(pay, :alice, %{X: 1}, probes: cat)
    end
  end

  test "D22 supplying the graveyard can be necessary even with floating mana", %{store: store} do
    for sources <- [
          ["Island", "Wild Cantor"],
          ["Wild Cantor"],
          ["Island", "Island", "Wild Cantor"]
        ] do
      {state, id} = board(store, "Cobbled Lancer", sources)

      st =
        if length(sources) == 2,
          do: state,
          else: update_in(state.players[:alice].mana_pool, &ManaPool.add(&1, :U, 1))

      pay = cast({st, id})
      assert {:ok, plan, _} = PaymentPlanner.plan_and_verify(pay, :alice, sources: :all_sources)
      assert Enum.any?(plan.activations, &(elem(&1, 0) == source_id(pay, "Wild Cantor")))
      assert {:cast_spell, id, %{using: :normal}} in Engine.legal_actions(st, :alice)
    end
  end

  test "D46 dependencies determine order across permutations", %{store: store} do
    for i <- 0..2 do
      pay =
        cast(
          board(
            store,
            "Darksteel Ingot",
            List.insert_at(["Lotus Petal", "Lotus Petal"], i, "Mox Opal")
          )
        )

      assert {:ok, plan} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)
      assert elem(hd(plan.activations), 0) == source_id(pay, "Mox Opal")
    end
  end

  test "D42 newly sacrificed mana sources can be delved", %{store: store} do
    for source <- ["Blood Pet", "Lotus Petal"] do
      {state, id} = board(store, "Gurmag Angler", [source | List.duplicate("Forest", 5)])
      pay = cast({state, id})

      assert {:ok, %{delve: [_]}, _} =
               PaymentPlanner.plan_and_verify(pay, :alice, sources: :all_sources)

      refute PaymentPlanner.can_pay?(pay, :alice, sources: :auto)
      assert {:cast_spell, id, %{using: :normal}} in Engine.legal_actions(state, :alice)
    end
  end

  test "D52 helper colors and generic-only resources are verified", %{store: store} do
    for creature <- ["Savannah Lions", "Grizzly Bears"] do
      pay = cast(board(store, "Ephemeral Shields", ["Grizzly Bears", creature]))
      pay = respond(pay, [{:object, source_id(pay, "Grizzly Bears")}])

      assert PaymentPlanner.can_pay?(pay, :alice) ==
               (creature == "Savannah Lions")

      refute PaymentPlanner.can_pay?(pay, :alice, sources: :auto)
    end

    pay = cast(board(store, "Siege Wurm", List.duplicate("Bear Cub", 7)))
    assert {:ok, %{convoke: ids}} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)
    assert length(ids) == 7
  end

  test "D53 neither a helper nor an unsafe source proves arbitrary costs affordable", %{
    store: store
  } do
    for {spell, sources, extra} <- [
          {"Serra Angel", ["Battlefield Forge"], %{}},
          {"Siege Wurm", ["Ornithopter"], %{}},
          {"Gurmag Angler", [], %{"graveyard" => ["Forest"]}},
          {"Siege Wurm", List.duplicate("Ornithopter", 7), %{}},
          {"Siege Wurm", List.duplicate("Ornithopter", 16), %{}},
          {"Gurmag Angler", [], %{"graveyard" => List.duplicate("Forest", 16)}}
        ] do
      {state, id} = board(store, spell, sources, extra)
      pay = cast({state, id})
      assert {:error, :cannot_pay} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)
      refute {:cast_spell, id, %{using: :normal}} in Engine.legal_actions(state, :alice)
    end
  end

  test "D53 fixed unsafe taps still bound mana before interaction search", %{store: store} do
    for sources <- [["Battlefield Forge"], List.duplicate("Pristine Talisman", 4)] do
      pay = cast(board(store, "Serra Angel", sources))

      assert {:error, :cannot_pay} =
               PaymentPlanner.plan(pay, :alice, sources: :all_sources, search_budget: 1)
    end
  end

  test "D53 generic helpers and ordinary wrong-color lands cannot supply black", %{store: store} do
    for n <- [1, 4] do
      pay =
        cast(
          board(store, "Gurmag Angler", List.duplicate("Forest", n), %{
            "graveyard" => List.duplicate("Bear Cub", 15)
          })
        )

      assert {:error, :cannot_pay} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)
    end
  end

  test "D04 D61 pure taps cannot enable a missing subtype", %{store: store} do
    custom = custom_source(store, [:tap], {:add_mana, :B, 1})

    for pred <- [{:subtype, "Zombie"}, {:type, :enchantment}] do
      pay =
        cast(
          board(with_cost(custom, %{B: 1}), "Mind Stone", [
            "Test Source",
            "Forest",
            "Forest",
            "Forest"
          ])
        )

      id = source_id(pay, "Test Source")

      pay =
        update_in(pay.objects[id].base.abilities, fn [ab] ->
          [Map.put(ab, :activation_condition, {:exists, {:objects_in, :battlefield, pred}})]
        end)

      assert {:error, :cannot_pay} =
               PaymentPlanner.plan(pay, :alice, sources: :all_sources, search_budget: 1)

      assert {:ok, 3, %{exact?: true}} = PaymentPlanner.max_payable_x(pay, :alice, %{X: 1})
    end
  end

  test "D42 D53 skip impossible helper subsets before activating a missing color", %{store: store} do
    pay =
      cast(
        board(store, "Gurmag Angler", ["Blood Pet"], %{
          "graveyard" => List.duplicate("Bear Cub", 16)
        })
      )

    assert {:ok, %{delve: picked}} =
             PaymentPlanner.plan(pay, :alice, sources: :all_sources, search_budget: 8)

    assert length(picked) == 6
  end

  test "D45 ward checks life after mana activations and refreshes availability", %{store: store} do
    for life <- [1, 2, 3] do
      setup = %{
        "alice" => %{
          "life" => life,
          "battlefield" => ["Swamp", "Pristine Talisman", "Pristine Talisman", "Wastes"],
          "hand" => [%{"test" => "Stab"}]
        },
        "bob" => %{"battlefield" => ["Ovika, Enigma Goliath"]}
      }

      {:ok, state, labels} = Setup.build(%{"setup" => setup}, store, nil)
      target = source_id(state, "Ovika, Enigma Goliath")
      pay = cast({state, oid(state, labels["test"])}) |> respond([{:object, target}])
      {:ok, stack, _} = Engine.handle_action(pay, :alice, {:respond, :auto_pay})
      {:ok, passed, _} = Engine.handle_action(stack, :alice, :pass_priority)

      {:awaiting_input, :alice, prompt, ward, _} =
        Engine.handle_action(passed, :bob, :pass_priority)

      assert prompt.options.non_mana_payable? == life >= 3
      assert {:ok, plan, _} = PaymentPlanner.plan_and_verify(ward, :alice, sources: :all_sources)
      assert {:ok, ready, _} = PaymentPlanner.execute_plan(ward, :alice, plan)
      assert ready.pending_prompt.options.non_mana_payable?
      assert {:error, _} = Engine.handle_action(ward, :alice, {:respond, :auto_pay})
    end
  end

  test "D04 D09 count and eligibility change after an ordinary tap", %{store: store} do
    tapped = {:objects_in, :battlefield, {:and, [:permanent, {:type, :land}, :tapped]}}
    sources = ["Test Source", "Forest", %{"card" => "Forest", "tapped" => true}]
    custom = custom_source(store, [:tap], {:add_mana, :G, {:count, tapped}})
    pay = cast(board(custom, "Darksteel Ingot", sources))
    assert {:ok, _} = PaymentPlanner.plan(pay, :alice)
    assert_replay(pay)

    custom = custom_source(store, [:tap], {:add_mana, :G, 2})
    pay = cast(board(custom, "Darksteel Ingot", sources))
    id = source_id(pay, "Test Source")

    pay =
      update_in(pay.objects[id].base.abilities, fn [ab] ->
        [Map.put(ab, :activation_condition, {:cmp, :gte, {:count, tapped}, 2})]
      end)

    assert {:ok, _} = PaymentPlanner.plan(pay, :alice)
    assert_replay(pay)
  end

  test "D40 X bounds ignore locked siblings and stale observations outside payment", %{
    store: store
  } do
    pay = cast(board(store, "Savannah Lions", ["Forest", "Three Tree Mascot"]))
    id = source_id(pay, "Three Tree Mascot")
    cat = PaymentPlanner.probe_sources(pay, :alice)

    {:awaiting_input, _, _, inner, _} =
      Engine.handle_action(pay, :alice, {:activate_mana_ability, id, {:line, 2}})

    assert {:error, :cannot_pay} =
             PaymentPlanner.max_payable_x(inner, :alice, %{W: 1, X: 1}, probes: cat)

    st = put_in(pay.objects[source_id(pay, "Forest")].tapped?, true)
    st = %{st | pending_prompt: nil}

    assert {:error, {:unsure, _}} =
             PaymentPlanner.max_payable_x(st, :alice, %{W: 1, X: 1}, probes: cat)
  end

  test "D39 D40 the filter can require an untapped land when it starts paying", %{store: store} do
    custom = custom_source(store, [:tap, {:mana, %{B: 1}}], {:add_mana, :G, 2})
    pay = cast(board(custom, "Bear Cub", ["Test Source", "Swamp"]))
    id = source_id(pay, "Test Source")
    condn = {:exists, {:objects_in, :battlefield, {:and, [{:type, :land}, {:not, :tapped}]}}}

    pay =
      update_in(pay.objects[id].base.abilities, fn [ab] ->
        [Map.put(ab, :activation_condition, condn)]
      end)

    {:awaiting_input, _, _, inner, _} =
      Engine.handle_action(pay, :alice, {:activate_mana_ability, id, {:line, 1}})

    {:ok, ready, _} = PaymentPlanner.plan_and_verify(inner, :alice, sources: :all_sources)
    assert length(ready.activations) == 1
    assert_replay(pay)
  end

  defp resolved(state) do
    {:ok, stack, _} = Engine.handle_action(state, :alice, {:respond, :auto_pay})
    {:ok, passed, _} = Engine.handle_action(stack, :alice, :pass_priority)
    {:ok, done, _} = Engine.handle_action(passed, :bob, :pass_priority)
    done
  end

  test "D09 an Elf actually enters between windows and refreshes the other source", %{
    store: store
  } do
    {st, id} =
      board(store, "Llanowar Elves", ["Elvish Archdruid", "Forest"], %{
        "hand" => [%{"test" => "Llanowar Elves"}, "Bear Cub"]
      })

    first = cast({st, id})
    cat = PaymentPlanner.probe_sources(first, :alice)
    ready = resolved(first)
    [bear] = ready.zones[{:hand, :alice}]
    next = cast({ready, bear})
    refute PaymentPlanner.probes_complete_for_state?(cat, next, :alice)
    assert PaymentPlanner.plan(next, :alice, probes: cat) == PaymentPlanner.plan(next, :alice)
    assert {:ok, _} = PaymentPlanner.plan(next, :alice, probes: cat)
  end

  test "D41 a resolved aura removes a source retained across cancellation", %{store: store} do
    {st, id} =
      board(store, "Llanowar Elves", ["Llanowar Elves", "Island"], %{
        "hand" => [%{"test" => "Llanowar Elves"}, "Witness Protection"]
      })

    first = cast({st, id})
    cat = PaymentPlanner.probe_sources(first, :alice)
    {:ok, back, _} = Engine.handle_action(first, :alice, {:respond, :cancel})

    aura =
      Enum.find(
        back.zones[{:hand, :alice}],
        &(back.objects[&1].base.name == "Witness Protection")
      )

    ready =
      cast({back, aura}) |> respond([{:object, source_id(back, "Llanowar Elves")}]) |> resolved()

    [elf] = ready.zones[{:hand, :alice}]
    next = cast({ready, elf})
    refute PaymentPlanner.probes_complete_for_state?(cat, next, :alice)

    assert {:ok, 0, %{exact?: true}} =
             PaymentPlanner.max_payable_x(next, :alice, %{X: 1}, probes: cat)

    assert {:error, :cannot_pay} = PaymentPlanner.plan(next, :alice, probes: cat)
  end

  test "D45 optional ward must ask the payer when mana can supply life", %{store: store} do
    for source <- ["Pristine Talisman", "Wastes"] do
      game = %{
        "id" => "ward-live-life",
        "setup" => %{
          "alice" => %{"battlefield" => [%{"target" => "Ovika, Enigma Goliath"}]},
          "bob" => %{
            "life" => 2,
            "battlefield" => [%{"s" => "Swamp"}, "Wastes", "Wastes", source],
            "hand" => [%{"spell" => "Stab"}]
          }
        },
        "steps" => [
          %{"pass" => "alice"},
          %{"cast" => %{"card" => "spell", "targets" => ["target"], "pay" => ["s"]}},
          %{"pass_until" => "stack_empty"}
        ]
      }

      result = Runner.run_scenario(game, "test.yaml", store)

      if source == "Wastes" do
        assert result.status == :pass
      else
        assert result.status == :fail
        assert result.reason =~ "unanswered question: pay_optional_cost"
      end
    end
  end

  test "D43 two-brid and filter paths use the initial pool first", %{store: store} do
    hybrid = with_cost(store, %{{:hybrid_2, :W} => 1, :U => 1})
    {st, id} = board(hybrid, "Mind Stone", ["Island", "Plains", "Sol Ring"])
    st = update_in(st.players[:alice].mana_pool, &ManaPool.add(&1, :G, 1))
    pay = cast({st, id})

    pay =
      if pay.pending_prompt.kind == :choose_hybrid,
        do: respond(pay, %{generic: 2, U: 1}),
        else: pay

    assert {:ok, %{allocation: %{G: 1}}} = PaymentPlanner.plan(pay, :alice)

    {st, id} =
      board(with_cost(store, %{W: 1, generic: 1}), "Mind Stone", ["Three Tree Mascot", "Sol Ring"])

    pay = cast({update_in(st.players[:alice].mana_pool, &ManaPool.add(&1, :G, 1)), id})
    assert {:ok, plan} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)
    assert {:ok, ready, _} = PaymentPlanner.execute_plan(pay, :alice, plan)

    assert Map.has_key?(plan.allocation, :G) or
             ManaPool.count(ready.players.alice.mana_pool, :G) == 0
  end

  test "D52 improvise pays only generic and competes with artifact mana", %{store: store} do
    for n <- 4..5 do
      pay = cast(board(store, "Bastion Inventor", ["Island" | List.duplicate("Ornithopter", n)]))

      if n == 5,
        do: assert_replay(pay),
        else: refute(PaymentPlanner.can_pay?(pay, :alice, sources: :all_sources))
    end
  end

  test "a budget cutoff stays unknown while a larger search can verify", %{store: store} do
    pay = cast(board(store, "Darksteel Ingot", ["Lotus Petal", "Lotus Petal", "Mox Opal"]))

    assert {:error, {:unsure, _}} =
             PaymentPlanner.plan(pay, :alice, sources: :all_sources, search_budget: 0)

    assert_replay(pay)
  end

  test "repeat discard sources share one supply of cards", %{store: store} do
    custom = custom_source(store, [{:discard, :card, 1}], {:add_mana, :G, 1})

    for count <- [3, 4] do
      hand = [%{"test" => "Mind Stone"} | List.duplicate("Forest", count)]

      pay =
        cast(
          board(
            with_cost(custom, %{generic: 4}),
            "Mind Stone",
            List.duplicate("Test Source", 2),
            %{"hand" => hand}
          )
        )

      result = PaymentPlanner.plan(pay, :alice, sources: :all_sources, search_budget: 10)

      if count == 3,
        do: assert(result == {:error, :cannot_pay}),
        else: assert(match?({:ok, _}, result))
    end
  end

  test "the interaction allowance is shared across divided target alternatives", %{store: store} do
    custom = custom_source(store, [], {:add_mana, :G, 1})
    {state, id} = board(custom, "Arc Lightning", ["Test Source" | List.duplicate("Bear Cub", 6)])
    {_, stats} = Preme.LegalActions.for_player_with_stats(state, :alice)
    assert stats.unsure_actions == [{:cast_spell, id, %{using: :normal}}]
    assert stats.payment_attempts <= 3
  end

  defp gated_payment(store, spell, extras, effect) do
    custom = custom_source(store, [:tap], effect)
    {state, id} = board(custom, spell, extras ++ ["Forest", "Test Source"])
    source = source_id(state, "Test Source")
    forest = source_id(state, "Forest")
    condition = {:exists, {:objects_in, :battlefield, {:and, [:tapped, {:subtype, "Forest"}]}}}

    state =
      update_in(state.objects[source].base, fn card ->
        [ab] = card.abilities
        %{card | types: [:land], abilities: [Map.put(ab, :activation_condition, condition)]}
      end)

    pay = cast({state, id})

    pay =
      if pay.pending_prompt.kind == :choose_targets,
        do: respond(pay, [{:player, :bob}]),
        else: pay

    {pay, forest, source}
  end

  test "auto payment drops unrelated taps while retaining the enabling tap", %{store: store} do
    for {spell, extra, policy} <- [
          {"Shock", ["Llanowar Elves"], :auto},
          {"Shock", ["Island", "Swamp"], :lands_only},
          {"Lightning Bolt", ["Plains"], :all_sources}
        ] do
      {pay, forest, source} = gated_payment(store, spell, extra, {:add_mana, :R, 1})

      assert {:ok, plan, {:ok, paid, _}} =
               PaymentPlanner.plan_and_verify(pay, :alice, sources: policy)

      assert Enum.map(plan.activations, &elem(&1, 0)) == [forest, source]
      assert length(plan.step_details) == 2
      for name <- extra, do: refute(paid.objects[source_id(pay, name)].tapped?)

      if policy == :auto,
        do: assert({:ok, ^paid, _} = Engine.handle_action(pay, :alice, {:respond, :auto_pay}))
    end
  end

  test "pruning keeps aligned choice answers, required generic mana and a bare enabler", %{
    store: store
  } do
    for {amount, extras} <- [
          {0, ["Island"]},
          {1, ["Wastes"]},
          {1, ["Plains"]},
          {1, ["Swamp"]},
          {1, ["Island"]},
          {2, ["Island"]},
          {0, []}
        ] do
      {pay, forest, source} =
        gated_payment(
          with_cost(store, %{generic: amount, R: 1}),
          "Mind Stone",
          extras,
          {:add_mana_choice, [:U, :R], 1}
        )

      assert {:ok, plan} = PaymentPlanner.plan(pay, :alice)

      expected =
        if amount == 2, do: [source_id(pay, "Island"), forest, source], else: [forest, source]

      assert Enum.map(plan.activations, &elem(&1, 0)) == expected
      assert {:ok, ready, _} = PaymentPlanner.execute_plan(pay, :alice, plan)

      assert {:ok, _, _} =
               Engine.handle_action(ready, :alice, {:respond, %{pay: plan.allocation}})
    end
  end

  defp suppressor(store, filter, target) do
    custom = custom_source(store, [{:sacrifice, :self}], {:add_mana, :C, 1})
    {state, id} = board(custom, "Bear Cub", ["Test Source", target])
    source = source_id(state, "Test Source")

    static = %{
      kind: :static,
      id: {:line, 2},
      line: 2,
      filter: filter,
      source_zones: [:battlefield],
      modifications: [{:layer6, :lose_all_abilities}]
    }

    state =
      update_in(state.objects[source].base, fn card ->
        %{card | types: [:enchantment], abilities: [static | card.abilities]}
      end)

    {state, id}
  end

  test "a departing static source restores absent mana abilities", %{store: store} do
    for {type, target} <- [
          {:creature, "Llanowar Elves"},
          {:land, "Forest"},
          {:artifact, "Darksteel Ingot"}
        ] do
      {state, id} = suppressor(store, {:type, type}, target)
      pay = cast({state, id})
      assert map_size(PaymentPlanner.probe_sources(pay, :alice).entries) == 1
      assert_replay(pay)
      assert {:cast_spell, id, %{using: :normal}} in Engine.legal_actions(state, :alice)
      refute PaymentPlanner.max_payable_x(pay, :alice, %{X: 1}) == {:ok, 1, %{exact?: true}}
      refute PaymentPlanner.can_pay?(pay, :alice, sources: :auto)
    end
  end

  test "a single sacrifice without hidden mana is still bounded", %{store: store} do
    pay = cast(board(store, "Bear Cub", ["Wild Cantor"]))
    assert {:error, :cannot_pay} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)
    assert {:ok, 1, %{exact?: true}} = PaymentPlanner.max_payable_x(pay, :alice, %{X: 1})
  end

  test "mana value restrictions admit positive X even when zero is impossible", %{store: store} do
    for {restriction, mult, n} <- [
          {{:mana_value_cmp, :gte, 3}, 1, 3},
          {%{spell: {:mana_value_eq, 5}}, 2, 5},
          {{:forbid_spell, {:mana_value_cmp, :lt, 4}}, 1, 4}
        ] do
      cost = %{X: mult, G: 1}
      {state, id} = board(with_cost(store, cost), "Mind Stone", [])

      state =
        update_in(state.players.alice.mana_pool, &ManaPool.add_restricted(&1, :G, restriction, n))

      x = div(n - 1, mult)
      chooser = cast({state, id})
      pay = respond(chooser, x)
      assert {:ok, _, _} = Engine.handle_action(pay, :alice, {:respond, %{pay: %{G: n}}})
      assert {:ok, ^x, %{exact?: true}} = PaymentPlanner.max_payable_x(chooser, :alice, cost)

      assert {:ok, ^x, %{exact?: true}} =
               PaymentPlanner.max_payable_x(respond(chooser, 0), :alice, cost)

      assert {:cast_spell, id, %{using: :normal}} in Engine.legal_actions(state, :alice)
    end
  end

  test "a restricted source and callback see each trial's mana value", %{store: store} do
    cost = %{X: 1, G: 1}
    custom = custom_source(store, [:tap], {:add_mana, :G, 5, %{only_for: {:mana_value_eq, 4}}})
    {state, id} = board(with_cost(custom, cost), "Mind Stone", ["Test Source"])
    chooser = cast({state, id})
    assert_replay(respond(chooser, 3))
    pay = respond(chooser, 0)
    assert {:ok, 3, %{exact?: true}} = PaymentPlanner.max_payable_x(pay, :alice, cost)

    assert {:ok, 3, %{exact?: true}} =
             PaymentPlanner.max_payable_x(pay, :alice, &Preme.ManaCost.substitute_x(cost, &1),
               max: 5
             )

    assert {:error, :cannot_pay} = PaymentPlanner.max_payable_x(pay, :alice, cost, max: 2)
    assert {:cast_spell, id, %{using: :normal}} in Engine.legal_actions(state, :alice)
  end

  test "a tap followed by untap leaves the source available to pay the outer tap", %{store: store} do
    for {effect, n} <- [
          {{:add_mana, :G, 1}, 1},
          {{:add_mana_choice, [:G, :R], 1}, 1},
          {{:add_mana, :G, 1}, 2}
        ] do
      custom = custom_source(store, [:tap], {:seq, [effect, {:untap, :self}]})
      {state, _} = board(custom, "Bear Cub", ["Test Source"])
      id = source_id(state, "Test Source")

      outer = %{
        id: {:line, 2},
        line: 2,
        kind: :activated,
        source_zones: [:battlefield],
        cost: [:tap, {:mana, %{G: n}}],
        targets: [],
        effect: {:change_life, :gain, :controller, 1}
      }

      state = update_in(state.objects[id].base.abilities, &[outer | &1])
      action = {:activate_ability, id, outer.id}
      {:awaiting_input, _, _, pay, _} = Engine.handle_action(state, :alice, action)
      assert_replay(pay)
      assert action in Engine.legal_actions(state, :alice)
      refute PaymentPlanner.max_payable_x(pay, :alice, %{X: 1}) == {:ok, 0, %{exact?: true}}

      pay =
        update_in(pay.objects[id].base.abilities, fn [ab, mana] ->
          [ab, %{mana | effect: effect}]
        end)

      assert {:error, :cannot_pay} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)
    end
  end
end
