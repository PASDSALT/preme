defmodule Preme.PaymentFinalReviewTest do
  use ExUnit.Case, async: false

  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.LegalActions
  alias Preme.ManaCost
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.PaymentPlanner
  alias Preme.TargetSpec
  alias Preme.TestCardStore

  setup_all do
    %{store: TestCardStore.default!()}
  end

  defp board(store, spell, sources) do
    alice = %{"hand" => [spell], "battlefield" => sources}
    {:ok, state, _} = Setup.build(%{"setup" => %{"alice" => alice, "bob" => %{}}}, store)
    [id] = state.zones[{:hand, :alice}]
    {state, id}
  end

  defp window({state, id}) do
    {:awaiting_input, :alice, _, pay, _} = Engine.handle_action(state, :alice, {:cast_spell, id})
    pay
  end

  defp cost({state, id}, cost) do
    {update_in(
       state.objects[id].base,
       &%{&1 | mana_cost: cost, mana_value: ManaCost.mana_value(cost)}
     ), id}
  end

  defp land(store, name, effect, cost \\ [:tap]) do
    ab = %{
      id: {:line, 1},
      line: 1,
      kind: :activated,
      targets: [],
      source_zones: [:battlefield],
      cost: cost,
      effect: effect
    }

    card = %{store.by_name["Guildless Commons"] | name: name, oracle_id: name, abilities: [ab]}

    %{
      store
      | by_name: Map.put(store.by_name, name, card),
        by_oracle_id: Map.put(store.by_oracle_id, name, card)
    }
  end

  @colors [:W, :U, :B, :R, :G]
  @tight %{W: 5, U: 5, B: 5, R: 5, G: 7}
  defp bundles(store, amounts, cost) do
    custom =
      Enum.reduce(amounts, store, fn n, s ->
        land(s, "Source #{n}", {:add_mana_choice, @colors, n})
      end)

    board(custom, "Mind Stone", Enum.map(amounts, &"Source #{&1}")) |> cost(cost)
  end

  @tag timeout: 5000
  test "a truncated heterogeneous bundle search stops even without a witness", %{store: store} do
    for {amounts, demand, mode} <- [
          {2..7, @tight, :optimal},
          {7..2//-1, %{@tight | G: 6, W: 6}, :witness},
          {3..8, %{W: 6, U: 6, B: 6, R: 6, G: 9}, :optimal}
        ] do
      pay = window(bundles(store, amounts, demand))
      {:reductions, before} = Process.info(self(), :reductions)
      assert {:error, {:unsure, _}} = PaymentPlanner.plan(pay, :alice, mode: mode)
      {:reductions, after_run} = Process.info(self(), :reductions)
      assert after_run - before < 8_000_000
    end
  end

  test "small choice products still return witnesses and proofs", %{store: store} do
    pay = window(bundles(store, 2..3, %{W: 2, U: 3}))
    assert {:ok, %{activations: [_, _]}} = PaymentPlanner.plan(pay, :alice)
    short = window(bundles(store, 2..3, %{W: 2, U: 2, G: 1}))
    assert {:error, :cannot_pay} = PaymentPlanner.plan(short, :alice)
  end

  for {source, symbol} <- [{"Rakdos Carnarium", :B}, {"Azorius Chancery", :U}, {"Gruul Turf", :G}] do
    test "fallback removes the extra Commons beside #{source}", %{store: store} do
      for n <- [4, 6, 8] do
        pay =
          board(store, "Mind Stone", [unquote(source) | List.duplicate("Guildless Commons", n)])
          |> cost(%{:generic => 1, unquote(symbol) => 1})
          |> window()

        assert {:ok, %{activations: [_]}} = PaymentPlanner.plan(pay, :alice)
        assert {:ok, paid, _} = Engine.handle_action(pay, :alice, {:respond, :auto_pay})
        assert Preme.ManaPool.total(paid.players.alice.mana_pool) == 0
      end
    end
  end

  defp scenario(store, spell, battlefield, grave, action) do
    alice = %{"hand" => [%{"spell" => spell}], "battlefield" => battlefield, "graveyard" => grave}
    game = %{"id" => "payment", "setup" => %{"alice" => alice, "bob" => %{}}, "steps" => [action]}
    Runner.run_scenario(game, "test.yaml", store)
  end

  test "only named convokers supply colored symbols", %{store: store} do
    cast = %{"cast" => %{"card" => "spell", "convoke" => ["lion"]}}

    for {spell, lands, extra} <- [
          {"Siege Wurm", List.duplicate("Island", 6), "Grizzly Bears"},
          {"Referee Squad", List.duplicate("Forest", 7), "Merfolk of the Pearl Trident"}
        ] do
      sources = [%{"lion" => "Savannah Lions"}, extra, extra | lands]
      assert %{status: :pass} = scenario(store, spell, sources, [], %{"illegal" => cast})
    end

    assert %{status: :pass} =
             scenario(
               store,
               "Siege Wurm",
               [%{"lion" => "Savannah Lions"} | List.duplicate("Forest", 6)],
               [],
               cast
             )
  end

  test "named helpers leave the filters and their input to flow", %{store: store} do
    grave = for i <- 1..3, do: %{"g#{i}" => "Bear Cub"}
    lands = ["Shimmering Grotto", "Shimmering Grotto" | List.duplicate("Forest", 4)]
    cast = %{"cast" => %{"card" => "spell", "delve" => ["g1", "g2", "g3"]}}
    assert %{status: :pass} = scenario(store, "Treasure Cruise", lands, grave, cast)

    for {spell, kind} <- [{"Reverse Engineer", :improvise}, {"Referee Squad", :convoke}] do
      # A filter-only land is independent. The mixed land above also needs search.
      filter =
        land(store, "Filter", {:add_mana_choice, @colors, 1}, [{:mana, %{generic: 1}}, :tap])

      pay =
        board(filter, spell, ["Memnite", "Filter", "Filter" | List.duplicate("Forest", 4)])
        |> window()

      [id | _] = pay.zones.battlefield

      assert {:ok, plan} =
               PaymentPlanner.plan(pay, :alice,
                 sources: :all_sources,
                 fixed_helpers: [{kind, id}],
                 search_budget: 0
               )

      assert plan[kind] == [id]
    end
  end

  test "a named convoker can cover generic or matching colored mana", %{store: store} do
    for {lands, expected} <- [{["Forest"], :G}, {["Island"], :U}] do
      pay =
        board(store, "Referee Squad", ["Merfolk of the Pearl Trident" | lands])
        |> cost(%{generic: 1, U: 1})
        |> window()

      [helper | _] = pay.zones.battlefield

      assert {:ok, plan} =
               PaymentPlanner.plan(pay, :alice,
                 fixed_helpers: [{:convoke, helper}],
                 search_budget: 0
               )

      assert plan.allocation == %{expected => 1}
    end
  end

  test "unusable helper sets spend no verification attempts", %{store: store} do
    for {first, second, third} <- [{:W, :U, :G}, {:G, :W, :U}, {:U, :W, :G}] do
      by_color = %{W: "Savannah Lions", U: "Merfolk of the Pearl Trident", G: "Bear Cub"}
      creatures = List.duplicate(by_color[first], 17) ++ [by_color[second], by_color[third]]
      pay = board(store, "Siege Wurm", creatures) |> cost(%{W: 1, U: 1, G: 1}) |> window()

      assert {:ok, %{convoke: [_, _, _]}} =
               PaymentPlanner.plan(pay, :alice, sources: :all_sources, search_budget: 1)

      assert {:error, {:unsure, _}} =
               PaymentPlanner.plan(pay, :alice, sources: :all_sources, search_budget: 0)
    end
  end

  test "unsuitable pairs do not exhaust convoke with improvise or hybrid costs", %{store: store} do
    for demand <- [%{generic: 1, U: 1}, %{:generic => 1, {:hybrid, :U, :B} => 1}] do
      sources =
        ["Inspiring Statuary" | List.duplicate("Memnite", 17)] ++ ["Merfolk of the Pearl Trident"]

      pay = board(store, "Referee Squad", sources) |> cost(demand) |> window()

      pay =
        if pay.pending_prompt.kind == :choose_hybrid do
          {:awaiting_input, :alice, _, chosen, _} =
            Engine.handle_action(pay, :alice, {:respond, %{generic: 1, U: 1}})

          chosen
        else
          pay
        end

      assert {:ok, plan} =
               PaymentPlanner.plan(pay, :alice, sources: :all_sources, search_budget: 1)

      assert length(plan.convoke) + length(Map.get(plan, :improvise, [])) == 2
    end
  end

  for {creature, altar, n} <- [
        {"Llanowar Elves", "Phyrexian Altar", 2},
        {"Elvish Mystic", "Phyrexian Altar", 2},
        {"Llanowar Elves", "Ashnod's Altar", 3}
      ] do
    test "tap #{creature} before feeding #{altar}", %{store: store} do
      pay =
        board(store, "Mind Stone", [unquote(altar) | List.duplicate(unquote(creature), 6)])
        |> cost(%{generic: 6 * unquote(n)})
        |> window()

      assert {:ok, %{activations: acts}} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)
      assert length(acts) == 12
      assert {:error, :cannot_pay} = PaymentPlanner.plan(pay, :alice, sources: :lands_only)
    end
  end

  test "a missing color still allows a tapped creature to be sacrificed later", %{store: store} do
    for demand <- [%{generic: 6, B: 6}, %{generic: 10, R: 2}] do
      pay =
        board(store, "Mind Stone", ["Phyrexian Altar" | List.duplicate("Llanowar Elves", 6)])
        |> cost(demand)
        |> window()

      assert {:ok, %{activations: acts}} = PaymentPlanner.plan(pay, :alice, sources: :all_sources)
      assert length(acts) == 12
    end
  end

  defp truncated(store, n) do
    bonus = %{filter: {:type, :sorcery}, modifications: [], duration: :until_end_of_turn}

    land(
      store,
      "Choice",
      {:add_mana_choice, @colors, n, %{any_combination?: true, on_spend_effect: bonus}}
    )
  end

  for policy <- [:auto, :lands_only] do
    test "a truncated probe stays uncertain under #{policy}", %{store: store} do
      for n <- [5, 6] do
        pay = window(board(truncated(store, n), "Mind Stone", ["Choice"]))
        opts = [sources: unquote(policy)]
        assert {:error, {:unsure, _}} = PaymentPlanner.plan(pay, :alice, opts)
        assert PaymentPlanner.can_pay?(pay, :alice, opts)
      end

      complete = window(board(truncated(store, 2), "Mind Stone", ["Choice"]))
      assert {:ok, _} = PaymentPlanner.plan(complete, :alice, sources: unquote(policy))
      compact = land(store, "Choice", {:add_mana_choice, @colors, 5, %{any_combination?: true}})

      assert {:ok, _} =
               PaymentPlanner.plan(window(board(compact, "Mind Stone", ["Choice"])), :alice,
                 sources: unquote(policy)
               )
    end
  end

  defp targeting({state, id}, spec, extra) do
    spell = %{
      id: {:line, 1},
      line: 1,
      kind: :spell,
      targets: [spec],
      effect: {:add_mana, :G, 1}
    }

    tax = %{id: {:line, 2}, line: 2, kind: :additional_cost, cost: [extra]}
    {put_in(state.objects[id].base.abilities, if(extra, do: [spell, tax], else: [spell])), id}
  end

  for extra <- [{:sacrifice, :creature, 1}, {:pay_life, 1}, {:sacrifice, :permanent, 1}, nil] do
    test "target-independent shortage with #{inspect(extra)}", %{store: store} do
      spec = %TargetSpec{id: :t1, filter: :creature, count: {:up_to, 2}}

      {state, id} =
        board(store, "Divination", List.duplicate("Grizzly Bears", 14))
        |> cost(%{generic: 2, B: 1})
        |> targeting(spec, unquote(Macro.escape(extra)))

      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert stats.payment_attempts == 1
      refute {:cast_spell, id, %{using: :normal}} in actions
      assert stats.unsure_count == 0
    end
  end

  test "division alone adds no mana-value thresholds", %{store: store} do
    for count <- [1, {:up_to, 2}] do
      spec = %TargetSpec{id: :t1, filter: :creature, count: count, divide: :x}

      {state, id} =
        board(store, "Divination", List.duplicate("Bear Cub", 40))
        |> cost(%{X: 1, G: 1})
        |> targeting(spec, nil)

      state =
        Enum.reduce(Enum.with_index(state.zones.battlefield, 1), state, fn {oid, mv}, s ->
          put_in(s.objects[oid].base.mana_value, mv)
        end)

      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert stats.payment_attempts <= 3
      refute {:cast_spell, id, %{using: :normal}} in actions
    end
  end

  for wrapper <- [:if, :let, :may, :seq, :direct] do
    test "mana value restriction inside #{wrapper}", %{store: store} do
      produce = {:add_mana, :G, 4, %{only_for: {:mana_value_eq, 4}}}

      effect =
        case unquote(wrapper) do
          :if -> {:if, {:matches, :self, {:type, :land}}, produce, nil}
          :let -> {:let, :found, {:seq, []}, produce}
          :may -> {:may, :controller, produce}
          :seq -> {:seq, [produce]}
          :direct -> produce
        end

      {state, id} =
        board(land(store, "Source", effect), "Mind Stone", ["Source"]) |> cost(%{X: 1, G: 1})

      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert {:cast_spell, id, %{using: :normal}} in actions
      unless unquote(wrapper) == :may, do: assert(stats.unsure_count == 0)
    end
  end

  test "unreadable production leaves a negative X search unresolved", %{store: store} do
    effect = {:seq, [{:add_mana, :R, 1}, {:modify_counters, :add, :self, "charge", 1}]}

    {state, id} =
      board(land(store, "Source", effect), "Mind Stone", ["Source"]) |> cost(%{X: 1, G: 1})

    {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
    action = {:cast_spell, id, %{using: :normal}}
    assert action in actions
    assert action in stats.unsure_actions
  end

  test "an unresolved land payment cannot satisfy an illegal step", %{store: store} do
    store = land(store, "Optional", {:may, :controller, {:add_mana, :G, 2}})

    result =
      scenario(store, "Mind Stone", ["Optional"], [], %{
        "illegal" => %{"cast" => %{"card" => "spell"}}
      })

    assert %{status: :fail, reason: reason} = result
    assert reason =~ "inconclusive land payment"
  end

  test "incomplete taps only affect policies that can use the source", %{store: store} do
    store = truncated(store, 5)
    {state, id} = board(store, "Mind Stone", ["Choice"])
    [source] = state.zones.battlefield
    artifact = put_in(state.objects[source].base.types, [:artifact])
    pay = window({artifact, id})
    assert {:error, :cannot_pay} = PaymentPlanner.plan(pay, :alice, sources: :lands_only)
    assert {:error, {:unsure, _}} = PaymentPlanner.plan(pay, :alice, sources: :auto)
    other = window(board(store, "Mind Stone", ["Choice", "Island", "Island"]))

    assert {:ok, %{activations: [_, _]}} =
             PaymentPlanner.plan(other, :alice, sources: :lands_only)
  end

  for prompt <- [:spell, :special, :optional] do
    test "#{prompt} auto-pay distinguishes a cutoff from shortage", %{store: store} do
      for {lands, expected} <- [
            {["Choice"], :unknown},
            {[], :short},
            {["Island", "Island"], :paid}
          ] do
        spell = if unquote(prompt) == :spell, do: "Mind Stone", else: "Saw It Coming"
        {state, id} = board(truncated(store, 5), spell, lands)

        result =
          case unquote(prompt) do
            :spell ->
              Engine.handle_action(state, :alice, {:cast_spell, id})

            :special ->
              Engine.handle_action(state, :alice, {:special_action, id, :foretell})

            :optional ->
              effect =
                {:may_pay_cost, :controller, [{:mana, %{generic: 2}}],
                 %{if_paid: {:add_mana, :G, 1}, if_not_paid: nil}}

              VM.run(state, effect, %{controller_id: :alice})
          end

        assert {:awaiting_input, :alice, _, pay, _} = result
        answer = Engine.handle_action(pay, :alice, {:respond, :auto_pay})

        case expected do
          :short -> assert {:error, :insufficient_mana} = answer
          :unknown -> assert {:error, {:unsure, _}} = answer
          :paid -> assert {:ok, _, _} = answer
        end
      end
    end
  end
end
