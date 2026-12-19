defmodule Preme.BatchGRetargetProjectionTest do
  @moduledoc """
  Batch G (CORE.md §24.10) real-game and unit tests for retarget slot phrases,
  omitted empty slots, no offered `divide` + plain `kept_division`, pairwise
  constraint suppression on single-target retargets, and Check 5 phrase-vs-bounds
  invariants.
  """
  use ExUnit.Case, async: true

  alias Preme.CardStore
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.GameObject
  alias Preme.Oracle.Checks
  alias Preme.Oracle.PlainDataCheck
  alias Preme.Oracle.Setup
  alias Preme.Oracle.TokenIndex
  alias Preme.Projection
  alias Preme.Projection.Descriptions
  alias Preme.Prompt
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.TestCardStore

  setup_all do
    store = TestCardStore.default!()
    {:ok, tidx} = TokenIndex.load_default()
    %{store: store, tidx: tidx}
  end

  defp build_state(setup_map, store, tidx \\ nil) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store, tidx)
    {state, labels}
  end

  defp obj_id(state, labels, label) do
    eid = Map.fetch!(labels, label)
    Projection.omniscient(state).entity_to_object |> Map.fetch!(eid)
  end

  defp pass_both(state) do
    p1 = Projection.omniscient(state).priority_player_id
    {:ok, st1, ev1} = Engine.handle_action(state, p1, :pass_priority)
    assert :ok = Checks.check_transition(state, st1, ev1)
    p2 = Projection.omniscient(st1).priority_player_id
    {st1, Engine.handle_action(st1, p2, :pass_priority)}
  end

  defp cast_and_resolve_teach(state, labels) do
    teach_oid = obj_id(state, labels, "teach")

    {:awaiting_input, :alice, %Prompt{id: h_id, kind: :choose_hybrid}, st_h, _} =
      Engine.handle_action(state, :alice, {:cast_spell, teach_oid})

    {:awaiting_input, :alice, %Prompt{id: tp_id, kind: :pay_mana}, st_tp, _} =
      Engine.handle_action(st_h, :alice, {:respond, h_id, %{R: 2}})

    {:ok, st_teach_stack, _} =
      Engine.handle_action(st_tp, :alice, {:respond, tp_id, :auto_pay})

    {_st_p1, {:ok, st_after_teach, _}} = pass_both(st_teach_stack)
    st_after_teach
  end

  defp assert_waiting_view(state, viewer, waiting_for, kind) do
    proj = Projection.for_player(state, viewer)
    pr = proj.pending_prompt
    assert Map.keys(pr) |> Enum.sort() == [:kind, :source, :waiting_for]
    assert pr.waiting_for == waiting_for
    assert pr.kind == kind
    refute Map.has_key?(pr, :options)
    refute Map.has_key?(pr, :message)
  end

  defp counter_count(state, oid, kind) do
    Projection.omniscient(state).objects[oid].counters |> Map.get(kind, 0)
  end

  # --- 1. Teach by Example + Biogenic Upgrade (2 targets, divided) ---

  describe "1. Teach by Example copying Biogenic Upgrade (two targets, kept_division)" do
    test "names two target creatures, offers no divide, carries kept_division [2, 1], hides options from Bob/spectator, and remaps shares positionally on resolution",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"cub_a" => "Bear Cub"},
                %{"cub_b" => "Bear Cub"},
                %{"lions" => "Savannah Lions"},
                %{"bears" => "Grizzly Bears"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"},
                %{"f3" => "Forest"},
                %{"f4" => "Forest"},
                %{"f5" => "Forest"},
                %{"f6" => "Forest"}
              ],
              "hand" => [%{"teach" => "Teach by Example"}, %{"upg" => "Biogenic Upgrade"}]
            },
            "bob" => %{}
          },
          store
        )

      st_after_teach = cast_and_resolve_teach(state, labels)
      upg_oid = obj_id(st_after_teach, labels, "upg")
      cub_a = obj_id(st_after_teach, labels, "cub_a")
      cub_b = obj_id(st_after_teach, labels, "cub_b")
      lions = obj_id(st_after_teach, labels, "lions")
      bears = obj_id(st_after_teach, labels, "bears")

      # Cast Biogenic Upgrade choosing two targets (cub_a, cub_b) with division 2 and 1.
      {:awaiting_input, :alice, %Prompt{id: t_id, kind: :choose_targets}, st_t, ev_t} =
        Engine.handle_action(st_after_teach, :alice, {:cast_spell, upg_oid})

      assert :ok = Checks.check_transition(st_after_teach, st_t, ev_t)
      choose_spec = Projection.for_player(st_t, :alice).pending_prompt.options.spec
      assert choose_spec.description == "one, two, or three target creatures"
      assert choose_spec.divide == 3

      {:awaiting_input, :alice, %Prompt{id: d_id, kind: :divide_among_targets}, st_d, _} =
        Engine.handle_action(st_t, :alice, {:respond, t_id, [{:object, cub_a}, {:object, cub_b}]})

      {:awaiting_input, :alice, %Prompt{id: p_id, kind: :pay_mana}, st_p, _} =
        Engine.handle_action(
          st_d,
          :alice,
          {:respond, d_id, %{{:object, cub_a} => 2, {:object, cub_b} => 1}}
        )

      {:ok, st_stack, _} = Engine.handle_action(st_p, :alice, {:respond, p_id, :auto_pay})

      # Resolve Teach by Example's delayed trigger -> :choose_new_targets prompt.
      {st_p1,
       {:awaiting_input, :alice, %Prompt{id: cnt_id, kind: :choose_new_targets}, st_cnt, ev_cnt}} =
        pass_both(st_stack)

      assert :ok = Checks.check_transition(st_p1, st_cnt, ev_cnt)

      # Chooser's view: exact two-target phrase, no divide offered, kept_division [2, 1].
      proj_alice = Projection.for_player(st_cnt, :alice)
      [slot] = proj_alice.pending_prompt.options.slots
      assert slot.slot_id == :t1

      assert slot.spec == %{
               id: :t1,
               description: "two target creatures",
               min: 2,
               max: 2,
               constraint: nil,
               divide: nil
             }

      assert slot.current == [{:object, cub_a}, {:object, cub_b}]
      assert slot.kept_division == [2, 1]

      # Other player's and spectator's views: waiting stub only.
      assert_waiting_view(st_cnt, :bob, :alice, :choose_new_targets)
      assert_waiting_view(st_cnt, :spectator, :alice, :choose_new_targets)

      # Retarget copy to [lions, bears]: lions takes slot 0 (share 2), bears takes slot 1 (share 1).
      {:ok, st_copy_stacked, ev_copy} =
        Engine.handle_action(
          st_cnt,
          :alice,
          {:respond, cnt_id, [{:object, lions}, {:object, bears}]}
        )

      assert :ok = Checks.check_transition(st_cnt, st_copy_stacked, ev_copy)

      # Resolve the copy (top of stack) -> lions gets +2 doubled to 4, bears gets +1 doubled to 2.
      {_st_before_res, {:ok, st_after_copy, _}} = pass_both(st_copy_stacked)
      assert counter_count(st_after_copy, lions, "+1/+1") == 4
      assert counter_count(st_after_copy, bears, "+1/+1") == 2
      assert counter_count(st_after_copy, cub_a, "+1/+1") == 0
      assert counter_count(st_after_copy, cub_b, "+1/+1") == 0

      # Resolve original -> cub_a gets +2 doubled to 4, cub_b gets +1 doubled to 2.
      {_st_before_orig, {:ok, st_after_orig, _}} = pass_both(st_after_copy)
      assert counter_count(st_after_orig, cub_a, "+1/+1") == 4
      assert counter_count(st_after_orig, cub_b, "+1/+1") == 2
    end

    test "copying Biogenic Upgrade after one target died and the original was countered preserves LKI current and kept_division [2, 1]",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"cub_a" => "Bear Cub"},
                %{"cub_b" => "Bear Cub"},
                %{"bears" => "Grizzly Bears"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"},
                %{"f3" => "Forest"},
                %{"f4" => "Forest"},
                %{"f5" => "Forest"},
                %{"f6" => "Forest"}
              ],
              "hand" => [%{"teach" => "Teach by Example"}, %{"upg" => "Biogenic Upgrade"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"bm1" => "Mountain"},
                %{"bi1" => "Island"},
                %{"bi2" => "Island"}
              ],
              "hand" => [%{"burst" => "Burst Lightning"}, %{"negate" => "Negate"}]
            }
          },
          store
        )

      st_after_teach = cast_and_resolve_teach(state, labels)
      upg_oid = obj_id(st_after_teach, labels, "upg")
      cub_a = obj_id(st_after_teach, labels, "cub_a")
      cub_b = obj_id(st_after_teach, labels, "cub_b")
      bears = obj_id(st_after_teach, labels, "bears")
      burst_oid = obj_id(st_after_teach, labels, "burst")
      negate_oid = obj_id(st_after_teach, labels, "negate")

      # Alice casts Biogenic Upgrade targeting [cub_a (2), cub_b (1)].
      # Teach by Example's delayed trigger is put on top of the stack above Biogenic Upgrade.
      {:awaiting_input, :alice, %Prompt{id: t_id, kind: :choose_targets}, st_t, _} =
        Engine.handle_action(st_after_teach, :alice, {:cast_spell, upg_oid})

      {:awaiting_input, :alice, %Prompt{id: d_id, kind: :divide_among_targets}, st_d, _} =
        Engine.handle_action(st_t, :alice, {:respond, t_id, [{:object, cub_a}, {:object, cub_b}]})

      {:awaiting_input, :alice, %Prompt{id: p_id, kind: :pay_mana}, st_p, _} =
        Engine.handle_action(
          st_d,
          :alice,
          {:respond, d_id, %{{:object, cub_a} => 2, {:object, cub_b} => 1}}
        )

      {:ok, st_stack, _} = Engine.handle_action(st_p, :alice, {:respond, p_id, :auto_pay})
      [_teach_trig_oid, upg_stack_oid] = Projection.omniscient(st_stack).stack

      # Alice passes; Bob kills cub_a with Burst Lightning and counters Biogenic Upgrade with Negate.
      {:ok, st_bob1, _} = Engine.handle_action(st_stack, :alice, :pass_priority)

      {:awaiting_input, :bob, %Prompt{id: bk_id, kind: :choose_kicker}, st_bk, _} =
        Engine.handle_action(st_bob1, :bob, {:cast_spell, burst_oid})

      {:awaiting_input, :bob, %Prompt{id: bt_id, kind: :choose_targets}, st_bt, _} =
        Engine.handle_action(st_bk, :bob, {:respond, bk_id, false})

      {:awaiting_input, :bob, %Prompt{id: bp_id, kind: :pay_mana}, st_bp, _} =
        Engine.handle_action(st_bt, :bob, {:respond, bt_id, [{:object, cub_a}]})

      {:ok, st_burst_stack, _} = Engine.handle_action(st_bp, :bob, {:respond, bp_id, :auto_pay})
      {_st_p, {:ok, st_cub_dead, _}} = pass_both(st_burst_stack)

      refute cub_a in Projection.omniscient(st_cub_dead).battlefield

      # Alice passes; Bob casts Negate targeting the original Biogenic Upgrade on the stack.
      {:ok, st_bob2, _} = Engine.handle_action(st_cub_dead, :alice, :pass_priority)

      {:awaiting_input, :bob, %Prompt{id: nt_id, kind: :choose_targets}, st_nt, _} =
        Engine.handle_action(st_bob2, :bob, {:cast_spell, negate_oid})

      {:awaiting_input, :bob, %Prompt{id: np_id, kind: :pay_mana}, st_np, _} =
        Engine.handle_action(st_nt, :bob, {:respond, nt_id, [{:object, upg_stack_oid}]})

      {:ok, st_neg_stack, _} = Engine.handle_action(st_np, :bob, {:respond, np_id, :auto_pay})
      {_st_p, {:ok, st_countered, _}} = pass_both(st_neg_stack)

      # Original Biogenic Upgrade has left the stack; only Teach by Example's trigger remains.
      assert length(Projection.omniscient(st_countered).stack) == 1

      # Teach by Example's trigger resolves from LKI -> :choose_new_targets prompt.
      {st_before_cnt,
       {:awaiting_input, :alice, %Prompt{id: cnt_id, kind: :choose_new_targets}, st_cnt, ev_cnt}} =
        pass_both(st_countered)

      assert :ok = Checks.check_transition(st_before_cnt, st_cnt, ev_cnt)

      [slot] = Projection.for_player(st_cnt, :alice).pending_prompt.options.slots
      assert slot.slot_id == :t1

      assert slot.spec == %{
               id: :t1,
               description: "two target creatures",
               min: 2,
               max: 2,
               constraint: nil,
               divide: nil
             }

      assert slot.current == [{:object, cub_a}, {:object, cub_b}]
      assert slot.kept_division == [2, 1]
      refute {:object, cub_a} in slot.legal_targets
      assert {:object, bears} in slot.legal_targets
      assert_waiting_view(st_cnt, :bob, :alice, :choose_new_targets)
      assert_waiting_view(st_cnt, :spectator, :alice, :choose_new_targets)

      # CR 115.7d / CR 115.7f: Leave dead cub_a unchanged at position 0 (share 2) and retarget
      # position 1 (share 1) from cub_b to bears -> bears gets 1 counter doubled to 2.
      {:ok, st_copy_stacked, ev_copy} =
        Engine.handle_action(
          st_cnt,
          :alice,
          {:respond, cnt_id, [{:object, cub_a}, {:object, bears}]}
        )

      assert :ok = Checks.check_transition(st_cnt, st_copy_stacked, ev_copy)
      {_st_p, {:ok, st_done, _}} = pass_both(st_copy_stacked)
      assert counter_count(st_done, bears, "+1/+1") == 2
      assert counter_count(st_done, cub_b, "+1/+1") == 0
    end
  end

  # --- 2. Teach by Example + Single-Target Spell & "Up To" Slots ---

  describe "2. Teach by Example copying single-target spell and up-to slots" do
    test "copying single-target Burst Lightning projects 'any target', divide: nil, kept_division: nil",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"}
              ],
              "hand" => [%{"teach" => "Teach by Example"}, %{"burst" => "Burst Lightning"}]
            },
            "bob" => %{}
          },
          store
        )

      st_after_teach = cast_and_resolve_teach(state, labels)
      burst_oid = obj_id(st_after_teach, labels, "burst")

      {:awaiting_input, :alice, %Prompt{id: k_id, kind: :choose_kicker}, st_k, _} =
        Engine.handle_action(st_after_teach, :alice, {:cast_spell, burst_oid})

      {:awaiting_input, :alice, %Prompt{id: t_id, kind: :choose_targets}, st_t, _} =
        Engine.handle_action(st_k, :alice, {:respond, k_id, false})

      {:awaiting_input, :alice, %Prompt{id: p_id, kind: :pay_mana}, st_p, _} =
        Engine.handle_action(st_t, :alice, {:respond, t_id, [{:player, :bob}]})

      {:ok, st_stack, _} = Engine.handle_action(st_p, :alice, {:respond, p_id, :auto_pay})

      {st_p1, {:awaiting_input, :alice, %Prompt{kind: :choose_new_targets}, st_cnt, ev_cnt}} =
        pass_both(st_stack)

      assert :ok = Checks.check_transition(st_p1, st_cnt, ev_cnt)

      [slot] = Projection.for_player(st_cnt, :alice).pending_prompt.options.slots
      assert slot.slot_id == :t1

      assert slot.spec == %{
               id: :t1,
               description: "any target",
               min: 1,
               max: 1,
               constraint: nil,
               divide: nil
             }

      assert slot.current == [{:player, :bob}]
      assert slot.kept_division == nil

      assert_waiting_view(st_cnt, :bob, :alice, :choose_new_targets)
      assert_waiting_view(st_cnt, :spectator, :alice, :choose_new_targets)
    end

    test "copying Macabre Waltz cast with 1 target projects singular phrase (not 'up to two'); cast with 0 targets emits no prompt",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"s1" => "Swamp"},
                %{"s2" => "Swamp"}
              ],
              "graveyard" => [%{"gy_cub1" => "Bear Cub"}, %{"gy_cub2" => "Grizzly Bears"}],
              "hand" => [
                %{"teach" => "Teach by Example"},
                %{"waltz" => "Macabre Waltz"},
                %{"extra" => "Plains"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      st_after_teach = cast_and_resolve_teach(state, labels)
      waltz_oid = obj_id(st_after_teach, labels, "waltz")
      gy_cub1 = obj_id(st_after_teach, labels, "gy_cub1")

      # Cast Macabre Waltz with 1 target from its "up to two" slot.
      {:awaiting_input, :alice, %Prompt{id: t_id, kind: :choose_targets}, st_t, _} =
        Engine.handle_action(st_after_teach, :alice, {:cast_spell, waltz_oid})

      assert Projection.for_player(st_t, :alice).pending_prompt.options.spec.description ==
               "up to two target creature cards in your graveyard"

      {:awaiting_input, :alice, %Prompt{id: p_id, kind: :pay_mana}, st_p, _} =
        Engine.handle_action(st_t, :alice, {:respond, t_id, [{:object, gy_cub1}]})

      {:ok, st_stack, _} = Engine.handle_action(st_p, :alice, {:respond, p_id, :auto_pay})

      {st_p1, {:awaiting_input, :alice, %Prompt{kind: :choose_new_targets}, st_cnt, ev_cnt}} =
        pass_both(st_stack)

      assert :ok = Checks.check_transition(st_p1, st_cnt, ev_cnt)

      [slot] = Projection.for_player(st_cnt, :alice).pending_prompt.options.slots
      assert slot.slot_id == :t1

      assert slot.spec == %{
               id: :t1,
               description: "target creature card in your graveyard",
               min: 1,
               max: 1,
               constraint: nil,
               divide: nil
             }

      assert slot.current == [{:object, gy_cub1}]
      assert slot.kept_division == nil
      assert_waiting_view(st_cnt, :bob, :alice, :choose_new_targets)
      assert_waiting_view(st_cnt, :spectator, :alice, :choose_new_targets)

      # Cast Macabre Waltz with 0 targets -> copy goes onto stack directly with NO prompt.
      {:awaiting_input, :alice, %Prompt{id: p0_id, kind: :pay_mana}, st_p0, _} =
        Engine.handle_action(st_t, :alice, {:respond, t_id, []})

      {:ok, st_stack0, _} = Engine.handle_action(st_p0, :alice, {:respond, p0_id, :auto_pay})

      {st_p0_1, {:ok, st_copied0, ev_copied0}} = pass_both(st_stack0)
      assert :ok = Checks.check_transition(st_p0_1, st_copied0, ev_copied0)
      assert Projection.for_player(st_copied0, :alice).pending_prompt == nil
      assert length(Projection.for_player(st_copied0, :alice).stack) == 2
    end

    test "copying multi-slot Primal Might cast with empty t2 omits empty slot from options.slots",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"}
              ],
              "hand" => [%{"teach" => "Teach by Example"}, %{"pm" => "Primal Might"}]
            },
            "bob" => %{"battlefield" => [%{"lions" => "Savannah Lions"}]}
          },
          store
        )

      st_after_teach = cast_and_resolve_teach(state, labels)
      pm_oid = obj_id(st_after_teach, labels, "pm")
      cub = obj_id(st_after_teach, labels, "cub")

      {:awaiting_input, :alice, %Prompt{id: x_id, kind: :choose_x}, st_x, _} =
        Engine.handle_action(st_after_teach, :alice, {:cast_spell, pm_oid})

      {:awaiting_input, :alice, %Prompt{id: t1_id, kind: :choose_targets}, st_t1, _} =
        Engine.handle_action(st_x, :alice, {:respond, x_id, 1})

      {:awaiting_input, :alice, %Prompt{id: t2_id, kind: :choose_targets}, st_t2, _} =
        Engine.handle_action(st_t1, :alice, {:respond, t1_id, [{:object, cub}]})

      # Choose 0 targets for Primal Might's "up to one target creature you don't control" slot.
      {:awaiting_input, :alice, %Prompt{id: p_id, kind: :pay_mana}, st_p, _} =
        Engine.handle_action(st_t2, :alice, {:respond, t2_id, []})

      {:ok, st_stack, _} = Engine.handle_action(st_p, :alice, {:respond, p_id, :auto_pay})

      {st_p1, {:awaiting_input, :alice, %Prompt{kind: :choose_new_targets}, st_cnt, ev_cnt}} =
        pass_both(st_stack)

      assert :ok = Checks.check_transition(st_p1, st_cnt, ev_cnt)

      # Only :t1 is projected; empty :t2 is omitted.
      [slot] = Projection.for_player(st_cnt, :alice).pending_prompt.options.slots
      assert slot.slot_id == :t1

      assert slot.spec == %{
               id: :t1,
               description: "target creature you control",
               min: 1,
               max: 1,
               constraint: nil,
               divide: nil
             }

      assert slot.current == [{:object, cub}]
      assert slot.kept_division == nil
    end
  end

  # --- 3. Bolt Bend (:retarget_stack_object) ---

  describe "3. Bolt Bend changing targets (:retarget_stack_object)" do
    test "Bolt Bend on Burst Lightning projects 'any target', divide: nil, kept_division: nil for both viewers",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"cub" => "Bear Cub"}, %{"m1" => "Mountain"}],
              "hand" => [%{"burst" => "Burst Lightning"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"},
                %{"m4" => "Mountain"},
                %{"m5" => "Mountain"}
              ],
              "hand" => [%{"bend" => "Bolt Bend"}]
            }
          },
          store
        )

      burst_oid = obj_id(state, labels, "burst")
      bend_oid = obj_id(state, labels, "bend")

      {:awaiting_input, :alice, %Prompt{id: k_id, kind: :choose_kicker}, st_k, _} =
        Engine.handle_action(state, :alice, {:cast_spell, burst_oid})

      {:awaiting_input, :alice, %Prompt{id: t_id, kind: :choose_targets}, st_t, _} =
        Engine.handle_action(st_k, :alice, {:respond, k_id, false})

      {:awaiting_input, :alice, %Prompt{id: p_id, kind: :pay_mana}, st_p, _} =
        Engine.handle_action(st_t, :alice, {:respond, t_id, [{:player, :bob}]})

      {:ok, st_burst, _} = Engine.handle_action(st_p, :alice, {:respond, p_id, :auto_pay})
      [burst_stack_oid] = Projection.omniscient(st_burst).stack

      # Alice passes; Bob responds with Bolt Bend targeting Burst Lightning.
      {:ok, st_bob_prio, _} = Engine.handle_action(st_burst, :alice, :pass_priority)

      {:awaiting_input, :bob, %Prompt{id: bt_id, kind: :choose_targets}, st_bt, _} =
        Engine.handle_action(st_bob_prio, :bob, {:cast_spell, bend_oid})

      {:awaiting_input, :bob, %Prompt{id: bp_id, kind: :pay_mana}, st_bp, _} =
        Engine.handle_action(st_bt, :bob, {:respond, bt_id, [{:object, burst_stack_oid}]})

      {:ok, st_bend_stack, _} = Engine.handle_action(st_bp, :bob, {:respond, bp_id, :auto_pay})

      {st_p1,
       {:awaiting_input, :bob, %Prompt{kind: :retarget_stack_object}, st_retarg, ev_retarg}} =
        pass_both(st_bend_stack)

      assert :ok = Checks.check_transition(st_p1, st_retarg, ev_retarg)

      [slot] = Projection.for_player(st_retarg, :bob).pending_prompt.options.slots
      assert slot.slot_id == :t1

      assert slot.spec == %{
               id: :t1,
               description: "any target",
               min: 1,
               max: 1,
               constraint: nil,
               divide: nil
             }

      assert slot.current == [{:player, :bob}]
      assert slot.kept_division == nil
      assert_waiting_view(st_retarg, :alice, :bob, :retarget_stack_object)
      assert_waiting_view(st_retarg, :spectator, :bob, :retarget_stack_object)
    end

    test "Bolt Bend on 1-target Biogenic Upgrade projects 'target creature', divide: nil, kept_division: [3]",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"},
                %{"f3" => "Forest"},
                %{"f4" => "Forest"},
                %{"f5" => "Forest"},
                %{"f6" => "Forest"}
              ],
              "hand" => [%{"upg" => "Biogenic Upgrade"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"bears" => "Grizzly Bears"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"},
                %{"m4" => "Mountain"}
              ],
              "hand" => [%{"bend" => "Bolt Bend"}]
            }
          },
          store
        )

      upg_oid = obj_id(state, labels, "upg")
      bend_oid = obj_id(state, labels, "bend")
      cub = obj_id(state, labels, "cub")
      bears = obj_id(state, labels, "bears")

      {:awaiting_input, :alice, %Prompt{id: t_id, kind: :choose_targets}, st_t, _} =
        Engine.handle_action(state, :alice, {:cast_spell, upg_oid})

      {:awaiting_input, :alice, %Prompt{id: d_id, kind: :divide_among_targets}, st_d, _} =
        Engine.handle_action(st_t, :alice, {:respond, t_id, [{:object, cub}]})

      {:awaiting_input, :alice, %Prompt{id: p_id, kind: :pay_mana}, st_p, _} =
        Engine.handle_action(st_d, :alice, {:respond, d_id, %{{:object, cub} => 3}})

      {:ok, st_upg_stack, _} = Engine.handle_action(st_p, :alice, {:respond, p_id, :auto_pay})
      [upg_stack_oid] = Projection.omniscient(st_upg_stack).stack

      {:ok, st_bob_prio, _} = Engine.handle_action(st_upg_stack, :alice, :pass_priority)

      {:awaiting_input, :bob, %Prompt{id: bt_id, kind: :choose_targets}, st_bt, _} =
        Engine.handle_action(st_bob_prio, :bob, {:cast_spell, bend_oid})

      {:awaiting_input, :bob, %Prompt{id: bp_id, kind: :pay_mana}, st_bp, _} =
        Engine.handle_action(st_bt, :bob, {:respond, bt_id, [{:object, upg_stack_oid}]})

      {:ok, st_bend_stack, _} = Engine.handle_action(st_bp, :bob, {:respond, bp_id, :auto_pay})

      {st_p1,
       {:awaiting_input, :bob, %Prompt{id: r_id, kind: :retarget_stack_object}, st_retarg,
        ev_retarg}} = pass_both(st_bend_stack)

      assert :ok = Checks.check_transition(st_p1, st_retarg, ev_retarg)

      [slot] = Projection.for_player(st_retarg, :bob).pending_prompt.options.slots

      assert slot.spec == %{
               id: :t1,
               description: "target creature",
               min: 1,
               max: 1,
               constraint: nil,
               divide: nil
             }

      assert slot.current == [{:object, cub}]
      assert slot.kept_division == [3]
      assert_waiting_view(st_retarg, :alice, :bob, :retarget_stack_object)

      # Redirect to Bob's Bears; after Biogenic Upgrade resolves, Bears receives 3 doubled to 6.
      {:ok, st_after_bend, ev_after_bend} =
        Engine.handle_action(st_retarg, :bob, {:respond, r_id, [{:object, bears}]})

      assert :ok = Checks.check_transition(st_retarg, st_after_bend, ev_after_bend)
      {_st_p, {:ok, st_done, _}} = pass_both(st_after_bend)
      assert counter_count(st_done, bears, "+1/+1") == 6
      assert counter_count(st_done, cub, "+1/+1") == 0
    end

    test "Bolt Bend on 1-target Soul-Shackled Zombie trigger suppresses vacuous :same_zone constraint and allows retargeting to the other graveyard",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"s1" => "Swamp"},
                %{"s2" => "Swamp"},
                %{"s3" => "Swamp"},
                %{"s4" => "Swamp"}
              ],
              "graveyard" => [%{"alice_gy_card" => "Bear Cub"}],
              "hand" => [%{"zombie" => "Soul-Shackled Zombie"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"},
                %{"m4" => "Mountain"}
              ],
              "graveyard" => [%{"bob_gy_card" => "Plains"}],
              "hand" => [%{"bend" => "Bolt Bend"}]
            }
          },
          store
        )

      zombie_oid = obj_id(state, labels, "zombie")
      bend_oid = obj_id(state, labels, "bend")
      alice_gy = obj_id(state, labels, "alice_gy_card")
      bob_gy = obj_id(state, labels, "bob_gy_card")

      # Cast and resolve Soul-Shackled Zombie -> ETB trigger prompts :choose_targets.
      {:awaiting_input, :alice, %Prompt{id: zp_id, kind: :pay_mana}, st_zp, _} =
        Engine.handle_action(state, :alice, {:cast_spell, zombie_oid})

      {:ok, st_z_stack, _} = Engine.handle_action(st_zp, :alice, {:respond, zp_id, :auto_pay})

      {_st_p1, {:awaiting_input, :alice, %Prompt{id: zt_id, kind: :choose_targets}, st_zt, _}} =
        pass_both(st_z_stack)

      # Choose only 1 target (Alice's Bear Cub in graveyard).
      {:ok, st_trig_stack, _} =
        Engine.handle_action(st_zt, :alice, {:respond, zt_id, [{:object, alice_gy}]})

      [trig_stack_oid] = Projection.omniscient(st_trig_stack).stack

      # Alice passes; Bob casts Bolt Bend targeting the ETB trigger.
      {:ok, st_bob_prio, _} = Engine.handle_action(st_trig_stack, :alice, :pass_priority)

      {:awaiting_input, :bob, %Prompt{id: bt_id, kind: :choose_targets}, st_bt, _} =
        Engine.handle_action(st_bob_prio, :bob, {:cast_spell, bend_oid})

      {:awaiting_input, :bob, %Prompt{id: bp_id, kind: :pay_mana}, st_bp, _} =
        Engine.handle_action(st_bt, :bob, {:respond, bt_id, [{:object, trig_stack_oid}]})

      {:ok, st_bend_stack, _} = Engine.handle_action(st_bp, :bob, {:respond, bp_id, :auto_pay})

      {st_p2,
       {:awaiting_input, :bob, %Prompt{id: r_id, kind: :retarget_stack_object}, st_retarg,
        ev_retarg}} = pass_both(st_bend_stack)

      assert :ok = Checks.check_transition(st_p2, st_retarg, ev_retarg)

      [slot] = Projection.for_player(st_retarg, :bob).pending_prompt.options.slots

      assert slot.spec == %{
               id: :t1,
               description: "target card in a graveyard",
               min: 1,
               max: 1,
               constraint: nil,
               divide: nil
             }

      assert slot.current == [{:object, alice_gy}]
      assert slot.kept_division == nil
      assert {:object, bob_gy} in slot.other_legal_targets
      assert_waiting_view(st_retarg, :alice, :bob, :retarget_stack_object)

      # Bob retargets the trigger to his own graveyard card (different graveyard!) and resolves.
      {:ok, st_retargeted, ev_retargeted} =
        Engine.handle_action(st_retarg, :bob, {:respond, r_id, [{:object, bob_gy}]})

      assert :ok = Checks.check_transition(st_retarg, st_retargeted, ev_retargeted)
      {_st_p, {:ok, st_done, _}} = pass_both(st_retargeted)
      omni_done = Projection.omniscient(st_done)
      assert alice_gy in omni_done.players.alice.graveyard
      refute bob_gy in omni_done.players.bob.graveyard
      assert Enum.any?(omni_done.exile, &(omni_done.objects[&1].name == "Plains"))
    end

    test "Bolt Bend on 1-target Macabre Waltz projects 'target creature card in your graveyard', divide: nil, kept_division: nil",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"s1" => "Swamp"}, %{"s2" => "Swamp"}],
              "graveyard" => [%{"gy_cub" => "Bear Cub"}, %{"gy_bears" => "Grizzly Bears"}],
              "hand" => [%{"waltz" => "Macabre Waltz"}, %{"extra" => "Plains"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"},
                %{"m4" => "Mountain"}
              ],
              "hand" => [%{"bend" => "Bolt Bend"}]
            }
          },
          store
        )

      waltz_oid = obj_id(state, labels, "waltz")
      bend_oid = obj_id(state, labels, "bend")
      gy_cub = obj_id(state, labels, "gy_cub")
      gy_bears = obj_id(state, labels, "gy_bears")

      {:awaiting_input, :alice, %Prompt{id: t_id, kind: :choose_targets}, st_t, _} =
        Engine.handle_action(state, :alice, {:cast_spell, waltz_oid})

      {:awaiting_input, :alice, %Prompt{id: p_id, kind: :pay_mana}, st_p, _} =
        Engine.handle_action(st_t, :alice, {:respond, t_id, [{:object, gy_cub}]})

      {:ok, st_waltz_stack, _} = Engine.handle_action(st_p, :alice, {:respond, p_id, :auto_pay})
      [waltz_stack_oid] = Projection.omniscient(st_waltz_stack).stack

      {:ok, st_bob_prio, _} = Engine.handle_action(st_waltz_stack, :alice, :pass_priority)

      {:awaiting_input, :bob, %Prompt{id: bt_id, kind: :choose_targets}, st_bt, _} =
        Engine.handle_action(st_bob_prio, :bob, {:cast_spell, bend_oid})

      {:awaiting_input, :bob, %Prompt{id: bp_id, kind: :pay_mana}, st_bp, _} =
        Engine.handle_action(st_bt, :bob, {:respond, bt_id, [{:object, waltz_stack_oid}]})

      {:ok, st_bend_stack, _} = Engine.handle_action(st_bp, :bob, {:respond, bp_id, :auto_pay})

      {st_p1,
       {:awaiting_input, :bob, %Prompt{id: r_id, kind: :retarget_stack_object}, st_retarg,
        ev_retarg}} = pass_both(st_bend_stack)

      assert :ok = Checks.check_transition(st_p1, st_retarg, ev_retarg)

      [slot] = Projection.for_player(st_retarg, :bob).pending_prompt.options.slots
      assert slot.slot_id == :t1

      assert slot.spec == %{
               id: :t1,
               description: "target creature card in your graveyard",
               min: 1,
               max: 1,
               constraint: nil,
               divide: nil
             }

      assert slot.current == [{:object, gy_cub}]
      assert slot.kept_division == nil
      assert {:object, gy_bears} in slot.other_legal_targets
      assert_waiting_view(st_retarg, :alice, :bob, :retarget_stack_object)
      assert_waiting_view(st_retarg, :spectator, :bob, :retarget_stack_object)

      {:ok, st_retargeted, ev_retargeted} =
        Engine.handle_action(st_retarg, :bob, {:respond, r_id, [{:object, gy_bears}]})

      assert :ok = Checks.check_transition(st_retarg, st_retargeted, ev_retargeted)

      {_st_p, {:awaiting_input, :alice, %Prompt{id: d_id, kind: :discard}, st_disc, _}} =
        pass_both(st_retargeted)

      extra_oid = obj_id(st_disc, labels, "extra")
      {:ok, st_done, _} = Engine.handle_action(st_disc, :alice, {:respond, d_id, [extra_oid]})
      omni_done = Projection.omniscient(st_done)
      assert gy_cub in omni_done.players.alice.graveyard

      assert Enum.any?(
               omni_done.players.alice.hand,
               &(omni_done.objects[&1].name == "Grizzly Bears")
             )
    end

    test "Bolt Bend on 1-target Chandra, Flameshaper -4 projects 'target creature or planeswalker', divide: nil, kept_division: [8]",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"chandra" => "Chandra, Flameshaper"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"bears" => "Grizzly Bears"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"},
                %{"m4" => "Mountain"}
              ],
              "hand" => [%{"bend" => "Bolt Bend"}]
            }
          },
          store
        )

      chandra_oid = obj_id(state, labels, "chandra")
      bears = obj_id(state, labels, "bears")
      bend_oid = obj_id(state, labels, "bend")

      # Activate Chandra's -4 (line 3) with 1 target (bears) and division 8.
      {:awaiting_input, :alice, %Prompt{id: t_id, kind: :choose_targets}, st_t, _} =
        Engine.handle_action(state, :alice, {:activate_ability, chandra_oid, {:line, 3}})

      choose_spec = Projection.for_player(st_t, :alice).pending_prompt.options.spec
      assert choose_spec.description == "any number of target creatures and/or planeswalkers"
      assert choose_spec.divide == 8

      {:awaiting_input, :alice, %Prompt{id: d_id, kind: :divide_among_targets}, st_d, _} =
        Engine.handle_action(st_t, :alice, {:respond, t_id, [{:object, bears}]})

      {:ok, st_chandra_stack, _} =
        Engine.handle_action(st_d, :alice, {:respond, d_id, %{{:object, bears} => 8}})

      [chandra_ab_oid] = Projection.omniscient(st_chandra_stack).stack

      {:ok, st_bob_prio, _} = Engine.handle_action(st_chandra_stack, :alice, :pass_priority)

      {:awaiting_input, :bob, %Prompt{id: bt_id, kind: :choose_targets}, st_bt, _} =
        Engine.handle_action(st_bob_prio, :bob, {:cast_spell, bend_oid})

      {:awaiting_input, :bob, %Prompt{id: bp_id, kind: :pay_mana}, st_bp, _} =
        Engine.handle_action(st_bt, :bob, {:respond, bt_id, [{:object, chandra_ab_oid}]})

      {:ok, st_bend_stack, _} = Engine.handle_action(st_bp, :bob, {:respond, bp_id, :auto_pay})

      {st_p1,
       {:awaiting_input, :bob, %Prompt{id: r_id, kind: :retarget_stack_object}, st_retarg,
        ev_retarg}} = pass_both(st_bend_stack)

      assert :ok = Checks.check_transition(st_p1, st_retarg, ev_retarg)

      [slot] = Projection.for_player(st_retarg, :bob).pending_prompt.options.slots
      assert slot.slot_id == :t1

      assert slot.spec == %{
               id: :t1,
               description: "target creature or planeswalker",
               min: 1,
               max: 1,
               constraint: nil,
               divide: nil
             }

      assert slot.current == [{:object, bears}]
      assert slot.kept_division == [8]
      assert {:object, chandra_oid} in slot.other_legal_targets
      assert_waiting_view(st_retarg, :alice, :bob, :retarget_stack_object)
      assert_waiting_view(st_retarg, :spectator, :bob, :retarget_stack_object)

      # Redirect the 8 damage to Chandra herself -> Chandra takes 8 and dies, Bears survives.
      {:ok, st_retargeted, ev_retargeted} =
        Engine.handle_action(st_retarg, :bob, {:respond, r_id, [{:object, chandra_oid}]})

      assert :ok = Checks.check_transition(st_retarg, st_retargeted, ev_retargeted)
      {_st_p, {:ok, st_done, _}} = pass_both(st_retargeted)
      omni_done = Projection.omniscient(st_done)
      assert bears in omni_done.battlefield
      refute chandra_oid in omni_done.battlefield
    end

    test "Bolt Bend on a 1-target copy of Biogenic Upgrade projects 'target creature', divide: nil, kept_division: [3]",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"},
                %{"f3" => "Forest"},
                %{"f4" => "Forest"},
                %{"f5" => "Forest"},
                %{"f6" => "Forest"}
              ],
              "hand" => [%{"teach" => "Teach by Example"}, %{"upg" => "Biogenic Upgrade"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"bears" => "Grizzly Bears"},
                %{"bm1" => "Mountain"},
                %{"bm2" => "Mountain"},
                %{"bm3" => "Mountain"},
                %{"bm4" => "Mountain"}
              ],
              "hand" => [%{"bend" => "Bolt Bend"}]
            }
          },
          store
        )

      st_after_teach = cast_and_resolve_teach(state, labels)
      upg_oid = obj_id(st_after_teach, labels, "upg")
      bend_oid = obj_id(st_after_teach, labels, "bend")
      cub = obj_id(st_after_teach, labels, "cub")
      bears = obj_id(st_after_teach, labels, "bears")

      {:awaiting_input, :alice, %Prompt{id: t_id, kind: :choose_targets}, st_t, _} =
        Engine.handle_action(st_after_teach, :alice, {:cast_spell, upg_oid})

      {:awaiting_input, :alice, %Prompt{id: d_id, kind: :divide_among_targets}, st_d, _} =
        Engine.handle_action(st_t, :alice, {:respond, t_id, [{:object, cub}]})

      {:awaiting_input, :alice, %Prompt{id: p_id, kind: :pay_mana}, st_p, _} =
        Engine.handle_action(st_d, :alice, {:respond, d_id, %{{:object, cub} => 3}})

      {:ok, st_upg_stack, _} = Engine.handle_action(st_p, :alice, {:respond, p_id, :auto_pay})

      # Resolve Teach by Example's trigger keeping targets -> copy of Biogenic Upgrade on top of stack.
      {_st_p,
       {:awaiting_input, :alice, %Prompt{id: cnt_id, kind: :choose_new_targets}, st_cnt, _}} =
        pass_both(st_upg_stack)

      {:ok, st_copy_on_stack, _} = Engine.handle_action(st_cnt, :alice, {:respond, cnt_id, :keep})
      [copy_stack_oid, _orig_stack_oid] = Projection.omniscient(st_copy_on_stack).stack

      # Alice passes; Bob casts Bolt Bend targeting the COPY on the stack.
      {:ok, st_bob_prio, _} = Engine.handle_action(st_copy_on_stack, :alice, :pass_priority)

      {:awaiting_input, :bob, %Prompt{id: bt_id, kind: :choose_targets}, st_bt, _} =
        Engine.handle_action(st_bob_prio, :bob, {:cast_spell, bend_oid})

      {:awaiting_input, :bob, %Prompt{id: bp_id, kind: :pay_mana}, st_bp, _} =
        Engine.handle_action(st_bt, :bob, {:respond, bt_id, [{:object, copy_stack_oid}]})

      {:ok, st_bend_stack, _} = Engine.handle_action(st_bp, :bob, {:respond, bp_id, :auto_pay})

      {st_p1,
       {:awaiting_input, :bob, %Prompt{id: r_id, kind: :retarget_stack_object}, st_retarg,
        ev_retarg}} = pass_both(st_bend_stack)

      assert :ok = Checks.check_transition(st_p1, st_retarg, ev_retarg)

      [slot] = Projection.for_player(st_retarg, :bob).pending_prompt.options.slots

      assert slot.spec == %{
               id: :t1,
               description: "target creature",
               min: 1,
               max: 1,
               constraint: nil,
               divide: nil
             }

      assert slot.current == [{:object, cub}]
      assert slot.kept_division == [3]
      assert_waiting_view(st_retarg, :alice, :bob, :retarget_stack_object)
      assert_waiting_view(st_retarg, :spectator, :bob, :retarget_stack_object)

      # Redirect the copy to Bob's Bears; copy gives Bears 6 counters, original gives Cub 6 counters.
      {:ok, st_retargeted, ev_retargeted} =
        Engine.handle_action(st_retarg, :bob, {:respond, r_id, [{:object, bears}]})

      assert :ok = Checks.check_transition(st_retarg, st_retargeted, ev_retargeted)
      {_st_p, {:ok, st_after_copy, _}} = pass_both(st_retargeted)
      assert counter_count(st_after_copy, bears, "+1/+1") == 6
      assert counter_count(st_after_copy, cub, "+1/+1") == 0

      {_st_p2, {:ok, st_after_orig, _}} = pass_both(st_after_copy)
      assert counter_count(st_after_orig, cub, "+1/+1") == 6
    end
  end

  # --- 4. Thousand-Year Storm (multiple sequential copies of Biogenic Upgrade) ---

  describe "4. Thousand-Year Storm creating multiple sequential copies" do
    test "retargeting Copy 1 of Biogenic Upgrade leaves Copy 2 with original current, exact phrase, divide: nil, and kept_division [2, 1]",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"storm" => "Thousand-Year Storm"},
                %{"cub_a" => "Bear Cub"},
                %{"cub_b" => "Bear Cub"},
                %{"lions" => "Savannah Lions"},
                %{"bears" => "Grizzly Bears"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"},
                %{"f3" => "Forest"},
                %{"f4" => "Forest"},
                %{"f5" => "Forest"},
                %{"f6" => "Forest"}
              ],
              "hand" => [
                %{"bw1" => "Boltwave"},
                %{"bw2" => "Boltwave"},
                %{"upg" => "Biogenic Upgrade"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      # Cast two prior Boltwaves (and resolve them + Storm's 1 copy of the second Boltwave)
      # so Biogenic Upgrade is the 3rd instant/sorcery cast this turn -> 2 copies!
      bw1 = obj_id(state, labels, "bw1")

      {:awaiting_input, :alice, %Prompt{id: p1, kind: :pay_mana}, st_p1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, bw1})

      {:ok, st_s1, _} = Engine.handle_action(st_p1, :alice, {:respond, p1, :auto_pay})
      # Resolve Storm trigger (0 copies) and Boltwave 1.
      {_, {:ok, st_after_t1, _}} = pass_both(st_s1)
      {_, {:ok, st_after_bw1, _}} = pass_both(st_after_t1)

      bw2 = obj_id(st_after_bw1, labels, "bw2")

      {:awaiting_input, :alice, %Prompt{id: p2, kind: :pay_mana}, st_p2, _} =
        Engine.handle_action(st_after_bw1, :alice, {:cast_spell, bw2})

      {:ok, st_s2, _} = Engine.handle_action(st_p2, :alice, {:respond, p2, :auto_pay})
      # Resolve Storm trigger (1 untargeted copy), copy, and Boltwave 2.
      {_, {:ok, st_after_t2, _}} = pass_both(st_s2)
      {_, {:ok, st_after_c2, _}} = pass_both(st_after_t2)
      {_, {:ok, st_after_bw2, _}} = pass_both(st_after_c2)

      # Now cast Biogenic Upgrade with 2 targets (cub_a: 2, cub_b: 1).
      upg = obj_id(st_after_bw2, labels, "upg")
      cub_a = obj_id(st_after_bw2, labels, "cub_a")
      cub_b = obj_id(st_after_bw2, labels, "cub_b")
      lions = obj_id(st_after_bw2, labels, "lions")
      bears = obj_id(st_after_bw2, labels, "bears")

      {:awaiting_input, :alice, %Prompt{id: ut_id, kind: :choose_targets}, st_ut, _} =
        Engine.handle_action(st_after_bw2, :alice, {:cast_spell, upg})

      {:awaiting_input, :alice, %Prompt{id: ud_id, kind: :divide_among_targets}, st_ud, _} =
        Engine.handle_action(
          st_ut,
          :alice,
          {:respond, ut_id, [{:object, cub_a}, {:object, cub_b}]}
        )

      {:awaiting_input, :alice, %Prompt{id: up_id, kind: :pay_mana}, st_up, _} =
        Engine.handle_action(
          st_ud,
          :alice,
          {:respond, ud_id, %{{:object, cub_a} => 2, {:object, cub_b} => 1}}
        )

      {:ok, st_u_stack, _} = Engine.handle_action(st_up, :alice, {:respond, up_id, :auto_pay})

      # Resolve Storm trigger -> Copy 1 :choose_new_targets prompt.
      {st_b1,
       {:awaiting_input, :alice, %Prompt{id: c1_id, kind: :choose_new_targets}, st_c1, ev_c1}} =
        pass_both(st_u_stack)

      assert :ok = Checks.check_transition(st_b1, st_c1, ev_c1)
      [slot1] = Projection.for_player(st_c1, :alice).pending_prompt.options.slots
      assert slot1.spec.description == "two target creatures"
      assert slot1.spec.divide == nil
      assert slot1.current == [{:object, cub_a}, {:object, cub_b}]
      assert slot1.kept_division == [2, 1]
      assert_waiting_view(st_c1, :bob, :alice, :choose_new_targets)

      # Retarget Copy 1 to [lions, bears] -> immediately prompts for Copy 2!
      {:awaiting_input, :alice, %Prompt{id: c2_id, kind: :choose_new_targets}, st_c2, ev_c2} =
        Engine.handle_action(
          st_c1,
          :alice,
          {:respond, c1_id, [{:object, lions}, {:object, bears}]}
        )

      assert :ok = Checks.check_transition(st_c1, st_c2, ev_c2)
      [slot2] = Projection.for_player(st_c2, :alice).pending_prompt.options.slots
      assert slot2.spec.description == "two target creatures"
      assert slot2.spec.divide == nil
      assert slot2.current == [{:object, cub_a}, {:object, cub_b}]
      assert slot2.kept_division == [2, 1]
      assert_waiting_view(st_c2, :bob, :alice, :choose_new_targets)

      # Keep Copy 2's targets -> stack now has Copy 2 (top), Copy 1, Original.
      {:ok, st_all_stacked, ev_c2_done} =
        Engine.handle_action(st_c2, :alice, {:respond, c2_id, :keep})

      assert :ok = Checks.check_transition(st_c2, st_all_stacked, ev_c2_done)
      assert length(Projection.for_player(st_all_stacked, :alice).stack) == 3
    end
  end

  # --- 5. Unit Edge Cases & Check 5 / Checks Negative Tests ---

  describe "5. Formatter edge cases, Targeting.slot_kept_division/3, and Check 5 negative cases" do
    test "Descriptions.format_target_spec/3 handles divide: :x with X=0, lower-bound tightening, and retarget constraint suppression" do
      div_x = %TargetSpec{
        id: :t1,
        filter: {:and, [:permanent, {:type, :creature}]},
        count: {:range, 1, :infinity},
        divide: :x
      }

      assert {:ok, %{description: "zero target creatures", min: 0, max: 0, divide: nil}} =
               Descriptions.format_target_spec(div_x, {0, 0}, %{x_value: 0})

      up_to_two = %TargetSpec{
        id: :t1,
        filter: {:and, [:permanent, {:type, :creature}]},
        count: {:up_to, 2}
      }

      assert {:ok, %{description: "one or two target creatures", min: 1, max: 2}} =
               Descriptions.format_target_spec(up_to_two, {1, 2}, %{})

      assert {:ok, %{description: "target creature", min: 1, max: 1}} =
               Descriptions.format_target_spec(up_to_two, {1, 1}, %{})

      # Defensive: min_n > spec_max does not crash range formatting.
      assert {:ok, %{description: "three or four target creatures", min: 3, max: 4}} =
               Descriptions.format_target_spec(up_to_two, {3, 4}, %{})

      same_gy = %TargetSpec{
        id: :t1,
        filter: {:and, [:card, {:in_zone, :graveyard}]},
        count: {:up_to, 2},
        constraint: :same_zone
      }

      assert {:ok,
              %{
                description: "target card in a graveyard",
                min: 1,
                max: 1,
                constraint: nil,
                divide: nil
              }} = Descriptions.format_target_spec(same_gy, {1, 1}, %{retarget?: true})

      assert {:ok,
              %{
                description: "two target cards in the same graveyard",
                min: 2,
                max: 2,
                constraint: :same_zone,
                divide: nil
              }} = Descriptions.format_target_spec(same_gy, {2, 2}, %{retarget?: true})
    end

    test "format_target_spec/3 agrees with Check 5 for divided up_to/range, missing x_value, min_n < spec_min, and {:range, 0, 0}" do
      creature_filter = {:and, [:permanent, {:type, :creature}]}

      # Divided {:up_to, 2} and {:range, 0, 2} under CR 601.2d ({1, 2}): must NOT say "up to two".
      for count <- [{:up_to, 2}, {:range, 0, 2}] do
        spec = %TargetSpec{id: :t1, filter: creature_filter, count: count, divide: 3}

        assert {:ok,
                %{description: "one or two target creatures", min: 1, max: 2, divide: 3} = proj} =
                 Descriptions.format_target_spec(spec, {1, 2}, %{})

        assert :ok =
                 PlainDataCheck.check_projection(
                   %{pending_prompt: %{kind: :choose_targets, options: %{spec: proj}}},
                   :alice
                 )
      end

      # divide: :x without :x_value and non-zero bounds keeps "one or more", not "zero".
      div_x = %TargetSpec{
        id: :t1,
        filter: creature_filter,
        count: {:range, 1, :infinity},
        divide: :x
      }

      assert {:ok,
              %{description: "one or more target creatures", min: 1, max: 3, divide: nil} = proj_x} =
               Descriptions.format_target_spec(div_x, {1, 3}, %{})

      assert :ok =
               PlainDataCheck.check_projection(
                 %{pending_prompt: %{kind: :choose_targets, options: %{spec: proj_x}}},
                 :alice
               )

      # min_n < spec_min tightens to match min_n.
      two_spec = %TargetSpec{id: :t1, filter: creature_filter, count: 2}

      assert {:ok, %{description: "one or two target creatures", min: 1, max: 2} = proj_two} =
               Descriptions.format_target_spec(two_spec, {1, 2}, %{})

      assert :ok =
               PlainDataCheck.check_projection(
                 %{pending_prompt: %{kind: :choose_targets, options: %{spec: proj_two}}},
                 :alice
               )

      # {:range, 0, 0} formats cleanly as "zero ..." instead of crashing via {:up_to, 0}.
      zero_any = %TargetSpec{id: :t1, filter: :any_target, count: {:range, 0, 0}}
      zero_cre = %TargetSpec{id: :t1, filter: creature_filter, count: {:range, 0, 0}}

      assert {:ok, %{description: "zero targets", min: 0, max: 0} = proj_za} =
               Descriptions.format_target_spec(zero_any, {0, 0}, %{})

      assert {:ok, %{description: "zero target creatures", min: 0, max: 0} = proj_zc} =
               Descriptions.format_target_spec(zero_cre, {0, 0}, %{})

      for p <- [proj_za, proj_zc] do
        assert :ok =
                 PlainDataCheck.check_projection(
                   %{pending_prompt: %{kind: :choose_targets, options: %{spec: p}}},
                   :alice
                 )
      end
    end

    test "Targeting.slot_kept_division/3 returns nil for empty/improper current and extracts shares in current order" do
      divs = %{t1: %{{:object, 10} => 2, {:object, 11} => 1}}
      assert Targeting.slot_kept_division(divs, :t1, [{:object, 10}, {:object, 11}]) == [2, 1]
      assert Targeting.slot_kept_division(divs, :t1, [{:object, 11}, {:object, 10}]) == [1, 2]
      assert Targeting.slot_kept_division(divs, :t1, []) == nil
      assert Targeting.slot_kept_division(divs, :t1, [{:object, 10} | :bad]) == nil
      assert Targeting.slot_kept_division(divs, :t2, [{:object, 10}]) == nil
      assert Targeting.slot_kept_division(nil, :t1, [{:object, 10}]) == nil
    end

    test "PlainDataCheck rejects phrase/bounds mismatches, non-idiomatic 'one target', empty slots, offered divide, 1-target constraint, and bad kept_division" do
      assert :error = PlainDataCheck.parse_target_phrase_bounds("one target creature", nil)

      assert {:ok, {1, 1}} =
               PlainDataCheck.parse_target_phrase_bounds(
                 "another target creature you control",
                 nil
               )

      # Mismatched :choose_targets phrase vs bounds
      assert {:fail, _} =
               PlainDataCheck.check_projection(
                 %{
                   pending_prompt: %{
                     kind: :choose_targets,
                     options: %{
                       spec: %{
                         id: :t1,
                         description: "one, two, or three target creatures",
                         min: 2,
                         max: 2,
                         constraint: nil,
                         divide: 3
                       }
                     }
                   }
                 },
                 :alice
               )

      # Empty options.slots on retarget prompt
      assert {:fail, _} =
               PlainDataCheck.check_projection(
                 %{pending_prompt: %{kind: :choose_new_targets, options: %{slots: []}}},
                 :alice
               )

      # Offered divide on retarget slot
      assert {:fail, _} =
               PlainDataCheck.check_projection(
                 %{
                   pending_prompt: %{
                     kind: :choose_new_targets,
                     options: %{
                       slots: [
                         %{
                           slot_id: :t1,
                           current: [{:object, 1}],
                           kept_division: [3],
                           spec: %{
                             id: :t1,
                             description: "target creature",
                             min: 1,
                             max: 1,
                             constraint: nil,
                             divide: 3
                           }
                         }
                       ]
                     }
                   }
                 },
                 :alice
               )

      # Range phrase on 1-target retarget slot
      assert {:fail, _} =
               PlainDataCheck.check_projection(
                 %{
                   pending_prompt: %{
                     kind: :retarget_stack_object,
                     options: %{
                       slots: [
                         %{
                           slot_id: :t1,
                           current: [{:object, 1}],
                           kept_division: nil,
                           spec: %{
                             id: :t1,
                             description: "one, two, or three target creatures",
                             min: 1,
                             max: 1,
                             constraint: nil,
                             divide: nil
                           }
                         }
                       ]
                     }
                   }
                 },
                 :alice
               )

      # Pairwise constraint retained on 1-target retarget slot
      assert {:fail, _} =
               PlainDataCheck.check_projection(
                 %{
                   pending_prompt: %{
                     kind: :retarget_stack_object,
                     options: %{
                       slots: [
                         %{
                           slot_id: :t1,
                           current: [{:object, 1}],
                           kept_division: nil,
                           spec: %{
                             id: :t1,
                             description: "target card in a graveyard",
                             min: 1,
                             max: 1,
                             constraint: :same_zone,
                             divide: nil
                           }
                         }
                       ]
                     }
                   }
                 },
                 :alice
               )

      # Malformed kept_division (wrong length / zero share / missing key)
      for bad_slot <- [
            %{
              slot_id: :t1,
              current: [{:object, 1}, {:object, 2}],
              spec: %{
                id: :t1,
                description: "two target creatures",
                min: 2,
                max: 2,
                constraint: nil,
                divide: nil
              }
            },
            %{
              slot_id: :t1,
              current: [{:object, 1}, {:object, 2}],
              kept_division: [3],
              spec: %{
                id: :t1,
                description: "two target creatures",
                min: 2,
                max: 2,
                constraint: nil,
                divide: nil
              }
            },
            %{
              slot_id: :t1,
              current: [{:object, 1}, {:object, 2}],
              kept_division: [2, 0],
              spec: %{
                id: :t1,
                description: "two target creatures",
                min: 2,
                max: 2,
                constraint: nil,
                divide: nil
              }
            }
          ] do
        assert {:fail, _} =
                 PlainDataCheck.check_projection(
                   %{pending_prompt: %{kind: :choose_new_targets, options: %{slots: [bad_slot]}}},
                   :alice
                 )
      end
    end

    test "Checks.check_state_invariants/2 catches dropped or misordered kept_division against copy.stack_data.divisions",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"cub_a" => "Bear Cub"},
                %{"cub_b" => "Bear Cub"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"},
                %{"f3" => "Forest"},
                %{"f4" => "Forest"},
                %{"f5" => "Forest"},
                %{"f6" => "Forest"}
              ],
              "hand" => [%{"teach" => "Teach by Example"}, %{"upg" => "Biogenic Upgrade"}]
            },
            "bob" => %{}
          },
          store
        )

      st_after_teach = cast_and_resolve_teach(state, labels)
      upg_oid = obj_id(st_after_teach, labels, "upg")
      cub_a = obj_id(st_after_teach, labels, "cub_a")
      cub_b = obj_id(st_after_teach, labels, "cub_b")

      {:awaiting_input, :alice, %Prompt{id: t_id}, st_t, _} =
        Engine.handle_action(st_after_teach, :alice, {:cast_spell, upg_oid})

      {:awaiting_input, :alice, %Prompt{id: d_id}, st_d, _} =
        Engine.handle_action(st_t, :alice, {:respond, t_id, [{:object, cub_a}, {:object, cub_b}]})

      {:awaiting_input, :alice, %Prompt{id: p_id}, st_p, _} =
        Engine.handle_action(
          st_d,
          :alice,
          {:respond, d_id, %{{:object, cub_a} => 2, {:object, cub_b} => 1}}
        )

      {:ok, st_stack, _} = Engine.handle_action(st_p, :alice, {:respond, p_id, :auto_pay})

      {_st_p1, {:awaiting_input, :alice, %Prompt{kind: :choose_new_targets}, st_cnt, _}} =
        pass_both(st_stack)

      assert :ok = Checks.check_state_invariants(st_cnt)

      # Corrupt the slot's kept_division to nil (dropped) or [1, 2] (misordered):
      # Checks.check_state_invariants/2 MUST catch both!
      for bad_div <- [nil, [1, 2]] do
        corrupted_state =
          update_in(st_cnt.pending_prompt.options.slots, fn [slot] ->
            [%{slot | kept_division: bad_div}]
          end)

        assert {:fail, msg} = Checks.check_state_invariants(corrupted_state)
        assert msg =~ "kept_division"
      end

      # Also catch dropped or incomplete/non-positive copy.stack_data.divisions even when
      # the slot's kept_division is nil (preventing silent agreement on a broken copy).
      {mod, fun, meta} = st_cnt.pending_prompt.continuation

      for {bad_sd_divs, expected_msg} <- [
            {%{}, "missing stack_data.divisions"},
            {%{t1: %{{:object, cub_a} => 2}}, "incomplete or non-positive"},
            {%{t1: %{{:object, cub_a} => 2, {:object, cub_b} => 0}}, "incomplete or non-positive"}
          ] do
        bad_meta = put_in(meta.copy.stack_data.divisions, bad_sd_divs)

        bad_prompt =
          st_cnt.pending_prompt
          |> Map.put(:continuation, {mod, fun, bad_meta})
          |> update_in([Access.key!(:options), :slots], fn [slot] ->
            [%{slot | kept_division: nil}]
          end)

        assert {:fail, msg} =
                 Checks.check_state_invariants(%{st_cnt | pending_prompt: bad_prompt})

        assert msg =~ "kept_division"
        assert msg =~ expected_msg
      end
    end
  end

  # --- 6. Batch G Audit Fixes (F1–F4) ---

  describe "6. Batch G audit fixes (F1–F4)" do
    test "F1: 3-player concession during :choose_new_targets refreshes legal_targets (departed + newly legal)",
         %{store: store} do
      card = fn name ->
        {:ok, defn} = CardStore.fetch_by_name(store, name)
        defn
      end

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :charlie],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 77,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [
                %{label: :alice_angel, card_def: card.("Serra Angel")},
                %{label: :m1, card_def: card.("Mountain")},
                %{label: :m2, card_def: card.("Mountain")},
                %{label: :p1, card_def: card.("Plains")},
                %{label: :p2, card_def: card.("Plains")}
              ],
              hand: [
                %{label: :teach, card_def: card.("Teach by Example")},
                %{label: :destroy_evil, card_def: card.("Destroy Evil")}
              ]
            },
            bob: %{
              name: "Bob",
              life: 20,
              battlefield: [
                %{label: :bob_angel, card_def: card.("Serra Angel")}
              ]
            },
            charlie: %{
              name: "Charlie",
              life: 20,
              battlefield: [
                %{label: :charlie_angel, card_def: card.("Serra Angel")},
                %{label: :charlie_wp, card_def: card.("Witness Protection")}
              ]
            }
          }
        })

      bob_angel_setup = obj_id(state, labels, :bob_angel)
      wp_oid = obj_id(state, labels, :charlie_wp)
      state = put_in(state.objects[wp_oid].attached_to, bob_angel_setup)

      pass_all = fn st ->
        Enum.reduce_while(1..10, st, fn _, cur ->
          pid = Projection.omniscient(cur).priority_player_id

          case Engine.handle_action(cur, pid, :pass_priority) do
            {:ok, next_st, _} ->
              if Projection.omniscient(next_st).stack == Projection.omniscient(cur).stack do
                {:cont, next_st}
              else
                {:halt, {:ok, next_st}}
              end

            {:awaiting_input, _, _, _, _} = await ->
              {:halt, await}
          end
        end)
      end

      # Alice resolves Teach by Example in the 3-player game.
      teach_oid = obj_id(state, labels, :teach)

      {:awaiting_input, :alice, %Prompt{id: h_id, kind: :choose_hybrid}, st_h, _} =
        Engine.handle_action(state, :alice, {:cast_spell, teach_oid})

      {:awaiting_input, :alice, %Prompt{id: tp_id, kind: :pay_mana}, st_tp, _} =
        Engine.handle_action(st_h, :alice, {:respond, h_id, %{R: 2}})

      {:ok, st_teach_stack, _} =
        Engine.handle_action(st_tp, :alice, {:respond, tp_id, :auto_pay})

      {:ok, st_after_teach} = pass_all.(st_teach_stack)

      # Alice casts Destroy Evil (mode 1: destroy target creature with toughness 4 or greater)
      # targeting her own Serra Angel. Bob's Serra Angel is currently a 1/1 under Charlie's
      # Witness Protection, so only Alice's and Charlie's Serra Angels are legal targets.
      de_oid = obj_id(st_after_teach, labels, :destroy_evil)
      alice_angel = obj_id(st_after_teach, labels, :alice_angel)
      bob_angel = obj_id(st_after_teach, labels, :bob_angel)
      charlie_angel = obj_id(st_after_teach, labels, :charlie_angel)

      {:awaiting_input, :alice, %Prompt{id: m_id, kind: :choose_modes}, st_m, _} =
        Engine.handle_action(st_after_teach, :alice, {:cast_spell, de_oid})

      {:awaiting_input, :alice, %Prompt{id: t_id, kind: :choose_targets}, st_t, _} =
        Engine.handle_action(st_m, :alice, {:respond, m_id, [1]})

      {:awaiting_input, :alice, %Prompt{id: p_id, kind: :pay_mana}, st_p, _} =
        Engine.handle_action(st_t, :alice, {:respond, t_id, [{:object, alice_angel}]})

      {:ok, st_de_stack, _} = Engine.handle_action(st_p, :alice, {:respond, p_id, :auto_pay})

      # Resolve Teach by Example's delayed trigger -> :choose_new_targets prompt for Alice.
      {:awaiting_input, :alice, %Prompt{id: cnt_id, kind: :choose_new_targets}, st_cnt, _} =
        pass_all.(st_de_stack)

      [slot_before] = Projection.for_player(st_cnt, :alice).pending_prompt.options.slots
      assert {:object, charlie_angel} in slot_before.legal_targets
      refute {:object, bob_angel} in slot_before.legal_targets
      assert slot_before.current == [{:object, alice_angel}]
      assert slot_before.kept_division == nil

      # Charlie concedes while Alice is answering :choose_new_targets!
      # CR 800.4a: Charlie's Serra Angel AND Witness Protection leave immediately.
      {:awaiting_input, :alice, %Prompt{id: ^cnt_id, kind: :choose_new_targets}, st_after_conc,
       ev_conc} = Engine.handle_action(st_cnt, :charlie, :concede)

      assert :ok = Checks.check_transition(st_cnt, st_after_conc, ev_conc)

      [slot_after] = Projection.for_player(st_after_conc, :alice).pending_prompt.options.slots
      assert slot_after.current == [{:object, alice_angel}]
      assert slot_after.kept_division == nil
      refute {:object, charlie_angel} in slot_after.legal_targets
      assert {:object, bob_angel} in slot_after.legal_targets

      # Submitting the departed creature is rejected; retargeting to Bob's newly-4/4 Angel succeeds!
      assert {:error, {:illegal_new_target, _}} =
               Engine.handle_action(
                 st_after_conc,
                 :alice,
                 {:respond, cnt_id, [{:object, charlie_angel}]}
               )

      {:ok, st_copied, ev_copied} =
        Engine.handle_action(st_after_conc, :alice, {:respond, cnt_id, [{:object, bob_angel}]})

      assert :ok = Checks.check_transition(st_after_conc, st_copied, ev_copied)
      {_st_p, {:ok, st_after_copy, _}} = pass_both(st_copied)
      refute bob_angel in Projection.omniscient(st_after_copy).battlefield
    end

    test "F1: 3-player concession during :choose_new_targets preserves current and kept_division [2, 1]",
         %{store: store} do
      card = fn name ->
        {:ok, defn} = CardStore.fetch_by_name(store, name)
        defn
      end

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :charlie],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 78,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [
                %{label: :a_cub, card_def: card.("Bear Cub")},
                %{label: :m1, card_def: card.("Mountain")},
                %{label: :m2, card_def: card.("Mountain")},
                %{label: :f1, card_def: card.("Forest")},
                %{label: :f2, card_def: card.("Forest")},
                %{label: :f3, card_def: card.("Forest")},
                %{label: :f4, card_def: card.("Forest")},
                %{label: :f5, card_def: card.("Forest")},
                %{label: :f6, card_def: card.("Forest")}
              ],
              hand: [
                %{label: :teach, card_def: card.("Teach by Example")},
                %{label: :upg, card_def: card.("Biogenic Upgrade")}
              ]
            },
            bob: %{
              name: "Bob",
              life: 20,
              battlefield: [%{label: :b_cub, card_def: card.("Bear Cub")}]
            },
            charlie: %{
              name: "Charlie",
              life: 20,
              battlefield: [%{label: :c_cub, card_def: card.("Bear Cub")}]
            }
          }
        })

      pass_all = fn st ->
        Enum.reduce_while(1..10, st, fn _, cur ->
          pid = Projection.omniscient(cur).priority_player_id

          case Engine.handle_action(cur, pid, :pass_priority) do
            {:ok, next_st, _} ->
              if Projection.omniscient(next_st).stack == Projection.omniscient(cur).stack do
                {:cont, next_st}
              else
                {:halt, {:ok, next_st}}
              end

            {:awaiting_input, _, _, _, _} = await ->
              {:halt, await}
          end
        end)
      end

      teach_oid = obj_id(state, labels, :teach)

      {:awaiting_input, :alice, %Prompt{id: h_id}, st_h, _} =
        Engine.handle_action(state, :alice, {:cast_spell, teach_oid})

      {:awaiting_input, :alice, %Prompt{id: tp_id}, st_tp, _} =
        Engine.handle_action(st_h, :alice, {:respond, h_id, %{R: 2}})

      {:ok, st_teach_stack, _} =
        Engine.handle_action(st_tp, :alice, {:respond, tp_id, :auto_pay})

      {:ok, st_after_teach} = pass_all.(st_teach_stack)

      upg_oid = obj_id(st_after_teach, labels, :upg)
      a_cub = obj_id(st_after_teach, labels, :a_cub)
      b_cub = obj_id(st_after_teach, labels, :b_cub)
      c_cub = obj_id(st_after_teach, labels, :c_cub)

      {:awaiting_input, :alice, %Prompt{id: t_id}, st_t, _} =
        Engine.handle_action(st_after_teach, :alice, {:cast_spell, upg_oid})

      {:awaiting_input, :alice, %Prompt{id: d_id}, st_d, _} =
        Engine.handle_action(st_t, :alice, {:respond, t_id, [{:object, a_cub}, {:object, b_cub}]})

      {:awaiting_input, :alice, %Prompt{id: p_id}, st_p, _} =
        Engine.handle_action(
          st_d,
          :alice,
          {:respond, d_id, %{{:object, a_cub} => 2, {:object, b_cub} => 1}}
        )

      {:ok, st_upg_stack, _} = Engine.handle_action(st_p, :alice, {:respond, p_id, :auto_pay})

      {:awaiting_input, :alice, %Prompt{id: cnt_id, kind: :choose_new_targets}, st_cnt, _} =
        pass_all.(st_upg_stack)

      {:awaiting_input, :alice, %Prompt{id: ^cnt_id, kind: :choose_new_targets}, st_after_conc,
       ev_conc} = Engine.handle_action(st_cnt, :charlie, :concede)

      assert :ok = Checks.check_transition(st_cnt, st_after_conc, ev_conc)

      [slot] = Projection.for_player(st_after_conc, :alice).pending_prompt.options.slots
      assert slot.current == [{:object, a_cub}, {:object, b_cub}]
      assert slot.kept_division == [2, 1]
      refute {:object, c_cub} in slot.legal_targets
      assert {:object, a_cub} in slot.legal_targets
      assert {:object, b_cub} in slot.legal_targets
    end

    test "F1: 3-player concession during triggered :choose_targets refreshes legal_targets and max_targets",
         %{store: store} do
      card = fn name ->
        {:ok, defn} = CardStore.fetch_by_name(store, name)
        defn
      end

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :charlie],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 79,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [
                %{label: :s1, card_def: card.("Swamp")},
                %{label: :s2, card_def: card.("Swamp")},
                %{label: :s3, card_def: card.("Swamp")},
                %{label: :s4, card_def: card.("Swamp")}
              ],
              graveyard: [%{label: :a_gy, card_def: card.("Plains")}],
              hand: [%{label: :zombie, card_def: card.("Soul-Shackled Zombie")}]
            },
            bob: %{name: "Bob", life: 20},
            charlie: %{
              name: "Charlie",
              life: 20,
              graveyard: [
                %{label: :c_gy1, card_def: card.("Bear Cub")},
                %{label: :c_gy2, card_def: card.("Grizzly Bears")}
              ]
            }
          }
        })

      pass_all = fn st ->
        Enum.reduce_while(1..10, st, fn _, cur ->
          pid = Projection.omniscient(cur).priority_player_id

          case Engine.handle_action(cur, pid, :pass_priority) do
            {:ok, next_st, _} -> {:cont, next_st}
            {:awaiting_input, _, _, _, _} = await -> {:halt, await}
          end
        end)
      end

      zombie_oid = obj_id(state, labels, :zombie)
      a_gy = obj_id(state, labels, :a_gy)
      c_gy1 = obj_id(state, labels, :c_gy1)
      c_gy2 = obj_id(state, labels, :c_gy2)

      {:awaiting_input, :alice, %Prompt{id: zp_id}, st_zp, _} =
        Engine.handle_action(state, :alice, {:cast_spell, zombie_oid})

      {:ok, st_z_stack, _} = Engine.handle_action(st_zp, :alice, {:respond, zp_id, :auto_pay})

      {:awaiting_input, :alice, %Prompt{id: zt_id, kind: :choose_targets}, st_zt, _} =
        pass_all.(st_z_stack)

      opts_before = Projection.for_player(st_zt, :alice).pending_prompt.options
      assert {:object, c_gy1} in opts_before.legal_targets
      assert {:object, c_gy2} in opts_before.legal_targets
      assert opts_before.max_targets == 2

      # Charlie concedes: Charlie's 2 graveyard cards leave immediately, leaving only Alice's 1 card.
      {:awaiting_input, :alice, %Prompt{id: ^zt_id, kind: :choose_targets}, st_after_conc,
       ev_conc} = Engine.handle_action(st_zt, :charlie, :concede)

      assert :ok = Checks.check_transition(st_zt, st_after_conc, ev_conc)
      opts_after = Projection.for_player(st_after_conc, :alice).pending_prompt.options
      assert opts_after.legal_targets == [{:object, a_gy}]
      assert opts_after.min_targets == 0
      assert opts_after.max_targets == 1
      assert opts_after.spec.max == 1
      assert opts_after.spec.description == "up to two target cards in the same graveyard"
    end

    test "F2: validate_changed_targets/5 and slot_targets_changed?/3 agree under permutations",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"a_cub" => "Bear Cub"}, %{"lions" => "Savannah Lions"}]
            },
            "bob" => %{
              "battlefield" => [%{"b_cub" => "Bear Cub"}, %{"hex_b" => "Bear Cub"}],
              "hand" => []
            }
          },
          store
        )

      a_cub = obj_id(state, labels, "a_cub")
      b_cub = obj_id(state, labels, "b_cub")
      lions = obj_id(state, labels, "lions")

      # Undivided downstream slot referencing :t1 via {:not_in_slot, :t1} (like Drakuseth).
      t2_undivided = %TargetSpec{
        id: :t2,
        filter: {:and, [:any_target, {:not_in_slot, :t1}]},
        count: {:up_to, 2},
        divide: nil
      }

      ctx_t1_changed_to_bcub = %{
        controller_id: :alice,
        source_object_id: nil,
        stack_object_id: nil,
        chosen_targets: %{t1: [{:object, b_cub}], t2: [{:player, :bob}, {:object, b_cub}]},
        changed_slots: MapSet.new([:t1])
      }

      # Reordering undivided t2 from [b_cub, bob] -> [bob, b_cub] MUST NOT bypass {:not_in_slot, :t1}!
      assert {:error, {:new_target_invalidates_unchanged_target, _}} =
               Targeting.validate_changed_targets(
                 state,
                 t2_undivided,
                 [{:player, :bob}, {:object, b_cub}],
                 [{:object, b_cub}, {:player, :bob}],
                 ctx_t1_changed_to_bcub
               )

      # Keeping t2 in original order [b_cub, bob] is also rejected.
      assert {:error, {:new_target_invalidates_unchanged_target, _}} =
               Targeting.validate_changed_targets(
                 state,
                 t2_undivided,
                 [{:object, b_cub}, {:player, :bob}],
                 [{:object, b_cub}, {:player, :bob}],
                 ctx_t1_changed_to_bcub
               )

      # Changing b_cub to lions produces a legal final set [bob, lions].
      ctx_legal =
        put_in(ctx_t1_changed_to_bcub.chosen_targets.t2, [{:player, :bob}, {:object, lions}])

      assert :ok =
               Targeting.validate_changed_targets(
                 state,
                 t2_undivided,
                 [{:player, :bob}, {:object, lions}],
                 [{:object, b_cub}, {:player, :bob}],
                 ctx_legal
               )

      # Pure permutation of an undivided slot is NOT a change, whereas permutation of a
      # divided slot IS a positional change.
      t1_undivided = %TargetSpec{
        id: :t1,
        filter: {:and, [:permanent, {:type, :creature}]},
        count: 2,
        divide: nil
      }

      t1_divided = %TargetSpec{
        id: :t1,
        filter: {:and, [:permanent, {:type, :creature}]},
        count: {:range, 1, 3},
        divide: 3
      }

      refute Targeting.slot_targets_changed?(
               t1_undivided,
               [{:object, b_cub}, {:object, a_cub}],
               [{:object, a_cub}, {:object, b_cub}]
             )

      assert Targeting.slot_targets_changed?(
               t1_divided,
               [{:object, b_cub}, {:object, a_cub}],
               [{:object, a_cub}, {:object, b_cub}]
             )

      # End-to-end through VM.handle_new_targets: permuting an undivided upstream slot :t1
      # must NOT mark :t1 as changed, so an already-illegal unchanged downstream target in :t2
      # is still allowed per CR 115.7d–e.
      t2_attached = %TargetSpec{
        id: :t2,
        filter: {:and, [:permanent, {:attached_to_slot, :t1}]},
        count: 1,
        divide: nil
      }

      {:ok, spell_def} = CardStore.fetch_by_name(store, "Biogenic Upgrade")

      synthetic_copy = %GameObject{
        object_id: 999_001,
        entity_id: 999_001,
        kind: :copy,
        owner_id: :alice,
        controller_id: :alice,
        zone: :stack,
        timestamp: 1,
        base: spell_def,
        stack_data: %{
          target_specs: [t1_undivided, t2_attached],
          targets: %{
            t1: [{:object, a_cub}, {:object, b_cub}],
            t2: [{:object, lions}]
          },
          effect: []
        }
      }

      slots = [
        %{slot_id: :t1, spec: t1_undivided, current: [{:object, a_cub}, {:object, b_cub}]},
        %{slot_id: :t2, spec: t2_attached, current: [{:object, lions}]}
      ]

      prompt = %Prompt{
        id: 1,
        player_id: :alice,
        kind: :choose_new_targets,
        message: "Choose new targets.",
        options: %{copy_of: "Biogenic Upgrade", slots: slots},
        continuation: {VM, :handle_new_targets, %{}}
      }

      meta = %{
        copy: synthetic_copy,
        slots: slots,
        remaining_copies: 0,
        new_targets?: true,
        frames: [],
        ctx: %{controller_id: :alice, source_object_id: nil},
        env: %{},
        on_complete: nil
      }

      # Permuting :t1 ([b_cub, a_cub]) while leaving detached :t2 ([lions]) unchanged is legal!
      assert {:ok, _next_st, _evs} =
               VM.handle_new_targets(
                 state,
                 prompt,
                 [{:object, b_cub}, {:object, a_cub}, {:object, lions}],
                 meta
               )

      # Divided slot with cross-slot ref: keeping a_cub at position 0 when upstream changed to a_cub
      # MUST fail (unchanged at position 0 is validated against changed :t1).
      t2_div_ref = %TargetSpec{
        id: :t2,
        filter: {:and, [:permanent, {:type, :creature}, {:not_in_slot, :t1}]},
        count: {:range, 1, 3},
        divide: 3
      }

      div_ctx = %{
        controller_id: :alice,
        source_object_id: nil,
        stack_object_id: nil,
        chosen_targets: %{t1: [{:object, a_cub}], t2: [{:object, a_cub}, {:object, lions}]},
        changed_slots: MapSet.new([:t1])
      }

      assert {:error, {:new_target_invalidates_unchanged_target, _}} =
               Targeting.validate_changed_targets(
                 state,
                 t2_div_ref,
                 [{:object, a_cub}, {:object, lions}],
                 [{:object, a_cub}, {:object, b_cub}],
                 div_ctx
               )
    end

    test "F3: format_target_spec/3 suppresses pairwise constraint when count holds at most 1 target" do
      diff_ctrl_up_to_two = %TargetSpec{
        id: :t1,
        filter: {:and, [:permanent, {:type, :creature}]},
        count: {:up_to, 2},
        constraint: :different_controllers
      }

      # Tightened {1, 1}: effective count collapses to 1 -> suppress constraint.
      assert {:ok,
              %{
                description: "target creature",
                min: 1,
                max: 1,
                constraint: nil,
                divide: nil
              } = proj_tight} =
               Descriptions.format_target_spec(diff_ctrl_up_to_two, {1, 1}, %{})

      assert :ok =
               PlainDataCheck.check_projection(
                 %{
                   pending_prompt: %{
                     kind: :choose_targets,
                     options: %{min_targets: 1, max_targets: 1, spec: proj_tight}
                   }
                 },
                 :alice
               )

      # divide: :x with X = 0 -> effective count collapses to 0 -> suppress constraint.
      div_x_constrained = %TargetSpec{
        id: :t1,
        filter: {:and, [:permanent, {:type, :creature}]},
        count: {:range, 1, 2},
        constraint: :different_controllers,
        divide: :x
      }

      assert {:ok,
              %{
                description: "zero target creatures",
                min: 0,
                max: 0,
                constraint: nil,
                divide: nil
              } = proj_zero} =
               Descriptions.format_target_spec(div_x_constrained, {0, 0}, %{x_value: 0})

      assert :ok =
               PlainDataCheck.check_projection(
                 %{
                   pending_prompt: %{
                     kind: :choose_targets,
                     options: %{min_targets: 0, max_targets: 0, spec: proj_zero}
                   }
                 },
                 :alice
               )

      # {:up_to, 1} with pairwise constraint -> holds at most 1 target -> suppress constraint.
      up_to_one_gy = %TargetSpec{
        id: :t1,
        filter: {:and, [:card, {:in_zone, :graveyard}]},
        count: {:up_to, 1},
        constraint: :same_zone
      }

      assert {:ok,
              %{
                description: "up to one target card in a graveyard",
                min: 0,
                max: 1,
                constraint: nil,
                divide: nil
              } = proj_u1} =
               Descriptions.format_target_spec(up_to_one_gy, {0, 1}, %{})

      assert :ok =
               PlainDataCheck.check_projection(
                 %{
                   pending_prompt: %{
                     kind: :choose_targets,
                     options: %{min_targets: 0, max_targets: 1, spec: proj_u1}
                   }
                 },
                 :alice
               )

      # Board-clamped {:up_to, 2} at {0, 1} (e.g. Soul-Shackled Zombie): slot can still hold 2,
      # so Batch F's card phrase and constraint are preserved.
      soul_shackled_spec = %TargetSpec{
        id: :t1,
        filter: {:and, [:card, {:in_zone, :graveyard}]},
        count: {:up_to, 2},
        constraint: :same_zone
      }

      assert {:ok,
              %{
                description: "up to two target cards in the same graveyard",
                min: 0,
                max: 1,
                constraint: :same_zone,
                divide: nil
              } = proj_ssz} =
               Descriptions.format_target_spec(soul_shackled_spec, {0, 1}, %{})

      assert :ok =
               PlainDataCheck.check_projection(
                 %{
                   pending_prompt: %{
                     kind: :choose_targets,
                     options: %{min_targets: 0, max_targets: 1, spec: proj_ssz}
                   }
                 },
                 :alice
               )

      # Negative Check 5: retaining a pairwise constraint on a <= 1 phrase fails.
      assert {:fail, _} =
               PlainDataCheck.check_projection(
                 %{
                   pending_prompt: %{
                     kind: :choose_targets,
                     options: %{
                       min_targets: 1,
                       max_targets: 1,
                       spec: %{proj_tight | constraint: :different_controllers}
                     }
                   }
                 },
                 :alice
               )
    end

    test "F4: Check 5 and Checks enforce choose_targets bounds, slot order, undivided nil, and divide sum",
         %{store: store} do
      # 1. PlainDataCheck :choose_targets spec bounds vs prompt min_targets/max_targets.
      good_choose_proj = %{
        pending_prompt: %{
          kind: :choose_targets,
          options: %{
            min_targets: 0,
            max_targets: 2,
            spec: %{
              id: :t1,
              description: "up to two target creatures",
              min: 0,
              max: 2,
              constraint: nil,
              divide: nil
            }
          }
        }
      }

      assert :ok = PlainDataCheck.check_projection(good_choose_proj, :alice)

      bad_choose_max = put_in(good_choose_proj.pending_prompt.options.spec.max, 1)
      assert {:fail, msg_max} = PlainDataCheck.check_projection(bad_choose_max, :alice)
      assert msg_max =~ "max_targets"

      bad_choose_min =
        good_choose_proj
        |> put_in([:pending_prompt, :options, :min_targets], 1)

      assert {:fail, msg_min} = PlainDataCheck.check_projection(bad_choose_min, :alice)
      assert msg_min =~ "min_targets"

      # 2. Checks.check_state_invariants on divided Biogenic Upgrade copy:
      #    - slot.current order mismatch against sd.targets
      #    - division total mismatch (sum != resolved raw_spec.divide)
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"cub_a" => "Bear Cub"},
                %{"cub_b" => "Bear Cub"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"},
                %{"f3" => "Forest"},
                %{"f4" => "Forest"},
                %{"f5" => "Forest"},
                %{"f6" => "Forest"}
              ],
              "hand" => [%{"teach" => "Teach by Example"}, %{"upg" => "Biogenic Upgrade"}]
            },
            "bob" => %{}
          },
          store
        )

      st_after_teach = cast_and_resolve_teach(state, labels)
      upg_oid = obj_id(st_after_teach, labels, "upg")
      cub_a = obj_id(st_after_teach, labels, "cub_a")
      cub_b = obj_id(st_after_teach, labels, "cub_b")

      {:awaiting_input, :alice, %Prompt{id: t_id}, st_t, _} =
        Engine.handle_action(st_after_teach, :alice, {:cast_spell, upg_oid})

      {:awaiting_input, :alice, %Prompt{id: d_id}, st_d, _} =
        Engine.handle_action(st_t, :alice, {:respond, t_id, [{:object, cub_a}, {:object, cub_b}]})

      {:awaiting_input, :alice, %Prompt{id: p_id}, st_p, _} =
        Engine.handle_action(
          st_d,
          :alice,
          {:respond, d_id, %{{:object, cub_a} => 2, {:object, cub_b} => 1}}
        )

      {:ok, st_stack, _} = Engine.handle_action(st_p, :alice, {:respond, p_id, :auto_pay})

      {_st_p1, {:awaiting_input, :alice, %Prompt{kind: :choose_new_targets}, st_cnt, _}} =
        pass_both(st_stack)

      assert :ok = Checks.check_state_invariants(st_cnt)

      # Reordered slot.current [cub_b, cub_a] (even with matching kept_division [1, 2]) MUST fail
      # because it disagrees with copy.stack_data.targets.t1 ([cub_a, cub_b])!
      reordered_current_state =
        update_in(st_cnt.pending_prompt.options.slots, fn [slot] ->
          [%{slot | current: [{:object, cub_b}, {:object, cub_a}], kept_division: [1, 2]}]
        end)

      assert {:fail, msg_order} = Checks.check_state_invariants(reordered_current_state)
      assert msg_order =~ "do not match stack_data targets"

      # Extra/duplicate slot in options.slots MUST fail!
      extra_slot_state =
        update_in(st_cnt.pending_prompt.options.slots, fn [slot] -> [slot, slot] end)

      assert {:fail, msg_extra} = Checks.check_state_invariants(extra_slot_state)
      assert msg_extra =~ "do not match stack_data targets"

      # Division shares summing to 4 instead of 3 (even if kept_division matches [2, 2]) MUST fail!
      {mod, fun, meta} = st_cnt.pending_prompt.continuation

      bad_sum_meta =
        put_in(meta.copy.stack_data.divisions, %{
          t1: %{{:object, cub_a} => 2, {:object, cub_b} => 2}
        })

      bad_sum_prompt =
        st_cnt.pending_prompt
        |> Map.put(:continuation, {mod, fun, bad_sum_meta})
        |> update_in([Access.key!(:options), :slots], fn [slot] ->
          [%{slot | kept_division: [2, 2]}]
        end)

      assert {:fail, msg_sum} =
               Checks.check_state_invariants(%{st_cnt | pending_prompt: bad_sum_prompt})

      assert msg_sum =~ "sum to 4, expected divide total 3"

      # 3. Undivided copy (Burst Lightning) with a stray stack_data.divisions entry MUST fail!
      {st_bl0, labels_bl} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"}
              ],
              "hand" => [%{"teach" => "Teach by Example"}, %{"burst" => "Burst Lightning"}]
            },
            "bob" => %{}
          },
          store
        )

      st_bl_teach = cast_and_resolve_teach(st_bl0, labels_bl)
      burst_oid = obj_id(st_bl_teach, labels_bl, "burst")

      {:awaiting_input, :alice, %Prompt{id: bk_id}, st_bk, _} =
        Engine.handle_action(st_bl_teach, :alice, {:cast_spell, burst_oid})

      {:awaiting_input, :alice, %Prompt{id: bt_id}, st_bt, _} =
        Engine.handle_action(st_bk, :alice, {:respond, bk_id, false})

      {:awaiting_input, :alice, %Prompt{id: bp_id}, st_bp, _} =
        Engine.handle_action(st_bt, :alice, {:respond, bt_id, [{:player, :bob}]})

      {:ok, st_bl_stack, _} = Engine.handle_action(st_bp, :alice, {:respond, bp_id, :auto_pay})

      {_st_p2, {:awaiting_input, :alice, %Prompt{kind: :choose_new_targets}, st_bl_cnt, _}} =
        pass_both(st_bl_stack)

      assert :ok = Checks.check_state_invariants(st_bl_cnt)

      {bl_mod, bl_fun, bl_meta} = st_bl_cnt.pending_prompt.continuation

      stray_div_meta =
        update_in(
          bl_meta.copy.stack_data,
          &Map.put(&1, :divisions, %{t1: %{{:player, :bob} => 2}})
        )

      for bad_kept <- [[2], nil] do
        stray_prompt =
          st_bl_cnt.pending_prompt
          |> Map.put(:continuation, {bl_mod, bl_fun, stray_div_meta})
          |> update_in([Access.key!(:options), :slots], fn [slot] ->
            [%{slot | kept_division: bad_kept}]
          end)

        assert {:fail, msg_stray} =
                 Checks.check_state_invariants(%{st_bl_cnt | pending_prompt: stray_prompt})

        assert msg_stray =~ "undivided target spec has unexpected stack_data.divisions"
      end
    end
  end
end
