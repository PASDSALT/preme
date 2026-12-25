defmodule Preme.PromptContractTest do
  use ExUnit.Case, async: true

  alias Preme.CardStore
  alias Preme.Effects.VM
  alias Preme.Layers
  alias Preme.Oracle.Setup
  alias Preme.Prompt
  alias Preme.Prompt.ActionFacts
  alias Preme.Prompt.PaymentSpec
  alias Preme.Stack

  defp prompt(kind, continuation, options \\ %{}) do
    %Prompt{
      id: 1,
      player_id: :alice,
      kind: kind,
      message: "",
      options: options,
      continuation: continuation
    }
  end

  test "spell X carries combined additional mana and reads targets from the cast" do
    cast = %{
      spell_id: 42,
      base_cost: %{X: 1},
      self_reductions: [],
      non_mana_costs: [],
      kicked?: true,
      kicker_cost: %{G: 1},
      buyback_paid?: true,
      buyback_mana: %{R: 1},
      chosen_additional_costs: [{:mana, %{R: 1}}],
      target_specs: [:spell_target]
    }

    p = prompt(:choose_x, {Stack, :handle_cast_choose_x, %{cast_ctx: cast, max: 5}}, %{max: 2})
    assert ActionFacts.spell_x?(p)
    assert ActionFacts.spell_base_cost(p) == {:ok, %{X: 1}}
    assert ActionFacts.x_targets(p) == [:spell_target]
    assert {:spell, %{additional_mana: %{G: 1, R: 2}, spell_id: 42}, 5} = ActionFacts.x_payment(p)
  end

  test "activation X reads the prompt limit, top-level targets and ability mana fallback" do
    act = %{source_oid: 7, ability: %{cost: [:tap, {:mana, :card_mana_cost}]}}
    ctx = %{act_ctx: act, target_specs: [:ability_target], max: 5}
    p = prompt(:choose_x, {Stack, :handle_activate_choose_x, ctx}, %{max: 2})
    refute ActionFacts.spell_x?(p)
    assert ActionFacts.x_targets(p) == [:ability_target]
    assert ActionFacts.x_payment(p) == {:ability, 7, :card_mana_cost, 2}
  end

  test "a different continuation does not inherit spell or activation policy" do
    p = prompt(:choose_x, {VM, :other, %{locked_abilities: MapSet.new([1])}})
    # A resolving ability stays locked whatever the open question is (CR 605.3c).
    assert ActionFacts.locked_abilities(p) == MapSet.new([1])
    assert ActionFacts.x_payment(p) == :unknown
    assert ActionFacts.x_targets(p) == []
    assert ActionFacts.target_reductions(p) == []
    assert ActionFacts.spell_base_cost(p) == :none
  end

  test "optional payment checks player and X before planning and preserves supplied snapshot" do
    empty = %{"filler" => 0}

    {:ok, state, _} =
      Setup.build(%{"setup" => %{"alice" => empty, "bob" => empty}}, CardStore.new([]))

    assert PaymentSpec.from_state(state, :alice, []) == {:error, :no_pending_payment}
    meta = %{mana_cost: %{X: 2}, life_cost: 1}
    p = prompt(:pay_optional_cost, {VM, :handle_may_pay_branch, meta}, %{has_x?: true})
    pending = %{state | pending_prompt: p}
    snapshot = Layers.evaluate_snapshot(pending)
    assert PaymentSpec.from_state(pending, :bob, []) == {:error, :wrong_prompt_player}
    assert PaymentSpec.from_state(pending, :alice, []) == {:error, :cannot_pay}

    assert {:ok,
            %{
              cost: %{generic: 6},
              life_cost: 1,
              pay_kind: {:pay_optional_x, 3},
              snapshot: ^snapshot
            }} =
             PaymentSpec.from_state(pending, :alice, x_value: 3, snapshot: snapshot)

    assert PaymentSpec.from_state(pending, :alice,
             x_value: 3,
             prompt_id: p.id + 1,
             require_optional_x?: true
           ) == {:error, :prompt_id_mismatch}

    assert PaymentSpec.from_state(pending, :alice,
             x_value: -1,
             require_optional_x?: true
           ) == {:error, :invalid_x_value}

    fixed_opt =
      prompt(:pay_optional_cost, {VM, :handle_may_pay_branch, %{mana_cost: %{generic: 2}}}, %{
        has_x?: false
      })

    assert PaymentSpec.from_state(%{state | pending_prompt: fixed_opt}, :alice,
             x_value: 2,
             require_optional_x?: true
           ) == {:error, :not_optional_x_payment}
  end

  test "selection bounds include both endpoints and reject malformed, repeated or unknown IDs" do
    assert Prompt.valid_selection?([], [], 0, 0)
    assert Prompt.valid_selection?([3], [1, 2, 3], 1, 2)
    assert Prompt.valid_selection?([3, 1], [1, 2, 3], 1, 2)

    for invalid <- [[], [1, 2, 3], [1, 1], [4], [1 | 2]] do
      refute Prompt.valid_selection?(invalid, [1, 2, 3], 1, 2)
    end
  end

  test "nested announcement operations agree on the restored context and outer prompt" do
    outer = prompt(:pay_mana, {Stack, :handle_pay_mana, %{}})

    before = %Preme.GameState{
      seed: 1,
      rng: nil,
      turn_order: [:alice],
      players: %{},
      zones: %{},
      active_player_id: :alice,
      frozen_library_tops: %{alice: 9}
    }

    locks = MapSet.new([{7, 1}])
    inner = %{pre_action_state: before, mode: {:prompt, outer}, locked_abilities: locks}

    for {key, fun} <- [
          cast_ctx: :handle_pay_mana,
          act_ctx: :handle_activate_choose_x,
          pay_ctx: :handle_mana_ability_pay_cost_objects,
          mana_ctx: :handle_mana_ability_choose_x
        ] do
      ctx = %{key => inner} |> :erlang.term_to_binary() |> :erlang.binary_to_term([:safe])
      p = prompt(:choose_x, {Stack, fun, ctx})
      assert Prompt.cancellable?(p)
      refute Stack.cancellable_continuation?(:unknown, ctx)
      assert ActionFacts.locked_abilities(p) == locks
      assert Prompt.StackContext.action(ctx) == inner
      assert Prompt.StackContext.frozen_tops(ctx) == %{alice: 9}
      assert Prompt.StackContext.interrupted(ctx) == {:outer_prompt, outer}
    end
  end
end
