defmodule Preme.Effects.EffectShapeTest do
  use ExUnit.Case, async: true

  alias Preme.IR.EffectShape

  test "unclassified shapes fail describe/1, classified?/1, and describe!/1" do
    for unknown <- [
          :future_leaf,
          {:future_op, :controller},
          {:destroy, :self, %{}, :extra},
          {:choose_keep_per_type_and_sacrifice, :controller, [:creature], :extra},
          {:may_pay_cost, :controller, [], :not_a_branch},
          {:register_effect, :unknown_kind, %{}},
          {:seq, :not_a_list},
          123,
          nil
        ] do
      assert :unknown == EffectShape.describe(unknown), inspect(unknown)
      refute EffectShape.classified?(unknown), inspect(unknown)

      assert_raise ArgumentError, ~r/unclassified effect shape/, fn ->
        EffectShape.describe!(unknown)
      end
    end
  end

  test "immediate children preserve order, handle absent optional keys, and rewrite without losing data" do
    a = {:draw_cards, :controller, 1}
    b = {:mill, :each_opponent, 2}

    # Sequential combinators
    assert {:sequential, [^a, ^b]} = EffectShape.child_flow({:seq, [a, b]})
    assert EffectShape.immediate_children({:seq, [a, b]}) == [a, b]
    assert {:sequential, [^a, ^b]} = EffectShape.child_flow({:let, :ev, a, b})
    assert {:sequential, [^b]} = EffectShape.child_flow({:let_objects, :objs, :self, b})
    assert {:sequential, [^b]} = EffectShape.child_flow({:let_int, :n, 3, b})

    # Branching combinators preserve nil branches in child_flow and order in immediate_children
    assert {:branch, [^a, ^b]} = EffectShape.child_flow({:if, :was_cast, a, b})
    assert EffectShape.immediate_children({:if, :was_cast, a, b}) == [a, b]
    assert {:branch, [^a, nil]} = EffectShape.child_flow({:if, :was_cast, a, nil})
    assert EffectShape.immediate_children({:if, :was_cast, a, nil}) == [a]

    # Absent optional branch keys on :may_pay_cost preserve map keys on rewrite
    paid_only =
      {:may_pay_cost, :controller, [{:mana, %{R: 1}}], %{if_paid: a, bind_players?: true}}

    assert {:branch, [^a, nil]} = EffectShape.child_flow(paid_only)
    assert EffectShape.immediate_children(paid_only) == [a]

    rewritten_paid_only =
      EffectShape.map_immediate_children(paid_only, fn {:draw_cards, p, n} ->
        {:draw_cards, p, n + 1}
      end)

    assert rewritten_paid_only ==
             {:may_pay_cost, :controller, [{:mana, %{R: 1}}],
              %{if_paid: {:draw_cards, :controller, 2}, bind_players?: true}}

    not_paid_only = {:may_pay_cost, :controller, [{:pay_life, 2}], %{if_not_paid: b}}
    assert {:branch, [nil, ^b]} = EffectShape.child_flow(not_paid_only)
    assert EffectShape.immediate_children(not_paid_only) == [b]

    both_branches =
      {:may_pay_cost, :each_opponent, [{:mana, %{U: 1}}], %{if_paid: a, if_not_paid: b}}

    assert {:branch, [^a, ^b]} = EffectShape.child_flow(both_branches)
    assert EffectShape.immediate_children(both_branches) == [a, b]

    # Action wrappers count as actions themselves; pure combinators do not
    assert {:ok, %{kind: :action_wrapper, counts_as_action?: true}} =
             EffectShape.describe(both_branches)

    assert {:ok, %{kind: :action_wrapper, counts_as_action?: true}} =
             EffectShape.describe({:remove_counter_if_you_do, :self, "+1/+1", 1, a})

    for pure <- [
          {:seq, [a]},
          {:if, true, a, b},
          {:may, :controller, a},
          {:let, :x, a, b},
          {:let_objects, :o, :self, a},
          {:let_int, :n, 1, a}
        ] do
      assert {:ok, %{kind: :combinator, counts_as_action?: false}} = EffectShape.describe(pure)
    end
  end

  test "leading_child unwraps sequential combinators and preserves siblings on replace" do
    a = {:draw_cards, :controller, 1}
    b = {:mill, :controller, 2}
    c = {:scry, :controller, 1}

    for {op, expected_child, expected_replaced} <- [
          {{:seq, [a, b]}, a, {:seq, [c, b]}},
          {{:let, :ev, a, b}, a, {:let, :ev, c, b}},
          {{:let_objects, :o, :self, a}, a, {:let_objects, :o, :self, c}},
          {{:let_int, :n, 2, a}, a, {:let_int, :n, 2, c}}
        ] do
      assert {:ok, ^expected_child, replace} = EffectShape.leading_child(op)
      assert replace.(c) == expected_replaced
    end

    for non_leading <- [
          {:seq, []},
          {:if, true, a, b},
          {:may, :controller, a},
          {:may_pay_cost, :controller, [], %{if_paid: a}},
          {:remove_counter_if_you_do, :self, "+1/+1", 1, a},
          a,
          :end_turn
        ] do
      assert :none == EffectShape.leading_child(non_leading), inspect(non_leading)
    end
  end

  test "separate abilities and non-effect data are distinguished from immediate children" do
    inner = {:add_mana, :G, 1}
    ab = %{id: {:line, 1}, kind: :triggered, effect: inner}

    boundaries = [
      {{:create_delayed_trigger, %{event: {:step_begins, :end_step}, body: %{effect: inner}}},
       [{:delayed_trigger, inner}]},
      {{:may_pay_cost, :controller, [{:mana, %{B: 1}}], {:reflexive_trigger, %{effect: inner}}},
       [{:reflexive_trigger, inner}]},
      {{:queue_reflexive_trigger, %{effect: inner}}, [{:reflexive_trigger, inner}]},
      {{:add_mana_tracked, %{G: 1}, 1, %{filter: :creature, body: %{effect: inner}}},
       [{:tracked_mana_trigger, inner}]},
      {{:create_emblem, :controller, ab}, [{:emblem_ability, ab}]},
      {{:create_emblem, :controller, %{abilities: [ab]}}, [{:emblem_ability, ab}]},
      {{:register_effect, :continuous,
        %{
          duration: :until_end_of_turn,
          target: :self,
          modifications: [{:layer6, {:grant_ability, ab}}]
        }}, [{:granted_ability, ab}]},
      {{:create_token, :controller, {:custom, %{abilities: [ab]}, []}, 1},
       [{:token_ability, ab}]},
      {{:create_token, :controller, {:copy_of, :self, %{add_abilities: [ab]}}, 1,
        %{tapped?: true}}, [{:token_ability, ab}]}
    ]

    for {op, expected_separate} <- boundaries do
      assert {:ok, %{kind: :ability_boundary, counts_as_action?: true}} = EffectShape.describe(op)
      assert EffectShape.immediate_children(op) == []
      assert EffectShape.separate_abilities(op) == expected_separate
    end

    # Non-effect data: unless_player_acts alternatives, move_zone entry effects, add_mana opts
    unless_op =
      {:unless_player_acts, :each_opponent, %{option: :lose_life, kind: :lose_life, amount: 3},
       [%{option: :sac, kind: :sacrifice, filter: :creature, count: 1}]}

    assert {:ok, %{kind: :leaf, non_effect_data: :payment_alternatives}} =
             EffectShape.describe(unless_op)

    assert EffectShape.immediate_children(unless_op) == []
    assert EffectShape.separate_abilities(unless_op) == []

    move_op =
      {:move_zone, :self, :battlefield,
       %{tapped?: true, effects: [{:layer6, {:grant_keyword, :haste}}]}}

    assert {:ok, %{kind: :leaf, non_effect_data: :move_zone_opts}} = EffectShape.describe(move_op)
    assert EffectShape.immediate_children(move_op) == []
    assert EffectShape.separate_abilities(move_op) == []

    mana_opts_op =
      {:add_mana, :G, 1,
       %{on_spend_effect: %{filter: :creature, duration: :until_end_of_turn, modifications: []}}}

    assert {:ok, %{kind: :leaf, non_effect_data: :add_mana_opts}} =
             EffectShape.describe(mana_opts_op)

    assert EffectShape.immediate_children(mana_opts_op) == []
    assert EffectShape.separate_abilities(mana_opts_op) == []
  end

  test "player arguments are read and rewritten across single, nested, multi-arity, and two-player shapes" do
    tag_player = fn p -> {:rewritten, p} end

    cases = [
      {{:draw_cards, :controller, 2}, [:controller], {:draw_cards, {:rewritten, :controller}, 2},
       :standard},
      {{:discard_cards_random, :each_opponent, 1}, [:each_opponent],
       {:discard_cards_random, {:rewritten, :each_opponent}, 1}, :standard},
      {{:choose_keep_per_type_and_sacrifice, :each_player}, [:each_player],
       {:choose_keep_per_type_and_sacrifice, {:rewritten, :each_player}}, :standard},
      {{:choose_keep_per_type_and_sacrifice, :each_player, [:artifact, :creature]},
       [:each_player],
       {:choose_keep_per_type_and_sacrifice, {:rewritten, :each_player}, [:artifact, :creature]},
       :standard},
      {{:change_life, :lose, :each_opponent, 3}, [:each_opponent],
       {:change_life, :lose, {:rewritten, :each_opponent}, 3}, :standard},
      {{:deal_damage_from, :self, :controller, 2}, [:controller],
       {:deal_damage_from, :self, {:rewritten, :controller}, 2}, :standard},
      {{:modify_player_counters, :add, :controller, "poison", 1}, [:controller],
       {:modify_player_counters, :add, {:rewritten, :controller}, "poison", 1}, :standard},
      {{:deal_damage_batch, [{:controller, 1}, {:each_opponent, 2}]},
       [:controller, :each_opponent],
       {:deal_damage_batch, [{{:rewritten, :controller}, 1}, {{:rewritten, :each_opponent}, 2}]},
       :standard},
      {{:skip_next_untap_mass_player, {:land, :each_opponent}}, [:each_opponent],
       {:skip_next_untap_mass_player, {:land, {:rewritten, :each_opponent}}}, :standard},
      {{:reveal_hand_and_choose_discard, :controller, :each_opponent, :card},
       [:controller, :each_opponent],
       {:reveal_hand_and_choose_discard, {:rewritten, :controller}, {:rewritten, :each_opponent},
        :card}, :explicit_only},
      {{:reveal_hand_and_choose_exile, :each_opponent, :controller, :nonland},
       [:each_opponent, :controller],
       {:reveal_hand_and_choose_exile, {:rewritten, :each_opponent}, {:rewritten, :controller},
        :nonland}, :explicit_only},
      {{:look_top_and_pile_split, :controller, :each_opponent, 5, %{chosen_dest: :hand}},
       [:controller],
       {:look_top_and_pile_split, {:rewritten, :controller}, :each_opponent, 5,
        %{chosen_dest: :hand}}, :standard},
      {{:sacrifice, :self}, [], {:sacrifice, :self}, :implicit_sacrifice},
      {:end_turn, [], :end_turn, :none},
      {{:proliferate}, [], {:proliferate}, :none}
    ]

    for {op, expected_players, expected_mapped, expected_policy} <- cases do
      assert {:ok, %{player_policy: ^expected_policy}} = EffectShape.describe(op), inspect(op)
      assert EffectShape.players(op) == expected_players, inspect(op)
      assert EffectShape.map_players(op, tag_player) == expected_mapped, inspect(op)
    end
  end
end
