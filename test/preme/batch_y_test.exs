defmodule Preme.BatchYTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CombatState
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.IR.Validator
  alias Preme.LKI
  alias Preme.ModeSpec
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.Oracle.TokenIndex
  alias Preme.PaymentPlanner
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.TargetSpec
  alias Preme.TestCardStore
  alias Preme.Zones

  setup_all do
    store = TestCardStore.default!()
    {:ok, token_index} = TokenIndex.load_default()
    %{store: store, token_index: token_index}
  end

  defp build_state(setup_map, store, token_index) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store, token_index)
    {state, labels}
  end

  defp put_synthetic_card(state, card_def, owner_id, zone, opts \\ []) do
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      kind: Keyword.get(opts, :kind, :card),
      definition_id: card_def.oracle_id,
      owner_id: owner_id,
      controller_id: Keyword.get(opts, :controller_id, owner_id),
      zone: zone,
      base: card_def,
      timestamp: ts,
      tapped?: Keyword.get(opts, :tapped?, false),
      counters: Keyword.get(opts, :counters, %{}),
      attached_to: Keyword.get(opts, :attached_to),
      linked_exiled_ids: Keyword.get(opts, :linked_exiled_ids, []),
      controlled_since_turn_start:
        Keyword.get(opts, :controlled_since_turn_start, if(zone == :battlefield, do: owner_id))
    }

    next_state = %{
      state
      | objects: Map.put(state.objects, oid, obj),
        zones: Map.update!(state.zones, zone, &(&1 ++ [oid]))
    }

    {oid, next_state}
  end

  defp vanilla_def(id, name, opts \\ []) do
    %CardDefinition{
      oracle_id: id,
      name: name,
      layout: :normal,
      mana_cost: Keyword.get(opts, :mana_cost, %{generic: 1, G: 1}),
      mana_value: Keyword.get(opts, :mana_value, 2),
      supertypes: Keyword.get(opts, :supertypes, []),
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, ["Bear"]),
      colors: Keyword.get(opts, :colors, [:green]),
      power: Keyword.get(opts, :power, 2),
      toughness: Keyword.get(opts, :toughness, 2),
      abilities: Keyword.get(opts, :abilities, [])
    }
  end

  defp live_oid(state, labels, label) do
    eid = Map.fetch!(labels, label)

    Enum.find_value(state.objects, fn {oid, obj} ->
      if obj.entity_id == eid, do: oid
    end)
  end

  # ============================================================================
  # Item 1: Last known information for "that card" after a zone move (CR 608.2h)
  # ============================================================================

  describe "Item 1: CR 608.2h LKI for public-zone moves" do
    test "graveyard -> battlefield as copy reads LKI mana value from graveyard", %{
      store: store,
      token_index: ti
    } do
      {state, _} = build_state(%{"alice" => %{}, "bob" => %{}}, store, ti)

      gy_card =
        vanilla_def("gy-clone", "Clone Card", mana_cost: %{generic: 3, U: 1}, mana_value: 4)

      bf_copy =
        vanilla_def("bf-ceratops", "Big Dino", mana_cost: %{generic: 4, G: 2}, mana_value: 6)

      {old_oid, state} = put_synthetic_card(state, gy_card, :alice, {:graveyard, :alice})
      lki = LKI.capture(state, old_oid)

      {new_oid, state} = put_synthetic_card(state, bf_copy, :alice, :battlefield)

      state = %{
        state
        | objects: Map.delete(state.objects, old_oid),
          zones: Map.put(state.zones, {:graveyard, :alice}, []),
          lki: Map.put(state.lki, old_oid, lki)
      }

      ctx = %{controller_id: :alice, targets: %{t1: [{:object, old_oid}]}}
      env = %{:"$moved_objects" => %{old_oid => new_oid}}

      assert {:ok, 4} =
               Eval.eval_int_checked(state, {:object_stat, :mana_value, {:slot, :t1}}, ctx, env)
    end

    test "stack -> graveyard (countered {X} spell) reads LKI mana value from stack", %{
      store: store,
      token_index: ti
    } do
      {state, _} = build_state(%{"alice" => %{}, "bob" => %{}}, store, ti)

      stack_card =
        vanilla_def("x-spell", "X Spell", mana_cost: %{generic: 3, G: 1}, mana_value: 4)

      gy_card = vanilla_def("x-spell", "X Spell", mana_cost: %{X: 1, G: 1}, mana_value: 1)

      {stack_oid, state} = put_synthetic_card(state, stack_card, :alice, :stack)
      lki = LKI.capture(state, stack_oid)

      {gy_oid, state} = put_synthetic_card(state, gy_card, :alice, {:graveyard, :alice})

      state = %{
        state
        | objects: Map.delete(state.objects, stack_oid),
          zones: Map.put(state.zones, :stack, []),
          lki: Map.put(state.lki, stack_oid, lki)
      }

      ctx = %{controller_id: :alice, targets: %{t1: [{:object, stack_oid}]}}
      env = %{:"$moved_objects" => %{stack_oid => gy_oid}}

      assert {:ok, 4} =
               Eval.eval_int_checked(state, {:object_stat, :mana_value, {:slot, :t1}}, ctx, env)
    end

    test "exile -> battlefield as copy reads LKI mana value from exile", %{
      store: store,
      token_index: ti
    } do
      {state, _} = build_state(%{"alice" => %{}, "bob" => %{}}, store, ti)

      exiled =
        vanilla_def("ex-clone", "Exiled Card", mana_cost: %{generic: 2, U: 1}, mana_value: 3)

      copied = vanilla_def("bf-big", "Big Copy", mana_cost: %{generic: 7}, mana_value: 7)

      {ex_oid, state} = put_synthetic_card(state, exiled, :alice, :exile)
      lki = LKI.capture(state, ex_oid)

      {bf_oid, state} = put_synthetic_card(state, copied, :alice, :battlefield)

      state = %{
        state
        | objects: Map.delete(state.objects, ex_oid),
          zones: Map.put(state.zones, :exile, []),
          lki: Map.put(state.lki, ex_oid, lki)
      }

      ctx = %{controller_id: :alice, targets: %{t1: [{:object, ex_oid}]}}
      env = %{:"$moved_objects" => %{ex_oid => bf_oid}}

      assert {:ok, 3} =
               Eval.eval_int_checked(state, {:object_stat, :mana_value, {:slot, :t1}}, ctx, env)
    end
  end

  # ============================================================================
  # Item 2: Modal casts / casts entries / activate / trigger_targets with empty target lists
  # ============================================================================

  describe "Item 2: Modal cast/casts/activate/trigger_targets with untargeted modes" do
    test "cast with mode list and all-empty nested targets succeeds; non-empty target on targetless mode fails",
         %{store: store, token_index: ti} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"card" => "Island", "count" => 4}],
              "hand" => [%{"cryptic" => "Cryptic Command"}],
              "library" => [%{"top_card" => "Savannah Lions"}]
            },
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          store,
          ti
        )

      steps = [
        %{
          "illegal" => %{
            "cast" => %{"card" => "cryptic", "mode" => [3, 4], "targets" => [["cub"], []]}
          }
        },
        %{"cast" => %{"card" => "cryptic", "mode" => [3, 4], "targets" => [[], []]}},
        %{"pass_until" => "stack_empty"},
        %{"expect" => %{"cub" => %{"tapped" => true}, "top_card" => %{"zone" => "hand"}}}
      ]

      assert :ok = StepExecutor.run_steps(state, steps, labels, card_store: store)
    end

    test "casts entry with mode list and all-empty nested targets succeeds", %{
      store: store,
      token_index: ti
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"card" => "Mountain", "count" => 6}],
              "hand" => [
                %{"ed" => "Electrodominance"},
                %{"fiery" => "Fiery Confluence"}
              ]
            },
            "bob" => %{}
          },
          store,
          ti
        )

      steps = [
        %{"cast" => %{"card" => "ed", "x" => 4, "targets" => ["bob"]}},
        %{
          "pass_until" => "stack_empty",
          "choices" => %{
            "alice" => %{
              "casts" => [
                %{"card" => "fiery", "mode" => [2, 2, 2], "targets" => [[], [], []]}
              ]
            }
          }
        },
        %{"expect" => %{"bob" => %{"life" => 10}}}
      ]

      assert :ok = StepExecutor.run_steps(state, steps, labels, card_store: store)
    end

    test "activate with modes and trigger_targets with modes accept all-empty nested target lists",
         %{store: store, token_index: ti} do
      {state, labels} = build_state(%{"alice" => %{}, "bob" => %{}}, store, ti)

      modes = [
        %ModeSpec{
          id: 1,
          label: "Gain 1 life",
          targets: [],
          effect: {:change_life, :gain, :controller, 1}
        },
        %ModeSpec{
          id: 2,
          label: "Gain 2 life",
          targets: [],
          effect: {:change_life, :gain, :controller, 2}
        },
        %ModeSpec{
          id: 3,
          label: "Deal 1 damage",
          targets: [%TargetSpec{id: :t1, filter: :player, count: 1}],
          effect: {:deal_damage, {:slot, :t1}, 1}
        }
      ]

      modal_perm =
        vanilla_def("modal-act-perm", "Modal Permanent",
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              cost: [],
              targets: [],
              effect: :noop,
              source_zones: [:battlefield],
              modes: modes,
              mode_count: 2
            }
          ]
        )

      {perm_oid, st1} = put_synthetic_card(state, modal_perm, :alice, :battlefield)
      labels1 = Map.put(labels, "mperm", st1.objects[perm_oid].entity_id)

      assert :ok =
               StepExecutor.run_steps(
                 st1,
                 [
                   %{
                     "activate" => %{
                       "card" => "mperm",
                       "line" => 1,
                       "mode" => [1, 2],
                       "targets" => [[], []]
                     }
                   },
                   %{"pass_until" => "stack_empty"},
                   %{"expect" => %{"alice" => %{"life" => 23}}}
                 ],
                 labels1,
                 card_store: store
               )

      # Modal triggered ability with all-empty nested trigger_targets
      modal_trig =
        vanilla_def("modal-trig-perm", "Modal Trigger",
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :triggered,
              event: :enters_battlefield,
              filter: :self,
              targets: [],
              effect: :noop,
              source_zones: [:battlefield],
              modes: modes,
              mode_count: 2
            }
          ]
        )

      {trig_oid, st2} = put_synthetic_card(state, modal_trig, :alice, {:hand, :alice})
      labels2 = Map.put(labels, "mtrig", st2.objects[trig_oid].entity_id)

      # Give alice mana to cast modal_trig ({1}{G})
      st2 = put_in(st2.players.alice.mana_pool.mana[:G], 2)

      assert :ok =
               StepExecutor.run_steps(
                 st2,
                 [
                   %{"cast" => %{"card" => "mtrig"}},
                   %{
                     "pass_until" => "stack_empty",
                     "choices" => %{
                       "alice" => %{
                         "trigger_targets" => [
                           %{"trigger" => "mtrig", "mode" => [1, 2], "targets" => [[], []]}
                         ]
                       }
                     }
                   },
                   %{"expect" => %{"alice" => %{"life" => 23}}}
                 ],
                 labels2,
                 card_store: store
               )
    end
  end

  # ============================================================================
  # Item 3: Guarding impossible :may actions (CR 608.2d)
  # ============================================================================

  describe "Item 3: CR 608.2d impossible :may guards" do
    test ":attach and :attach_self auto-decline when host left, is non-creature, or has protection; prompt when legal",
         %{store: store, token_index: ti} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"blade" => "Hero's Blade"},
                %{"cub" => "Bear Cub"},
                %{"plains" => "Plains"}
              ]
            },
            "bob" => %{}
          },
          store,
          ti
        )

      blade_oid = live_oid(state, labels, "blade")
      cub_oid = live_oid(state, labels, "cub")
      plains_oid = live_oid(state, labels, "plains")

      # 1. Host absent (left battlefield) -> auto-declines with OptionalActionDeclined
      absent_ctx = %{
        controller_id: :alice,
        source_object_id: blade_oid,
        triggering_subject: {:object, 999_999}
      }

      assert {:ok, _st, [%Events.OptionalActionDeclined{player_id: :alice, action: :attach}]} =
               VM.run(
                 state,
                 {:may, :controller, {:attach, :self, :triggering_object}},
                 absent_ctx
               )

      assert {:ok, _st, [%Events.OptionalActionDeclined{player_id: :alice, action: :attach_self}]} =
               VM.run(state, {:may, :controller, {:attach_self, :triggering_object}}, absent_ctx)

      # 2. Host is a land (non-creature) -> illegal attachment for Equipment -> auto-declines
      land_ctx = %{
        controller_id: :alice,
        source_object_id: blade_oid,
        triggering_subject: {:object, plains_oid}
      }

      assert {:ok, _st, [%Events.OptionalActionDeclined{player_id: :alice, action: :attach}]} =
               VM.run(state, {:may, :controller, {:attach, :self, :triggering_object}}, land_ctx)

      # 3. Host has protection from artifacts -> illegal attachment -> auto-declines
      prot_def =
        vanilla_def("prot-art", "Protected Creature",
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :keyword,
              keywords: [{:protection, {:type, :artifact}}],
              text: "Protection from artifacts"
            }
          ]
        )

      {prot_oid, state_prot} = put_synthetic_card(state, prot_def, :alice, :battlefield)

      prot_ctx = %{
        controller_id: :alice,
        source_object_id: blade_oid,
        triggering_subject: {:object, prot_oid}
      }

      assert {:ok, _st, [%Events.OptionalActionDeclined{player_id: :alice, action: :attach}]} =
               VM.run(
                 state_prot,
                 {:may, :controller, {:attach, :self, :triggering_object}},
                 prot_ctx
               )

      # 4. Source Equipment left the battlefield -> auto-declines
      absent_src_ctx = %{
        controller_id: :alice,
        source_object_id: 888_888,
        triggering_subject: {:object, cub_oid}
      }

      assert {:ok, _st, [%Events.OptionalActionDeclined{player_id: :alice, action: :attach}]} =
               VM.run(
                 state,
                 {:may, :controller, {:attach, :self, :triggering_object}},
                 absent_src_ctx
               )

      # 5. Source Equipment is also a creature (CR 301.5c) -> cannot attach -> auto-declines
      anim_blade_state =
        update_in(state.objects[blade_oid].base, fn base ->
          %{base | types: [:artifact, :creature], power: 2, toughness: 2}
        end)

      # 6. Host is a legal creature -> prompts :confirm_may (even if already attached per CR 701.3b)
      legal_ctx = %{
        controller_id: :alice,
        source_object_id: blade_oid,
        triggering_subject: {:object, cub_oid}
      }

      assert {:ok, _st, [%Events.OptionalActionDeclined{player_id: :alice, action: :attach}]} =
               VM.run(
                 anim_blade_state,
                 {:may, :controller, {:attach, :self, :triggering_object}},
                 legal_ctx
               )

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr, _st, []} =
               VM.run(state, {:may, :controller, {:attach, :self, :triggering_object}}, legal_ctx)

      # Direct handle_confirm_may with `true` when impossible is rejected with :illegal_may_choice
      {VM, :handle_confirm_may, meta} = pr.continuation

      assert {:error, :illegal_may_choice} =
               VM.handle_confirm_may(state, pr, true, %{meta | ctx: absent_ctx})

      # Already attached to cub -> still legal to prompt under CR 701.3b
      attached_state =
        put_in(state.objects[blade_oid].attached_to, cub_oid)

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, _st, []} =
               VM.run(
                 attached_state,
                 {:may, :controller, {:attach, :self, :triggering_object}},
                 legal_ctx
               )
    end

    test ":move_zone auto-declines when target slot empty, already in dest, or token off battlefield",
         %{store: store, token_index: ti} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "graveyard" => [%{"lions" => "Savannah Lions"}],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store,
          ti
        )

      lions_oid = live_oid(state, labels, "lions")
      cub_oid = live_oid(state, labels, "cub")

      op = {:may, :controller, {:move_zone, {:slot, :t1}, :hand, %{from: :graveyard}}}

      # 0 targets chosen for "up to one"
      empty_ctx = %{controller_id: :alice, targets: %{t1: []}}

      assert {:ok, _st, [%Events.OptionalActionDeclined{player_id: :alice, action: :move_zone}]} =
               VM.run(state, op, empty_ctx)

      # Already in hand (and wrong from zone)
      hand_ctx = %{controller_id: :alice, targets: %{t1: [{:object, cub_oid}]}}

      assert {:ok, _st, [%Events.OptionalActionDeclined{player_id: :alice, action: :move_zone}]} =
               VM.run(state, op, hand_ctx)

      # Token off battlefield (CR 111.8) cannot change zones
      tok_def = vanilla_def("tok-gy", "Zombie Token")

      {tok_oid, state_with_tok} =
        put_synthetic_card(state, tok_def, :alice, {:graveyard, :alice}, kind: :token)

      tok_ctx = %{controller_id: :alice, targets: %{t1: [{:object, tok_oid}]}}

      assert {:ok, _st, [%Events.OptionalActionDeclined{player_id: :alice, action: :move_zone}]} =
               VM.run(state_with_tok, op, tok_ctx)

      # Legal graveyard card -> prompts :confirm_may
      legal_ctx = %{controller_id: :alice, targets: %{t1: [{:object, lions_oid}]}}

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, _st, []} =
               VM.run(state, op, legal_ctx)

      # Empty linked exile auto-declines with OptionalActionDeclined
      {src_oid, state_with_src} =
        put_synthetic_card(state, vanilla_def("dragon", "Dragon"), :alice, :battlefield)

      linked_ctx = %{controller_id: :alice, source_object_id: src_oid}

      assert {:ok, _st, [%Events.OptionalActionDeclined{player_id: :alice, action: :move_zone}]} =
               VM.run(
                 state_with_src,
                 {:may, :controller, {:move_zone, {:linked_exiled, :self}, :hand, %{}}},
                 linked_ctx
               )
    end

    test "empty target slot guards targeted ops while draw/search on empty library remain unguarded",
         %{store: store, token_index: ti} do
      {state, _} = build_state(%{"alice" => %{"filler" => 0}, "bob" => %{}}, store, ti)
      empty_ctx = %{controller_id: :alice, targets: %{t1: []}}

      for inner <- [
            {:destroy, {:slot, :t1}},
            {:tap, {:slot, :t1}},
            {:untap, {:slot, :t1}},
            {:deal_damage, {:slot, :t1}, 2},
            {:deal_damage_from, :self, {:slot, :t1}, 2},
            {:deal_damage_from, {:slot, :t1}, :each_opponent, 3},
            {:modify_counters, :add, {:slot, :t1}, "+1/+1", {:divided, :t1}},
            {:explore, {:slot, :t1}, 1},
            {:skip_next_untap, {:slot, :t1}, :controllers_next},
            {:register_effect, :continuous,
             %{target: {:slot, :t1}, duration: :until_end_of_turn, modifications: []}}
          ] do
        assert {:ok, _st, [%Events.OptionalActionDeclined{player_id: :alice}]} =
                 VM.run(state, {:may, :controller, inner}, empty_ctx),
               "expected auto-decline for empty slot op #{inspect(inner)}"

        assert {:guarded, _} = VM.effective_may_guard(inner)
      end

      # Finding 4: {:deal_damage_from, {:slot, :t1}, :opponent, 3} prompts when :t1 is live
      {src_oid, st_live_src} =
        put_synthetic_card(state, vanilla_def("dmg-src", "Damage Source"), :alice, :battlefield)

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, _st, []} =
               VM.run(
                 st_live_src,
                 {:may, :controller, {:deal_damage_from, {:slot, :t1}, :each_opponent, 3}},
                 %{controller_id: :alice, targets: %{t1: [{:object, src_oid}]}}
               )

      assert {:guarded, _} = VM.effective_may_guard({:attach, :self, :triggering_object})
      assert {:guarded, _} = VM.effective_may_guard({:attach_self, :triggering_object})
      assert {:guarded, _} = VM.effective_may_guard({:move_zone, {:slot, :t1}, :hand, %{}})

      # CR 121.3 / CR 701.23a exemptions still prompt on empty library
      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, _st, []} =
               VM.run(state, {:may, :controller, {:draw_cards, :controller, 1}}, %{
                 controller_id: :alice
               })

      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, _st, []} =
               VM.run(
                 state,
                 {:may, :controller, {:search_library, :controller, :any, %{max: 1}}},
                 %{controller_id: :alice}
               )
    end
  end

  # ============================================================================
  # Item 4: Activation object costs & Validator/Runtime parity
  # ============================================================================

  describe "Item 4: Validator/Runtime activated ability cost parity (all 28 shapes)" do
    test "every cost element accepted by Validator.validate_cost_element/1 is handled by runtime",
         %{store: store, token_index: ti} do
      validator_path = Path.expand("../../lib/preme/ir/validator.ex", __DIR__)
      {:ok, ast} = validator_path |> File.read!() |> Code.string_to_quoted()

      validator_heads = extract_validate_cost_element_shapes(ast)

      # All 28 concrete cost element shapes accepted by Validator.validate_cost_element/1
      fixtures = [
        {:tap, :tap},
        {{:sacrifice, :self}, {:sacrifice, :self}},
        {{:exile, :self}, {:exile, :self}},
        {{:exile_from_graveyard, :self}, {:exile_from_graveyard, :self}},
        {{:return_to_hand, :self}, {:return_to_hand, :self}},
        {{:tap_object, :grantor}, {:tap_object, :grantor}},
        {{:tap_objects, 3}, {:tap_objects, {:and, [:permanent, {:type, :creature}]}, 1}},
        {{:tap_creatures_total_power, 2}, {:tap_creatures_total_power, 2}},
        {{:remove_counters, :self}, {:remove_counters, :self, "+1/+1", 1}},
        {{:add_counters, :self}, {:add_counters, :self, "+1/+1", 1}},
        {{:sacrifice, 3}, {:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1}},
        {{:discard, :self}, {:discard, :self}},
        {:discard_hand, :discard_hand},
        {{:discard, 3}, {:discard, :card, 1}},
        {{:discard_random, 3}, {:discard_random, :card, 1}},
        {{:return_to_hand, 3}, {:return_to_hand, {:and, [:permanent, {:type, :artifact}]}, 1}},
        {{:exile_from_graveyard, 3}, {:exile_from_graveyard, :card, 1}},
        {{:exile_permanent, 3}, {:exile_permanent, {:and, [:permanent, {:type, :creature}]}, 1}},
        {{:reveal_from_hand, 3}, {:reveal_from_hand, :card, 1}},
        {{:add_counters_other, 4},
         {:add_counters_other, {:and, [:permanent, {:type, :creature}]}, "-1/-1", 1}},
        {{:loyalty, 2}, {:loyalty, 1}},
        {{:pay_life, 2}, {:pay_life, 1}},
        {{:pay_energy, 2}, {:pay_energy, 1}},
        {:reveal_self_from_hand, :reveal_self_from_hand},
        {{:return_unblocked_attacker, 2}, {:return_unblocked_attacker, 1}},
        {:unpayable, :unpayable},
        {{:mana, :card_mana_cost}, {:mana, :card_mana_cost}},
        {{:mana, :map}, {:mana, %{G: 1}}}
      ]

      fixture_shapes = MapSet.new(fixtures, &elem(&1, 0))
      assert fixture_shapes == MapSet.new(validator_heads)
      assert length(fixtures) == 28

      for {shape_key, cost_elem} <- fixtures do
        assert :ok = Validator.validate_cost_element(cost_elem),
               "Validator rejected #{inspect(cost_elem)}"

        assert :ok = Validator.validate_cost_list([cost_elem]),
               "Validator.validate_cost_list rejected #{inspect(cost_elem)}"

        {state, src_oid, expected_outcome} =
          setup_state_for_cost_element(cost_elem, store, ti)

        res = Engine.handle_action(state, :alice, {:activate_ability, src_oid, {:line, 1}})
        final = drive_activation_prompts(res, :alice)

        case expected_outcome do
          :unpayable ->
            assert {:error, :unpayable_cost} = final,
                   "expected :unpayable_cost for #{inspect(shape_key)}, got #{inspect(final)}"

          :stacked ->
            assert {:ok, after_st, evs} = final,
                   "cost element #{inspect(shape_key)} (#{inspect(cost_elem)}) failed runtime activation: #{inspect(final)}"

            assert length(Zones.ids(after_st, :stack)) == 1,
                   "expected ability on stack for #{inspect(shape_key)}"

            assert_cost_element_paid!(shape_key, state, after_st, src_oid, evs)
        end
      end
    end

    test "reveal_from_hand cost keeps card visible_to opponents on stack (CR 701.20a) and is not disjoint from discard costs (CR 701.20b / CR 601.2h)",
         %{store: store, token_index: ti} do
      {state, labels} = build_state(%{"alice" => %{}, "bob" => %{}}, store, ti)

      {hand_oid, state} =
        put_synthetic_card(
          state,
          vanilla_def("rev-card", "Revealed Card"),
          :alice,
          {:hand, :alice}
        )

      labels = Map.put(labels, "rev", state.objects[hand_oid].entity_id)

      # Finding 1: activated ability with {:reveal_from_hand, :card, 1} keeps revealed card
      # visible to opponents while on the stack and hides it again after resolution.
      rev_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [{:reveal_from_hand, :card, 1}],
        effect: {:change_life, :gain, :controller, 1},
        targets: [],
        source_zones: [:battlefield]
      }

      {perm_oid, st1} =
        put_synthetic_card(
          state,
          vanilla_def("rev-perm", "Reveal Perm", abilities: [rev_ab]),
          :alice,
          :battlefield
        )

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects}, st_pr, _} =
               Engine.handle_action(st1, :alice, {:activate_ability, perm_oid, {:line, 1}})

      assert {:ok, on_stack, _evs} = Engine.handle_action(st_pr, :alice, {:respond, [hand_oid]})
      bob_proj = Projection.for_player(on_stack, :bob)
      assert [stack_entry] = bob_proj.stack

      assert [%{name: "Revealed Card", hidden?: false}] =
               stack_entry.stack_info.revealed_cost_cards

      assert :ok =
               StepExecutor.run_steps(
                 on_stack,
                 [
                   %{"expect" => %{"rev" => %{"visible_to" => ["alice", "bob"]}}},
                   %{"pass_until" => "stack_empty"},
                   %{"expect" => %{"rev" => %{"visible_to" => ["alice"]}}}
                 ],
                 labels,
                 card_store: store
               )

      # Finding 2: reveal_from_hand + discard (both orders) and reveal_from_hand + discard_random
      # succeed with ONLY 1 card in hand, emitting CardsShown before DiscardCard (CR 701.20b / 601.2h).
      for cost <- [
            [{:reveal_from_hand, :card, 1}, {:discard, :card, 1}],
            [{:discard, :card, 1}, {:reveal_from_hand, :card, 1}],
            [{:reveal_from_hand, :card, 1}, {:discard_random, :card, 1}]
          ] do
        ab = %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          cost: cost,
          effect: {:change_life, :gain, :controller, 1},
          targets: [],
          source_zones: [:battlefield]
        }

        {p_oid, st_c} =
          put_synthetic_card(
            state,
            vanilla_def("combo-hand", "Combo Hand", abilities: [ab]),
            :alice,
            :battlefield
          )

        res = Engine.handle_action(st_c, :alice, {:activate_ability, p_oid, {:line, 1}})
        assert {:ok, after_c, evs} = drive_activation_prompts(res, :alice)
        assert Zones.ids(after_c, {:hand, :alice}) == []
        assert length(Zones.ids(after_c, {:graveyard, :alice})) == 1

        shown_idx = Enum.find_index(evs, &match?(%Events.CardsShown{}, &1))
        discard_idx = Enum.find_index(evs, &match?(%Events.DiscardCard{}, &1))
        assert is_integer(shown_idx) and is_integer(discard_idx) and shown_idx < discard_idx
      end

      # Mana ability with reveal_from_hand + discard works with 1 card in hand and PaymentPlanner
      # treats :reveal_from_hand as non-competing with :discard in live_object_costs_available?.
      mana_combo_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [{:reveal_from_hand, :card, 1}, {:discard, :card, 1}],
        effect: {:add_mana, :G, 1},
        targets: [],
        source_zones: [:battlefield]
      }

      {mp_oid, st_mp} =
        put_synthetic_card(
          state,
          vanilla_def("mana-combo", "Mana Combo", abilities: [mana_combo_ab]),
          :alice,
          :battlefield
        )

      st_probe = %{
        st_mp
        | pending_prompt: %Prompt{
            id: 999_999,
            player_id: :alice,
            kind: :pay_mana,
            message: "Pay mana",
            allow_mana_abilities?: true,
            options: %{cost: %{G: 1}, pool: %{}},
            continuation: {Preme.Stack, :handle_pay_mana, %{}}
          }
      }

      # Activate the mana ability directly with 1 card in hand: reveals then discards it and adds {G}
      mana_res = Engine.handle_action(st_mp, :alice, {:activate_ability, mp_oid, {:line, 1}})
      assert {:ok, after_mp, mp_evs} = drive_activation_prompts(mana_res, :alice)
      assert after_mp.players.alice.mana_pool.mana[:G] == 1
      assert Zones.ids(after_mp, {:hand, :alice}) == []

      mp_shown = Enum.find_index(mp_evs, &match?(%Events.CardsShown{}, &1))
      mp_discard = Enum.find_index(mp_evs, &match?(%Events.DiscardCard{}, &1))
      assert is_integer(mp_shown) and is_integer(mp_discard) and mp_shown < mp_discard

      probes = PaymentPlanner.probe_sources(st_probe, :alice)
      assert [outcome] = Map.get(probes.outcomes_by_oid, mp_oid, [])
      assert Enum.any?(outcome.object_costs, &(&1.kind == :reveal_from_hand))
      assert Enum.any?(outcome.object_costs, &(&1.kind == :discard))

      # With 1 card in hand, live_object_costs_available? admits the outcome (putting it in
      # set-aside -> exact?: false). Without the Finding 2 fix, grouping :reveal_from_hand
      # with :discard rejects the outcome (exact?: true).
      assert {:ok, 0, %{exact?: false}} =
               PaymentPlanner.max_payable_x(st_probe, :alice, %{X: 1},
                 probes: probes,
                 sources: :all_sources
               )

      # Removing the single card from hand drops the outcome (exact?: true)
      st_no_hand = %{
        st_probe
        | objects: Map.delete(st_probe.objects, hand_oid),
          zones: Map.put(st_probe.zones, {:hand, :alice}, [])
      }

      assert {:ok, 0, %{exact?: true}} =
               PaymentPlanner.max_payable_x(st_no_hand, :alice, %{X: 1},
                 probes: probes,
                 sources: :all_sources
               )
    end

    test "return_to_hand cost supports returning self with :tap, tapped land after mana, joint disjointness, cancel rollback, and mana ability",
         %{store: store, token_index: ti} do
      {state, _} = build_state(%{"alice" => %{}, "bob" => %{}}, store, ti)

      # 1. Self-return + :tap (taps before moving to hand; ability stays on stack per CR 113.7a)
      ab_self = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [
          :tap,
          {:return_to_hand, {:and, [:permanent, {:type, :artifact}, {:controller, :you}]}, 1}
        ],
        effect: {:change_life, :gain, :controller, 1},
        targets: [],
        source_zones: [:battlefield]
      }

      art_def =
        vanilla_def("self-ret-art", "Artifact Creature",
          types: [:artifact, :creature],
          abilities: [ab_self]
        )

      {art_oid, st1} = put_synthetic_card(state, art_def, :alice, :battlefield)

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects, options: opts}, st_pr, _} =
               Engine.handle_action(st1, :alice, {:activate_ability, art_oid, {:line, 1}})

      assert opts.cost_kind == :return
      assert art_oid in opts.candidates

      # CR 734.1 cancel rollback leaves board untouched
      assert {:ok, rolled_back, [%Events.ActionCancelled{}]} =
               Engine.handle_action(st_pr, :alice, {:respond, :cancel})

      assert Map.has_key?(rolled_back.objects, art_oid)
      assert Zones.ids(rolled_back, :stack) == []

      # Actually pay by returning self
      assert {:ok, after_st, evs} =
               Engine.handle_action(st_pr, :alice, {:respond, [art_oid]})

      refute Map.has_key?(after_st.objects, art_oid)
      assert length(Zones.ids(after_st, {:hand, :alice})) == 1
      assert length(Zones.ids(after_st, :stack)) == 1
      assert Enum.any?(evs, &match?(%Events.TapPermanent{object_id: ^art_oid}, &1))

      # 2. Joint disjointness: sacrifice + return_to_hand on a single permanent fails upfront
      ab_joint = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [
          {:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1},
          {:return_to_hand, {:and, [:permanent, {:type, :creature}]}, 1}
        ],
        effect: {:change_life, :gain, :controller, 1},
        targets: [],
        source_zones: [:battlefield]
      }

      joint_def = vanilla_def("joint-ret", "Joint Perm", abilities: [ab_joint])
      {j_oid, st_one} = put_synthetic_card(state, joint_def, :alice, :battlefield)

      assert {:error, :unpayable_cost} =
               Engine.handle_action(st_one, :alice, {:activate_ability, j_oid, {:line, 1}})

      {other_oid, st_two} =
        put_synthetic_card(st_one, vanilla_def("other-bear", "Other Bear"), :alice, :battlefield)

      # With two creatures, trying to sacrifice j_oid and return j_oid is rejected; disjoint succeeds
      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects}, st_j1, _} =
               Engine.handle_action(st_two, :alice, {:activate_ability, j_oid, {:line, 1}})

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects, options: ret_opts}, st_j2,
              _} =
               Engine.handle_action(st_j1, :alice, {:respond, [j_oid]})

      assert ret_opts.cost_kind == :return
      assert ret_opts.candidates == [other_oid]
      assert {:ok, st_j3, _} = Engine.handle_action(st_j2, :alice, {:respond, [other_oid]})
      assert length(Zones.ids(st_j3, :stack)) == 1

      # 3. Mana ability with return_to_hand cost
      mana_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [{:return_to_hand, {:and, [:permanent, {:type, :land}, {:controller, :you}]}, 1}],
        effect: {:add_mana, :U, 1},
        targets: [],
        source_zones: [:battlefield]
      }

      land_def =
        vanilla_def("oboro-like", "Bounce Land",
          mana_cost: nil,
          mana_value: 0,
          types: [:land],
          subtypes: [],
          colors: [],
          power: nil,
          toughness: nil,
          abilities: [mana_ab]
        )

      {l_oid, st_m} = put_synthetic_card(state, land_def, :alice, :battlefield)

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects, options: m_opts}, st_m1,
              _} =
               Engine.handle_action(st_m, :alice, {:activate_ability, l_oid, {:line, 1}})

      assert m_opts.cost_kind == :return
      assert {:ok, st_m2, _} = Engine.handle_action(st_m1, :alice, {:respond, [l_oid]})
      assert st_m2.players.alice.mana_pool.mana[:U] == 1
      assert length(Zones.ids(st_m2, {:hand, :alice})) == 1

      # 4. {:mana, :card_mana_cost} on a card with nil mana_cost cleanly returns :unpayable_cost
      nil_mc_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [{:mana, :card_mana_cost}],
        effect: {:change_life, :gain, :controller, 1},
        targets: [],
        source_zones: [:battlefield]
      }

      nil_mc_def =
        vanilla_def("nil-mc", "No Cost Land",
          mana_cost: nil,
          mana_value: 0,
          types: [:land],
          subtypes: [],
          colors: [],
          power: nil,
          toughness: nil,
          abilities: [nil_mc_ab]
        )

      {nm_oid, st_nm} = put_synthetic_card(state, nil_mc_def, :alice, :battlefield)

      assert {:error, :unpayable_cost} =
               Engine.handle_action(st_nm, :alice, {:activate_ability, nm_oid, {:line, 1}})

      # 5. PaymentPlanner.probe_sources recognizes :return object cost on mana ability
      st_probe = %{
        st_m
        | pending_prompt: %Prompt{
            id: 999_999,
            player_id: :alice,
            kind: :pay_mana,
            message: "Pay mana",
            allow_mana_abilities?: true,
            options: %{cost: %{U: 1}, pool: %{}},
            continuation: {Preme.Stack, :handle_pay_mana, %{}}
          }
      }

      probes = PaymentPlanner.probe_sources(st_probe, :alice)
      assert [outcome] = Map.get(probes.outcomes_by_oid, l_oid, [])
      assert outcome.alters_battlefield?
      assert Enum.any?(outcome.object_costs, fn oc -> oc.kind == :return end)
    end
  end

  # ============================================================================
  # Item 5: Flat targets list split across an unbounded first target phrase
  # ============================================================================

  describe "Item 5: Partitioning flat targets with an unbounded non-final slot" do
    test "unbounded first slot + fixed second slot splits unambiguously with and without divide",
         %{store: store, token_index: ti} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"card" => "Island", "count" => 7},
                "Mountain"
              ],
              "hand" => [%{"opus" => "Magma Opus"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"turtle" => "Aegis Turtle"},
                %{"gear" => "Adventuring Gear"}
              ]
            }
          },
          store,
          ti
        )

      # 1. Illegal: divide names cub (1 target) leaving only gear (1 < 2) for tap slot
      steps_illegal = [
        %{
          "illegal" => %{
            "cast" => %{
              "card" => "opus",
              "targets" => ["cub", "gear"],
              "divide" => %{"cub" => 4}
            }
          }
        },
        # 2. Legal: 0 damage targets (no divide), 2 tap targets
        %{
          "cast" => %{
            "card" => "opus",
            "targets" => ["cub", "gear"]
          }
        },
        %{"pass_until" => "stack_empty"},
        %{
          "expect" => %{
            "cub" => %{"tapped" => true, "damage" => 0},
            "gear" => %{"tapped" => true}
          }
        }
      ]

      assert :ok = StepExecutor.run_steps(state, steps_illegal, labels, card_store: store)
    end

    test "non-divided unbounded first slot + fixed second slot splits cleanly, while two unbounded slots fail loudly",
         %{store: store, token_index: ti} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{},
            "bob" => %{
              "battlefield" => [
                %{"c1" => "Bear Cub"},
                %{"c2" => "Bear Cub"},
                %{"c3" => "Savannah Lions"}
              ]
            }
          },
          store,
          ti
        )

      # Spell A: tap any number of target creatures, destroy one target creature (unbounded + fixed 1)
      spell_a =
        vanilla_def("unb-fixed", "Unbounded Plus Fixed",
          mana_cost: %{},
          mana_value: 0,
          types: [:sorcery],
          subtypes: [],
          colors: [],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              targets: [
                %TargetSpec{
                  id: :t1,
                  filter: {:and, [:permanent, {:type, :creature}]},
                  count: {:range, 0, :infinity}
                },
                %TargetSpec{id: :t2, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
              ],
              effect: {:seq, [{:tap, {:slot, :t1}}, {:destroy, {:slot, :t2}}]}
            }
          ]
        )

      {oid_a, st_a} = put_synthetic_card(state, spell_a, :alice, {:hand, :alice})
      labels_a = Map.put(labels, "sp_a", st_a.objects[oid_a].entity_id)

      assert :ok =
               StepExecutor.run_steps(
                 st_a,
                 [
                   %{"cast" => %{"card" => "sp_a", "targets" => ["c1", "c2", "c3"]}},
                   %{"pass_until" => "stack_empty"},
                   %{
                     "expect" => %{
                       "c1" => %{"tapped" => true, "zone" => "battlefield"},
                       "c2" => %{"tapped" => true, "zone" => "battlefield"},
                       "c3" => %{"zone" => "graveyard"}
                     }
                   }
                 ],
                 labels_a,
                 card_store: store
               )

      # Spell B: two unbounded slots -> must fail loudly as ambiguous
      spell_b =
        vanilla_def("two-unb", "Two Unbounded",
          mana_cost: %{},
          mana_value: 0,
          types: [:sorcery],
          subtypes: [],
          colors: [],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              targets: [
                %TargetSpec{
                  id: :t1,
                  filter: {:and, [:permanent, {:type, :creature}]},
                  count: {:range, 0, :infinity}
                },
                %TargetSpec{
                  id: :t2,
                  filter: {:and, [:permanent, {:type, :creature}]},
                  count: {:range, 0, :infinity}
                }
              ],
              effect: {:seq, [{:tap, {:slot, :t1}}, {:destroy, {:slot, :t2}}]}
            }
          ]
        )

      {oid_b, st_b} = put_synthetic_card(state, spell_b, :alice, {:hand, :alice})
      labels_b = Map.put(labels, "sp_b", st_b.objects[oid_b].entity_id)

      assert {:fail, msg} =
               StepExecutor.run_steps(
                 st_b,
                 [%{"cast" => %{"card" => "sp_b", "targets" => ["c1", "c2"]}}],
                 labels_b,
                 card_store: store
               )

      assert msg =~ "cannot partition"
    end

    test "divided unbounded slot + non-fixed trailing slot splits via divide, and illegal.trigger_targets partitions unbounded + fixed slots",
         %{store: store, token_index: ti} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{},
            "bob" => %{
              "battlefield" => [
                %{"c1" => "Bear Cub"},
                %{"c2" => "Bear Cub"},
                %{"c3" => "Savannah Lions"},
                %{"pl" => "Plains"}
              ]
            }
          },
          store,
          ti
        )

      # Finding 3a: divided unbounded first slot + variable (up-to-2) second slot splits via divide
      div_var_spell =
        vanilla_def("div-var", "Divided Plus Up To Two",
          mana_cost: %{},
          mana_value: 0,
          types: [:sorcery],
          subtypes: [],
          colors: [],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              targets: [
                %TargetSpec{
                  id: :t1,
                  filter: {:and, [:permanent, {:type, :creature}]},
                  count: {:range, 0, :infinity},
                  divide: 2
                },
                %TargetSpec{
                  id: :t2,
                  filter: {:and, [:permanent, {:type, :creature}]},
                  count: {:range, 0, 2}
                }
              ],
              effect:
                {:seq, [{:deal_damage, {:slot, :t1}, {:divided, :t1}}, {:tap, {:slot, :t2}}]}
            }
          ]
        )

      {sp_oid, st_div} = put_synthetic_card(state, div_var_spell, :alice, {:hand, :alice})
      labels_div = Map.put(labels, "sp_div", st_div.objects[sp_oid].entity_id)

      assert :ok =
               StepExecutor.run_steps(
                 st_div,
                 [
                   %{
                     "cast" => %{
                       "card" => "sp_div",
                       "targets" => ["c1", "c2", "c3"],
                       "divide" => %{"c1" => 1, "c2" => 1}
                     }
                   },
                   %{"pass_until" => "stack_empty"},
                   %{
                     "expect" => %{
                       "c1" => %{"damage" => 1, "tapped" => false},
                       "c2" => %{"damage" => 1, "tapped" => false},
                       "c3" => %{"damage" => 0, "tapped" => true}
                     }
                   }
                 ],
                 labels_div,
                 card_store: store
               )

      # Finding 3b: illegal.trigger_targets with unbounded first slot + fixed second slot
      # routes ["c1", "pl"] as t1=["c1"] (legal creature) and t2=["pl"] (illegal land for creature slot)
      trig_card =
        vanilla_def("trig-unb", "Trigger Unbounded Plus Fixed",
          mana_cost: %{},
          mana_value: 0,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :triggered,
              event: :enters_battlefield,
              filter: :self,
              source_zones: [:battlefield],
              targets: [
                %TargetSpec{
                  id: :t1,
                  filter: {:and, [:permanent, {:type, :creature}]},
                  count: {:range, 0, :infinity}
                },
                %TargetSpec{
                  id: :t2,
                  filter: {:and, [:permanent, {:type, :creature}]},
                  count: 1
                }
              ],
              effect: {:seq, [{:tap, {:slot, :t1}}, {:destroy, {:slot, :t2}}]}
            }
          ]
        )

      {t_oid, st_t} = put_synthetic_card(state, trig_card, :alice, {:hand, :alice})
      labels_t = Map.put(labels, "tcard", st_t.objects[t_oid].entity_id)

      assert :ok =
               StepExecutor.run_steps(
                 st_t,
                 [
                   %{"cast" => %{"card" => "tcard"}},
                   %{
                     "pass_until" => "stack_empty",
                     "choices" => %{
                       "alice" => %{
                         "illegal" => %{
                           "trigger_targets" => [
                             %{"trigger" => "tcard", "targets" => ["c1", "pl"]}
                           ]
                         },
                         "trigger_targets" => [
                           %{"trigger" => "tcard", "targets" => ["c1", "c2", "c3"]}
                         ]
                       }
                     }
                   },
                   %{
                     "expect" => %{
                       "c1" => %{"tapped" => true, "zone" => "battlefield"},
                       "c2" => %{"tapped" => true, "zone" => "battlefield"},
                       "c3" => %{"zone" => "graveyard"}
                     }
                   }
                 ],
                 labels_t,
                 card_store: store
               )
    end
  end

  # ============================================================================
  # Item 6: Any-color / multi-choice explicit pay alongside convoke/improvise/delve
  # ============================================================================

  describe "Item 6: Helper-aware explicit pay planning (convoke, improvise, delve)" do
    test "any-color mana ability pays {B} alongside convoke and rejects self-sacrifice+convoke",
         %{
           store: store,
           token_index: ti
         } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cantor" => "Wild Cantor"},
                %{"cub1" => "Bear Cub"},
                %{"cub2" => "Bear Cub"},
                %{"cub3" => "Bear Cub"},
                %{"cub4" => "Bear Cub"}
              ],
              "hand" => [%{"mob" => "Mob"}]
            },
            "bob" => %{"battlefield" => [%{"vamp" => "Highborn Vampire"}]}
          },
          store,
          ti
        )

      steps = [
        # Illegal: sacrificing cantor removes it before convoke
        %{
          "illegal" => %{
            "cast" => %{
              "card" => "mob",
              "targets" => ["vamp"],
              "convoke" => ["cantor", "cub1", "cub2", "cub3"],
              "pay" => [%{"ability" => "cantor", "line" => 2}]
            }
          }
        },
        # Illegal: only 3 convoke + 1 cantor = 4 mana for {4}{B} (all color choices fail)
        %{
          "illegal" => %{
            "cast" => %{
              "card" => "mob",
              "targets" => ["vamp"],
              "convoke" => ["cub1", "cub2", "cub3"],
              "pay" => [%{"ability" => "cantor", "line" => 2}]
            }
          }
        },
        # Legal: 4 green Bear Cubs convoke {4} + Wild Cantor chooses {B}
        %{
          "cast" => %{
            "card" => "mob",
            "targets" => ["vamp"],
            "convoke" => ["cub1", "cub2", "cub3", "cub4"],
            "pay" => [%{"ability" => "cantor", "line" => 2}]
          }
        },
        %{"pass_until" => "stack_empty"},
        %{
          "expect" => %{
            "cantor" => %{"zone" => "graveyard"},
            "vamp" => %{"zone" => "graveyard"}
          }
        }
      ]

      assert :ok = StepExecutor.run_steps(state, steps, labels, card_store: store)
    end

    test "any-color mana ability works alongside delve and multi-ability permanents are not collapsed",
         %{store: store, token_index: ti} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"cantor" => "Wild Cantor"}],
              "graveyard" => [
                %{"g1" => "Plains"},
                %{"g2" => "Plains"},
                %{"g3" => "Plains"},
                %{"g4" => "Plains"},
                %{"g5" => "Plains"},
                %{"g6" => "Plains"},
                %{"g7" => "Plains"}
              ],
              "hand" => [%{"cruise" => "Treasure Cruise"}]
            },
            "bob" => %{}
          },
          store,
          ti
        )

      # Treasure Cruise is {7}{U} with Delve: delve 7 + Wild Cantor chooses {U}
      steps = [
        %{
          "cast" => %{
            "card" => "cruise",
            "delve" => ["g1", "g2", "g3", "g4", "g5", "g6", "g7"],
            "pay" => [%{"ability" => "cantor", "line" => 2}]
          }
        },
        %{"pass_until" => "stack_empty"},
        %{
          "expect" => %{
            "cantor" => %{"zone" => "graveyard"},
            "alice" => %{"hand" => %{"count" => 3}}
          }
        }
      ]

      assert :ok = StepExecutor.run_steps(state, steps, labels, card_store: store)
    end

    test "colored convoke + choice mana picks remaining color and preserves distinct abilities on same permanent",
         %{store: store, token_index: ti} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"vamp" => "Highborn Vampire"},
                %{"cantor" => "Wild Cantor"}
              ]
            },
            "bob" => %{}
          },
          store,
          ti
        )

      # Synthetic {1}{W}{B} spell with convoke: vamp convokes {B}, cantor must pick {W}, plus multi-ability land
      two_color_convoke =
        vanilla_def("convoke-wb", "WB Convoke",
          mana_cost: %{W: 1, B: 1},
          mana_value: 2,
          types: [:sorcery],
          subtypes: [],
          colors: [:white, :black],
          power: nil,
          toughness: nil,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:convoke], text: "Convoke"},
            %{
              id: {:line, 2},
              line: 2,
              kind: :spell,
              targets: [],
              effect: {:change_life, :gain, :controller, 2}
            }
          ]
        )

      {sp_oid, state} = put_synthetic_card(state, two_color_convoke, :alice, {:hand, :alice})
      labels = Map.put(labels, "sp", state.objects[sp_oid].entity_id)

      # Part 1: Colored convoke (vamp pays {B}) + choice mana (cantor must choose {W})
      assert :ok =
               StepExecutor.run_steps(
                 state,
                 [
                   %{
                     "cast" => %{
                       "card" => "sp",
                       "convoke" => ["vamp"],
                       "pay" => [%{"ability" => "cantor", "line" => 2}]
                     }
                   },
                   %{"pass_until" => "stack_empty"},
                   %{
                     "expect" => %{
                       "alice" => %{"life" => 22},
                       "cantor" => %{"zone" => "graveyard"},
                       "vamp" => %{"tapped" => true}
                     }
                   }
                 ],
                 labels,
                 card_store: store
               )

      # Part 2 (Design Review Finding 1): a permanent with TWO abilities producing identical
      # static mana (ability 1 restricted to creature spells only, ability 2 unrestricted) must
      # NOT collapse ability 2!
      dual_ab_land =
        vanilla_def("two-ab-land", "Dual Ability Land",
          mana_cost: nil,
          mana_value: 0,
          types: [:land],
          subtypes: [],
          colors: [],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              cost: [:tap],
              effect: {:add_mana, :W, 1, %{only_for: {:type, :creature}}},
              targets: [],
              source_zones: [:battlefield]
            },
            %{
              id: {:line, 2},
              line: 2,
              kind: :activated,
              cost: [:tap],
              effect: {:add_mana, :W, 1},
              targets: [],
              source_zones: [:battlefield]
            }
          ]
        )

      {land_oid, state2} = put_synthetic_card(state, dual_ab_land, :alice, :battlefield)
      labels2 = Map.put(labels, "dland", state2.objects[land_oid].entity_id)

      assert :ok =
               StepExecutor.run_steps(
                 state2,
                 [
                   %{
                     "cast" => %{
                       "card" => "sp",
                       "convoke" => ["vamp"],
                       "pay" => ["dland"]
                     }
                   },
                   %{"pass_until" => "stack_empty"},
                   %{"expect" => %{"alice" => %{"life" => 22}}}
                 ],
                 labels2,
                 card_store: store
               )
    end

    test "improvise + choice mana and any_combination?: true mana ability + convoke both plan correctly",
         %{store: store, token_index: ti} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cantor" => "Wild Cantor"},
                %{"gear" => "Adventuring Gear"},
                %{"cub" => "Bear Cub"}
              ]
            },
            "bob" => %{}
          },
          store,
          ti
        )

      # Part 1: Improvise {1}{U} spell: gear improvises {1}, cantor must pick {U}
      imp_spell =
        vanilla_def("imp-u", "Improvise U",
          mana_cost: %{generic: 1, U: 1},
          mana_value: 2,
          types: [:sorcery],
          subtypes: [],
          colors: [:blue],
          power: nil,
          toughness: nil,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:improvise], text: "Improvise"},
            %{
              id: {:line, 2},
              line: 2,
              kind: :spell,
              targets: [],
              effect: {:change_life, :gain, :controller, 4}
            }
          ]
        )

      {imp_oid, st_imp} = put_synthetic_card(state, imp_spell, :alice, {:hand, :alice})
      labels_imp = Map.put(labels, "isp", st_imp.objects[imp_oid].entity_id)

      assert :ok =
               StepExecutor.run_steps(
                 st_imp,
                 [
                   %{
                     "cast" => %{
                       "card" => "isp",
                       "improvise" => ["gear"],
                       "pay" => [%{"ability" => "cantor", "line" => 2}]
                     }
                   },
                   %{"pass_until" => "stack_empty"},
                   %{
                     "expect" => %{
                       "alice" => %{"life" => 24},
                       "gear" => %{"tapped" => true},
                       "cantor" => %{"zone" => "graveyard"}
                     }
                   }
                 ],
                 labels_imp,
                 card_store: store
               )

      # Part 2: any_combination?: true mana ability (add 2 mana in any combination) + convoke
      combo_land =
        vanilla_def("combo-land", "Any Combo Land",
          mana_cost: nil,
          mana_value: 0,
          types: [:land],
          subtypes: [],
          colors: [],
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              cost: [:tap],
              effect: {:add_mana_choice, [:W, :U, :B, :R, :G], 2, %{any_combination?: true}},
              targets: [],
              source_zones: [:battlefield]
            }
          ]
        )

      # {1}{W}{B} with convoke: cub convokes {1}, combo_land must pick [:W, :B]
      wb1_convoke =
        vanilla_def("wb1-convoke", "WB1 Convoke",
          mana_cost: %{generic: 1, W: 1, B: 1},
          mana_value: 3,
          types: [:sorcery],
          subtypes: [],
          colors: [:white, :black],
          power: nil,
          toughness: nil,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:convoke], text: "Convoke"},
            %{
              id: {:line, 2},
              line: 2,
              kind: :spell,
              targets: [],
              effect: {:change_life, :gain, :controller, 5}
            }
          ]
        )

      {cl_oid, st_c1} = put_synthetic_card(state, combo_land, :alice, :battlefield)
      {sp_oid, st_c2} = put_synthetic_card(st_c1, wb1_convoke, :alice, {:hand, :alice})

      labels_c =
        labels
        |> Map.put("cland", st_c2.objects[cl_oid].entity_id)
        |> Map.put("wb1", st_c2.objects[sp_oid].entity_id)

      assert :ok =
               StepExecutor.run_steps(
                 st_c2,
                 [
                   %{
                     "cast" => %{
                       "card" => "wb1",
                       "convoke" => ["cub"],
                       "pay" => ["cland"]
                     }
                   },
                   %{"pass_until" => "stack_empty"},
                   %{
                     "expect" => %{
                       "alice" => %{"life" => 25},
                       "cub" => %{"tapped" => true},
                       "cland" => %{"tapped" => true}
                     }
                   }
                 ],
                 labels_c,
                 card_store: store
               )
    end

    test "hybrid cost + convoke + choice mana picks a valid hybrid expansion without false pruning",
         %{store: store, token_index: ti} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"vamp" => "Highborn Vampire"},
                %{"cantor" => "Wild Cantor"}
              ]
            },
            "bob" => %{}
          },
          store,
          ti
        )

      # Hybrid {B/G}{W/U} with convoke: vamp convokes {B} (satisfying {B/G}), cantor chooses {W} or {U}
      hybrid_convoke =
        vanilla_def("hybrid-convoke", "Hybrid Convoke",
          mana_cost: %{{:hybrid, :B, :G} => 1, {:hybrid, :W, :U} => 1},
          mana_value: 2,
          types: [:sorcery],
          subtypes: [],
          colors: [:black, :green, :white, :blue],
          power: nil,
          toughness: nil,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:convoke], text: "Convoke"},
            %{
              id: {:line, 2},
              line: 2,
              kind: :spell,
              targets: [],
              effect: {:change_life, :gain, :controller, 3}
            }
          ]
        )

      {sp_oid, state} = put_synthetic_card(state, hybrid_convoke, :alice, {:hand, :alice})
      labels = Map.put(labels, "hsp", state.objects[sp_oid].entity_id)

      assert :ok =
               StepExecutor.run_steps(
                 state,
                 [
                   %{
                     "cast" => %{
                       "card" => "hsp",
                       "convoke" => ["vamp"],
                       "pay" => [%{"ability" => "cantor", "line" => 2}]
                     }
                   },
                   %{"pass_until" => "stack_empty"},
                   %{
                     "expect" => %{
                       "alice" => %{"life" => 23},
                       "cantor" => %{"zone" => "graveyard"},
                       "vamp" => %{"tapped" => true}
                     }
                   }
                 ],
                 labels,
                 card_store: store
               )
    end
  end

  # ============================================================================
  # Helpers for Item 4 enumeration test
  # ============================================================================

  defp extract_validate_cost_element_shapes(ast) do
    {_, shapes} =
      Macro.prewalk(ast, [], fn
        {:def, _, [{:validate_cost_element, _, [arg]} | _]} = node, acc ->
          {node, acc ++ classify_cost_element_head(arg, nil)}

        {:def, _, [{:when, _, [{:validate_cost_element, _, [arg]}, guard]} | _]} = node, acc ->
          {node, acc ++ classify_cost_element_head(arg, guard)}

        node, acc ->
          {node, acc}
      end)

    shapes
  end

  defp classify_cost_element_head(atom, _guard) when is_atom(atom), do: [atom]

  defp classify_cost_element_head({:=, _, [inner, _var]}, guard),
    do: classify_cost_element_head(inner, guard)

  defp classify_cost_element_head({:{}, _, [{kind_var, _, nil}, _pred, _count]}, guard)
       when is_atom(kind_var) do
    extract_in_atoms(guard, kind_var) |> Enum.map(&{&1, 3})
  end

  defp classify_cost_element_head({:{}, _, [tag | rest]}, _guard) when is_atom(tag) do
    case rest do
      [:self | _] -> [{tag, :self}]
      _ -> [{tag, 1 + length(rest)}]
    end
  end

  defp classify_cost_element_head({tag, :self}, _guard) when is_atom(tag), do: [{tag, :self}]

  defp classify_cost_element_head({tag, :grantor}, _guard) when is_atom(tag),
    do: [{tag, :grantor}]

  defp classify_cost_element_head({:mana, :card_mana_cost}, _guard),
    do: [{:mana, :card_mana_cost}]

  defp classify_cost_element_head({:mana, _cost_var}, _guard), do: [{:mana, :map}]

  defp classify_cost_element_head({tag, _arg}, _guard) when is_atom(tag), do: [{tag, 2}]

  # Catch-all `def validate_cost_element(other)` error clause
  defp classify_cost_element_head({var, _, nil}, _guard) when is_atom(var), do: []

  defp extract_in_atoms(guard, var_name) do
    {_, found} =
      Macro.prewalk(guard, [], fn
        {:in, _, [{^var_name, _, nil}, list]} = node, acc when is_list(list) ->
          {node, acc ++ list}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp setup_state_for_cost_element(cost_elem, store, ti) do
    {base_state, _} = build_state(%{"alice" => %{}, "bob" => %{}}, store, ti)
    {src_zone, extra_setup} = cost_element_zone_and_mode(cost_elem)
    {grantor_oid, state} = maybe_put_grantor(base_state, extra_setup)

    ability =
      %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [cost_elem],
        effect: {:change_life, :gain, :controller, 1},
        targets: [],
        source_zones: [Zones.zone_kind(src_zone)]
      }
      |> maybe_put_grantor_id(grantor_oid)

    src_def =
      vanilla_def("src-card", "Source Card",
        mana_cost: %{G: 1},
        mana_value: 1,
        types: cost_element_source_types(extra_setup),
        abilities: [ability]
      )

    {src_oid, state} =
      put_synthetic_card(state, src_def, :alice, src_zone,
        counters: cost_element_source_counters(cost_elem)
      )

    state = apply_cost_element_extra_setup(state, extra_setup)
    expected = if cost_elem == :unpayable, do: :unpayable, else: :stacked
    {state, src_oid, expected}
  end

  defp cost_element_zone_and_mode({:exile_from_graveyard, :self}),
    do: {{:graveyard, :alice}, :none}

  defp cost_element_zone_and_mode({:discard, :self}), do: {{:hand, :alice}, :none}
  defp cost_element_zone_and_mode(:reveal_self_from_hand), do: {{:hand, :alice}, :none}

  defp cost_element_zone_and_mode({:return_unblocked_attacker, _}),
    do: {{:hand, :alice}, :unblocked_attacker}

  defp cost_element_zone_and_mode({:tap_object, :grantor}), do: {:battlefield, :grantor}
  defp cost_element_zone_and_mode({:loyalty, _}), do: {:battlefield, :planeswalker}
  defp cost_element_zone_and_mode({:pay_energy, _}), do: {:battlefield, :energy}
  defp cost_element_zone_and_mode({:mana, _}), do: {:battlefield, :mana}
  defp cost_element_zone_and_mode(_), do: {:battlefield, :board_helpers}

  defp maybe_put_grantor(state, :grantor),
    do: put_synthetic_card(state, vanilla_def("grantor", "Grantor"), :alice, :battlefield)

  defp maybe_put_grantor(state, _), do: {nil, state}

  defp maybe_put_grantor_id(ab, oid) when is_integer(oid), do: Map.put(ab, :from_object_id, oid)
  defp maybe_put_grantor_id(ab, _), do: ab

  defp cost_element_source_types(:planeswalker), do: [:planeswalker]
  defp cost_element_source_types(_), do: [:artifact, :creature]

  defp cost_element_source_counters({:remove_counters, :self, k, n}), do: %{k => n + 1}
  defp cost_element_source_counters({:loyalty, _}), do: %{"loyalty" => 3}
  defp cost_element_source_counters(_), do: %{}

  defp apply_cost_element_extra_setup(state, :energy),
    do: put_in(state.players.alice.counters["energy"], 3)

  defp apply_cost_element_extra_setup(state, :mana),
    do: update_in(state.players.alice.mana_pool, &Preme.ManaPool.add(&1, :G, 2))

  defp apply_cost_element_extra_setup(state, :unblocked_attacker) do
    {atk_oid, st2} =
      put_synthetic_card(state, vanilla_def("atk", "Attacker"), :alice, :battlefield)

    combat = %CombatState{
      attackers: %{atk_oid => {:player, :bob}},
      blockers_declared?: true,
      unblocked_attackers: MapSet.new([atk_oid])
    }

    %{st2 | phase: :combat, step: :declare_blockers, combat: combat}
  end

  defp apply_cost_element_extra_setup(state, _) do
    {_c_oid, st2} =
      put_synthetic_card(
        state,
        vanilla_def("helper-bf", "Helper", types: [:artifact, :creature]),
        :alice,
        :battlefield
      )

    {_h_oid, st3} =
      put_synthetic_card(st2, vanilla_def("helper-hand", "Hand Card"), :alice, {:hand, :alice})

    {_g_oid, st4} =
      put_synthetic_card(st3, vanilla_def("helper-gy", "GY Card"), :alice, {:graveyard, :alice})

    st4
  end

  defp drive_activation_prompts({:ok, _, _} = done, _pid), do: done
  defp drive_activation_prompts({:error, _} = err, _pid), do: err

  defp drive_activation_prompts(
         {:awaiting_input, pid, %Prompt{kind: :pay_mana, options: %{cost: cost}}, st, _},
         pid
       ) do
    alloc =
      Enum.reduce(cost, %{}, fn
        {:generic, n}, acc when n > 0 ->
          Map.update(acc, :G, n, &(&1 + n))

        {mt, n}, acc when mt in [:W, :U, :B, :R, :G, :C] and n > 0 ->
          Map.update(acc, mt, n, &(&1 + n))

        _, acc ->
          acc
      end)

    st
    |> Engine.handle_action(pid, {:respond, %{pay: alloc}})
    |> drive_activation_prompts(pid)
  end

  defp drive_activation_prompts(
         {:awaiting_input, pid,
          %Prompt{
            kind: :pay_cost_objects,
            options: %{mode: :min_total_power, candidates: [first | _]}
          }, st, _},
         pid
       ) do
    st
    |> Engine.handle_action(pid, {:respond, [first]})
    |> drive_activation_prompts(pid)
  end

  defp drive_activation_prompts(
         {:awaiting_input, pid,
          %Prompt{kind: :pay_cost_objects, options: %{count: count, candidates: cands}}, st, _},
         pid
       ) do
    st
    |> Engine.handle_action(pid, {:respond, Enum.take(cands, count)})
    |> drive_activation_prompts(pid)
  end

  defp assert_cost_element_paid!(:tap, _before, after_st, src_oid, _evs) do
    assert after_st.objects[src_oid].tapped?
  end

  defp assert_cost_element_paid!({:sacrifice, :self}, before, after_st, src_oid, _evs) do
    refute Map.has_key?(after_st.objects, src_oid)

    assert length(Zones.ids(after_st, {:graveyard, :alice})) ==
             length(Zones.ids(before, {:graveyard, :alice})) + 1
  end

  defp assert_cost_element_paid!({:exile, :self}, before, after_st, src_oid, _evs) do
    refute Map.has_key?(after_st.objects, src_oid)
    assert length(Zones.ids(after_st, :exile)) == length(Zones.ids(before, :exile)) + 1
  end

  defp assert_cost_element_paid!({:exile_from_graveyard, :self}, before, after_st, src_oid, _evs) do
    refute Map.has_key?(after_st.objects, src_oid)
    assert length(Zones.ids(after_st, :exile)) == length(Zones.ids(before, :exile)) + 1
  end

  defp assert_cost_element_paid!({:return_to_hand, :self}, before, after_st, src_oid, _evs) do
    refute Map.has_key?(after_st.objects, src_oid)

    assert length(Zones.ids(after_st, {:hand, :alice})) ==
             length(Zones.ids(before, {:hand, :alice})) + 1
  end

  defp assert_cost_element_paid!({:tap_object, :grantor}, _before, after_st, src_oid, _evs) do
    assert Enum.any?(Zones.ids(after_st, :battlefield), fn oid ->
             oid != src_oid and after_st.objects[oid].tapped?
           end)
  end

  defp assert_cost_element_paid!({:tap_objects, 3}, _before, after_st, _src_oid, _evs) do
    assert Enum.any?(Zones.ids(after_st, :battlefield), &after_st.objects[&1].tapped?)
  end

  defp assert_cost_element_paid!(
         {:tap_creatures_total_power, 2},
         _before,
         after_st,
         _src_oid,
         _evs
       ) do
    assert Enum.any?(Zones.ids(after_st, :battlefield), &after_st.objects[&1].tapped?)
  end

  defp assert_cost_element_paid!({:remove_counters, :self}, before, after_st, src_oid, _evs) do
    assert Map.get(after_st.objects[src_oid].counters, "+1/+1", 0) ==
             Map.get(before.objects[src_oid].counters, "+1/+1", 0) - 1
  end

  defp assert_cost_element_paid!({:add_counters, :self}, before, after_st, src_oid, _evs) do
    assert Map.get(after_st.objects[src_oid].counters, "+1/+1", 0) ==
             Map.get(before.objects[src_oid].counters, "+1/+1", 0) + 1
  end

  defp assert_cost_element_paid!({:sacrifice, 3}, before, after_st, _src_oid, _evs) do
    assert length(Zones.ids(after_st, :battlefield)) ==
             length(Zones.ids(before, :battlefield)) - 1

    assert length(Zones.ids(after_st, {:graveyard, :alice})) ==
             length(Zones.ids(before, {:graveyard, :alice})) + 1
  end

  defp assert_cost_element_paid!({:discard, :self}, before, after_st, src_oid, _evs) do
    refute Map.has_key?(after_st.objects, src_oid)

    assert length(Zones.ids(after_st, {:graveyard, :alice})) ==
             length(Zones.ids(before, {:graveyard, :alice})) + 1
  end

  defp assert_cost_element_paid!(:discard_hand, before, after_st, _src_oid, _evs) do
    assert Zones.ids(after_st, {:hand, :alice}) == []

    assert length(Zones.ids(after_st, {:graveyard, :alice})) ==
             length(Zones.ids(before, {:graveyard, :alice})) +
               length(Zones.ids(before, {:hand, :alice}))
  end

  defp assert_cost_element_paid!({k, 3}, before, after_st, _src_oid, _evs)
       when k in [:discard, :discard_random] do
    assert length(Zones.ids(after_st, {:hand, :alice})) ==
             length(Zones.ids(before, {:hand, :alice})) - 1

    assert length(Zones.ids(after_st, {:graveyard, :alice})) ==
             length(Zones.ids(before, {:graveyard, :alice})) + 1
  end

  defp assert_cost_element_paid!({:return_to_hand, 3}, before, after_st, _src_oid, _evs) do
    assert length(Zones.ids(after_st, :battlefield)) ==
             length(Zones.ids(before, :battlefield)) - 1

    assert length(Zones.ids(after_st, {:hand, :alice})) ==
             length(Zones.ids(before, {:hand, :alice})) + 1
  end

  defp assert_cost_element_paid!({:exile_from_graveyard, 3}, before, after_st, _src_oid, _evs) do
    assert length(Zones.ids(after_st, {:graveyard, :alice})) ==
             length(Zones.ids(before, {:graveyard, :alice})) - 1

    assert length(Zones.ids(after_st, :exile)) == length(Zones.ids(before, :exile)) + 1
  end

  defp assert_cost_element_paid!({:exile_permanent, 3}, before, after_st, _src_oid, _evs) do
    assert length(Zones.ids(after_st, :battlefield)) ==
             length(Zones.ids(before, :battlefield)) - 1

    assert length(Zones.ids(after_st, :exile)) == length(Zones.ids(before, :exile)) + 1
  end

  defp assert_cost_element_paid!({:reveal_from_hand, 3}, _before, after_st, _src_oid, evs) do
    assert Enum.any?(evs, &match?(%Events.CardsShown{reason: :reveal}, &1))
    [stack_oid] = Zones.ids(after_st, :stack)

    assert length(Map.get(after_st.objects[stack_oid].stack_data, :revealed_cost_object_ids, [])) ==
             1
  end

  defp assert_cost_element_paid!({:add_counters_other, 4}, _before, after_st, _src_oid, _evs) do
    assert Enum.any?(Zones.ids(after_st, :battlefield), fn oid ->
             Map.get(after_st.objects[oid].counters, "-1/-1", 0) == 1
           end)
  end

  defp assert_cost_element_paid!({:loyalty, 2}, before, after_st, src_oid, _evs) do
    assert Map.get(after_st.objects[src_oid].counters, "loyalty", 0) ==
             Map.get(before.objects[src_oid].counters, "loyalty", 0) + 1
  end

  defp assert_cost_element_paid!({:pay_life, 2}, before, after_st, _src_oid, _evs) do
    assert after_st.players.alice.life == before.players.alice.life - 1
  end

  defp assert_cost_element_paid!({:pay_energy, 2}, before, after_st, _src_oid, _evs) do
    assert Map.get(after_st.players.alice.counters, "energy", 0) ==
             Map.get(before.players.alice.counters, "energy", 0) - 1
  end

  defp assert_cost_element_paid!(:reveal_self_from_hand, _before, after_st, _src_oid, evs) do
    assert Enum.any?(evs, &match?(%Events.CardsShown{reason: :reveal}, &1))
    [stack_oid] = Zones.ids(after_st, :stack)
    assert after_st.objects[stack_oid].stack_data.source_revealed? == true
  end

  defp assert_cost_element_paid!(
         {:return_unblocked_attacker, 2},
         before,
         after_st,
         _src_oid,
         _evs
       ) do
    assert length(Zones.ids(after_st, :battlefield)) ==
             length(Zones.ids(before, :battlefield)) - 1

    assert length(Zones.ids(after_st, {:hand, :alice})) ==
             length(Zones.ids(before, {:hand, :alice})) + 1
  end

  defp assert_cost_element_paid!({:mana, _}, before, after_st, _src_oid, _evs) do
    assert after_st.players.alice.mana_pool.mana[:G] ==
             before.players.alice.mana_pool.mana[:G] - 1
  end
end
