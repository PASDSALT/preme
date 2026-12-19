defmodule Preme.Effects.OptionalPaymentTest do
  use ExUnit.Case, async: true

  alias Preme.{CardStore, Events}
  alias Preme.Effects.{ExecutionContext, OptionalPayment, PlayerBinding}
  alias Preme.Oracle.Setup

  @bound {:player_list, [:bob]}
  @draw {:draw_cards, :controller, 1}

  test "controller fallback in a sequence is specific to may" do
    seq = {:seq, [@draw]}

    assert {:seq, [{:draw_cards, @bound, 1}]} =
             PlayerBinding.bind(seq, @bound, :each_player, :may)

    assert ^seq = PlayerBinding.bind(seq, @bound, :each_player, :branch)
    assert {:draw_cards, @bound, 1} = PlayerBinding.bind(@draw, @bound, :each_player, :branch)
  end

  test "an explicit payer preserves the controller of sibling instructions" do
    seq = {:seq, [@draw, {:change_life, :lose, :may_player, 2}]}

    for mode <- [:may, :branch] do
      assert {:seq, [@draw, {:change_life, :lose, @bound, 2}]} =
               PlayerBinding.bind(seq, @bound, :each_player, mode)
    end
  end

  test "one invalid deferred event drops the payer's entire payment" do
    player = %{"filler" => 0}

    {:ok, state, _} =
      Setup.build(%{"setup" => %{"alice" => player, "bob" => player}}, CardStore.new([]))

    alice = struct(Events.LifeChange, player_id: :alice)
    bob = struct(Events.LifeChange, player_id: :bob)
    invalid = struct(Events.MoveZone, object_id: -1)
    payments = [alice: alice, bob: bob, alice: invalid, alice: alice]

    assert {[bob], MapSet.new([:alice])} ==
             OptionalPayment.filter_deferred_payment_events(state, payments)
  end

  test "caller events affect reversibility while lexical bindings record only the new batch" do
    env = %{"$let_stack": [[], [:outer]]}
    draw = struct(Events.DrawCard)
    hidden = struct(Events.MoveZone, object_id: 1, new_object_id: 2, to: {:hand, :bob})
    public = struct(Events.MoveZone, object_id: 3, new_object_id: 4, to: :exile)
    {ctx, env} = ExecutionContext.after_batch(%{}, env, [draw], [hidden, public])
    assert ctx.effect_non_reversible?
    assert env[:"$let_stack"] == [[hidden, public], [:outer]]
    assert env[:"$moved_objects"] == %{3 => 4}
  end
end
