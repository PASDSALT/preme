defmodule Preme.ManaPrerequisiteTest do
  use ExUnit.Case
  alias Preme.{CardDefinition, GameObject, GameState, Player, Zones, Engine}

  defp obj(id, cost, effect) do
    ability = %{kind: :activated, id: 1, line: 1, cost: cost, effect: effect}
    assert :ok = Preme.IR.Validator.validate_ability(ability)

    card = %CardDefinition{
      oracle_id: "test#{id}",
      name: "test#{id}",
      layout: "normal",
      types: [:artifact],
      abilities: [ability]
    }

    %GameObject{
      object_id: id,
      entity_id: id,
      owner_id: 1,
      controller_id: 1,
      zone: :battlefield,
      timestamp: id,
      base: card,
      definition_id: card.oracle_id
    }
  end

  defp initial(kind, refund) do
    outer = obj(10, [{:mana, %{generic: 3}}], {:add_mana, :G, 1})
    artifacts = {:objects_in, :battlefield, {:type, :artifact}}

    {enable, cost} =
      case kind do
        :tap ->
          {{:untap, artifacts}, :tap}

        :counter ->
          {{:modify_counters, :add, artifacts, "charge", 1},
           {:remove_counters, :self, "charge", 1}}
      end

    enabler = obj(11, [{:pay_life, 1}], {:seq, [enable, {:add_mana, :R, 1}]})
    consumer = %{obj(12, [cost], {:seq, refund ++ [{:add_mana, :U, 1}]}) | tapped?: true}
    players = Map.new([1, 2], &{&1, %Player{id: &1, name: "P#{&1}"}})

    %GameState{
      seed: 1,
      rng: GameState.init_rng(1),
      players: players,
      turn_order: [1, 2],
      active_player_id: 1,
      priority_player_id: 1,
      zones: %{Zones.init([1, 2]) | battlefield: [10, 11, 12]},
      objects: %{10 => outer, 11 => enabler, 12 => consumer}
    }
  end

  defp activate(s, id), do: Engine.handle_action(s, 1, {:activate_mana_ability, id, 1})

  defp check_dependency(kind, refund) do
    {:awaiting_input, 1, _, s, _} = activate(initial(kind, refund), 10)
    assert {:error, _} = activate(s, 12)
    {:awaiting_input, 1, _, s, _} = activate(s, 11)

    case kind do
      :tap -> refute s.objects[12].tapped?
      :counter -> assert s.objects[12].counters["charge"] == 1
    end

    {:awaiting_input, 1, p, s, _} = activate(s, 12)

    cancel_with = fn keep ->
      Engine.handle_action(s, 1, {:respond, p.id, {:cancel, keep: keep}})
    end

    {:ok, none, _} = cancel_with.([])
    assert none.objects[12].tapped?
    assert none.objects[12].counters == %{}
    assert none.players[1].mana_pool.mana[:R] == 0
    assert none.players[1].mana_pool.mana[:U] == 0
    {:ok, all, _} = cancel_with.(:all)
    assert all.players[1].mana_pool.mana[:R] == 1
    assert all.players[1].mana_pool.mana[:U] == 1
    {:ok, final, events} = cancel_with.([12])
    cancel = Enum.find(events, &match?(%Preme.Events.ActionCancelled{}, &1))
    assert final.players[1].mana_pool.mana[:U] == 1
    assert {cancel.reversed_mana_abilities, final.players[1].mana_pool.mana[:R]} == {[], 1}
    assert final.objects[12] == all.objects[12]
    assert final.players == all.players
    assert final.objects == all.objects
  end

  test "a tap followed by sacrifice still requires the untap that enabled it" do
    consumer = %{obj(12, [:tap, {:sacrifice, :self}], {:add_mana, :U, 1}) | tapped?: true}
    state = put_in(initial(:tap, []).objects[12], consumer)
    {:awaiting_input, 1, _, paying, _} = activate(state, 10)
    assert {:error, :already_tapped} = activate(paying, 12)
    {:awaiting_input, 1, _, enabled, _} = activate(paying, 11)
    {:awaiting_input, 1, p, spent, _} = activate(enabled, 12)
    refute Map.has_key?(spent.objects, 12)

    cancel = fn keep ->
      Engine.handle_action(spent, 1, {:respond, p.id, {:cancel, keep: keep}})
    end

    assert {:ok, all, _} = cancel.(:all)
    assert {:ok, retained, events} = cancel.([12])
    assert retained.players[1].life == 19
    assert retained.players == all.players
    assert retained.objects == all.objects

    assert Enum.any?(
             events,
             &match?(%Preme.Events.ActionCancelled{reversed_mana_abilities: []}, &1)
           )

    assert {:ok, reversed, _} = cancel.([])
    assert reversed.objects[12].tapped?
    assert reversed.players[1].life == 20
  end

  test "graveyard ordering cannot drop the tap dependency or emit the tap twice" do
    consumer = %{
      obj(12, [:tap, {:sacrifice, :self}, :discard_hand], {:add_mana, :U, 1})
      | tapped?: true
    }

    spare = %{obj(13, [:tap], {:add_mana, :G, 1}) | zone: {:hand, 1}}
    state = initial(:tap, [])

    state = %{
      state
      | objects: Map.merge(state.objects, %{12 => consumer, 13 => spare}),
        zones: Map.put(state.zones, {:hand, 1}, [13])
    }

    {:awaiting_input, 1, _, paying, _} = activate(state, 10)
    {:awaiting_input, 1, _, enabled, _} = activate(paying, 11)

    assert {:awaiting_input, 1, %{kind: :order_graveyard_cards} = order, paused, events} =
             activate(enabled, 12)

    tap? = &match?(%Preme.Events.TapPermanent{object_id: 12, changed?: true}, &1)
    assert Enum.count(events, tap?) == 1

    assert {:awaiting_input, 1, p, spent, more} =
             Engine.handle_action(
               paused,
               1,
               {:respond, order.id, Enum.reverse(order.options.cards)}
             )

    refute Enum.any?(more, tap?)

    assert {:ok, retained, _} =
             Engine.handle_action(spent, 1, {:respond, p.id, {:cancel, keep: [12]}})

    assert retained.players[1].life == 19
    assert retained.players[1].mana_pool.mana[:R] == 1
    assert retained.players[1].mana_pool.mana[:U] == 1
  end

  test "a retained counter payment still needs its enabler after sacrifice and graveyard ordering" do
    consumer =
      obj(
        12,
        [{:remove_counters, :self, "charge", 1}, {:sacrifice, :self}, :discard_hand],
        {:add_mana, :U, 1}
      )

    spare = %{obj(13, [:tap], {:add_mana, :G, 1}) | zone: {:hand, 1}}
    state = initial(:counter, [])

    state = %{
      state
      | objects: Map.merge(state.objects, %{12 => consumer, 13 => spare}),
        zones: Map.put(state.zones, {:hand, 1}, [13])
    }

    {:awaiting_input, 1, _, paying, _} = activate(state, 10)
    assert {:error, _} = activate(paying, 12)
    {:awaiting_input, 1, _, enabled, _} = activate(paying, 11)

    {:awaiting_input, 1, %{kind: :order_graveyard_cards} = order, paused, _} =
      activate(enabled, 12)

    for cards <- [order.options.cards, Enum.reverse(order.options.cards)] do
      {:awaiting_input, 1, p, spent, _} =
        Engine.handle_action(paused, 1, {:respond, order.id, cards})

      assert {:ok, all, _} =
               Engine.handle_action(spent, 1, {:respond, p.id, {:cancel, keep: :all}})

      assert {:ok, retained, _} =
               Engine.handle_action(spent, 1, {:respond, p.id, {:cancel, keep: [12]}})

      assert retained.players[1].life == 19
      assert retained.players == all.players
      assert retained.objects == all.objects
      assert retained.zones == all.zones
    end
  end

  test "retaining tap cost retains prerequisite untap" do
    check_dependency(:tap, [])
  end

  test "retaining tap cost still needs prerequisite untap when ability untaps itself" do
    check_dependency(:tap, [{:untap, :self}])
  end

  test "retaining counter cost retains prerequisite placement" do
    check_dependency(:counter, [])
  end

  test "retaining counter cost still needs placement when ability replaces the counter" do
    check_dependency(:counter, [{:modify_counters, :add, :self, "charge", 1}])
  end

  test "reversing an earlier tap preserves a later retained untap and retap" do
    all = {:objects_in, :battlefield, {:type, :artifact}}
    early = obj(11, [{:pay_life, 1}], {:seq, [{:tap, all}, {:add_mana, :R, 1}]})
    untapper = obj(12, [{:pay_life, 1}], {:seq, [{:untap, :self}, {:add_mana, :U, 1}]})
    tapper = obj(13, [:tap], {:add_mana, :G, 1})
    [tap] = tapper.base.abilities
    both = update_in(untapper.base.abilities, &(&1 ++ [%{tap | id: 2, line: 2}]))

    s =
      initial(:tap, [])
      |> put_in([Access.key(:objects), 11], early)
      |> put_in([Access.key(:objects), 12], both)

    run = fn ids ->
      state =
        Enum.reduce(ids, s, fn {id, ability}, state ->
          assert {:awaiting_input, 1, _, next, _} =
                   Engine.handle_action(state, 1, {:activate_mana_ability, id, ability})

          next
        end)

      assert {:ok, result, _} =
               Engine.handle_action(
                 state,
                 1,
                 {:respond, state.pending_prompt.id, {:cancel, keep: [12]}}
               )

      result
    end

    expected = run.([{10, 1}, {12, 1}, {12, 2}])
    actual = run.([{10, 1}, {11, 1}, {12, 1}, {12, 2}])
    assert actual.objects[12].tapped?
    assert actual.objects == expected.objects
    assert actual.players == expected.players
  end

  for {mode, effect} <- [
        activate_ability: {:change_life, :gain, :controller, 1},
        activate_mana_ability: {:add_mana, :G, 1}
      ] do
    test "a preexisting mana shortage does not keep a missing tap source alive in #{mode}" do
      source = obj(10, [:tap, {:mana, %{generic: 2}}], unquote(Macro.escape(effect)))
      spare = obj(11, [:tap], {:add_mana, :U, 1})
      ids = [1, 2, 3]

      s = %{
        initial(:tap, [])
        | turn_order: ids,
          players: Map.new(ids, &{&1, %Player{id: &1, name: "P#{&1}"}}),
          objects: %{10 => %{source | owner_id: 2}, 11 => spare},
          zones: %{Zones.init(ids) | battlefield: [10, 11]}
      }

      assert {:awaiting_input, 1, %{kind: :pay_mana}, pay, _} =
               Engine.handle_action(s, 1, {unquote(mode), 10, 1})

      assert {:awaiting_input, 1, %{kind: :pay_mana}, _, _} =
               Engine.handle_action(pay, 3, :concede)

      assert {:ok, aborted, events} = Engine.handle_action(pay, 2, :concede)
      assert Preme.Events.cancelled?(events)
      refute Map.has_key?(aborted.objects, 10)
      assert is_nil(aborted.pending_prompt)
      assert aborted.players[2].lost?
    end
  end
end
