defmodule Preme.AnnouncementRefreshTest do
  use ExUnit.Case, async: true
  alias Preme.{CardDefinition, Engine, Projection, Zones}

  defp card(name, attrs) do
    struct!(
      CardDefinition,
      [oracle_id: name, name: name, layout: "normal", supported?: true] ++ attrs
    )
  end

  defp announcement(abilities, kind \\ :spell) do
    spell =
      card("Choice",
        types: if(kind == :spell, do: [:sorcery], else: [:artifact]),
        mana_cost: %{generic: 0},
        mana_value: 0,
        abilities: abilities
      )

    zone = if kind == :spell, do: :hand, else: :battlefield

    {:ok, s, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 17,
        players: %{
          alice: %{zone => [%{card_def: spell}]},
          bob: %{},
          carol: %{
            battlefield: [%{card_def: card("Target", types: [:creature], power: 2, toughness: 2)}]
          }
        }
      })

    action =
      case kind do
        :spell ->
          {:cast_spell, hd(Zones.ids(s, {:hand, :alice}))}

        :activated ->
          source = Enum.find(Zones.ids(s, :battlefield), &(s.objects[&1].controller_id == :alice))
          {:activate_ability, source, {:line, 1}}
      end

    {:awaiting_input, :alice, _, next, _} = Engine.handle_action(s, :alice, action)
    next
  end

  defp modal(count, kind) do
    target = %Preme.TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}}

    modes = [
      %Preme.ModeSpec{
        id: 1,
        label: "Destroy",
        targets: [target],
        effect: {:destroy, {:slot, :t1}}
      },
      %Preme.ModeSpec{id: 2, label: "Gain", effect: {:change_life, :gain, :controller, 1}}
    ]

    announcement(
      [
        %{
          kind: kind,
          cost: [],
          source_zones: [:battlefield],
          id: {:line, 1},
          line: 1,
          targets: [],
          modes: modes,
          mode_count: count,
          effect: nil
        }
      ],
      kind
    )
  end

  test "losing a required mode cancels once and preserves the departure" do
    pending = modal(2, :spell)
    assert %{kind: :choose_modes} = Projection.describe_prompt(pending, :alice)
    [stack_id] = Zones.ids(pending, :stack)
    entity = pending.objects[stack_id].entity_id
    assert {:ok, restored, events} = Engine.handle_action(pending, :carol, :concede)
    assert restored.players.carol.lost?
    assert Zones.ids(restored, :stack) == []
    assert [hand_id] = Zones.ids(restored, {:hand, :alice})
    assert restored.objects[hand_id].entity_id == entity
    refute restored.pending_prompt

    assert [%{player_id: :alice, entity_id: ^entity}] =
             Enum.filter(events, &is_struct(&1, Preme.Events.ActionCancelled))
  end

  for kind <- [:spell, :activated] do
    test "a departure refreshes #{kind} modes with the same question ID" do
      state = modal(1, unquote(kind))

      %{id: id, kind: :choose_modes, choice_spec: {:subset, %{candidates: before}}} =
        Projection.describe_prompt(state, :alice)

      assert Enum.map(before, & &1.value) == [1, 2]
      assert {:awaiting_input, :alice, _, live, _} = Engine.handle_action(state, :carol, :concede)

      assert %{id: ^id, choice_spec: {:subset, %{candidates: [%{value: 2}]}}} =
               Projection.describe_prompt(live, :alice)

      assert {:error, :invalid_modes} = Engine.handle_action(live, :alice, {:respond, id, 1})
      assert {:ok, _, _} = Engine.handle_action(live, :alice, {:respond, id, 2})
    end
  end

  test "plan positions and sparse cost indices survive departure before or after a plan locks" do
    alt = %{kind: :alternative_cost, id: {:line, 1}, line: 1, cost: [{:pay_life, 1}]}

    extra = %{
      kind: :additional_cost,
      id: {:line, 2},
      line: 2,
      choice: [
        %{id: :first, cost: [{:pay_life, 2}]},
        %{id: :impossible, cost: [{:sacrifice, {:type, :artifact}, 1}]},
        %{id: :last, cost: [{:pay_life, 3}]}
      ]
    }

    spell = %{
      kind: :spell,
      id: {:line, 3},
      line: 3,
      targets: [],
      effect: {:change_life, :gain, :controller, 1}
    }

    state = announcement([alt, extra, spell])

    %{id: id, kind: :choose_cast_plan, choice_spec: {:one_of, plans}} =
      Projection.describe_prompt(state, :alice)

    assert Enum.map(plans, & &1.value) == [0, 1]

    for stage <- [:plan, :cost], plan <- plans do
      before = refresh_at(state, id, stage == :plan)

      assert {:awaiting_input, :alice, _, cost, _} =
               Engine.handle_action(before, :alice, {:respond, id, plan.value})

      %{id: cost_id, kind: :choose_additional_cost} = Projection.describe_prompt(cost, :alice)
      live = refresh_at(cost, cost_id, stage == :cost)
      %{choice_spec: {:one_of, options}} = Projection.describe_prompt(live, :alice)
      assert Enum.map(options, & &1.value) == [0, 2]

      assert {:error, :invalid_additional_cost_choice} =
               Engine.handle_action(live, :alice, {:respond, cost_id, 1})

      for option <- options do
        assert {:ok, paid, _} =
                 Engine.handle_action(live, :alice, {:respond, cost_id, option.value})

        assert paid.players.alice.life == 20 - plan.value - if(option.value == 0, do: 2, else: 3)
      end
    end
  end

  defp refresh_at(state, _, false), do: state

  defp refresh_at(state, id, true) do
    assert {:awaiting_input, :alice, %{id: ^id}, live, _} =
             Engine.handle_action(state, :carol, :concede)

    assert Projection.describe_prompt(state, :alice) == Projection.describe_prompt(live, :alice)
    live
  end

  test "a conditional alternative disappears when the only qualifying player leaves" do
    alt = %{
      kind: :alternative_cost,
      id: {:line, 1},
      line: 1,
      cost: [{:pay_life, 1}],
      condition:
        {:any_player_satisfies, :any_player, {:controls_count_cmp, {:type, :creature}, :gte, 1}}
    }

    spell = %{
      kind: :spell,
      id: {:line, 2},
      line: 2,
      targets: [],
      effect: {:change_life, :gain, :controller, 1}
    }

    other = %{alt | id: {:line, 3}, line: 3, cost: [{:pay_life, 4}]} |> Map.delete(:condition)
    state = announcement([alt, other, spell])
    %{id: id, choice_spec: {:one_of, plans}} = Projection.describe_prompt(state, :alice)
    assert Enum.map(plans, & &1.value) == [0, 1, 2]
    assert {:awaiting_input, :alice, _, live, _} = Engine.handle_action(state, :carol, :concede)

    # The second alternative cannot inherit a cheaper plan's stale answer.
    for stale <- [1, {:alternative, 1}] do
      assert {:error, :invalid_cast_plan} =
               Engine.handle_action(live, :alice, {:respond, id, stale})
    end

    assert %{id: ^id, choice_spec: {:one_of, [%{value: 0}, %{value: 2}]}} =
             Projection.describe_prompt(live, :alice)

    for valid <- [2, {:alternative, 2}, :alternative] do
      assert {:ok, paid, _} = Engine.handle_action(live, :alice, {:respond, id, valid})
      assert paid.players.alice.life == 16
    end

    state = announcement([alt, spell])

    assert %{id: id, kind: :choose_cast_plan, choice_spec: {:one_of, [%{value: 0}, %{value: 1}]}} =
             Projection.describe_prompt(state, :alice)

    assert {:awaiting_input, :alice, _, live, _} = Engine.handle_action(state, :carol, :concede)

    assert %{id: ^id, choice_spec: {:one_of, [%{value: 0}]}} =
             Projection.describe_prompt(live, :alice)

    for stale <- [1, :alternative, {:alternative, 1}] do
      assert {:error, :invalid_cast_plan} =
               Engine.handle_action(live, :alice, {:respond, id, stale})
    end

    assert {:ok, paid, _} = Engine.handle_action(live, :alice, {:respond, id, 0})
    assert paid.players.alice.life == 20
  end
end
