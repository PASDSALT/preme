defmodule Preme.Effects.EffectScopeTest do
  use ExUnit.Case, async: true
  alias Preme.IR.EffectScope
  alias Preme.TargetSpec

  test "every nested-ability boundary exposes only its outer arguments and preserves nested scopes on remap" do
    remap = %{t1: :t2}
    inner_ref = {:slot, :t1}
    outer_ref = {:slot, :t1}
    remapped = {:slot, :t2}

    inner_spec = %TargetSpec{id: :t1, filter: :creature, count: 1}
    inner_body = %{targets: [inner_spec], effect: {:destroy, inner_ref}}

    inner_ab = %{
      id: {:line, 1},
      kind: :triggered,
      targets: [inner_spec],
      effect: {:destroy, inner_ref}
    }

    cases = [
      {
        {:create_delayed_trigger, %{event: :dies, tracked_subject: outer_ref, body: inner_body}},
        [outer_ref],
        [],
        {:create_delayed_trigger, %{event: :dies, tracked_subject: remapped, body: inner_body}}
      },
      {
        {:create_delayed_trigger, %{event: :cast_spell, body: inner_body}},
        [],
        [],
        {:create_delayed_trigger, %{event: :cast_spell, body: inner_body}}
      },
      {
        {:layer6, {:grant_ability, inner_ab}},
        [],
        [],
        {:layer6, {:grant_ability, inner_ab}}
      },
      {
        {:create_emblem, outer_ref, inner_ab},
        [outer_ref],
        [],
        {:create_emblem, remapped, inner_ab}
      },
      {
        {:add_mana_tracked, :R, outer_ref, %{body: inner_body}},
        [outer_ref],
        [],
        {:add_mana_tracked, :R, remapped, %{body: inner_body}}
      },
      {
        {:may_pay_cost, outer_ref, [{:sacrifice, outer_ref}], {:reflexive_trigger, inner_body}},
        [outer_ref, [{:sacrifice, outer_ref}]],
        [],
        {:may_pay_cost, remapped, [{:sacrifice, remapped}], {:reflexive_trigger, inner_body}}
      },
      {
        {:queue_reflexive_trigger, inner_body},
        [],
        [],
        {:queue_reflexive_trigger, inner_body}
      },
      {
        {:custom, %{abilities: [inner_ab]}, [:flying]},
        [],
        [[:flying]],
        {:custom, %{abilities: [inner_ab]}, [:flying]}
      },
      {
        {:copy_of, outer_ref, %{abilities: [inner_ab], add_keywords: [:haste]}},
        [outer_ref],
        [[:haste]],
        {:copy_of, remapped, %{abilities: [inner_ab], add_keywords: [:haste]}}
      }
    ]

    for {node, expected_outer, expected_isolated, expected_remapped} <- cases do
      assert {:nested_ability, %{outer: ^expected_outer, isolated: ^expected_isolated}} =
               EffectScope.classify(node)

      assert TargetSpec.remap_slots(node, remap) == expected_remapped
    end
  end

  test "isolated boundaries keep outer target slots while separating future/static predicates from outer trigger referents" do
    remap = %{t1: :t2}

    cases = [
      {
        {:add_mana, :R, {:object_stat, :power, {:slot, :t1}},
         %{restrict: {:attached_to_slot, :t1}}},
        [{:object_stat, :power, {:slot, :t1}}],
        [%{restrict: {:attached_to_slot, :t1}}],
        {:add_mana, :R, {:object_stat, :power, {:slot, :t2}},
         %{restrict: {:attached_to_slot, :t2}}}
      },
      {
        {:register_effect, :continuous,
         %{
           filter: {:attached_to_slot, :t1},
           modifications: [{:layer6, {:grant_keyword, :flying}}]
         }},
        [%{modifications: [{:layer6, {:grant_keyword, :flying}}]}],
        [{:attached_to_slot, :t1}],
        {:register_effect, :continuous,
         %{
           filter: {:attached_to_slot, :t2},
           modifications: [{:layer6, {:grant_keyword, :flying}}]
         }}
      },
      {
        {:register_effect, :replacement,
         %{affected: {:slot, :t1}, pattern: :dies, modification: :exile}},
        [{:slot, :t1}],
        [:dies, :exile],
        {:register_effect, :replacement,
         %{affected: {:slot, :t2}, pattern: :dies, modification: :exile}}
      },
      {
        {:move_zone, {:slot, :t1}, :battlefield,
         %{effects: [{:attach, {:slot, :t1}}], tapped?: true}},
        [{:slot, :t1}, :battlefield, %{tapped?: true}],
        [[{:attach, {:slot, :t1}}]],
        {:move_zone, {:slot, :t2}, :battlefield,
         %{effects: [{:attach, {:slot, :t2}}], tapped?: true}}
      },
      {
        {:rule, {:cant_be_blocked_by, {:attached_to_slot, :t1}}},
        [],
        [{:attached_to_slot, :t1}],
        {:rule, {:cant_be_blocked_by, {:attached_to_slot, :t2}}}
      },
      {
        {:rule, {:cant_block_object, {:slot, :t1}}},
        [{:slot, :t1}],
        [],
        {:rule, {:cant_block_object, {:slot, :t2}}}
      },
      {
        {:protection, {:attached_to_slot, :t1}},
        [],
        [{:attached_to_slot, :t1}],
        {:protection, {:attached_to_slot, :t2}}
      },
      {
        {:layer6, {:grant_protection, [{:attached_to_slot, :t1}], :exempt_self}},
        [],
        [[{:attached_to_slot, :t1}]],
        {:layer6, {:grant_protection, [{:attached_to_slot, :t2}], :exempt_self}}
      },
      {
        {:register_effect, :continuous,
         %{
           duration: :until_end_of_turn,
           unclaimed_next_spell_filter: {:attached_to_slot, :t1},
           modifications: []
         }},
        [%{duration: :until_end_of_turn, modifications: []}],
        [{:attached_to_slot, :t1}],
        {:register_effect, :continuous,
         %{
           duration: :until_end_of_turn,
           unclaimed_next_spell_filter: {:attached_to_slot, :t2},
           modifications: []
         }}
      },
      {
        {:layer7a, {:set_pt_cda_pair, {:slot, :t1}, {:slot, :t1}}},
        [],
        [{:slot, :t1}, {:slot, :t1}],
        {:layer7a, {:set_pt_cda_pair, {:slot, :t2}, {:slot, :t2}}}
      }
    ]

    for {node, expected_outer, expected_isolated, expected_remapped} <- cases do
      assert {:isolated, %{outer: ^expected_outer, isolated: ^expected_isolated}} =
               EffectScope.classify(node)

      assert TargetSpec.remap_slots(node, remap) == expected_remapped
    end
  end

  test "transparent nodes classify as :transparent and remap all nested slots" do
    op = {:seq, [{:destroy, {:slot, :t1}}, {:deal_damage, {:slot, :t1}, {:divided, :t1}}]}
    assert EffectScope.classify(op) == :transparent

    assert TargetSpec.remap_slots(op, %{t1: :t2}) ==
             {:seq, [{:destroy, {:slot, :t2}}, {:deal_damage, {:slot, :t2}, {:divided, :t2}}]}
  end
end
