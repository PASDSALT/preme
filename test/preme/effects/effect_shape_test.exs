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

  test "every wrapper derives child traversal and exact rebuilt rewrite from one child-location spec" do
    m1 = {:draw_cards, :controller, 1}
    m2 = {:mill, :each_opponent, 2}
    m3 = {:scry, :controller, 3}

    # Strict marker rewrite: changes every child distinctly and crashes if called on nil or non-child.
    mark = fn {tag, p, n} when is_integer(n) -> {tag, p, n + 100} end
    r1 = mark.(m1)
    r2 = mark.(m2)
    r3 = mark.(m3)

    cases = [
      # Sequential combinators
      {{:seq, [m1, m2, m3]}, {:sequential, [m1, m2, m3]}, [m1, m2, m3], {:seq, [r1, r2, r3]}},
      {{:seq, []}, {:sequential, []}, [], {:seq, []}},
      {{:let, :ev, m1, m2}, {:sequential, [m1, m2]}, [m1, m2], {:let, :ev, r1, r2}},
      {{:let_objects, :objs, :self, m1}, {:sequential, [m1]}, [m1],
       {:let_objects, :objs, :self, r1}},
      {{:let_int, :n, 4, m2}, {:sequential, [m2]}, [m2], {:let_int, :n, 4, r2}},

      # Branching combinators: both branches and explicit nil in either slot
      {{:if, :was_cast, m1, m2}, {:branch, [m1, m2]}, [m1, m2], {:if, :was_cast, r1, r2}},
      {{:if, :was_cast, m1, nil}, {:branch, [m1, nil]}, [m1], {:if, :was_cast, r1, nil}},
      {{:if, :was_cast, nil, m2}, {:branch, [nil, m2]}, [m2], {:if, :was_cast, nil, r2}},

      # Optional wrappers
      {{:may, :controller, m1}, {:optional, m1}, [m1], {:may, :controller, r1}},
      {{:remove_counter_if_you_do, :self, "+1/+1", 1, m2}, {:optional, m2}, [m2],
       {:remove_counter_if_you_do, :self, "+1/+1", 1, r2}},

      # :may_pay_cost with both branches and unrelated field
      {{:may_pay_cost, :each_opponent, [{:mana, %{U: 1}}],
        %{if_paid: m1, if_not_paid: m2, bind_players?: false}}, {:branch, [m1, m2]}, [m1, m2],
       {:may_pay_cost, :each_opponent, [{:mana, %{U: 1}}],
        %{if_paid: r1, if_not_paid: r2, bind_players?: false}}},

      # :may_pay_cost with :if_paid alone (absent :if_not_paid) and unrelated field
      {{:may_pay_cost, :controller, [{:mana, %{R: 1}}], %{if_paid: m1, bind_players?: true}},
       {:branch, [m1, nil]}, [m1],
       {:may_pay_cost, :controller, [{:mana, %{R: 1}}], %{if_paid: r1, bind_players?: true}}},

      # :may_pay_cost with :if_not_paid alone (absent :if_paid) and unrelated field
      {{:may_pay_cost, :controller, [{:pay_life, 2}], %{if_not_paid: m2, extra_opt: :keep}},
       {:branch, [nil, m2]}, [m2],
       {:may_pay_cost, :controller, [{:pay_life, 2}], %{if_not_paid: r2, extra_opt: :keep}}},

      # :may_pay_cost with explicit nil in :if_not_paid + :bind_x?
      {{:may_pay_cost, :controller, [{:mana, %{X: 1}}],
        %{if_paid: m1, if_not_paid: nil, bind_x?: true}}, {:branch, [m1, nil]}, [m1],
       {:may_pay_cost, :controller, [{:mana, %{X: 1}}],
        %{if_paid: r1, if_not_paid: nil, bind_x?: true}}},

      # :may_pay_cost with explicit nil in :if_paid + :bind_players?
      {{:may_pay_cost, :each_opponent, [{:pay_life, 3}],
        %{if_paid: nil, if_not_paid: m2, bind_players?: true}}, {:branch, [nil, m2]}, [m2],
       {:may_pay_cost, :each_opponent, [{:pay_life, 3}],
        %{if_paid: nil, if_not_paid: r2, bind_players?: true}}},

      # :may_pay_cost with separate reflexive trigger (ability boundary, never rewritten as immediate child)
      {{:may_pay_cost, :controller, [{:mana, %{B: 1}}],
        {:reflexive_trigger, %{effect: m3, targets: []}}}, :none, [],
       {:may_pay_cost, :controller, [{:mana, %{B: 1}}],
        {:reflexive_trigger, %{effect: m3, targets: []}}}}
    ]

    for {op, expected_flow, expected_children, expected_rebuilt} <- cases do
      assert EffectShape.child_flow(op) == expected_flow, inspect(op)
      assert EffectShape.immediate_children(op) == expected_children, inspect(op)

      rebuilt = EffectShape.map_immediate_children(op, mark)
      assert rebuilt == expected_rebuilt, inspect(op)

      assert EffectShape.immediate_children(rebuilt) ==
               Enum.map(EffectShape.immediate_children(op), mark),
             inspect(op)
    end

    # Explicitly check absent keys vs explicit nil preservation on :may_pay_cost branch maps.
    {:may_pay_cost, _, _, paid_only_map} =
      EffectShape.map_immediate_children(
        {:may_pay_cost, :controller, [{:mana, %{R: 1}}], %{if_paid: m1, bind_players?: true}},
        mark
      )

    refute Map.has_key?(paid_only_map, :if_not_paid)
    assert paid_only_map.bind_players? == true

    {:may_pay_cost, _, _, not_paid_only_map} =
      EffectShape.map_immediate_children(
        {:may_pay_cost, :controller, [{:pay_life, 2}], %{if_not_paid: m2, extra_opt: :keep}},
        mark
      )

    refute Map.has_key?(not_paid_only_map, :if_paid)
    assert not_paid_only_map.extra_opt == :keep

    {:may_pay_cost, _, _, explicit_nil_not_paid_map} =
      EffectShape.map_immediate_children(
        {:may_pay_cost, :controller, [{:mana, %{X: 1}}],
         %{if_paid: m1, if_not_paid: nil, bind_x?: true}},
        mark
      )

    assert Map.fetch(explicit_nil_not_paid_map, :if_not_paid) == {:ok, nil}
    assert explicit_nil_not_paid_map.bind_x? == true

    {:may_pay_cost, _, _, explicit_nil_paid_map} =
      EffectShape.map_immediate_children(
        {:may_pay_cost, :each_opponent, [{:pay_life, 3}],
         %{if_paid: nil, if_not_paid: m2, bind_players?: true}},
        mark
      )

    assert Map.fetch(explicit_nil_paid_map, :if_paid) == {:ok, nil}
    assert explicit_nil_paid_map.bind_players? == true

    # Action wrappers count as actions themselves; pure combinators do not
    assert {:ok, %{kind: :action_wrapper, counts_as_action?: true}} =
             EffectShape.describe(
               {:may_pay_cost, :each_opponent, [{:mana, %{U: 1}}],
                %{if_paid: m1, if_not_paid: m2}}
             )

    assert {:ok, %{kind: :ability_boundary, counts_as_action?: true}} =
             EffectShape.describe(
               {:may_pay_cost, :controller, [{:mana, %{B: 1}}],
                {:reflexive_trigger, %{effect: m3}}}
             )

    assert {:ok, %{kind: :action_wrapper, counts_as_action?: true}} =
             EffectShape.describe({:remove_counter_if_you_do, :self, "+1/+1", 1, m1})

    for pure <- [
          {:seq, [m1]},
          {:if, true, m1, m2},
          {:may, :controller, m1},
          {:let, :x, m1, m2},
          {:let_objects, :o, :self, m1},
          {:let_int, :n, 1, m1}
        ] do
      assert {:ok, %{kind: :combinator, counts_as_action?: false}} = EffectShape.describe(pure)
    end
  end

  test "payment_costs/1 extracts declared cost lists authoritatively and excludes unless_player_acts alternatives" do
    m1 = {:draw_cards, :controller, 1}
    m2 = {:mill, :controller, 2}

    counter_costs = [{:mana, %{generic: 2}}]
    upkeep_costs = [{:pay_life, 1}, {:mana, %{U: 1}}]
    branch_costs = [{:mana, %{R: 1}}, {:pay_life, 2}]
    reflexive_costs = [{:discard, :card, 1}]

    assert EffectShape.payment_costs(
             {:counter_unless_pays, :each_opponent, counter_costs, {:slot, :t1}}
           ) == counter_costs

    assert EffectShape.payment_costs({:cumulative_upkeep, :self, upkeep_costs}) == upkeep_costs

    assert EffectShape.payment_costs(
             {:may_pay_cost, :controller, branch_costs, %{if_paid: m1, if_not_paid: m2}}
           ) == branch_costs

    assert EffectShape.payment_costs(
             {:may_pay_cost, :controller, reflexive_costs, {:reflexive_trigger, %{effect: m1}}}
           ) == reflexive_costs

    # Alternatives in :unless_player_acts are structured payment choices, never a cost list
    unless_op =
      {:unless_player_acts, :each_opponent, %{option: :lose_life, kind: :lose_life, amount: 3},
       [%{option: :sac, kind: :sacrifice, filter: :creature, count: 1}]}

    assert EffectShape.payment_costs(unless_op) == []

    # Ordinary leaves, combinators, and unknown terms return []
    for no_costs <- [
          m1,
          {:destroy, :self},
          :end_turn,
          {:seq, [m1, m2]},
          {:unknown_op, :controller, [{:pay_life, 1}]}
        ] do
      assert EffectShape.payment_costs(no_costs) == [], inspect(no_costs)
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
          {:may_pay_cost, :controller, [{:mana, %{B: 1}}], {:reflexive_trigger, %{effect: a}}},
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
