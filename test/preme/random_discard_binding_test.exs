defmodule Preme.RandomDiscardBindingTest do
  use ExUnit.Case, async: true

  test "each child independently contributes its source zone and runtime notes" do
    noop = {:draw_cards, :controller, 1}

    wrappers = [
      &{:seq, [&1, noop]},
      &{:seq, [noop, &1]},
      &{:if, true, &1, noop},
      &{:if, true, noop, &1},
      &{:let, :v, &1, noop},
      &{:let, :v, noop, &1},
      &{:let_int, :v, 1, &1},
      &{:let_objects, :v, :self, &1},
      &{:may, :controller, &1},
      &{:remove_counter_if_you_do, :self, "charge", 1, &1},
      &{:may_pay_cost, :controller, [], %{if_paid: &1, if_not_paid: noop}},
      &{:may_pay_cost, :controller, [], %{if_paid: noop, if_not_paid: &1}},
      &{:may_pay_cost, :controller, [], {:reflexive_trigger, %{effect: &1}}},
      &{:create_delayed_trigger, %{body: %{effect: &1}}}
    ]

    for wrap <- wrappers, zone <- [:hand, :graveyard] do
      op = wrap.({:move_zone, :self, :battlefield, %{from: zone}})

      assert Preme.Characteristics.source_zones(%{kind: :activated, cost: [], effect: op}) == [
               zone
             ],
             inspect(op)
    end

    notes = fn eff ->
      Preme.Templates.RuntimeSemantics.analyze_ability(%{kind: :spell, effect: eff}).op_notes
    end

    marker = {:search_library, :controller, :any, %{destination: :hand, max: 1}}
    expected = notes.(marker)
    refute expected == []

    for wrap <-
          wrappers ++
            [
              &{:queue_reflexive_trigger, %{effect: &1}},
              &{:add_mana_tracked, %{G: 1}, 1, %{body: %{effect: &1}}},
              &{:create_emblem, :controller, %{abilities: [%{effect: &1}]}},
              &{:create_token, :controller, {:custom, %{abilities: [%{effect: &1}]}, []}, 1}
            ] do
      op = wrap.(marker)
      assert expected -- notes.(op) == [], inspect(op)
    end
  end

  test "payer detection considers either child and optional guards follow the first action" do
    noop = {:draw_cards, :controller, 1}
    marker = {:mill, :may_player, 1}

    for op <- [
          {:seq, [marker, noop]},
          {:let, :v, marker, noop},
          {:let_int, :v, 1, marker},
          {:let_objects, :v, :self, marker}
        ] do
      assert {:guarded, _} = Preme.Effects.OptionalAction.effective_may_guard(op)
      assert Preme.Effects.PlayerBinding.explicit_payer?(op, :each_player)
    end

    for op <- [
          {:seq, [noop, marker]},
          {:let, :v, noop, marker},
          {:if, true, marker, noop},
          {:if, true, noop, marker}
        ] do
      assert Preme.Effects.PlayerBinding.explicit_payer?(op, :each_player)
    end
  end

  test "each child is traversed and each consenting player's branch is bound" do
    a = {:discard_cards_random, :controller, 1}
    b = {:discard_cards_random, :controller, 2}

    for wrapper <- [
          fn x, y -> {:seq, [x, y]} end,
          fn x, y -> {:let, :answer, x, y} end,
          fn x, y -> {:if, true, x, y} end,
          fn x, y -> {:let_objects, :cards, :self, {:seq, [x, y]}} end,
          fn x, y -> {:let_int, :n, 1, {:seq, [x, y]}} end
        ] do
      op = wrapper.(a, b)
      assert Preme.IR.Op.reachable_ops(op) == [a, b]
      bound = Preme.Effects.PlayerBinding.bind(op, {:player, :bob}, :each_opponent, :may)
      assert bound == wrapper.(put_elem(a, 1, {:player, :bob}), put_elem(b, 1, {:player, :bob}))
    end

    for op <- [
          {:may, :controller, a},
          {:may_pay_cost, :controller, [], %{if_paid: a, if_not_paid: b}},
          {:remove_counter_if_you_do, :self, "+1/+1", 1, a}
        ] do
      assert a in Preme.IR.Op.reachable_ops(op)
      if elem(op, 0) == :may_pay_cost, do: assert(b in Preme.IR.Op.reachable_ops(op))
    end
  end

  test "the consenting opponent discards at random" do
    for source <- [:controller, :may_player, :each_opponent] do
      op = {:discard_cards_random, source, 1}

      assert {:discard_cards_random, {:player, :bob}, 1} =
               Preme.Effects.PlayerBinding.bind(op, {:player, :bob}, :each_opponent, :may)
    end
  end

  test "a consenting opponent cannot discard randomly from an empty hand" do
    {:ok, state, _} =
      Preme.Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 9,
        players: %{alice: %{}, bob: %{}}
      })

    refute Preme.Effects.OptionalAction.may_option_legal?(
             state,
             :bob,
             {:discard_cards_random, :controller, 1},
             {true, :each_opponent},
             %{controller_id: :alice},
             %{}
           )
  end
end
