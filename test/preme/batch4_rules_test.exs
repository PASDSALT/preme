defmodule Preme.Batch4RulesTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Validator
  alias Preme.Layers.DependencySolver
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.StepExecutor
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.Templates.Slots
  alias Preme.TestCardStore
  alias Preme.Turn

  setup_all do
    store = TestCardStore.default!()
    lib = Templates.load!()
    {:ok, store: store, lib: lib}
  end

  defp defn_by_name!(store, name) do
    {:ok, defn} = CardStore.fetch_by_name(store, name)
    defn
  end

  defp make_state(store, opts) do
    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: Keyword.get(opts, :active, :alice),
        step: Keyword.get(opts, :step, :precombat_main),
        seed: Keyword.get(opts, :seed, 0),
        predefined_tokens: CardStore.predefined_tokens(store),
        players: %{
          alice: Keyword.get(opts, :alice, %{}),
          bob: Keyword.get(opts, :bob, %{})
        }
      })

    {state, labels}
  end

  defp oid_for(state, labels, label) do
    view = Projection.omniscient(state)
    Map.fetch!(view.entity_to_object, Map.fetch!(labels, label))
  end

  describe "CR 109.2, CR 112.1a & CR 115: Predicates and Targeting" do
    test "CR 112.1a: :spell matches stack cards and never matches abilities on the stack", %{
      store: store
    } do
      cub = defn_by_name!(store, "Bear Cub")
      bouncer = defn_by_name!(store, "Bigfin Bouncer")

      {state, labels} =
        make_state(store,
          alice: %{hand: [%{card_def: cub, label: "cub"}], battlefield: []},
          bob: %{battlefield: [%{card_def: bouncer, label: "bouncer"}]}
        )

      cub_oid = oid_for(state, labels, "cub")

      # Move cub to stack as a spell, and put a synthetic ability object on the stack.
      {state, [moved]} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: cub_oid,
          to: :stack,
          controller_id: :alice,
          reason: :cast_spell,
          stack_data: %{kind: :spell, caster_id: :alice}
        })

      spell_oid = moved.new_object_id
      {ab_oid, state} = GameState.allocate_object_id(state)
      {ts, state} = GameState.allocate_timestamp(state)

      ab_obj = %GameObject{
        object_id: ab_oid,
        kind: :ability,
        owner_id: :bob,
        controller_id: :bob,
        zone: :stack,
        base: nil,
        stack_data: %{kind: :triggered_ability, controller_id: :bob, effect: nil},
        timestamp: ts,
        entered_turn: state.turn_number
      }

      state = %{
        state
        | zones: Map.update!(state.zones, :stack, &[ab_oid | &1]),
          objects: Map.put(state.objects, ab_oid, ab_obj)
      }

      spec = %TargetSpec{id: :t1, filter: :spell, count: 1}
      ctx = %{controller_id: :alice, source_object_id: nil, stack_object_id: nil}
      legal = Targeting.legal_targets(state, spec, ctx)

      assert legal == [{:object, spell_oid}]
      refute {:object, ab_oid} in legal
    end

    test "CR 115.5: a counterspell cannot target itself when cast onto an empty stack", %{
      store: store
    } do
      cancel = defn_by_name!(store, "Cancel")
      island = defn_by_name!(store, "Island")

      {state, labels} =
        make_state(store,
          alice: %{
            hand: [%{card_def: cancel, label: "cancel"}],
            battlefield: List.duplicate(%{card_def: island}, 3)
          }
        )

      cancel_oid = oid_for(state, labels, "cancel")

      assert {:error, :no_legal_targets} =
               Engine.handle_action(state, :alice, {:cast_spell, cancel_oid})
    end

    test "CR 109.2: Anthem static ability buffs battlefield creatures only, not creature spells on stack",
         %{store: store} do
      anthem = defn_by_name!(store, "Anthem of Champions")
      cub = defn_by_name!(store, "Bear Cub")

      {state, labels} =
        make_state(store,
          alice: %{
            battlefield: [
              %{card_def: anthem, label: "anthem"},
              %{card_def: cub, label: "bf_cub"}
            ],
            hand: [%{card_def: cub, label: "stack_cub"}]
          }
        )

      stack_cub_hand_oid = oid_for(state, labels, "stack_cub")

      {state, [moved]} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: stack_cub_hand_oid,
          to: :stack,
          controller_id: :alice,
          reason: :cast_spell,
          stack_data: %{kind: :spell, caster_id: :alice}
        })

      bf_chars = Characteristics.get!(state, oid_for(state, labels, "bf_cub"))
      stack_chars = Characteristics.get!(state, moved.new_object_id)

      assert {bf_chars.power, bf_chars.toughness} == {3, 3}
      assert {stack_chars.power, stack_chars.toughness} == {2, 2}
    end

    test "CR 608.2b: multi-target revalidation keeps legal targets when only one target becomes illegal",
         %{store: store} do
      cub = defn_by_name!(store, "Bear Cub")

      {state, labels} =
        make_state(store,
          alice: %{
            battlefield: [
              %{card_def: cub, label: "c1"},
              %{card_def: cub, label: "c2"}
            ]
          }
        )

      c1_oid = oid_for(state, labels, "c1")
      c2_oid = oid_for(state, labels, "c2")

      # Move c1 to graveyard so it becomes illegal while c2 stays legal.
      {state, _} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: c1_oid,
          to: {:graveyard, :alice},
          reason: :effect
        })

      spec1 = %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
      spec2 = %TargetSpec{id: :t2, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}

      fake_stack_obj = %GameObject{
        object_id: 999,
        kind: :card,
        owner_id: :alice,
        controller_id: :alice,
        zone: :stack,
        timestamp: 1,
        stack_data: %{
          kind: :spell,
          caster_id: :alice,
          target_specs: [spec1, spec2],
          targets: %{t1: [{:object, c1_oid}], t2: [{:object, c2_oid}]}
        }
      }

      state = %{
        state
        | zones: Map.update!(state.zones, :stack, &[999 | &1]),
          objects: Map.put(state.objects, 999, fake_stack_obj)
      }

      assert {:ok, valid, illegal} = Targeting.revalidate_targets(state, fake_stack_obj)
      assert valid == %{t1: [], t2: [{:object, c2_oid}]}
      assert illegal == %{t1: [{:object, c1_oid}]}
    end
  end

  describe "CR 613, CR 122.1a & CR 107.1b: Layers 6 & 7c, Counters, Timestamps & RuleEffects" do
    test "CR 122.1a (PIE finding #5): off-battlefield creature card with +1/+1 counter still evaluates Layer 7c with slow path active",
         %{store: store} do
      anthem = defn_by_name!(store, "Anthem of Champions")
      cub = defn_by_name!(store, "Bear Cub")

      {state, labels} =
        make_state(store,
          alice: %{
            battlefield: [%{card_def: anthem, label: "anthem"}],
            exile: [%{card_def: cub, label: "exiled_cub", counters: %{"+1/+1" => 2}}]
          }
        )

      exiled_oid = oid_for(state, labels, "exiled_cub")
      chars = Characteristics.get!(state, exiled_oid)

      # Anthem does not buff exiled cards, but the +1/+1 counters on the creature card DO apply (CR 122.1a).
      assert {chars.power, chars.toughness} == {4, 4}
    end

    test "CR 122.1a (PIE finding #4): +1/+1 counters on a noncreature permanent do not modify P/T or crash",
         %{store: store} do
      anthem = defn_by_name!(store, "Anthem of Champions")

      {state, labels} =
        make_state(store,
          alice: %{
            battlefield: [%{card_def: anthem, label: "anthem", counters: %{"+1/+1" => 2}}]
          }
        )

      chars = Characteristics.get!(state, oid_for(state, labels, "anthem"))
      assert chars.power == nil
      assert chars.toughness == nil
    end

    test "CR 107.1b & CR 514.2: negative P/T is never clamped and expires at cleanup", %{
      store: store
    } do
      turtle = defn_by_name!(store, "Aegis Turtle")

      {state, labels} =
        make_state(store, alice: %{battlefield: [%{card_def: turtle, label: "t"}]})

      t_oid = oid_for(state, labels, "t")

      eff = %ContinuousEffect{
        id: nil,
        timestamp: nil,
        controller_id: :alice,
        source_object_id: nil,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([t_oid]),
        modifications: [{:layer7c, {:modify_pt, {-2, -2}}}]
      }

      {state, _} = EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{effect: eff})
      chars = Characteristics.get!(state, t_oid)
      assert {chars.power, chars.toughness} == {-2, 3}

      {state, _} =
        EventPipeline.apply_event(state, %Events.ExpireContinuousEffects{
          duration: :until_end_of_turn
        })

      chars_after = Characteristics.get!(state, t_oid)
      assert {chars_after.power, chars_after.toughness} == {0, 5}
    end

    test "CR 613.7e: setup moves an attached Aura timestamp ONLY when listed before its host", %{
      store: store
    } do
      pacifism = defn_by_name!(store, "Pacifism")
      cub = defn_by_name!(store, "Bear Cub")
      anthem = defn_by_name!(store, "Anthem of Champions")

      # Aura listed BEFORE host -> aura timestamp moves immediately after host (before anthem).
      {state1, labels1} =
        make_state(store,
          alice: %{
            battlefield: [
              %{card_def: pacifism, label: "pac", attached_to_label: "cub"},
              %{card_def: cub, label: "cub"},
              %{card_def: anthem, label: "anthem"}
            ]
          }
        )

      v1 = Projection.omniscient(state1)
      ts_cub1 = v1.objects[oid_for(state1, labels1, "cub")].timestamp
      ts_pac1 = v1.objects[oid_for(state1, labels1, "pac")].timestamp
      ts_ant1 = v1.objects[oid_for(state1, labels1, "anthem")].timestamp
      assert ts_cub1 < ts_pac1 and ts_pac1 < ts_ant1

      # Aura listed AFTER host and after anthem -> keeps its own later timestamp (after anthem).
      {state2, labels2} =
        make_state(store,
          alice: %{
            battlefield: [
              %{card_def: cub, label: "cub"},
              %{card_def: anthem, label: "anthem"},
              %{card_def: pacifism, label: "pac", attached_to_label: "cub"}
            ]
          }
        )

      v2 = Projection.omniscient(state2)
      ts_cub2 = v2.objects[oid_for(state2, labels2, "cub")].timestamp
      ts_ant2 = v2.objects[oid_for(state2, labels2, "anthem")].timestamp
      ts_pac2 = v2.objects[oid_for(state2, labels2, "pac")].timestamp
      assert ts_cub2 < ts_ant2 and ts_ant2 < ts_pac2
    end
  end

  describe "CR 704.5m & CR 702.33: Aura SBA, Kicker & CR 734.1 Rollback" do
    test "CR 704.5m: an unattached Aura on the battlefield is put into its owner's graveyard as an SBA",
         %{store: store} do
      pacifism = defn_by_name!(store, "Pacifism")

      {state, labels} =
        make_state(store, alice: %{battlefield: [%{card_def: pacifism, label: "pac"}]})

      assert {:ok, next_state, _} = Turn.grant_priority_with_sba(state, :alice, [])
      view = Projection.omniscient(next_state)
      pac_obj = view.objects[Map.fetch!(view.entity_to_object, labels["pac"])]
      assert pac_obj.zone == :graveyard
    end

    test "CR 702.33a & CR 202.3: kicker increases total cost while printed mana_value stays 1, and invalid kicker rolls back",
         %{store: store} do
      burst = defn_by_name!(store, "Burst Lightning")
      mountain = defn_by_name!(store, "Mountain")

      {state, labels} =
        make_state(store,
          alice: %{
            hand: [%{card_def: burst, label: "burst"}],
            battlefield: List.duplicate(%{card_def: mountain}, 5)
          }
        )

      burst_oid = oid_for(state, labels, "burst")

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_kicker}, s1, _} =
               Engine.handle_action(state, :alice, {:cast_spell, burst_oid})

      # Rejects kicker count > 1 (CR 702.33a) and supports CR 734.1 :cancel rollback.
      assert {:error, :invalid_kicker_choice} =
               Engine.handle_action(s1, :alice, {:respond, 2})

      assert {:ok, rolled_back, [%Events.ActionCancelled{}]} =
               Engine.handle_action(s1, :alice, {:respond, :cancel})

      assert rolled_back == state

      # Kicked = true -> target bob -> pay_mana shows cost {4}{R}, while mana_value stays 1!
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, s2, _} =
               Engine.handle_action(s1, :alice, {:respond, true})

      assert {:awaiting_input, :alice,
              %Prompt{kind: :pay_mana, options: %{cost: total_cost, spell_id: stack_oid}}, s3, _} =
               Engine.handle_action(s2, :alice, {:respond, [{:player, :bob}]})

      assert total_cost == %{R: 1, generic: 4}
      assert Characteristics.get!(s3, stack_oid).mana_value == 1
    end
  end

  describe "CR 603.3d: Targeted Triggers & Pre-removal Before :order_triggers" do
    test "unsatisfiable non-stack targeted trigger is pre-removed before :order_triggers so 1 remaining trigger stacks directly",
         %{store: store} do
      bouncer = defn_by_name!(store, "Bigfin Bouncer")
      # Create a simple untargeted ETB creature alongside Bigfin Bouncer (no opponent creatures!).
      etb_gain_life = %CardDefinition{
        oracle_id: "test-etb-life",
        name: "Test Life ETB",
        layout: "normal",
        types: [:creature],
        power: 1,
        toughness: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :triggered,
            event: :enters_battlefield,
            filter: :self,
            targets: [],
            effect: {:change_life, :gain, :controller, 1}
          }
        ],
        supported?: true
      }

      {state, labels} =
        make_state(store,
          alice: %{
            hand: [
              %{card_def: bouncer, label: "bouncer"},
              %{card_def: etb_gain_life, label: "healer"}
            ]
          },
          bob: %{battlefield: []}
        )

      # Move both to battlefield simultaneously so both ETB triggers queue at once.
      {state, _} =
        EventPipeline.apply_all(state, [
          %Events.MoveZone{
            object_id: oid_for(state, labels, "bouncer"),
            to: :battlefield,
            controller_id: :alice,
            reason: :effect
          },
          %Events.MoveZone{
            object_id: oid_for(state, labels, "healer"),
            to: :battlefield,
            controller_id: :alice,
            reason: :effect
          }
        ])

      # Must NOT emit :order_triggers because Bigfin Bouncer has no legal target (CR 603.3d).
      assert {:ok, stacked_state, evs} = Turn.grant_priority_with_sba(state, :alice, [])
      assert Enum.any?(evs, &match?(%Events.TriggerRemoved{reason: :no_legal_targets}, &1))
      view = Projection.omniscient(stacked_state)
      assert length(view.stack) == 1
    end
  end

  describe "Templates & Oracle Adapter Batch 4 Strictness" do
    test "keyword_list enforces exact English list grammar and rejects malformed lists" do
      assert {:ok, [:menace]} = Slots.parse_value(:keyword_list, "menace", %{})

      assert {:ok, [:trample, :lifelink]} =
               Slots.parse_value(:keyword_list, "trample and lifelink", %{})

      assert {:ok, [:flying, :first_strike, :lifelink]} =
               Slots.parse_value(:keyword_list, "flying, first strike, and lifelink", %{})

      assert {:error, _} = Slots.parse_value(:keyword_list, "flying, trample", %{})
      assert {:error, _} = Slots.parse_value(:keyword_list, "flying, and trample", %{})
      assert {:error, _} = Slots.parse_value(:keyword_list, "flying and haste and trample", %{})
      assert {:error, _} = Slots.parse_value(:keyword_list, "flying and flying", %{})
    end

    test "damage_subject excludes non-damageable objects like artifact or enchantment", %{
      lib: lib
    } do
      slot_ctx = %{
        subjects: lib.subjects_by_domain,
        keywords: lib.keywords,
        subject_parts: lib.subject_parts
      }

      assert {:ok, {:target_spec, :any_target}} =
               Slots.parse_value(:damage_subject, "any target", slot_ctx)

      assert {:ok, :each_opponent} =
               Slots.parse_value(:damage_subject, "each opponent", slot_ctx)

      assert {:error, _} =
               Slots.parse_value(
                 :damage_subject,
                 "target artifact or enchantment",
                 slot_ctx
               )

      assert {:error, _} =
               Slots.parse_value(
                 :damage_subject,
                 "target nonland permanent an opponent controls",
                 slot_ctx
               )
    end

    test "Preflight validates trigger_targets keys (mode, from, stack targets) and blocks unknown shapes",
         %{
           store: store
         } do
      base = fn tt_entry ->
        %{
          "setup" => %{"alice" => %{}, "bob" => %{}},
          "steps" => [
            %{"pass" => "alice", "choices" => %{"alice" => %{"trigger_targets" => [tt_entry]}}}
          ]
        }
      end

      assert :ok =
               Preflight.check(
                 base.(%{"trigger" => "bouncer", "targets" => ["cub"]}),
                 store
               )

      assert :ok =
               Preflight.check(
                 base.(%{"trigger" => "bouncer", "mode" => 1, "targets" => ["cub"]}),
                 store
               )

      assert {:blocked, _} =
               Preflight.check(
                 base.(%{"trigger" => "bouncer", "mode" => "bad", "targets" => ["cub"]}),
                 store
               )

      # Batch 10 supports "from" on trigger_targets; unknown keys remain blocked.
      assert :ok =
               Preflight.check(
                 base.(%{"trigger" => "bouncer", "from" => "other", "targets" => ["cub"]}),
                 store
               )

      assert {:blocked, _} =
               Preflight.check(
                 base.(%{"trigger" => "bouncer", "bogus" => "other", "targets" => ["cub"]}),
                 store
               )

      # Batch 8 supports stack-object target maps (e.g. Bolt Bend); unknown map shapes remain blocked.
      assert :ok =
               Preflight.check(
                 base.(%{"trigger" => "bouncer", "targets" => [%{"trigger" => "x"}]}),
                 store
               )

      assert {:blocked, _} =
               Preflight.check(
                 base.(%{"trigger" => "bouncer", "targets" => [%{"unknown_ref" => "x"}]}),
                 store
               )
    end

    test "StepExecutor fails on unused cast.kicked and distinguishes explicit targets: [] from omitted targets",
         %{store: store} do
      cub = defn_by_name!(store, "Bear Cub")
      stab = defn_by_name!(store, "Stab")
      forest = defn_by_name!(store, "Forest")
      swamp = defn_by_name!(store, "Swamp")

      # Unused `kicked: true` on non-kicker spell fails a legal step.
      {state1, labels1} =
        make_state(store,
          alice: %{
            hand: [%{card_def: cub, label: "cub"}],
            battlefield: [%{card_def: forest}, %{card_def: forest}]
          }
        )

      assert {:fail, msg} =
               StepExecutor.run_steps(
                 state1,
                 [%{"cast" => %{"card" => "cub", "kicked" => true}}],
                 labels1
               )

      assert msg =~ "unused answer(s) on cast: kicked"

      # Explicit `targets: []` under `illegal:` is rejected by engine (not auto-answered!)
      # even when there is only 1 legal creature on the battlefield.
      {state2, labels2} =
        make_state(store,
          alice: %{
            hand: [%{card_def: stab, label: "stab"}],
            battlefield: [%{card_def: swamp}]
          },
          bob: %{battlefield: [%{card_def: cub, label: "cub"}]}
        )

      assert :ok =
               StepExecutor.run_steps(
                 state2,
                 [%{"illegal" => %{"cast" => %{"card" => "stab", "targets" => []}}}],
                 labels2
               )
    end

    test "IR.Validator rejects undeclared target slots and malformed modifications" do
      assert {:error, {:undeclared_target_slot, :t1, _}} =
               Validator.validate_effect({:destroy, {:slot, :t1}}, MapSet.new())

      assert :ok =
               Validator.validate_effect({:destroy, {:slot, :t1}}, MapSet.new([:t1]))

      assert {:error, {:unsupported_predicate, {:mfa, Foo, :bar, []}}} =
               Validator.validate_predicate({:mfa, Foo, :bar, []})
    end
  end

  describe "Review Fix Regressions" do
    test "CR 613.7e: multiple attachments before host preserve relative order, chains sort host-first, cycles rejected",
         %{store: store} do
      pac = defn_by_name!(store, "Pacifism")
      courage = defn_by_name!(store, "Unflinching Courage")
      cub = defn_by_name!(store, "Bear Cub")

      # Two attachments listed before host -> preserve [pac, courage] order after cub.
      {s1, l1} =
        make_state(store,
          alice: %{
            battlefield: [
              %{card_def: pac, label: "a1", attached_to_label: "cub"},
              %{card_def: courage, label: "a2", attached_to_label: "cub"},
              %{card_def: cub, label: "cub"}
            ]
          }
        )

      v1 = Projection.omniscient(s1)
      ts_cub = v1.objects[oid_for(s1, l1, "cub")].timestamp
      ts_a1 = v1.objects[oid_for(s1, l1, "a1")].timestamp
      ts_a2 = v1.objects[oid_for(s1, l1, "a2")].timestamp
      assert ts_cub < ts_a1 and ts_a1 < ts_a2

      # Attachment chain [a1 -> a2, a2 -> cub, cub] -> cub < a2 < a1.
      {s2, l2} =
        make_state(store,
          alice: %{
            battlefield: [
              %{card_def: pac, label: "a1", attached_to_label: "a2"},
              %{card_def: courage, label: "a2", attached_to_label: "cub"},
              %{card_def: cub, label: "cub"}
            ]
          }
        )

      v2 = Projection.omniscient(s2)

      assert v2.objects[oid_for(s2, l2, "cub")].timestamp <
               v2.objects[oid_for(s2, l2, "a2")].timestamp

      assert v2.objects[oid_for(s2, l2, "a2")].timestamp <
               v2.objects[oid_for(s2, l2, "a1")].timestamp

      # Attachment cycle rejected cleanly.
      assert {:error, :cyclic_setup_attachments} =
               Engine.from_setup(%{
                 turn_order: [:alice, :bob],
                 active_player_id: :alice,
                 step: :precombat_main,
                 players: %{
                   alice: %{
                     battlefield: [
                       %{card_def: pac, label: "a1", attached_to_label: "a2"},
                       %{card_def: courage, label: "a2", attached_to_label: "a1"}
                     ]
                   },
                   bob: %{}
                 }
               })
    end

    test "CR 613.6: floating effect whose Layer 6 started set is empty stays locked to empty in post-layer RuleEffects",
         %{store: store} do
      cub = defn_by_name!(store, "Bear Cub")
      {state, labels} = make_state(store, alice: %{battlefield: [%{card_def: cub, label: "cub"}]})
      cub_oid = oid_for(state, labels, "cub")

      # Floating effect with false condition in Layer 6 and a :rule mod; must NOT re-evaluate in RuleEffects.
      eff = %ContinuousEffect{
        id: nil,
        timestamp: nil,
        controller_id: :alice,
        source_object_id: nil,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([cub_oid]),
        condition: false,
        modifications: [
          {:layer6, {:grant_keyword, :flying}},
          {:rule, :cant_attack}
        ]
      }

      {state, _} = EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{effect: eff})
      snap = Characteristics.snapshot(state)
      refute MapSet.member?(snap.chars[cub_oid].keywords, :flying)
      refute MapSet.member?(snap.rules.cant_attack, cub_oid)
    end

    test "CR 701.8a / CR 702.12b / CR 608.2h: simultaneous DestroyPermanent honors pre-batch static indestructible grant",
         %{store: store} do
      cub = defn_by_name!(store, "Bear Cub")

      granter = %CardDefinition{
        oracle_id: "test-indestructible-granter",
        name: "Test Shield",
        layout: "normal",
        types: [:enchantment],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: {:and, [:permanent, {:type, :creature}, {:controller, :you}]},
            modifications: [{:layer6, {:grant_keyword, :indestructible}}],
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      {state, labels} =
        make_state(store,
          alice: %{
            battlefield: [
              %{card_def: granter, label: "shield"},
              %{card_def: cub, label: "cub"}
            ]
          }
        )

      shield_oid = oid_for(state, labels, "shield")
      cub_oid = oid_for(state, labels, "cub")

      # Destroy shield and cub simultaneously: shield dies, cub survives because it had
      # indestructible in the pre-batch snapshot (CR 608.2h / CR 702.12b).
      {after_state, _} =
        EventPipeline.apply_all(state, [
          %Events.DestroyPermanent{object_id: shield_oid, reason: :effect},
          %Events.DestroyPermanent{object_id: cub_oid, reason: :effect}
        ])

      view = Projection.omniscient(after_state)
      assert view.objects[Map.fetch!(view.entity_to_object, labels["shield"])].zone == :graveyard
      assert view.objects[Map.fetch!(view.entity_to_object, labels["cub"])].zone == :battlefield
    end

    test "DependencySolver treats Layer 6 {:grant_keyword, _} groups as dependency-free and layers extract :kicker/:enchant",
         %{store: store} do
      effs = [
        %{
          condition: nil,
          filter: :attached,
          modifications: [{:layer6, {:grant_keyword, :trample}}]
        },
        %{
          condition: nil,
          filter: :attached,
          modifications: [{:layer6, {:grant_keyword, :lifelink}}]
        }
      ]

      assert DependencySolver.dependency_free_group?(:layer6, effs)

      burst = defn_by_name!(store, "Burst Lightning")
      pac = defn_by_name!(store, "Pacifism")

      {state, labels} =
        make_state(store,
          alice: %{
            hand: [
              %{card_def: burst, label: "burst"},
              %{card_def: pac, label: "pac"}
            ]
          }
        )

      assert MapSet.member?(
               Characteristics.get!(state, oid_for(state, labels, "burst")).keywords,
               :kicker
             )

      assert MapSet.member?(
               Characteristics.get!(state, oid_for(state, labels, "pac")).keywords,
               :enchant
             )
    end

    test "StepExecutor spends pre-existing pool mana first even when explicit pay adds earlier-color mana",
         %{store: store} do
      cub = defn_by_name!(store, "Bear Cub")
      plains = defn_by_name!(store, "Plains")
      forest = defn_by_name!(store, "Forest")

      {state, labels} =
        make_state(store,
          alice: %{
            hand: [%{card_def: cub, label: "cub"}],
            battlefield: [
              %{card_def: plains, label: "p1"},
              %{card_def: forest, label: "f1"}
            ]
          }
        )

      # Float {C: 1} in Alice's mana pool before casting Bear Cub ({1}{G}) with pay: [p1, f1].
      # Pre-existing {C: 1} must be spent for {1}, leaving {W: 1} (NOT {C: 1}) in pool!
      {state, _} =
        EventPipeline.apply_event(state, %Events.AddMana{
          player_id: :alice,
          mana_type: :C,
          amount: 1
        })

      assert :ok =
               StepExecutor.run_steps(
                 state,
                 [
                   %{"cast" => %{"card" => "cub", "pay" => ["p1", "f1"]}},
                   %{"expect" => %{"alice" => %{"mana_pool" => %{"W" => 1}}}}
                 ],
                 labels
               )
    end

    test "StepExecutor records auto_ordered_batches for interchangeable targeted triggers across :choose_targets",
         %{store: store} do
      bouncer = defn_by_name!(store, "Bigfin Bouncer")
      cub = defn_by_name!(store, "Bear Cub")
      plains = defn_by_name!(store, "Plains")

      {state, labels} =
        make_state(store,
          alice: %{
            hand: [
              %{card_def: bouncer, label: "b1"},
              %{card_def: bouncer, label: "b2"},
              %{card_def: plains, label: "plains"}
            ]
          },
          bob: %{battlefield: [%{card_def: cub, label: "cub"}]}
        )

      # Put both Bigfin Bouncers onto the battlefield simultaneously so both targeted
      # triggers queue with 1 legal target each (unambiguous_targets?: true).
      {state, _} =
        EventPipeline.apply_all(state, [
          %Events.MoveZone{
            object_id: oid_for(state, labels, "b1"),
            to: :battlefield,
            controller_id: :alice
          },
          %Events.MoveZone{
            object_id: oid_for(state, labels, "b2"),
            to: :battlefield,
            controller_id: :alice
          }
        ])

      # Playing a land triggers grant_priority_with_sba -> flushes both pending triggers
      # through :order_triggers (auto-ordered) and two :choose_targets prompts (auto-answered).
      # Both stack orderings must pass because the auto-ordered batch is tracked across
      # the subsequent :choose_targets prompts.
      assert :ok =
               StepExecutor.run_steps(
                 state,
                 [
                   %{"play_land" => "plains"},
                   %{
                     "expect" => %{
                       "stack" => [%{"trigger" => "b1"}, %{"trigger" => "b2"}]
                     }
                   }
                 ],
                 labels
               )

      assert :ok =
               StepExecutor.run_steps(
                 state,
                 [
                   %{"play_land" => "plains"},
                   %{
                     "expect" => %{
                       "stack" => [%{"trigger" => "b2"}, %{"trigger" => "b1"}]
                     }
                   }
                 ],
                 labels
               )
    end

    test "Preflight allows trigger_order from and blocks unknown keys and pass_until: pregame", %{
      store: store
    } do
      sc_from = %{
        "setup" => %{"alice" => %{}, "bob" => %{}},
        "steps" => [
          %{
            "pass" => "alice",
            "choices" => %{
              "alice" => %{"trigger_order" => [%{"trigger" => "a", "from" => "b"}]}
            }
          }
        ]
      }

      # Batch 10 supports "from" on trigger_order; unknown keys remain blocked.
      assert :ok = Preflight.check(sc_from, store)

      sc_bad_key = %{
        "setup" => %{"alice" => %{}, "bob" => %{}},
        "steps" => [
          %{
            "pass" => "alice",
            "choices" => %{
              "alice" => %{"trigger_order" => [%{"trigger" => "a", "bogus" => "b"}]}
            }
          }
        ]
      }

      assert {:blocked, _} = Preflight.check(sc_bad_key, store)

      sc_pregame = %{
        "setup" => %{"alice" => %{}, "bob" => %{}},
        "steps" => [%{"pass_until" => "pregame"}]
      }

      assert {:blocked, _} = Preflight.check(sc_pregame, store)
    end
  end
end
