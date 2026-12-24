defmodule Preme.PlayerBindingShapesTest do
  use ExUnit.Case, async: true

  alias Preme.{Engine, Zones}
  alias Preme.Effects.{PlayerBinding, VM}
  alias Preme.IR.Validator

  defp three_player_state(store) do
    bear = %{card_def: Map.fetch!(store.by_name, "Bear Cub")}
    island = %{card_def: Map.fetch!(store.by_name, "Island")}

    board = %{
      battlefield: [bear, bear, island],
      hand: [bear],
      library: [bear, bear, bear],
      graveyard: []
    }

    {:ok, state, _} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob, :carol],
        active_player_id: :alice,
        step: :precombat_main,
        seed: 11,
        players: %{alice: board, bob: board, carol: board}
      })

    state
  end

  defp respond!(state, pid, answer) do
    case Engine.handle_action(state, pid, {:respond, state.pending_prompt.id, answer}) do
      {:ok, next, _} -> next
      {:awaiting_input, _, _, next, _} -> next
      other -> flunk("unexpected engine response for #{pid}: #{inspect(other, limit: 8)}")
    end
  end

  describe "rules corrections isolated against PlayerBinding" do
    test "CR 608.2d / CR 109.5: three-tuple choose_keep_per_type_and_sacrifice binds paying opponent" do
      store = Preme.TestCardStore.default!()
      state = three_player_state(store)

      # Each opponent may pay 1 life; if they do, they keep one creature and sacrifice the rest.
      op =
        {:may_pay_cost, :each_opponent, [{:pay_life, 1}],
         %{
           if_paid: {:choose_keep_per_type_and_sacrifice, :controller, [:creature]},
           if_not_paid: nil
         }}

      assert :ok == Validator.validate_effect(op)

      # Bob pays, Carol declines -> ONLY Bob must be asked to keep a creature, NOT Alice.
      {:awaiting_input, :bob, _, s1, _} = VM.run(state, op, %{controller_id: :alice})
      s2 = respond!(s1, :bob, true)
      assert s2.pending_prompt.player_id == :carol
      s3 = respond!(s2, :carol, false)

      assert s3.pending_prompt != nil
      assert s3.pending_prompt.player_id == :bob
      assert s3.pending_prompt.kind == :choose_keep_per_type

      [keep_oid | _] = s3.pending_prompt.options.candidates_by_type.creature
      s4 = respond!(s3, :bob, %{creature: keep_oid})

      # Bob sacrificed both the unkept Bear Cub and the Island (2 cards -> graveyard order prompt).
      s5 =
        if s4.pending_prompt && s4.pending_prompt.kind == :order_graveyard_cards do
          respond!(s4, :bob, s4.pending_prompt.options.cards)
        else
          s4
        end

      assert is_nil(s5.pending_prompt)

      permanents_for = fn st, pid ->
        Enum.count(st.zones.battlefield, fn oid ->
          st.objects[oid].controller_id == pid
        end)
      end

      assert permanents_for.(s5, :alice) == 3
      assert permanents_for.(s5, :bob) == 1
      assert permanents_for.(s5, :carol) == 3
    end

    test "CR 109.5: explicit payer inside skip_next_untap_mass_player preserves sibling :controller" do
      store = Preme.TestCardStore.default!()
      state = three_player_state(store)

      body =
        {:seq,
         [
           {:skip_next_untap_mass_player, {{:type, :land}, :each_opponent}},
           {:draw_cards, :controller, 1}
         ]}

      assert :ok == Validator.validate_effect(body)
      assert PlayerBinding.explicit_payer?(body, :each_opponent)

      bound = PlayerBinding.bind(body, {:player_list, [:bob]}, :each_opponent, :may)

      assert bound ==
               {:seq,
                [
                  {:skip_next_untap_mass_player, {{:type, :land}, {:player_list, [:bob]}}},
                  {:draw_cards, :controller, 1}
                ]}

      {:ok, s_done, _} = VM.run(state, bound, %{controller_id: :alice})

      # Alice (controller) drew 1 card; Bob and Carol did not draw.
      assert Zones.count(s_done, {:hand, :alice}) == 2
      assert Zones.count(s_done, {:hand, :bob}) == 1
      assert Zones.count(s_done, {:hand, :carol}) == 1

      # Only Bob has the skip-untap continuous effect registered.
      assert Enum.any?(s_done.continuous_effects, fn eff ->
               eff.duration == {:until_next_untap_step, {:player, :bob}}
             end)

      refute Enum.any?(s_done.continuous_effects, fn eff ->
               eff.duration == {:until_next_untap_step, {:player, :carol}}
             end)
    end

    test "CR 608.2d / CR 101.4: remove_counter_if_you_do binds paying opponent in its body" do
      store = Preme.TestCardStore.default!()
      state = three_player_state(store)

      alice_oid =
        Enum.find(state.zones.battlefield, fn oid ->
          state.objects[oid].controller_id == :alice
        end)

      state = put_in(state.objects[alice_oid].counters, %{"+1/+1" => 1})

      op =
        {:may_pay_cost, :each_opponent, [{:pay_life, 1}],
         %{
           if_paid:
             {:remove_counter_if_you_do, :self, "+1/+1", 1, {:draw_cards, :each_opponent, 1}},
           if_not_paid: nil
         }}

      assert :ok == Validator.validate_effect(op)

      {:awaiting_input, :bob, _, s1, _} =
        VM.run(state, op, %{
          controller_id: :alice,
          source_object_id: alice_oid,
          source_entity_id: state.objects[alice_oid].entity_id
        })

      s2 = respond!(s1, :bob, true)
      assert s2.pending_prompt.player_id == :carol
      s3 = respond!(s2, :carol, false)
      assert is_nil(s3.pending_prompt)

      # Only paying opponent Bob drew a card; declining opponent Carol did not.
      assert Zones.count(s3, {:hand, :bob}) == 2
      assert Zones.count(s3, {:hand, :carol}) == 1
      assert Zones.count(s3, {:hand, :alice}) == 1
    end
  end

  describe "two-player, multi-arity, nested, and barrier shapes" do
    @bound {:player_list, [:bob]}

    test "different chooser and victim never implicitly rebind :controller" do
      for tag <- [:reveal_hand_and_choose_discard, :reveal_hand_and_choose_exile] do
        op = {tag, :controller, :each_opponent, :card}
        assert PlayerBinding.explicit_payer?(op, :each_opponent)

        assert PlayerBinding.bind(op, @bound, :each_opponent, :may) ==
                 {tag, :controller, @bound, :card}

        rev = {tag, :each_opponent, :controller, :card}
        assert PlayerBinding.explicit_payer?(rev, :each_opponent)

        assert PlayerBinding.bind(rev, @bound, :each_opponent, :may) ==
                 {tag, @bound, :controller, :card}

        both_ctrl = {tag, :controller, :controller, :card}
        refute PlayerBinding.explicit_payer?(both_ctrl, :each_opponent)
        assert PlayerBinding.bind(both_ctrl, @bound, :each_opponent, :may) == both_ctrl
      end
    end

    test "both choose_keep_per_type_and_sacrifice forms bind identically" do
      for op <- [
            {:choose_keep_per_type_and_sacrifice, :controller},
            {:choose_keep_per_type_and_sacrifice, :each_opponent},
            {:choose_keep_per_type_and_sacrifice, :controller, [:artifact, :creature]},
            {:choose_keep_per_type_and_sacrifice, :each_opponent, [:creature]}
          ] do
        expected = put_elem(op, 1, @bound)
        assert PlayerBinding.bind(op, @bound, :each_opponent, :may) == expected
        assert PlayerBinding.bind(op, @bound, :each_opponent, :branch) == expected
      end
    end

    test "sacrifice implicit controller rewrite respects explicit sibling payers and branch mode" do
      assert PlayerBinding.bind({:sacrifice, :self}, @bound, :each_opponent, :may) ==
               {:sacrifice_by, @bound, :self}

      assert PlayerBinding.bind({:sacrifice, :self}, @bound, :each_opponent, :branch) ==
               {:sacrifice_by, @bound, :self}

      seq = {:seq, [{:sacrifice, :self}]}
      assert PlayerBinding.bind(seq, @bound, :each_opponent, :branch) == seq

      assert PlayerBinding.bind(seq, @bound, :each_opponent, :may) ==
               {:seq, [{:sacrifice_by, @bound, :self}]}

      with_payer = {:seq, [{:sacrifice, :self}, {:draw_cards, :each_opponent, 1}]}

      assert PlayerBinding.bind(with_payer, @bound, :each_opponent, :may) ==
               {:seq, [{:sacrifice, :self}, {:draw_cards, @bound, 1}]}
    end

    test "inner :may and :may_pay_cost bind their own outer player without descending into children" do
      inner_may = {:may, :controller, {:draw_cards, :controller, 1}}

      assert PlayerBinding.bind(inner_may, @bound, :each_opponent, :may) ==
               {:may, @bound, {:draw_cards, :controller, 1}}

      inner_pay =
        {:may_pay_cost, :each_opponent, [{:pay_life, 1}],
         %{if_paid: {:draw_cards, :each_opponent, 1}, if_not_paid: nil}}

      assert PlayerBinding.bind(inner_pay, @bound, :each_opponent, :may) ==
               {:may_pay_cost, @bound, [{:pay_life, 1}],
                %{if_paid: {:draw_cards, :each_opponent, 1}, if_not_paid: nil}}
    end

    test "random discard, damage batch, damage from, and pile split bind their player args" do
      assert PlayerBinding.bind(
               {:discard_cards_random, :controller, 1},
               @bound,
               :each_opponent,
               :may
             ) == {:discard_cards_random, @bound, 1}

      assert PlayerBinding.bind(
               {:deal_damage_batch, [{:controller, 1}, {:each_opponent, 2}]},
               @bound,
               :each_opponent,
               :may
             ) == {:deal_damage_batch, [{:controller, 1}, {@bound, 2}]}

      assert PlayerBinding.bind(
               {:deal_damage_from, :self, :controller, 2},
               @bound,
               :each_opponent,
               :may
             ) == {:deal_damage_from, :self, @bound, 2}

      pile = {:look_top_and_pile_split, :controller, :each_opponent, 5, %{chosen_dest: :hand}}

      assert PlayerBinding.bind(pile, @bound, :each_opponent, :may) ==
               {:look_top_and_pile_split, @bound, :each_opponent, 5, %{chosen_dest: :hand}}
    end

    test "uncommon shapes missed by 300-seed wide games bind, traverse, and validate cleanly" do
      # Player-bearing shapes missed by seeds 1..300
      player_ops = [
        {:choose_and_untap, :each_opponent, {:type, :creature}, {:up_to, 1}},
        {:choose_exile_from_hand_and_plot, :each_opponent, :card, %{up_to: 1}},
        {:choose_keep_per_type_and_sacrifice, :each_opponent, [:artifact, :creature]},
        {:cloak, :each_opponent, {:library_top, 1}},
        {:lose_unspent_mana, :each_opponent},
        {:reveal_hand, :each_opponent},
        {:reveal_until_and_move, :each_opponent, {:type, :land}, :graveyard},
        {:sacrifice_by, :each_opponent, :self},
        {:tap_mana_lands, :each_opponent},
        {:win_game, :each_opponent}
      ]

      for op <- player_ops do
        assert :ok == Validator.validate_effect(op), inspect(op)
        assert Preme.IR.Op.reachable_ops(op) == [op], inspect(op)
        assert PlayerBinding.explicit_payer?(op, :each_opponent), inspect(op)
        assert PlayerBinding.bind(op, @bound, :each_opponent, :may) == put_elem(op, 1, @bound)

        # Controller fallback when no explicit payer is present
        ctrl_op = put_elem(op, 1, :controller)
        refute PlayerBinding.explicit_payer?(ctrl_op, :each_opponent), inspect(ctrl_op)

        assert PlayerBinding.bind(ctrl_op, @bound, :each_opponent, :may) ==
                 put_elem(op, 1, @bound)
      end

      # Playerless / object-only shapes missed by seeds 1..300
      playerless_ops = [
        {:backup_resolve, 1, :self},
        {:become_renowned, :self},
        {:cascade, :self},
        {:counter_and_suspend, :self, 2},
        {:double_power, :self, :until_end_of_turn},
        {:exile_and_suspend, :self, 2},
        {:mobilize, 1},
        {:move_counter, :self, :self, "+1/+1"},
        {:myriad},
        {:retarget, :self, :change_all},
        {:sacrifice_by_controller, :self}
      ]

      for op <- playerless_ops do
        assert :ok == Validator.validate_effect(op), inspect(op)
        assert Preme.IR.Op.reachable_ops(op) == [op], inspect(op)
        refute PlayerBinding.explicit_payer?(op, :each_opponent), inspect(op)
        assert PlayerBinding.bind(op, @bound, :each_opponent, :may) == op
      end

      # Wrapper shapes missed by seeds 1..300
      let_int_op = {:let_int, :n, 2, {:draw_cards, :each_opponent, {:var_int, :n}}}
      assert :ok == Validator.validate_effect(let_int_op)

      assert Preme.IR.Op.reachable_ops(let_int_op) == [
               {:draw_cards, :each_opponent, {:var_int, :n}}
             ]

      assert PlayerBinding.explicit_payer?(let_int_op, :each_opponent)

      assert PlayerBinding.bind(let_int_op, @bound, :each_opponent, :may) ==
               {:let_int, :n, 2, {:draw_cards, @bound, {:var_int, :n}}}
    end
  end
end
