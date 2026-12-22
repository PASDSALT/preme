defmodule Preme.Stack.CostAssignmentTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, CardStore, Prompt, Stack}
  alias Preme.Oracle.Setup

  setup do
    card = %CardDefinition{
      oracle_id: "c",
      name: "Creature",
      layout: "normal",
      types: [:creature],
      power: 2,
      toughness: 2,
      abilities: [],
      supported?: true
    }

    pair = ["Creature", "Creature"]

    alice = %{
      "filler" => 0,
      "battlefield" => ["Creature" | pair],
      "graveyard" => pair,
      "hand" => ["Creature", "Other"]
    }

    scenario = %{"setup" => %{"alice" => alice, "bob" => %{"filler" => 0}}}

    {:ok, state, _} =
      Setup.build(scenario, CardStore.new([card, %{card | name: "Other", oracle_id: "d"}]))

    [source, other, _] = state.zones.battlefield
    %{state: state, source: source, other: other}
  end

  test "activation reserves the source for a later return even when offered first", %{
    state: state,
    source: source,
    other: other
  } do
    ctx = %{
      cost_kind: :sacrifice,
      count: 1,
      candidates: [source, other],
      pay_ctx: %{source_oid: source},
      remaining_costs: [{:return_to_hand, :self, 1}]
    }

    prompt = prompt(:handle_activate_pay_cost_objects, ctx)
    assert {:ok, [^other]} = Stack.solve_pending_cost_prompt(state, prompt)
    blocked = prompt(:handle_activate_pay_cost_objects, %{ctx | candidates: [source]})
    assert :error == Stack.solve_pending_cost_prompt(state, blocked)
  end

  test "a spell looks ahead across cost kinds and honors the non-self preference", %{
    state: state,
    source: source,
    other: other
  } do
    cast = %{spell_id: source, selected_cost_oids: MapSet.new()}

    ctx = %{
      cost_kind: :sacrifice,
      count: 1,
      candidates: [source, other],
      cast_ctx: cast,
      remaining_non_mana: [{:return_to_hand, :self, 1}]
    }

    prompt = prompt(:handle_pay_cost_objects, ctx)
    assert {:ok, [^other]} = Stack.solve_pending_cost_prompt(state, prompt)
    free = prompt(:handle_pay_cost_objects, %{ctx | remaining_non_mana: []})
    assert {:ok, [^source]} = Stack.solve_pending_cost_prompt(state, free)

    assert {:ok, [^other]} =
             Stack.solve_pending_cost_prompt(state, free, prefer_non_self: source)

    same = prompt(:handle_pay_cost_objects, %{ctx | remaining_non_mana: [{:sacrifice, :self, 1}]})
    assert {:ok, [^other]} = Stack.solve_pending_cost_prompt(state, same)
  end

  test "random discard reserves a card even after interactive costs run out", %{
    state: state,
    source: source
  } do
    hand = state.zones[{:hand, :alice}]

    ctx = %{
      cost_kind: :discard,
      count: 2,
      candidates: hand,
      pay_ctx: %{source_oid: source, ability: %{cost: [{:discard_random, :any, 1}]}},
      remaining_costs: []
    }

    assert :error ==
             Stack.solve_pending_cost_prompt(
               state,
               prompt(:handle_mana_ability_pay_cost_objects, ctx)
             )
  end

  test "casting reserves the only eligible random discard while choosing a discard", %{
    state: state,
    source: source
  } do
    [first, second] = hand = state.zones[{:hand, :alice}]

    ctx = %{
      cost_kind: :discard,
      count: 1,
      candidates: hand,
      cast_ctx: %{spell_id: source, selected_cost_oids: MapSet.new()},
      remaining_non_mana: [{:discard_random, {:name, "Creature"}, 1}]
    }

    assert {:ok, [^second]} =
             Stack.solve_pending_cost_prompt(state, prompt(:handle_pay_cost_objects, ctx))

    assert :error ==
             Stack.solve_pending_cost_prompt(
               state,
               prompt(:handle_pay_cost_objects, %{ctx | candidates: [first]})
             )
  end

  test "crew and tap share the same pool of untapped creatures", %{state: state, source: source} do
    check = fn amount ->
      ability = %{cost: [{:tap_objects, :any, 1}, {:tap_creatures_total_power, amount}]}
      ctx = %{source_oid: source, ability: ability}

      Stack.check_pre_mana_battlefield_costs(
        state,
        :alice,
        prompt(:handle_activate_pay_mana, ctx, :pay_mana)
      )
    end

    assert :ok == check.(4)
    assert {:error, :unpayable_cost} == check.(5)
  end

  test "the automatic answer leaves a completable second prompt in both tap orders", %{
    state: state,
    source: source
  } do
    [^source, left, right] = state.zones.battlefield
    taps = {:tap_objects, :any, 2}
    crew = {:tap_creatures_total_power, 2}

    for costs <- [[taps, crew], [crew, taps]] do
      ctx = %{
        source_oid: source,
        source_entity_id: state.objects[source].entity_id,
        source_name: "Creature",
        stack_oid: 999,
        ability: %{cost: costs},
        selected_cost_events: [],
        selected_tap_oids: MapSet.new()
      }

      callback = {Stack, :handle_activate_pay_cost_objects}

      assert {:awaiting_input, :alice, first, pending, []} =
               Stack.ObjectCostPrompt.request(state, :alice, costs, ctx, :ordinary, callback, [])

      # Either prompt alone permits both helpers. The remaining cost then fails.
      assert {:error, :invalid_cost_objects} =
               Preme.Engine.handle_action(pending, :alice, {:respond, [left, right]})

      assert {:ok, chosen} = Stack.solve_pending_cost_prompt(pending, first)

      assert {:awaiting_input, :alice, second, next, []} =
               Preme.Engine.handle_action(pending, :alice, {:respond, chosen})

      assert {:ok, remaining} = Stack.solve_pending_cost_prompt(next, second)
      assert Enum.sort(chosen ++ remaining) == Enum.sort([source, left, right])
      assert Enum.sort(second.options.candidates) == Enum.sort(remaining)
    end
  end

  test "spell add_counters_other cost is reusable across multiple counter demands", %{
    state: state,
    source: source
  } do
    ctx = %{
      cost_kind: :add_counters_other,
      count: 1,
      candidates: [source],
      cast_ctx: %{spell_id: 999, selected_cost_oids: MapSet.new()},
      remaining_non_mana: [{:add_counters_other, :any, "-1/-1", 1}]
    }

    assert {:ok, [^source]} =
             Stack.solve_pending_cost_prompt(state, prompt(:handle_pay_cost_objects, ctx))
  end

  test "PaymentSpec populates life_cost from post-mana pay_life costs and handles mana-ability choose_x",
       %{state: state, source: source} do
    spell_pay_prompt =
      prompt(
        :handle_pay_mana,
        %{
          spell_id: source,
          cost: %{generic: 1},
          cast_ctx: %{non_mana_costs: [{:pay_life, 2}]}
        },
        :pay_mana
      )

    {:ok, spec} =
      Preme.Prompt.PaymentSpec.from_state(%{state | pending_prompt: spell_pay_prompt}, :alice, [])

    assert spec.life_cost == 2

    mana_x_prompt =
      prompt(
        :handle_mana_ability_choose_x,
        %{
          mana_ctx: %{
            source_oid: source,
            ability: %{cost: [{:mana, %{X: 1}}, :tap, {:pay_life, 3}]}
          }
        },
        :choose_x
      )

    snapshot = Preme.Layers.evaluate_snapshot(state)

    x_spec =
      Preme.Prompt.PaymentSpec.for_x(
        %{state | pending_prompt: mana_x_prompt},
        :alice,
        snapshot,
        []
      )

    assert x_spec.life_cost == 3
    assert MapSet.member?(x_spec.self_tap_excluded, source)
  end

  test "SpecialActions.handle_pay_cost_objects rejects improper lists without crashing", %{
    state: state,
    source: source
  } do
    p = %Prompt{
      id: 1,
      player_id: :alice,
      kind: :pay_cost_objects,
      message: "Choose",
      options: %{candidates: [source], count: 1},
      continuation:
        {Preme.SpecialActions, :handle_pay_cost_objects,
         %{
           action_ctx: %{selected_cost_events: [], selected_cost_oids: MapSet.new()},
           cost_kind: :sacrifice,
           filtered_cost?: false,
           count: 1,
           candidates: [source],
           remaining_non_mana: []
         }}
    }

    assert {:error, :invalid_cost_object} =
             Preme.Engine.handle_action(
               %{state | pending_prompt: p},
               :alice,
               {:respond, [source | :bad]}
             )
  end

  defp prompt(fun, ctx, kind \\ :pay_cost_objects) do
    struct(Prompt, player_id: :alice, kind: kind, options: %{}, continuation: {Stack, fun, ctx})
  end
end
