defmodule Preme.SearchReviewTest do
  use ExUnit.Case, async: false
  alias Preme.{Engine, LegalActions, Oracle.Setup, PaymentPlanner, TestCardStore}

  alias Preme.Prompt.ActionFacts

  setup_all do
    %{store: TestCardStore.default!()}
  end

  defp state(store, alice, bob \\ %{}) do
    {:ok, state, _} = Setup.build(%{"setup" => %{"alice" => alice, "bob" => bob}}, store)
    state
  end

  defp window(state, action) do
    assert {:awaiting_input, :alice, %{kind: :pay_mana}, pay, _} =
             Engine.handle_action(state, :alice, action)

    pay
  end

  defp greed(store, cost, extra, life) do
    state =
      state(store, %{
        "life" => life,
        "battlefield" => ["Greed" | List.duplicate("Swamp", 10) ++ extra]
      })

    [id | _] = state.zones.battlefield
    [ab] = state.objects[id].base.abilities

    state =
      if cost,
        do: put_in(state.objects[id].base.abilities, [%{ab | cost: [{:mana, %{B: 1}}, cost]}]),
        else: state

    {state, {:activate_ability, id, ab.id}}
  end

  test "a missing resource preserves the activation error even with many sources", %{store: store} do
    for {cost, error} <- [
          {nil, :insufficient_life},
          {{:pay_energy, 2}, :insufficient_energy},
          {{:remove_counters, :self, "charge", 1}, :insufficient_counters},
          {{:discard, :card, 1}, :unpayable_cost}
        ] do
      {state, action} = greed(store, cost, [], 1)
      pay = window(state, action)
      assert {:error, ^error} = Engine.handle_action(pay, :alice, {:respond, :auto_pay})
      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      refute action in actions
      assert stats.unsure_count == 0
    end
  end

  test "damage, spending life and sacrificing for mana do not fund a life cost", %{store: store} do
    for extra <- [["Battlefield Forge"], ["Blood Pet"], ["Mana Confluence"]] do
      {game, action} = greed(store, nil, extra, 1)

      assert {:error, :insufficient_life} =
               PaymentPlanner.plan(window(game, action), :alice,
                 sources: :all_sources,
                 search_budget: 0
               )
    end
  end

  test "only resource-changing sources need be tried before flow resumes", %{store: store} do
    for {extra, life} <- [{["Pristine Talisman"], 1}, {[], 2}] do
      {state, action} = greed(store, nil, extra, life)
      pay = window(state, action)
      assert {:ok, _} = PaymentPlanner.plan(pay, :alice, sources: :all_sources, search_budget: 1)
      assert action in Engine.legal_actions(state, :alice)
    end
  end

  test "the resource deficit selects the right kind of tap", %{store: store} do
    for {cost, error} <- [{nil, :insufficient_life}, {{:pay_energy, 2}, :insufficient_energy}] do
      {game, action} = greed(store, cost, ["Pristine Talisman"], 1)
      [_, id | _] = game.zones.battlefield

      ability = %{
        kind: :activated,
        id: {:line, 1},
        line: 1,
        source_zones: [:battlefield],
        targets: [],
        cost: [:tap],
        effect:
          {:seq, [{:add_mana, :C, 1}, {:modify_player_counters, :add, :controller, "energy", 2}]}
      }

      game = put_in(game.objects[id].base.abilities, [ability])
      game = put_in(game.objects[id].base.subtypes, [])
      pay = window(game, action)
      assert {:ok, _} = PaymentPlanner.plan(pay, :alice, sources: :all_sources, search_budget: 1)
      assert {:error, ^error} = PaymentPlanner.plan(pay, :alice, sources: :auto, search_budget: 0)
    end
  end

  test "ordinary taps cannot supply a missing permanent or graveyard card", %{store: store} do
    for cost <- [{:tap_objects, {:type, :creature}, 1}, {:exile_from_graveyard, :card, 1}] do
      {game, action} = greed(store, cost, ["Pristine Talisman"], 10)
      pay = window(game, action)

      assert {:error, :unpayable_cost} =
               PaymentPlanner.plan(pay, :alice, sources: :all_sources, search_budget: 0)
    end
  end

  test "a spell requiring counters needs an activation that can add them", %{store: store} do
    game =
      state(store, %{
        "hand" => ["Divination"],
        "battlefield" => ["Pristine Talisman" | List.duplicate("Island", 8)]
      })

    [id] = game.zones[{:hand, :alice}]

    ab = %{
      id: {:line, 2},
      line: 2,
      kind: :additional_cost,
      cost: [{:remove_counters_among, :permanent, "charge", 2}]
    }

    game = update_in(game.objects[id].base.abilities, &(&1 ++ [ab]))
    action = {:cast_spell, id, %{using: :normal}}

    assert {:error, :unpayable_cost} =
             PaymentPlanner.plan(window(game, action), :alice,
               sources: :all_sources,
               search_budget: 0
             )

    [source | _] = game.zones.battlefield

    game =
      update_in(game.objects[source].base.abilities, fn [tap] ->
        [
          %{
            tap
            | effect: {:seq, [{:add_mana, :C, 1}, {:modify_counters, :add, :self, "charge", 2}]}
          }
        ]
      end)

    assert {:ok, _} =
             PaymentPlanner.plan(window(game, action), :alice,
               sources: :all_sources,
               search_budget: 1
             )
  end

  test "fixed increases cover every combination of targets", %{store: store} do
    for tax <- [[], ["Thalia, Guardian of Thraben"]] do
      game =
        state(store, %{
          "hand" => ["Bounty of Might"],
          "battlefield" => tax ++ List.duplicate("Grizzly Bears", 16)
        })

      {actions, stats} = LegalActions.for_player_with_stats(game, :alice)
      refute Enum.any?(actions, &match?({:cast_spell, _, _}, &1))
      assert stats.payment_attempts == 1
    end
  end

  test "constrained sets skip mixed graveyards and repeated controllers", %{store: store} do
    for {constraint, zone, n, a, b} <- [
          {:same_zone, "graveyard", 4, 1, 31},
          {:same_zone, "graveyard", 3, 2, 20},
          {:different_controllers, "battlefield", 2, 102, 1}
        ],
        funded <- [false, true] do
      lands = if funded, do: ["Island", "Island", "Island"], else: []

      alice =
        Map.update(
          %{"hand" => ["Divination"], zone => List.duplicate("Bear Cub", a)},
          "battlefield",
          lands,
          &(&1 ++ lands)
        )

      game = state(store, alice, %{zone => List.duplicate("Bear Cub", b)})
      [id] = game.zones[{:hand, :alice}]

      filter =
        if zone == "graveyard",
          do: {:and, [:card, {:in_zone, :graveyard}]},
          else: {:and, [:permanent, {:type, :creature}]}

      spec = %Preme.TargetSpec{id: :t1, filter: filter, count: n, constraint: constraint}
      game = update_in(game.objects[id].base.abilities, fn [ab] -> [%{ab | targets: [spec]}] end)
      {actions, stats} = LegalActions.for_player_with_stats(game, :alice)
      assert stats.payment_attempts == 1
      assert stats.unsure_count == 0
      assert {:cast_spell, id, %{using: :normal}} in actions == funded
    end
  end

  test "nested target taxes and self reductions still keep shortages local" do
    for {filter, reductions, scope} <- [
          {:any, [], :targets},
          {{:type, :instant}, [], :targets},
          {{:not, {:targets_object, :self}}, [], :branch},
          {:any, [%{amount: 2}], :targets},
          {:any, [%{condition: {:targets_match, :creature}}], :branch},
          {:any, [%{amount: {:power_of, {:slot, :t1}}}], :branch}
        ] do
      ctx = %{cast_ctx: %{non_mana_costs: [], self_reductions: reductions}}
      prompt = struct(Preme.Prompt, continuation: {Preme.Stack, :handle_pay_mana, ctx})
      snapshot = %{rules: %{cost_modifiers: [%{filter: filter}]}}
      assert ActionFacts.shortage_scope(prompt, snapshot) == scope
    end
  end

  test "zero budget retains flow and supply proofs and verified plans", %{store: store} do
    for lands <- [
          [],
          ["Forest"],
          ["Swamp", "Swamp"],
          ["Phyrexian Altar", "Bear Cub"],
          ["Forest", "Forest"]
        ] do
      game = state(store, %{"hand" => ["Bear Cub"], "battlefield" => lands})
      [id] = game.zones[{:hand, :alice}]
      pay = window(game, {:cast_spell, id, %{using: :normal}})
      answer = PaymentPlanner.plan(pay, :alice, sources: :all_sources, search_budget: 0)

      if lands == ["Forest", "Forest"],
        do: assert(match?({:ok, _}, answer)),
        else: assert(answer == {:error, :cannot_pay})
    end
  end

  test "zero budget distinguishes a missing resource from untried help", %{store: store} do
    for {sources, expected} <- [
          {[], :insufficient_life},
          {["Pristine Talisman"], {:unsure, :set_aside_sources}}
        ] do
      {game, action} = greed(store, nil, sources, 1)

      assert {:error, ^expected} =
               PaymentPlanner.plan(window(game, action), :alice,
                 sources: :all_sources,
                 search_budget: 0
               )
    end
  end

  defp morph(store, cost, sources, opts, life) do
    game = state(store, %{"life" => life, "battlefield" => ["Bear Cub" | sources]})
    [id | _] = game.zones.battlefield
    ab = %{id: {:line, 1}, line: 1, kind: :morph, cost: cost ++ [{:pay_life, 2}]}

    game =
      update_in(game.objects[id], fn obj ->
        %{
          obj
          | base: %{obj.base | abilities: [ab]},
            face_down?: true,
            meta: %{obj.meta | face_down_kind: :morph}
        }
      end)

    {game, {:special_action, id, :turn_face_up, Map.put(opts, :using, :morph)}}
  end

  test "turning face up can gain life after the cost is locked including both X paths", %{
    store: store
  } do
    for {cost, other, opts} <- [
          {[], ["Exiled Doomsayer"], %{}},
          {[{:mana, %{generic: 2}}], [], %{}},
          {[{:mana, %{X: 1}}], [], %{x: 2}},
          {[{:mana, %{X: 1}}], [], %{}}
        ] do
      {game, action} = morph(store, cost, ["Pristine Talisman", "Swamp" | other], opts, 1)

      pay =
        case Engine.handle_action(game, :alice, action) do
          {:awaiting_input, _, %{kind: :choose_x}, next, _} -> window(next, {:respond, 2})
          {:awaiting_input, _, %{kind: :pay_mana}, next, _} -> next
        end

      assert pay.pending_prompt.options.cost == %{generic: 2}

      assert {:ok, _, {:ok, done, _}} =
               PaymentPlanner.plan_and_verify(pay, :alice, sources: :all_sources)

      refute done.objects[elem(action, 1)].face_down?
      assert done.players.alice.life == 0
    end
  end

  test "no mana window for life alone and no free life after a window", %{store: store} do
    {game, action} = morph(store, [], ["Pristine Talisman"], %{}, 1)
    assert {:error, :unpayable_cost} = Engine.handle_action(game, :alice, action)
    {game, action} = morph(store, [], [], %{}, 3)
    assert {:ok, done, _} = Engine.handle_action(game, :alice, action)
    assert done.players.alice.life == 1
    {game, action} = morph(store, [], ["Exiled Doomsayer", "Swamp", "Swamp"], %{}, 1)

    assert {:error, :unpayable_cost} =
             Engine.handle_action(window(game, action), :alice, {:respond, :auto_pay})

    refute action in Engine.legal_actions(game, :alice)
  end
end
