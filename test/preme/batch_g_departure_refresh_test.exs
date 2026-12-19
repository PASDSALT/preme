defmodule Preme.BatchGDepartureRefreshTest do
  @moduledoc """
  3-player CR 800.4a / D17 departure-refresh tests covering every
  `handle_other_player_departed/5` clause added alongside Batch G:
  - `Preme.Triggers`: `:handle_trigger_choose_modes` (including
    `unique_modes_per_object?: true`), `:handle_order_triggers`,
    `:handle_trigger_divide_among_targets`
  - `Preme.SBA`: `:handle_legend_rule` (active group, queued groups,
    `legendary_permanent_for?` + name check, and `handle_player_departed/5`)
  - `Preme.Effects.VM`: `:handle_choose_cast_from_exile`,
    `:handle_choose_objects_to_play`
  - `Preme.Effects.LibraryActions`: `:handle_choose_pile`
  """
  use ExUnit.Case, async: true

  alias Preme.CardStore
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.Events
  alias Preme.ModeSpec
  alias Preme.Oracle.Checks
  alias Preme.PendingTrigger
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.SBA
  alias Preme.TargetSpec
  alias Preme.TestCardStore
  alias Preme.Triggers

  setup_all do
    %{store: TestCardStore.default!()}
  end

  defp card_def(store, name) do
    {:ok, defn} = CardStore.fetch_by_name(store, name)
    defn
  end

  defp obj_id(state, labels, label) do
    eid = Map.fetch!(labels, label)
    Projection.omniscient(state).entity_to_object |> Map.fetch!(eid)
  end

  defp pass_until_prompt_or_stack_change(state) do
    start_stack = Projection.omniscient(state).stack
    do_pass_until(state, start_stack, 12)
  end

  defp do_pass_until(cur, start_stack, remaining) when remaining > 0 do
    pid = Projection.omniscient(cur).priority_player_id

    case Engine.handle_action(cur, pid, :pass_priority) do
      {:ok, next_st, _} ->
        if Projection.omniscient(next_st).stack == start_stack do
          do_pass_until(next_st, start_stack, remaining - 1)
        else
          {:ok, next_st}
        end

      {:awaiting_input, _, _, _, _} = await ->
        await
    end
  end

  @doc false
  def on_test_complete(state, _ctx, events), do: {:ok, state, events}

  @doc false
  def on_test_complete(state, _ctx, events, _applied?), do: {:ok, state, events}

  # --- 1. Triggers: :handle_trigger_choose_modes (Finding 1) ---

  describe "1. Triggers :handle_trigger_choose_modes with unique_modes_per_object?: true" do
    test "conceding player never re-enables already-chosen modes and removes trigger when no unchosen mode remains satisfiable",
         %{store: store} do
      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :charlie],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 101,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [%{label: :pact, card_def: card_def(store, "Demonic Pact")}]
            },
            bob: %{name: "Bob", life: 20},
            charlie: %{
              name: "Charlie",
              life: 20,
              battlefield: [%{label: :c_cub, card_def: card_def(store, "Bear Cub")}]
            }
          }
        })

      pact_oid = obj_id(state, labels, :pact)
      pact_eid = Map.fetch!(labels, :pact)

      # Record mode 1 as already chosen on the source permanent.
      state = put_in(state.objects[pact_oid].chosen_modes, %{{:line, 1} => MapSet.new([1])})

      m1 = %ModeSpec{
        id: 1,
        label: "Gain 1 life",
        targets: [],
        effect: {:change_life, :gain, :controller, 1}
      }

      m2 = %ModeSpec{
        id: 2,
        label: "Deal 2 damage to target creature",
        targets: [
          %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
        ],
        effect: {:deal_damage, {:slot, :t1}, 2}
      }

      m3 = %ModeSpec{
        id: 3,
        label: "Draw a card",
        targets: [],
        effect: {:draw, :controller, 1}
      }

      # Case A: Mode 1 already chosen, mode 2 targets Charlie's sole creature, mode 3 untargeted.
      trig_a = %PendingTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: pact_oid,
        source_entity_id: pact_eid,
        source_name: "Demonic Pact",
        ability_id: {:line, 1},
        line: 1,
        event: :upkeep,
        filter: :self,
        mode_count: 1,
        unique_modes: %{per_object?: true, prior_chosen: MapSet.new()},
        modes: [m1, m2, m3]
      }

      {:awaiting_input, :alice, %Prompt{id: pm_a, kind: :choose_modes, options: opts_a_before},
       st_a, _} =
        Triggers.flush_pending(
          %{state | pending_triggers: [trig_a]},
          [],
          {__MODULE__, :on_test_complete, %{}}
        )

      assert Enum.sort(opts_a_before.legal_modes) == [2, 3]

      # Charlie concedes: mode 2 loses its sole creature target; mode 1 MUST stay excluded!
      {:awaiting_input, :alice, %Prompt{id: ^pm_a, kind: :choose_modes, options: opts_a_after},
       st_a_after, _} = Engine.handle_action(st_a, :charlie, :concede)

      assert opts_a_after.legal_modes == [3]
      assert {:error, _} = Engine.handle_action(st_a_after, :alice, {:respond, pm_a, 1})
      assert {:error, _} = Engine.handle_action(st_a_after, :alice, {:respond, pm_a, 2})
      assert {:ok, st_a_done, _} = Engine.handle_action(st_a_after, :alice, {:respond, pm_a, 3})
      assert length(Projection.omniscient(st_a_done).stack) == 1

      # Case B: Mode 1 already chosen, mode 2 targets Charlie's sole creature, no mode 3.
      trig_b = %{trig_a | id: 2, modes: [m1, m2]}

      {:awaiting_input, :alice, %Prompt{kind: :choose_modes, options: opts_b_before}, st_b, _} =
        Triggers.flush_pending(
          %{state | pending_triggers: [trig_b]},
          [],
          {__MODULE__, :on_test_complete, %{}}
        )

      assert opts_b_before.legal_modes == [2]

      # Charlie concedes: zero unchosen satisfiable modes remain -> trigger removed (:no_legal_modes).
      {:ok, st_b_after, evs_b} = Engine.handle_action(st_b, :charlie, :concede)
      assert st_b_after.pending_prompt == nil
      assert Projection.omniscient(st_b_after).stack == []

      assert Enum.any?(
               evs_b,
               &match?(%Events.TriggerRemoved{trigger_id: 2, reason: :no_legal_modes}, &1)
             )
    end
  end

  # --- 2. Triggers: :handle_order_triggers and :handle_trigger_divide_among_targets ---

  describe "2. Triggers :handle_order_triggers and :handle_trigger_divide_among_targets" do
    test "conceding player is pruned from queued remaining_players/remaining_triggers during :order_triggers",
         %{store: store} do
      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :charlie],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 102,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [%{label: :a_cub, card_def: card_def(store, "Bear Cub")}]
            },
            bob: %{name: "Bob", life: 20},
            charlie: %{
              name: "Charlie",
              life: 20,
              battlefield: [%{label: :c_cub, card_def: card_def(store, "Bear Cub")}]
            }
          }
        })

      a_cub = obj_id(state, labels, :a_cub)
      c_cub = obj_id(state, labels, :c_cub)

      a_t1 = %PendingTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: a_cub,
        source_entity_id: Map.fetch!(labels, :a_cub),
        source_name: "Bear Cub",
        ability_id: {:line, 1},
        line: 1,
        event: :upkeep,
        filter: :self,
        effect: {:change_life, :gain, :controller, 1}
      }

      a_t2 = %{a_t1 | id: 2}

      c_t3 = %PendingTrigger{
        id: 3,
        controller_id: :charlie,
        source_object_id: c_cub,
        source_entity_id: Map.fetch!(labels, :c_cub),
        source_name: "Bear Cub",
        ability_id: {:line, 1},
        line: 1,
        event: :upkeep,
        filter: :self,
        effect: {:change_life, :gain, :controller, 1}
      }

      {:awaiting_input, :alice, %Prompt{id: ord_id, kind: :order_triggers}, st_ord, _} =
        Triggers.flush_pending(
          %{state | pending_triggers: [a_t1, a_t2, c_t3]},
          [],
          {__MODULE__, :on_test_complete, %{}}
        )

      {:awaiting_input, :alice, %Prompt{id: ^ord_id, kind: :order_triggers} = refreshed,
       st_after_conc, _} = Engine.handle_action(st_ord, :charlie, :concede)

      {Triggers, :handle_order_triggers, meta} = refreshed.continuation
      refute :charlie in meta.remaining_players
      assert meta.remaining_triggers == []

      {:ok, st_done, _} = Engine.handle_action(st_after_conc, :alice, {:respond, ord_id, [1, 2]})
      assert length(Projection.omniscient(st_done).stack) == 2
    end

    test "conceding player is pruned from queued remaining_players/remaining_triggers during :divide_among_targets",
         %{store: store} do
      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :charlie],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 103,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [
                %{label: :a_cub1, card_def: card_def(store, "Bear Cub")},
                %{label: :a_cub2, card_def: card_def(store, "Bear Cub")}
              ]
            },
            bob: %{name: "Bob", life: 20},
            charlie: %{
              name: "Charlie",
              life: 20,
              battlefield: [%{label: :c_cub, card_def: card_def(store, "Bear Cub")}]
            }
          }
        })

      a_cub1 = obj_id(state, labels, :a_cub1)
      a_cub2 = obj_id(state, labels, :a_cub2)
      c_cub = obj_id(state, labels, :c_cub)

      div_spec = %TargetSpec{
        id: :t1,
        filter: {:and, [:permanent, {:type, :creature}]},
        count: {:range, 1, 2},
        divide: 2
      }

      a_trig = %PendingTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: a_cub1,
        source_entity_id: Map.fetch!(labels, :a_cub1),
        source_name: "Bear Cub",
        ability_id: {:line, 1},
        line: 1,
        event: :upkeep,
        filter: :self,
        targets: [div_spec],
        effect: {:modify_counters, :add, {:slot, :t1}, "+1/+1", {:divided, :t1}}
      }

      c_trig = %PendingTrigger{
        id: 2,
        controller_id: :charlie,
        source_object_id: c_cub,
        source_entity_id: Map.fetch!(labels, :c_cub),
        source_name: "Bear Cub",
        ability_id: {:line, 1},
        line: 1,
        event: :upkeep,
        filter: :self,
        effect: {:change_life, :gain, :controller, 1}
      }

      {:awaiting_input, :alice, %Prompt{id: tgt_id, kind: :choose_targets}, st_tgt, _} =
        Triggers.flush_pending(
          %{state | pending_triggers: [a_trig, c_trig]},
          [],
          {__MODULE__, :on_test_complete, %{}}
        )

      {:awaiting_input, :alice, %Prompt{id: div_id, kind: :divide_among_targets}, st_div, _} =
        Engine.handle_action(
          st_tgt,
          :alice,
          {:respond, tgt_id, [{:object, a_cub1}, {:object, a_cub2}]}
        )

      {:awaiting_input, :alice, %Prompt{id: ^div_id, kind: :divide_among_targets} = refreshed,
       st_after_conc, _} = Engine.handle_action(st_div, :charlie, :concede)

      {Triggers, :handle_trigger_divide_among_targets, meta} = refreshed.continuation
      refute :charlie in meta.remaining_players
      assert meta.remaining_triggers == []

      {:ok, st_done, _} =
        Engine.handle_action(
          st_after_conc,
          :alice,
          {:respond, div_id, %{{:object, a_cub1} => 1, {:object, a_cub2} => 1}}
        )

      assert length(Projection.omniscient(st_done).stack) == 1
    end
  end

  # --- 3. SBA: :handle_legend_rule (Finding 2) ---

  describe "3. SBA :handle_legend_rule departure refresh (active & queued groups)" do
    test "refreshes active group, skips queued group reduced to 1 survivor, and checks legendary/name via live_legend_candidates",
         %{store: store} do
      krenko = card_def(store, "Krenko, Mob Boss")

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :charlie],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 104,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [
                %{label: :ak1, card_def: krenko},
                %{label: :ak2, card_def: krenko}
              ]
            },
            bob: %{
              name: "Bob",
              life: 20,
              battlefield: [%{label: :bk1, card_def: krenko}]
            },
            charlie: %{
              name: "Charlie",
              life: 20,
              battlefield: [
                %{label: :ck_for_alice, card_def: krenko},
                %{label: :ck_for_bob, card_def: krenko}
              ]
            }
          }
        })

      ak1 = obj_id(state, labels, :ak1)
      ak2 = obj_id(state, labels, :ak2)
      bk1 = obj_id(state, labels, :bk1)
      ck_for_alice = obj_id(state, labels, :ck_for_alice)
      ck_for_bob = obj_id(state, labels, :ck_for_bob)

      # Alice controls 3 Krenkos (including Charlie's); Bob controls 2 Krenkos (including Charlie's).
      state =
        state
        |> put_in([Access.key!(:objects), ck_for_alice, Access.key!(:controller_id)], :alice)
        |> put_in([Access.key!(:objects), ck_for_bob, Access.key!(:controller_id)], :bob)

      {:awaiting_input, :alice, %Prompt{id: lr_id, kind: :legend_rule, options: opts_before},
       st_lr, _} = SBA.check_and_continue(state, [], {__MODULE__, :on_test_complete, %{}})

      assert Enum.sort(opts_before.candidates) == Enum.sort([ak1, ak2, ck_for_alice])

      # Charlie concedes: Charlie's two Krenkos leave immediately (CR 800.4a).
      # Alice's prompt refreshes to [ak1, ak2]; Bob's queued group drops to [bk1] and is skipped!
      {:awaiting_input, :alice, %Prompt{id: ^lr_id, kind: :legend_rule, options: opts_after},
       st_after_conc, ev_conc} = Engine.handle_action(st_lr, :charlie, :concede)

      assert :ok = Checks.check_transition(st_lr, st_after_conc, ev_conc)
      assert Enum.sort(opts_after.candidates) == Enum.sort([ak1, ak2])
      refute ck_for_alice in opts_after.candidates

      # Picking the departed object is rejected; picking ak1 completes SBA without prompting Bob,
      # leaving bk1 alive on the battlefield!
      assert {:error, :invalid_legend_rule_choice} =
               Engine.handle_action(st_after_conc, :alice, {:respond, lr_id, ck_for_alice})

      {:ok, st_done, _} = Engine.handle_action(st_after_conc, :alice, {:respond, lr_id, ak1})
      assert st_done.pending_prompt == nil
      omni_done = Projection.omniscient(st_done)
      assert ak1 in omni_done.battlefield
      refute ak2 in omni_done.battlefield
      assert bk1 in omni_done.battlefield
    end

    test "auto-resolves active :legend_rule when departing player reduces surviving player to 1 legendary permanent, and also refreshes queued group on active player's departure",
         %{store: store} do
      krenko = card_def(store, "Krenko, Mob Boss")

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :charlie],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 105,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [%{label: :ak1, card_def: krenko}]
            },
            bob: %{name: "Bob", life: 20},
            charlie: %{
              name: "Charlie",
              life: 20,
              battlefield: [%{label: :ck1, card_def: krenko}]
            }
          }
        })

      ak1 = obj_id(state, labels, :ak1)
      ck1 = obj_id(state, labels, :ck1)
      state = put_in(state.objects[ck1].controller_id, :alice)

      {:awaiting_input, :alice, %Prompt{kind: :legend_rule}, st_lr, _} =
        SBA.check_and_continue(state, [], {__MODULE__, :on_test_complete, %{}})

      # Charlie concedes -> Alice now has only 1 Krenko -> legend rule auto-resolves!
      {:ok, st_done, _} = Engine.handle_action(st_lr, :charlie, :concede)
      assert st_done.pending_prompt == nil
      assert ak1 in Projection.omniscient(st_done).battlefield

      # Also verify handle_player_departed/5 -> resolve_legend_groups/5 skips Bob's queued group
      # when Alice (the prompted player) concedes and Alice owned Bob's second Krenko!
      {:ok, state2, labels2} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :charlie],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 106,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [
                %{label: :ak1, card_def: krenko},
                %{label: :ak2, card_def: krenko},
                %{label: :ak_for_bob, card_def: krenko}
              ]
            },
            bob: %{
              name: "Bob",
              life: 20,
              battlefield: [%{label: :bk1, card_def: krenko}]
            },
            charlie: %{name: "Charlie", life: 20}
          }
        })

      bk1_2 = obj_id(state2, labels2, :bk1)
      ak_for_bob = obj_id(state2, labels2, :ak_for_bob)
      state2 = put_in(state2.objects[ak_for_bob].controller_id, :bob)

      {:awaiting_input, :alice, %Prompt{kind: :legend_rule}, st_lr2, _} =
        SBA.check_and_continue(state2, [], {__MODULE__, :on_test_complete, %{}})

      {:ok, st_done2, _} = Engine.handle_action(st_lr2, :alice, :concede)
      assert st_done2.pending_prompt == nil
      assert bk1_2 in Projection.omniscient(st_done2).battlefield
    end
  end

  # --- 4. VM: :handle_choose_cast_from_exile (Etali, Primal Storm) ---

  describe "4. VM :handle_choose_cast_from_exile departure refresh" do
    test "Etali, Primal Storm in 3-player game removes departed player's exiled card (and finishes cleanly when none remain)",
         %{store: store} do
      # Case A: Alice exiles Boltwave, Bob exiles Bear Cub, Charlie exiles Savannah Lions.
      {:ok, state_a, labels_a} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :charlie],
          active_player_id: :alice,
          step: :beginning_of_combat,
          seed: 107,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [%{label: :etali, card_def: card_def(store, "Etali, Primal Storm")}],
              library: [%{label: :a_bolt, card_def: card_def(store, "Boltwave")}]
            },
            bob: %{
              name: "Bob",
              life: 20,
              library: [%{label: :b_cub, card_def: card_def(store, "Bear Cub")}]
            },
            charlie: %{
              name: "Charlie",
              life: 20,
              library: [%{label: :c_lions, card_def: card_def(store, "Savannah Lions")}]
            }
          }
        })

      etali_oid = obj_id(state_a, labels_a, :etali)

      {:awaiting_input, :alice, %Prompt{id: atk_id, kind: :declare_attackers}, st_atk, _} =
        pass_until_prompt_or_stack_change(state_a)

      {:ok, st_trig, _} =
        Engine.handle_action(st_atk, :alice, {:respond, atk_id, %{etali_oid => {:player, :bob}}})

      {:awaiting_input, :alice, %Prompt{id: ex_id, kind: :choose_cast_from_exile}, st_ex, _} =
        pass_until_prompt_or_stack_change(st_trig)

      a_bolt_oid = obj_id(st_ex, labels_a, :a_bolt)
      b_cub_oid = obj_id(st_ex, labels_a, :b_cub)
      c_lions_oid = obj_id(st_ex, labels_a, :c_lions)

      cards_before =
        Projection.for_player(st_ex, :alice).pending_prompt.options.cards
        |> Enum.map(& &1.object_id)

      assert Enum.sort(cards_before) == Enum.sort([a_bolt_oid, b_cub_oid, c_lions_oid])

      # Charlie concedes: Charlie's exiled Savannah Lions leaves immediately (CR 800.4a).
      {:awaiting_input, :alice, %Prompt{id: ^ex_id, kind: :choose_cast_from_exile}, st_ex_after,
       ev_conc} = Engine.handle_action(st_ex, :charlie, :concede)

      assert :ok = Checks.check_transition(st_ex, st_ex_after, ev_conc)

      cards_after =
        Projection.for_player(st_ex_after, :alice).pending_prompt.options.cards
        |> Enum.map(& &1.object_id)

      assert Enum.sort(cards_after) == Enum.sort([a_bolt_oid, b_cub_oid])
      refute c_lions_oid in cards_after

      assert {:error, :not_a_castable_candidate} =
               Engine.handle_action(st_ex_after, :alice, {:respond, ex_id, {:cast, c_lions_oid}})

      assert {:ok, _st_done, _} =
               Engine.handle_action(st_ex_after, :alice, {:respond, ex_id, :done})

      # Case B: Only Charlie exiled a nonland card (Alice & Bob exiled Plains).
      {:ok, state_b, labels_b} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :charlie],
          active_player_id: :alice,
          step: :beginning_of_combat,
          seed: 108,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [%{label: :etali, card_def: card_def(store, "Etali, Primal Storm")}],
              library: [%{label: :a_land, card_def: card_def(store, "Plains")}]
            },
            bob: %{
              name: "Bob",
              life: 20,
              library: [%{label: :b_land, card_def: card_def(store, "Plains")}]
            },
            charlie: %{
              name: "Charlie",
              life: 20,
              library: [%{label: :c_lions, card_def: card_def(store, "Savannah Lions")}]
            }
          }
        })

      etali_b = obj_id(state_b, labels_b, :etali)

      {:awaiting_input, :alice, %Prompt{id: atk_b, kind: :declare_attackers}, st_atk_b, _} =
        pass_until_prompt_or_stack_change(state_b)

      {:ok, st_trig_b, _} =
        Engine.handle_action(st_atk_b, :alice, {:respond, atk_b, %{etali_b => {:player, :bob}}})

      {:awaiting_input, :alice, %Prompt{kind: :choose_cast_from_exile}, st_ex_b, _} =
        pass_until_prompt_or_stack_change(st_trig_b)

      # Charlie concedes -> zero castable exiled cards remain -> prompt finishes cleanly!
      {:ok, st_b_done, ev_b} = Engine.handle_action(st_ex_b, :charlie, :concede)
      assert :ok = Checks.check_transition(st_ex_b, st_b_done, ev_b)
      assert st_b_done.pending_prompt == nil
    end
  end

  # --- 5. VM: :handle_choose_objects_to_play ---

  describe "5. VM :handle_choose_objects_to_play departure refresh" do
    test "prunes departed player's exiled cards, clamps min/max, and finishes cleanly if none remain",
         %{store: store} do
      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :charlie],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 109,
          players: %{
            alice: %{name: "Alice", life: 20},
            bob: %{
              name: "Bob",
              life: 20,
              exile: [%{label: :b_ex, card_def: card_def(store, "Bear Cub")}]
            },
            charlie: %{
              name: "Charlie",
              life: 20,
              exile: [%{label: :c_ex, card_def: card_def(store, "Savannah Lions")}]
            }
          }
        })

      b_ex = obj_id(state, labels, :b_ex)
      c_ex = obj_id(state, labels, :c_ex)

      # Case A: choose 2 of [b_ex, c_ex] -> Charlie concedes -> clamps to choose 1 of [b_ex].
      prompt_a = %Prompt{
        id: 1,
        player_id: :alice,
        kind: :choose_objects,
        message: "Alice: Choose 2 card(s) you may play.",
        allow_mana_abilities?: false,
        options: %{
          reason: :choose_to_play,
          min: 2,
          max: 2,
          candidates: [b_ex, c_ex],
          source_object_id: nil,
          source_entity_id: nil
        },
        continuation:
          {VM, :handle_choose_objects_to_play,
           %{
             player_id: :alice,
             candidates: [b_ex, c_ex],
             min: 2,
             max: 2,
             opts: %{choose: 2, duration: :this_turn, from: :exile},
             frames: [],
             ctx: %{controller_id: :alice, source_object_id: nil},
             env: %{},
             on_complete: nil
           }}
      }

      st_a = %{state | pending_prompt: prompt_a, priority_player_id: nil}

      {:awaiting_input, :alice, %Prompt{id: 1, kind: :choose_objects, options: opts_after},
       st_a_after, _} = Engine.handle_action(st_a, :charlie, :concede)

      assert opts_after.candidates == [b_ex]
      assert opts_after.min == 1
      assert opts_after.max == 1

      assert {:error, :invalid_object_choice} =
               Engine.handle_action(st_a_after, :alice, {:respond, 1, [c_ex]})

      assert {:ok, st_a_done, _} = Engine.handle_action(st_a_after, :alice, {:respond, 1, [b_ex]})
      assert st_a_done.pending_prompt == nil

      # Case B: only [c_ex] -> Charlie concedes -> prompt clears and step finishes cleanly.
      prompt_b = %{
        prompt_a
        | options: %{prompt_a.options | min: 1, max: 1, candidates: [c_ex]},
          continuation:
            {VM, :handle_choose_objects_to_play,
             %{
               player_id: :alice,
               candidates: [c_ex],
               min: 1,
               max: 1,
               opts: %{choose: 1, duration: :this_turn, from: :exile},
               frames: [],
               ctx: %{controller_id: :alice, source_object_id: nil},
               env: %{},
               on_complete: nil
             }}
      }

      st_b = %{state | pending_prompt: prompt_b, priority_player_id: nil}
      {:ok, st_b_done, _} = Engine.handle_action(st_b, :charlie, :concede)
      assert st_b_done.pending_prompt == nil
    end
  end

  # --- 6. LibraryActions: :handle_choose_pile (Curator of Destinies) ---

  describe "6. LibraryActions :handle_choose_pile departure refresh" do
    test "Curator of Destinies: when the pile owner concedes during opponent's :choose_pile, prompt clears cleanly",
         %{store: store} do
      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :charlie],
          active_player_id: :charlie,
          step: :precombat_main,
          seed: 110,
          players: %{
            alice: %{name: "Alice", life: 20},
            bob: %{name: "Bob", life: 20},
            charlie: %{
              name: "Charlie",
              life: 20,
              battlefield: [
                %{label: :i1, card_def: card_def(store, "Island")},
                %{label: :i2, card_def: card_def(store, "Island")},
                %{label: :i3, card_def: card_def(store, "Island")},
                %{label: :i4, card_def: card_def(store, "Island")},
                %{label: :i5, card_def: card_def(store, "Island")},
                %{label: :i6, card_def: card_def(store, "Island")}
              ],
              hand: [%{label: :curator, card_def: card_def(store, "Curator of Destinies")}],
              library: [
                %{label: :l1, card_def: card_def(store, "Plains")},
                %{label: :l2, card_def: card_def(store, "Island")},
                %{label: :l3, card_def: card_def(store, "Swamp")},
                %{label: :l4, card_def: card_def(store, "Mountain")},
                %{label: :l5, card_def: card_def(store, "Forest")}
              ]
            }
          }
        })

      curator_oid = obj_id(state, labels, :curator)

      {:awaiting_input, :charlie, %Prompt{id: p_id, kind: :pay_mana}, st_p, _} =
        Engine.handle_action(state, :charlie, {:cast_spell, curator_oid})

      {:ok, st_cur_stack, _} = Engine.handle_action(st_p, :charlie, {:respond, p_id, :auto_pay})

      # Resolve Curator of Destinies -> ETB trigger on stack -> resolve trigger -> :separate_piles.
      {:ok, st_etb_stack} = pass_until_prompt_or_stack_change(st_cur_stack)

      {:awaiting_input, :charlie, %Prompt{id: sep_id, kind: :separate_piles, options: sep_opts},
       st_sep, _} = pass_until_prompt_or_stack_change(st_etb_stack)

      [c1, c2, c3, c4, c5] = sep_opts.cards

      # Charlie separates into two piles -> chooses an opponent (Bob) to pick a pile.
      {:awaiting_input, :charlie, %Prompt{id: opp_id, kind: :choose_player}, st_opp, _} =
        Engine.handle_action(
          st_sep,
          :charlie,
          {:respond, sep_id, %{face_down: [c1, c2], face_up: [c3, c4, c5]}}
        )

      {:awaiting_input, :bob, %Prompt{kind: :choose_pile}, st_pile, _} =
        Engine.handle_action(st_opp, :charlie, {:respond, opp_id, :bob})

      # Charlie (the pile owner / chooser_id) concedes while Bob is answering :choose_pile!
      {:ok, st_done, ev_conc} = Engine.handle_action(st_pile, :charlie, :concede)
      assert :ok = Checks.check_transition(st_pile, st_done, ev_conc)
      assert st_done.pending_prompt == nil
      assert st_done.status == :in_progress
    end
  end
end
