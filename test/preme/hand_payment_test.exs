defmodule Preme.HandPaymentTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, Engine, Events, IR.Validator, Stack}

  defp cards(costs, kind) do
    ability = %{kind: kind, id: {:line, 1}, line: 1, cost: costs}
    assert :ok = Validator.validate_ability(ability)

    card = %CardDefinition{
      oracle_id: "spell",
      name: "Spell",
      layout: "normal",
      mana_cost: %{generic: 0},
      mana_value: 0,
      types: [:creature],
      power: 2,
      toughness: 2,
      abilities: [ability],
      supported?: true
    }

    other = %{card | name: "Other", oracle_id: "other", abilities: []}

    {card, other}
  end

  defp cast(costs) do
    {card, other} = cards(costs, :additional_cost)

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:a, :b],
        active_player_id: :a,
        step: :precombat_main,
        players: %{a: %{hand: [%{card_def: card}, %{card_def: other}]}, b: %{}}
      })

    [spell, only] = state.zones[{:hand, :a}]
    {only, Engine.handle_action(state, :a, {:cast_spell, spell})}
  end

  test "turning face up shares reveals, reserves discards and checks conflicting departures" do
    discard = {:discard, :card, 1}
    reveal = {:reveal_from_hand, :card, 1}

    for costs <- [[discard, reveal], [reveal, discard]] do
      {card, other} = cards(costs, :morph)

      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b],
          active_player_id: :a,
          step: :precombat_main,
          players: %{a: %{battlefield: [%{card_def: card}], hand: [%{card_def: other}]}, b: %{}}
        })

      [oid] = state.zones.battlefield
      [only] = state.zones[{:hand, :a}]

      state =
        update_in(state.objects[oid], fn obj ->
          %{obj | face_down?: true, meta: %{obj.meta | face_down_kind: :morph}}
        end)

      ctx = %{object_id: oid, selected_cost_oids: MapSet.new(), selected_cost_events: []}

      for impossible <- [[discard, discard], [{:sacrifice, :any, 1}, {:return_to_hand, :any, 1}]] do
        assert {:error, :unpayable_cost} =
                 Preme.SpecialActions.check_non_mana_costs(state, :a, ctx, impossible, nil)
      end

      assert {:awaiting_input, :a, _, first, _} =
               Engine.handle_action(
                 state,
                 :a,
                 {:special_action, oid, :turn_face_up, %{using: :morph}}
               )

      assert {:awaiting_input, :a, _, second, _} =
               Engine.handle_action(first, :a, {:respond, [only]})

      assert {:ok, done, events} = Engine.handle_action(second, :a, {:respond, [only]})
      refute done.objects[oid].face_down?

      assert [%Events.CardsShown{}, %Events.DiscardCard{}] =
               Enum.filter(
                 events,
                 &(is_struct(&1, Events.CardsShown) or is_struct(&1, Events.DiscardCard))
               )
    end
  end

  defp choose({:awaiting_input, :a, prompt, state, _}, id) do
    assert prompt.kind == :pay_cost_objects
    assert prompt.options.candidates == [id]
    assert {:ok, [^id]} = Stack.solve_pending_cost_prompt(state, prompt)
    Engine.handle_action(state, :a, {:respond, [id]})
  end

  test "a single card pays both reveal and discard in either declaration order" do
    reveal = {:reveal_from_hand, :card, 1}

    for kind <- [:discard, :discard_random],
        discard = {kind, :card, 1},
        costs <- [[reveal, discard], [discard, reveal]] do
      {only, first} = cast(costs)
      next = choose(first, only)
      assert {:ok, final, events} = if(kind == :discard, do: choose(next, only), else: next)
      assert final.zones[{:hand, :a}] == []
      assert [_] = final.zones[{:graveyard, :a}]
      assert [_] = final.zones.stack

      assert [%Events.CardsShown{}, %Events.DiscardCard{object_id: ^only}] =
               Enum.filter(
                 events,
                 &(is_struct(&1, Events.CardsShown) or is_struct(&1, Events.DiscardCard))
               )
    end
  end

  test "two reveals may name the same card and keep it in hand" do
    reveal = {:reveal_from_hand, :card, 1}
    {only, first} = cast([reveal, reveal])
    assert {:ok, final, events} = first |> choose(only) |> choose(only)
    assert final.zones[{:hand, :a}] == [only]
    assert Enum.count(events, &is_struct(&1, Events.CardsShown)) == 2
  end

  test "both activation routes allow the same card to be revealed and discarded" do
    reveal = {:reveal_from_hand, :card, 1}

    for route <- [:activate_ability, :activate_mana_ability],
        kind <- [:discard, :discard_random],
        discard = {kind, :card, 1},
        costs <- [[reveal, discard], [discard, reveal]] do
      effect =
        if route == :activate_ability,
          do: {:change_life, :gain, :controller, 1},
          else: {:add_mana, :G, 1}

      ability = %{kind: :activated, id: {:line, 1}, line: 1, cost: costs, effect: effect}
      assert :ok = Validator.validate_ability(ability)
      {source, other} = cards([reveal], :additional_cost)

      player = %{
        battlefield: [%{card_def: %{source | abilities: [ability]}}],
        hand: [%{card_def: other}]
      }

      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b],
          active_player_id: :a,
          step: :precombat_main,
          players: %{a: player, b: %{}}
        })

      [id] = state.zones.battlefield
      [only] = state.zones[{:hand, :a}]
      next = Engine.handle_action(state, :a, {route, id, ability.id}) |> choose(only)
      assert {:ok, paid, events} = if(kind == :discard, do: choose(next, only), else: next)
      assert paid.zones[{:hand, :a}] == []

      assert [%Events.CardsShown{}, %Events.DiscardCard{object_id: ^only}] =
               Enum.filter(
                 events,
                 &(is_struct(&1, Events.CardsShown) or is_struct(&1, Events.DiscardCard))
               )
    end
  end
end
