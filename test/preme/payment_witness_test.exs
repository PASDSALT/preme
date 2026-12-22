defmodule Preme.PaymentWitnessTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, Engine, IR.Validator, Stack}

  defp entry(name, abilities \\ []) do
    %{
      card_def: %CardDefinition{
        oracle_id: name,
        name: name,
        layout: "normal",
        mana_cost: %{generic: 0},
        mana_value: 0,
        types: [:creature],
        power: 2,
        toughness: 2,
        abilities: abilities,
        supported?: true
      }
    }
  end

  defp setup_cost(kind, cost) do
    ability = %{kind: kind, id: {:line, 1}, line: 1, cost: cost}

    ability =
      if kind == :activated,
        do: Map.put(ability, :effect, {:change_life, :gain, :controller, 1}),
        else: ability

    assert :ok = Validator.validate_ability(ability)
    source = entry("Source", [ability])
    others = [entry("Only"), entry("Other")]

    player =
      if kind == :additional_cost,
        do: %{hand: [source], battlefield: others},
        else: %{battlefield: others ++ [source]}

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :precombat_main,
        players: %{a: player, b: %{}}
      })

    case kind do
      :additional_cost ->
        {state, {:cast_spell, hd(state.zones[{:hand, :a}])}}

      :activated ->
        {state, {:activate_ability, List.last(state.zones.battlefield), {:line, 1}}}

      :morph ->
        oid = List.last(state.zones.battlefield)

        state =
          update_in(state.objects[oid], fn obj ->
            %{obj | face_down?: true, meta: %{obj.meta | face_down_kind: :morph}}
          end)

        {state, {:special_action, oid, :turn_face_up, %{using: :morph}}}
    end
  end

  defp answer({:awaiting_input, :a, prompt, state, _}) do
    assert {:ok, ids} = Stack.solve_pending_cost_prompt(state, prompt)
    {ids, Engine.handle_action(state, :a, {:respond, ids})}
  end

  test "both automatic answers commit across competing costs in all three payment paths" do
    kinds = [:return_to_hand, :exile_permanent, :sacrifice]

    for route <- [:additional_cost, :activated, :morph],
        first <- kinds,
        last <- kinds,
        first != last do
      {state, action} =
        setup_cost(route, [
          {first, {:or, [{:name, "Only"}, {:name, "Other"}]}, 1},
          {last, {:name, "Only"}, 1}
        ])

      [only, other | _] = state.zones.battlefield
      assert {[^other], second} = answer(Engine.handle_action(state, :a, action))
      assert {[^only], {:ok, done, _}} = answer(second)
      refute only in done.zones.battlefield
      refute other in done.zones.battlefield
    end
  end

  test "a flexible counter payment reserves named counters and cancels cleanly" do
    any = {:remove_counters_among, :permanent, :any, 2}
    named = {:remove_counters_among, :permanent, "charge", 1}

    for costs <- [[any, named], [named, any]] do
      {state, action} = setup_cost(:additional_cost, costs)
      [one, two] = state.zones.battlefield

      state =
        state
        |> put_in([Access.key(:objects), one, Access.key(:counters)], %{
          "charge" => 1,
          "+1/+1" => 1
        })
        |> put_in([Access.key(:objects), two, Access.key(:counters)], %{"+1/+1" => 1})

      first = Engine.handle_action(state, :a, action)

      if hd(costs) == any do
        {:awaiting_input, :a, _, pending, _} = first

        assert {:error, :invalid_counter_removal} =
                 Engine.handle_action(
                   pending,
                   :a,
                   {:respond, %{one => %{"charge" => 1, "+1/+1" => 1}}}
                 )
      end

      {_, second} = answer(first)
      assert {:awaiting_input, :a, _, pending, _} = second
      assert {:ok, restored, _} = Engine.handle_action(pending, :a, {:respond, :cancel})
      assert restored.zones == state.zones
      assert restored.objects == state.objects
      assert {_, {:ok, paid, _}} = answer(second)
      assert paid.objects[one].counters == %{}
      assert paid.objects[two].counters == %{}
    end
  end

  defp mana_payment(cost) do
    ability = %{kind: :activated, id: {:line, 1}, line: 1, cost: cost, effect: {:add_mana, :G, 1}}
    assert :ok = Validator.validate_ability(ability)
    player = %{battlefield: [entry("Only"), entry("Other"), entry("Source", [ability])]}

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :declare_blockers,
        players: %{a: player, b: %{}}
      })

    [only, other, source] = state.zones.battlefield
    combat = %Preme.CombatState{blockers_declared?: true, unblocked_attackers: MapSet.new([only])}
    state = %{state | combat: combat}
    {only, other, Engine.handle_action(state, :a, {:activate_mana_ability, source, {:line, 1}})}
  end

  test "mana payment reserves the only unblocked attacker in either order" do
    sac = {:sacrifice, {:or, [{:name, "Only"}, {:name, "Other"}]}, 1}
    back = {:return_unblocked_attacker, 1}

    for costs <- [[sac, back], [back, sac]] do
      {only, other, first} = mana_payment(costs)
      {a, second} = answer(first)
      {:awaiting_input, :a, _, pending, _} = second
      assert {:ok, restored, _} = Engine.handle_action(pending, :a, {:respond, :cancel})
      assert restored.players.a.mana_pool.mana[:G] == 0
      assert [^only, ^other, _] = restored.zones.battlefield
      {b, {:ok, done, _}} = answer(second)
      assert [a, b] == if(hd(costs) == sac, do: [[other], [only]], else: [[only], [other]])
      assert done.players.a.mana_pool.mana[:G] == 1
      assert [id] = done.zones[{:hand, :a}]
      assert done.objects[id].base.name == "Only"
      assert [id] = done.zones[{:graveyard, :a}]
      assert done.objects[id].base.name == "Other"
    end
  end

  test "mana payment collects and validates total power before producing mana" do
    {one, two, first} = mana_payment([{:tap_creatures_total_power, 3}])
    {:awaiting_input, :a, _, pending, _} = first
    assert {:error, :invalid_cost_objects} = Engine.handle_action(pending, :a, {:respond, [one]})
    assert {_, {:ok, done, _}} = answer(first)
    assert done.objects[one].tapped? and done.objects[two].tapped?
    assert done.players.a.mana_pool.mana[:G] == 1
  end

  test "mana payment reserves a named tap alongside a power requirement" do
    power = {:tap_creatures_total_power, 2}
    named = {:tap_objects, {:name, "Only"}, 1}

    for costs <- [[power, named], [named, power]] do
      {one, two, first} = mana_payment(costs)
      {_, second} = answer(first)
      {_, {:ok, done, _}} = answer(second)
      assert done.objects[one].tapped? and done.objects[two].tapped?
      assert done.players.a.mana_pool.mana[:G] == 1
    end
  end

  test "the random discard limit applies across spell cost lines before any payment prompt" do
    first = %{
      kind: :additional_cost,
      id: {:line, 1},
      line: 1,
      cost: [{:sacrifice, :permanent, 1}, {:discard_random, :card, 1}]
    }

    second = %{
      kind: :additional_cost,
      id: {:line, 2},
      line: 2,
      cost: [{:discard_random, {:name, "Only"}, 1}]
    }

    assert :ok = Validator.validate_ability(first)
    assert :ok = Validator.validate_ability(second)

    for price <- [0, 1], lines <- [[first, second], [second, first], [first]] do
      source = put_in(entry("Source", lines).card_def.mana_cost.generic, price)
      player = %{hand: [source, entry("Only"), entry("Other")], battlefield: [entry("Body")]}

      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b],
          active_player_id: :a,
          step: :precombat_main,
          players: %{a: player, b: %{}}
        })

      id = hd(state.zones[{:hand, :a}])
      result = Engine.handle_action(state, :a, {:cast_spell, id})

      if lines == [first] do
        assert {:awaiting_input, :a, _, _, _} = result

        if price == 0 do
          assert {_,
                  {:awaiting_input, :a, %{kind: :order_graveyard_cards, options: %{cards: cards}},
                   pending, _}} = answer(result)

          assert {:ok, paid, _} = Engine.handle_action(pending, :a, {:respond, cards})
          assert length(paid.zones[{:hand, :a}]) == 1
        end
      else
        assert {:error, {:duplicate_discard_random_cost, _}} = result
        refute {:cast_spell, id, %{using: :normal}} in Preme.LegalActions.for_player(state, :a)
      end
    end
  end
end
