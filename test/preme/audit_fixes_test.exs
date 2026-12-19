defmodule Preme.AuditFixesTest do
  @moduledoc """
  Regression tests for every finding from the Batch 6 (A1–A9) and Batch 7 (B1–B13) audits,
  plus related general-case invariants. Each test fails without its corresponding fix.
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.LKI
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.Templates.Loader
  alias Preme.Templates.Slots
  alias Preme.TestCardStore

  setup_all do
    store = TestCardStore.default!()
    {:ok, lib} = Loader.load()
    %{store: store, lib: lib}
  end

  defp run(store, scenario) do
    Runner.run_scenario(Map.put_new(scenario, "id", "audit-test"), "test.yaml", store)
  end

  defp put_custom_card(store, name, %CardDefinition{} = defn) do
    %{
      store
      | by_name: Map.put(store.by_name, name, defn),
        by_oracle_id: Map.put(store.by_oracle_id, defn.oracle_id, defn)
    }
  end

  defp build_state(setup_map, store) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store)
    {state, labels}
  end

  defp obj_id_for(state, labels, label) do
    eid = Map.fetch!(labels, label)
    Projection.omniscient(state).entity_to_object |> Map.fetch!(eid)
  end

  # ============================================================================
  # Batch 6 Audit Findings (A1 – A9)
  # ============================================================================

  describe "A1: illegal pay_cost always taps available lands on trial copy" do
    test "catches an undercharged Ward cost even when available lands cannot pay the advertised cost",
         %{store: store} do
      # Alice has 1 untapped Island. A paused :pay_optional_cost prompt advertises Ward {2},
      # but its continuation has a simulated undercharging bug (mana_cost: %{generic: 1}).
      # With A1 fixed, StepExecutor taps the 1 Island on the trial copy and sends %{U: 1},
      # which the undercharged continuation accepts — so the illegal check FAILS (catching the bug).
      # Without A1, mana_cost_payable_with_lands? returned false, skipped tapping the Island,
      # sent 0 mana, and wrongly let the illegal check pass.
      defmodule UnderchargedWardHelper do
        def finish(st, _arg, evs), do: {:ok, %{st | priority_player_id: :alice}, evs}
      end

      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"isl" => "Island"}]},
            "bob" => %{}
          },
          store
        )

      {prompt_id, state} = GameState.allocate_prompt_id(state)

      buggy_prompt = %Prompt{
        id: prompt_id,
        player_id: :alice,
        kind: :pay_optional_cost,
        message: "Pay optional cost.",
        allow_mana_abilities?: true,
        options: %{
          cost: [{:mana, %{generic: 2}}],
          mana_cost: %{generic: 2},
          life_cost: 0,
          non_mana_payable?: true,
          pool: %{},
          reason: :ward,
          stack_object_ids: []
        },
        continuation:
          {VM, :handle_pay_optional_cost,
           %{
             costs: [{:mana, %{generic: 1}}],
             mana_cost: %{generic: 1},
             life_cost: 0,
             stack_oids: [],
             frames: [],
             ctx: %{controller_id: :bob},
             env: %{},
             on_complete: {UnderchargedWardHelper, :finish, nil}
           }}
      }

      paused = %{state | pending_prompt: buggy_prompt, priority_player_id: nil}

      assert {:fail, reason} =
               StepExecutor.resolve_pending_prompt(paused, labels, %{
                 "alice" => %{"illegal" => %{"pay_cost" => true}, "pay_cost" => false}
               })

      assert reason =~ "illegal choice alice.illegal.pay_cost was accepted"

      # And with an honest Ward {2} engine, 1 untapped Island properly rejects illegal pay_cost: true
      # while 2 untapped Islands fails the illegal check.
      res_ok =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"swamp" => "Swamp"}, %{"isl" => "Island"}],
              "hand" => [%{"stab" => "Stab"}]
            },
            "bob" => %{"battlefield" => [%{"prowler" => "Cackling Prowler"}]}
          },
          "steps" => [
            %{"cast" => %{"card" => "stab", "targets" => ["prowler"], "pay" => ["swamp"]}},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{
                "alice" => %{"illegal" => %{"pay_cost" => true}, "pay_cost" => false}
              }
            },
            %{"expect" => %{"stab" => %{"zone" => "graveyard"}}}
          ]
        })

      assert res_ok.status == :pass
    end
  end

  describe "A2: optional_cost_payable? preserves pool surplus for filters and unlimited filters" do
    test "pool {R} surplus + Three Tree Mascot makes Ward {W} payable (adapter must not auto-decline)",
         %{store: store} do
      ward_w_card = %CardDefinition{
        oracle_id: "test-ward-w",
        name: "Test Ward White",
        layout: "normal",
        mana_cost: %{generic: 1},
        mana_value: 1,
        types: [:creature],
        subtypes: ["Bear"],
        power: 2,
        toughness: 2,
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :keyword, keywords: [{:ward, [{:mana, %{W: 1}}]}]}
        ],
        supported?: true
      }

      store = put_custom_card(store, "Test Ward White", ward_w_card)

      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"swamp" => "Swamp"},
                %{"mtn" => "Mountain"},
                %{"mascot" => "Three Tree Mascot"}
              ],
              "hand" => [%{"stab" => "Stab"}]
            },
            "bob" => %{"battlefield" => [%{"target_w" => "Test Ward White"}]}
          },
          "steps" => [
            %{"activate" => %{"card" => "mtn", "line" => 1}},
            %{"cast" => %{"card" => "stab", "targets" => ["target_w"], "pay" => ["swamp"]}},
            %{"pass_until" => "stack_empty"}
          ]
        })

      assert res.status == :fail
      assert res.reason =~ "unanswered question: pay_optional_cost"
    end

    test "pool {C}{C} surplus + unlimited color filter makes Ward {W}{U} payable", %{store: store} do
      ward_wu_card = %CardDefinition{
        oracle_id: "test-ward-wu",
        name: "Test Ward WU",
        layout: "normal",
        mana_cost: %{generic: 2},
        mana_value: 2,
        types: [:creature],
        subtypes: ["Bear"],
        power: 2,
        toughness: 2,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :keyword,
            keywords: [{:ward, [{:mana, %{W: 1, U: 1}}]}]
          }
        ],
        supported?: true
      }

      unlimited_filter = %CardDefinition{
        oracle_id: "test-unlimited-filter",
        name: "Test Prism",
        layout: "normal",
        mana_cost: %{generic: 2},
        mana_value: 2,
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [{:mana, %{generic: 1}}],
            targets: [],
            effect: {:add_mana_choice, [:W, :U, :B, :R, :G], 1},
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store =
        store
        |> put_custom_card("Test Ward WU", ward_wu_card)
        |> put_custom_card("Test Prism", unlimited_filter)

      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"swamp" => "Swamp"},
                %{"cb1" => "Crawling Barrens"},
                %{"cb2" => "Crawling Barrens"},
                %{"prism" => "Test Prism"}
              ],
              "hand" => [%{"stab" => "Stab"}]
            },
            "bob" => %{"battlefield" => [%{"target_wu" => "Test Ward WU"}]}
          },
          "steps" => [
            %{"activate" => %{"card" => "cb1", "line" => 1}},
            %{"activate" => %{"card" => "cb2", "line" => 1}},
            %{"cast" => %{"card" => "stab", "targets" => ["target_wu"], "pay" => ["swamp"]}},
            %{"pass_until" => "stack_empty"}
          ]
        })

      assert res.status == :fail
      assert res.reason =~ "unanswered question: pay_optional_cost"
    end
  end

  describe "A3: Eval.lookup_lki prefers state.lki over trigger-time ctx.source_lki" do
    test "reads last existence on battlefield after attachment and power changed before leaving",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cub_a" => "Bear Cub"},
                %{"cub_b" => "Bear Cub"},
                %{"gear" => %{"card" => "Adventuring Gear", "attached_to" => "cub_a"}}
              ]
            },
            "bob" => %{}
          },
          store
        )

      cub_a_oid = obj_id_for(state, labels, "cub_a")
      cub_b_oid = obj_id_for(state, labels, "cub_b")
      gear_oid = obj_id_for(state, labels, "gear")

      trigger_gear_lki =
        LKI.from_object(
          Map.fetch!(state.objects, gear_oid),
          Characteristics.get!(state, gear_oid)
        )

      trigger_cub_lki =
        LKI.from_object(
          Map.fetch!(state.objects, cub_a_oid),
          Characteristics.get!(state, cub_a_oid)
        )

      {state, _} =
        EventPipeline.apply_all(state, [
          %Events.AttachPermanent{object_id: gear_oid, target_id: cub_b_oid},
          %Events.AddCounter{object_id: cub_a_oid, kind: "+1/+1", amount: 3}
        ])

      {state, _} =
        EventPipeline.apply_all(state, [
          %Events.DestroyPermanent{object_id: gear_oid},
          %Events.DestroyPermanent{object_id: cub_a_oid}
        ])

      assert Eval.resolve_objects(
               state,
               :equipped_creature,
               %{source_object_id: gear_oid, source_lki: trigger_gear_lki, controller_id: :alice},
               %{}
             ) == [cub_b_oid]

      assert Eval.eval_int(
               state,
               {:object_stat, :power, :self},
               %{source_object_id: cub_a_oid, source_lki: trigger_cub_lki, controller_id: :alice},
               %{}
             ) == 5

      assert Eval.eval_bool(
               state,
               {:lki_matches, :self, {:stat_cmp, :power, :gte, 5}},
               %{source_object_id: cub_a_oid, source_lki: trigger_cub_lki, controller_id: :alice},
               %{}
             ) == true
    end
  end

  describe "A4: Ward still offers optional payment even if triggering spell already left stack" do
    test "CR 702.21a / CR 118.12a: Ward prompts :pay_optional_cost after spell is countered", %{
      store: store
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"swamp" => "Swamp"},
                %{"isl1" => "Island"},
                %{"isl2" => "Island"}
              ],
              "hand" => [%{"stab" => "Stab"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"prowler" => "Cackling Prowler"},
                %{"b_isl1" => "Island"},
                %{"b_isl2" => "Island"},
                %{"b_isl3" => "Island"}
              ],
              "hand" => [%{"cancel" => "Cancel"}]
            }
          },
          store
        )

      swamp_oid = obj_id_for(state, labels, "swamp")
      swamp_ab = hd(Characteristics.get!(state, swamp_oid).abilities).id

      {:ok, state, _} =
        Engine.handle_action(state, :alice, {:activate_ability, swamp_oid, swamp_ab})

      stab_oid = obj_id_for(state, labels, "stab")
      prowler_oid = obj_id_for(state, labels, "prowler")

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, stab_oid})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, state, _} =
        Engine.handle_action(state, :alice, {:respond, [{:object, prowler_oid}]})

      {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, :auto_pay})
      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)

      state =
        Enum.reduce(["b_isl1", "b_isl2", "b_isl3"], state, fn lbl, acc ->
          oid = obj_id_for(acc, labels, lbl)
          ab = hd(Characteristics.get!(acc, oid).abilities).id
          {:ok, next, _} = Engine.handle_action(acc, :bob, {:activate_ability, oid, ab})
          next
        end)

      stab_stack_oid = obj_id_for(state, labels, "stab")
      cancel_oid = obj_id_for(state, labels, "cancel")

      {:awaiting_input, :bob, %Prompt{kind: :choose_targets}, state, _} =
        Engine.handle_action(state, :bob, {:cast_spell, cancel_oid})

      {:awaiting_input, :bob, %Prompt{kind: :pay_mana}, state, _} =
        Engine.handle_action(state, :bob, {:respond, [{:object, stab_stack_oid}]})

      {:ok, state, _} = Engine.handle_action(state, :bob, {:respond, :auto_pay})
      {:ok, state, _} = Engine.handle_action(state, :bob, :pass_priority)
      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)
      assert length(Projection.omniscient(state).stack) == 1

      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_optional_cost, options: opts}, paused,
              _} =
               Engine.handle_action(state, :bob, :pass_priority)

      assert opts.stack_object_ids == []

      assert {:ok, done, _} = Engine.handle_action(paused, :alice, {:respond, false})
      assert Projection.omniscient(done).stack == []
    end
  end

  describe "A5: AttachPermanent refuses to attach an Aura that is also a creature" do
    test "CR 303.4d / CR 303.4j: creature Aura does not attach", %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"aura" => "Pacifism"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      cub_oid = obj_id_for(state, labels, "cub")
      aura_oid = obj_id_for(state, labels, "aura")

      animate_eff = %ContinuousEffect{
        id: nil,
        timestamp: nil,
        controller_id: :alice,
        source_object_id: nil,
        duration: :permanent,
        affected_object_ids: MapSet.new([aura_oid]),
        modifications: [
          {:layer4, {:type_change, %{card_types: {:add, [:creature]}, subtypes: :keep}}}
        ]
      }

      {state, _} =
        EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{effect: animate_eff})

      assert :creature in Characteristics.get!(state, aura_oid).types
      assert "Aura" in Characteristics.get!(state, aura_oid).subtypes

      {next_state, emitted} =
        EventPipeline.apply_event(state, %Events.AttachPermanent{
          object_id: aura_oid,
          target_id: cub_oid
        })

      assert emitted == []
      assert Map.fetch!(next_state.objects, aura_oid).attached_to == nil
    end
  end

  describe "A6: attach template binds source via object_subject anaphora" do
    test "self-enters attach resolves 'it' to :self, while post-token 'Attach it' fails loudly",
         %{lib: lib} do
      equip_info = %{name: "Test Armor", types: [:artifact], subtypes: ["Equipment"]}
      spell_info = %{name: "Test Spell", types: [:sorcery], subtypes: []}

      assert {:ok, [%{kind: :triggered, effect: {:attach, :self, {:slot, :t1}}}]} =
               Templates.compile(
                 Preme.TestText.line!(:equipment_attach),
                 equip_info,
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile(
                 "When this Equipment enters, create a 1/1 white Soldier creature token. Attach it to target creature you control.",
                 equip_info,
                 lib
               )

      assert {:ok, [%{kind: :spell, effect: {:attach, {:slot, :t1}, {:slot, :t2}}}]} =
               Templates.compile("Attach target artifact to target creature.", spell_info, lib)
    end
  end

  describe "A7: trailing ' if <cond>.' rejected after compound 'and' / ', then'" do
    test "single sentence with trailing 'if' matches, compound 'and ... if ...' fails loudly", %{
      lib: lib
    } do
      spell_info = %{name: "Test Spell", types: [:sorcery], subtypes: []}

      assert {:ok, [%{kind: :spell, effect: {:if, _, {:draw_cards, :controller, 1}, nil}}]} =
               Templates.compile(
                 "Draw a card if you control a creature with power 4 or greater.",
                 spell_info,
                 lib
               )

      assert {:ok,
              [
                %{
                  kind: :spell,
                  effect:
                    {:seq,
                     [{:scry, :controller, 1}, {:if, _, {:draw_cards, :controller, 1}, nil}]}
                }
              ]} =
               Templates.compile(
                 "Scry 1. Draw a card if you control a creature with power 4 or greater.",
                 spell_info,
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile(
                 "You gain 2 life and draw a card if you control a creature with power 4 or greater.",
                 spell_info,
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile(
                 "Scry 1, then draw a card if you control a creature with power 4 or greater.",
                 spell_info,
                 lib
               )
    end
  end

  describe "A8: loyalty ability derived structurally from {:loyalty, _} cost (CR 606.2–606.3)" do
    test "enforces sorcery timing and once-per-turn limit without any :loyalty? flag", %{
      store: store,
      lib: lib
    } do
      pw_info = %{name: "Test Walker", types: [:planeswalker], subtypes: []}

      assert {:ok, [compiled_ab]} = Templates.compile("+1: Draw a card.", pw_info, lib)
      refute Map.has_key?(compiled_ab, :loyalty?)
      assert Characteristics.loyalty_ability?(compiled_ab)

      raw_loyalty_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [{:loyalty, 1}],
        targets: [],
        effect: {:draw_cards, :controller, 1},
        source_zones: [:battlefield]
      }

      pw_def = %CardDefinition{
        oracle_id: "test-pw-a8",
        name: "Test Walker A8",
        layout: "normal",
        mana_cost: %{generic: 3},
        mana_value: 3,
        types: [:planeswalker],
        loyalty: 3,
        abilities: [raw_loyalty_ab],
        supported?: true
      }

      store = put_custom_card(store, "Test Walker A8", pw_def)

      # 1. Sorcery timing: cannot activate during Bob's turn.
      {bob_turn_state, labels_bob} =
        build_state(
          %{
            "turn" => %{"active" => "bob", "step" => "precombat_main"},
            "alice" => %{"battlefield" => [%{"pw" => "Test Walker A8"}]},
            "bob" => %{}
          },
          store
        )

      {:ok, bob_turn_state, _} = Engine.handle_action(bob_turn_state, :bob, :pass_priority)
      pw_oid_bob = obj_id_for(bob_turn_state, labels_bob, "pw")

      assert {:error, _} =
               Engine.handle_action(
                 bob_turn_state,
                 :alice,
                 {:activate_ability, pw_oid_bob, {:line, 1}}
               )

      # 2. Once-per-turn limit on Alice's main phase.
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"pw" => "Test Walker A8"}]},
            "bob" => %{}
          },
          store
        )

      pw_oid = obj_id_for(state, labels, "pw")

      assert {:ok, state, _} =
               Engine.handle_action(state, :alice, {:activate_ability, pw_oid, {:line, 1}})

      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)
      {:ok, state, _} = Engine.handle_action(state, :bob, :pass_priority)

      assert {:error, :loyalty_ability_already_activated} =
               Engine.handle_action(state, :alice, {:activate_ability, pw_oid, {:line, 1}})
    end
  end

  describe "A9: choose_and_return_to_owners_hands restricted to plural creature target subjects" do
    test "accepts plural creature target and rejects singular / non-creature subjects", %{
      lib: lib
    } do
      spell_info = %{name: "Test Bounce", types: [:instant], subtypes: []}

      assert {:ok, [%{kind: :spell, effect: {:move_zone, {:slot, :t1}, :hand, %{}}}]} =
               Templates.compile(
                 Preme.TestText.line!(:separate_controllers),
                 spell_info,
                 lib
               )

      for bad_text <- [
            "Choose target creature. Return those creatures to their owners' hands.",
            "Choose target artifact. Return those creatures to their owners' hands.",
            "Choose it. Return those creatures to their owners' hands.",
            "Return two target creatures controlled by different players to its owner's hand."
          ] do
        assert {:unsupported, _} = Templates.compile(bad_text, spell_info, lib)
      end
    end
  end

  # ============================================================================
  # Batch 7 Audit Findings (B1 – B13)
  # ============================================================================

  describe "B1: Spell copies emit BecomesTargeted, triggering Ward (CR 707.10c, 702.21a)" do
    test "copying Stab onto Cackling Prowler triggers Ward for the copy", %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"u1" => "Island"},
                %{"u2" => "Island"},
                %{"b1" => "Swamp"},
                %{"u3" => "Island"},
                %{"u4" => "Island"}
              ],
              "hand" => [%{"teach" => "Teach by Example"}, %{"stab" => "Stab"}]
            },
            "bob" => %{
              "battlefield" => [%{"prowler" => "Cackling Prowler"}]
            }
          },
          "steps" => [
            %{"cast" => %{"card" => "teach", "pay" => ["u1", "u2"]}},
            %{"pass_until" => "stack_empty"},
            %{"cast" => %{"card" => "stab", "targets" => ["prowler"], "pay" => ["b1"]}},
            %{"pass" => "alice"},
            %{"pass" => "bob", "choices" => %{"alice" => %{"pay_cost" => true}}},
            %{"pass" => "alice"},
            %{"pass" => "bob", "choices" => %{"alice" => %{"new_targets" => "keep"}}},
            %{
              "expect" => %{
                "bind" => %{"stab_copy" => %{"name" => "Stab", "zone" => "stack"}}
              }
            },
            %{
              "expect" => %{
                "stack" => [
                  %{"trigger" => "prowler"},
                  %{"spell" => "stab_copy"},
                  %{"spell" => "stab"}
                ]
              }
            },
            %{"pass_until" => "stack_empty"},
            %{"expect" => %{"prowler" => %{"power" => 2, "toughness" => 1}}}
          ]
        })

      assert res.status == :pass, "expected pass, got: #{inspect(res)}"
    end
  end

  describe "B2: Choosing new targets for a spell copy passes source_chars (enforces hexproof_from)" do
    test "CR 707.10c / CR 702.11d: copied black spell cannot retarget Knight of Grace (hexproof from black)",
         %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"u1" => "Island"},
                %{"u2" => "Island"},
                %{"b1" => "Swamp"}
              ],
              "hand" => [%{"teach" => "Teach by Example"}, %{"stab" => "Stab"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"knight" => "Knight of Grace"}
              ]
            }
          },
          "steps" => [
            %{"cast" => %{"card" => "teach", "pay" => ["u1", "u2"]}},
            %{"pass_until" => "stack_empty"},
            %{"cast" => %{"card" => "stab", "targets" => ["cub"], "pay" => ["b1"]}},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{
                "alice" => %{
                  "illegal" => %{"new_targets" => ["knight"]},
                  "new_targets" => "keep"
                }
              }
            },
            %{
              "expect" => %{
                "cub" => %{"zone" => "graveyard"},
                "knight" => %{"zone" => "battlefield", "power" => 2, "toughness" => 2}
              }
            }
          ]
        })

      assert res.status == :pass, "expected pass, got: #{inspect(res)}"
    end
  end

  describe "B3: Layer 4 type changes prune uncorrelated subtypes for :keep and {:add, _}" do
    test "CR 205.3d: adding creature subtype 'Angel' to a non-creature land does not grant Angel",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"land" => "Crawling Barrens"}, %{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      land_oid = obj_id_for(state, labels, "land")
      cub_oid = obj_id_for(state, labels, "cub")

      add_angel = %ContinuousEffect{
        id: nil,
        timestamp: nil,
        controller_id: :alice,
        source_object_id: nil,
        duration: :permanent,
        affected_object_ids: MapSet.new([land_oid, cub_oid]),
        modifications: [
          {:layer4, {:type_change, %{card_types: :keep, subtypes: {:add, ["Angel"]}}}}
        ]
      }

      {state, _} =
        EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{effect: add_angel})

      refute "Angel" in Characteristics.get!(state, land_oid).subtypes
      assert "Angel" in Characteristics.get!(state, cub_oid).subtypes
    end
  end

  describe "B4: replacement_order adapter strictness" do
    test "rejects duplicate labels, unknown labels, bare strings, cross-event leakage, and exercises illegal.replacement_order",
         %{store: store} do
      base_setup = %{
        "alice" => %{
          "battlefield" => [%{"r1" => "Mountain"}, %{"tyrant" => "Twinflame Tyrant"}],
          "hand" => [%{"bolt" => "Burst Lightning"}]
        },
        "bob" => %{
          "battlefield" => [%{"barricade" => "Crystal Barricade"}, %{"cub" => "Bear Cub"}]
        }
      }

      # 1. Duplicate labels must fail.
      res_dup =
        run(store, %{
          "setup" => base_setup,
          "steps" => [
            %{"cast" => %{"card" => "bolt", "targets" => ["cub"], "pay" => ["r1"]}},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{
                "bob" => %{"replacement_order" => ["barricade", "barricade", "tyrant"]}
              }
            }
          ]
        })

      assert res_dup.status == :fail
      assert res_dup.reason =~ "duplicate"

      # 2. Unknown label must fail.
      res_unknown =
        run(store, %{
          "setup" => base_setup,
          "steps" => [
            %{"cast" => %{"card" => "bolt", "targets" => ["cub"], "pay" => ["r1"]}},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{
                "bob" => %{"replacement_order" => ["ghost_label", "barricade", "tyrant"]}
              }
            }
          ]
        })

      assert res_unknown.status == :fail
      assert res_unknown.reason =~ "unknown label"

      # 3. Bare string in settle_replacement_order (for interchangeable effects) must fail.
      res_bare =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"r1" => "Mountain"},
                %{"t1" => "Twinflame Tyrant"},
                %{"t2" => "Twinflame Tyrant"}
              ],
              "hand" => [%{"bolt" => "Burst Lightning"}]
            },
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          "steps" => [
            %{"cast" => %{"card" => "bolt", "targets" => ["cub"], "pay" => ["r1"]}},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{"bob" => %{"replacement_order" => "t1"}}
            }
          ]
        })

      assert res_bare.status == :blocked

      # 4. illegal.replacement_order MUST be tested: legal order under illegal must FAIL.
      res_ill_legal =
        run(store, %{
          "setup" => base_setup,
          "steps" => [
            %{"cast" => %{"card" => "bolt", "targets" => ["cub"], "pay" => ["r1"]}},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{
                "bob" => %{
                  "illegal" => %{"replacement_order" => ["barricade", "tyrant"]},
                  "replacement_order" => ["barricade", "tyrant"]
                }
              }
            }
          ]
        })

      assert res_ill_legal.status == :fail
      assert res_ill_legal.reason =~ "illegal choice bob.illegal.replacement_order was accepted"

      # Non-competing permanent first under illegal.replacement_order must PASS.
      res_ill_rejected =
        run(store, %{
          "setup" => base_setup,
          "steps" => [
            %{"cast" => %{"card" => "bolt", "targets" => ["cub"], "pay" => ["r1"]}},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{
                "bob" => %{
                  "illegal" => %{"replacement_order" => ["cub", "tyrant"]},
                  "replacement_order" => ["barricade", "tyrant"]
                }
              }
            },
            %{"expect" => %{"cub" => %{"zone" => "battlefield", "damage" => 0}}}
          ]
        })

      assert res_ill_rejected.status == :pass, "expected pass, got: #{inspect(res_ill_rejected)}"

      # 5. Cross-event leakage: event 1 ends early (barricade prevents it, leaving tyrant
      # unconsumed); event 2 in the same step must NOT reuse leftover tyrant!
      two_ping_spell = %CardDefinition{
        oracle_id: "test-two-pings",
        name: "Test Two Pings",
        layout: "normal",
        mana_cost: %{R: 1},
        mana_value: 1,
        types: [:sorcery],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            targets: [
              %TargetSpec{
                id: :t1,
                filter: {:and, [:permanent, {:type, :creature}]},
                count: 1
              }
            ],
            effect:
              {:seq,
               [
                 {:deal_damage, {:slot, :t1}, 1},
                 {:deal_damage, {:slot, :t1}, 1}
               ]}
          }
        ],
        supported?: true
      }

      store_ping = put_custom_card(store, "Test Two Pings", two_ping_spell)

      res_leak =
        run(store_ping, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"r1" => "Mountain"}, %{"tyrant" => "Twinflame Tyrant"}],
              "hand" => [%{"pings" => "Test Two Pings"}]
            },
            "bob" => %{
              "battlefield" => [%{"barricade" => "Crystal Barricade"}, %{"cub" => "Bear Cub"}]
            }
          },
          "steps" => [
            %{"cast" => %{"card" => "pings", "targets" => ["cub"], "pay" => ["r1"]}},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{"bob" => %{"replacement_order" => ["barricade", "tyrant"]}}
            }
          ]
        })

      assert res_leak.status == :fail
      assert res_leak.reason =~ "unanswered question: replacement_order"
    end
  end

  describe "B5: Continuations do not re-emit pre-pause events on resume" do
    test "VM.handle_new_targets does not re-emit events emitted before :copy_spell", %{
      store: store
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"swamp" => "Swamp"}],
              "hand" => [%{"stab" => "Stab"}]
            },
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          store
        )

      swamp_oid = obj_id_for(state, labels, "swamp")
      swamp_ab = hd(Characteristics.get!(state, swamp_oid).abilities).id

      {:ok, state, _} =
        Engine.handle_action(state, :alice, {:activate_ability, swamp_oid, swamp_ab})

      stab_oid = obj_id_for(state, labels, "stab")
      cub_oid = obj_id_for(state, labels, "cub")

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, stab_oid})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, state, _} =
        Engine.handle_action(state, :alice, {:respond, [{:object, cub_oid}]})

      {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, :auto_pay})
      stab_stack_oid = obj_id_for(state, labels, "stab")

      effect =
        {:seq,
         [
           {:change_life, :gain, :controller, 2},
           {:copy_spell, :triggering_object, %{new_targets?: true}}
         ]}

      ctx = %{
        controller_id: :alice,
        triggering_event: %Events.CastSpell{
          player_id: :alice,
          object_id: stab_stack_oid,
          entity_id: Map.fetch!(labels, "stab")
        }
      }

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_new_targets}, paused, pause_evs} =
               VM.run(state, effect, ctx, nil)

      assert Enum.count(pause_evs, &match?(%Events.LifeChange{delta: 2}, &1)) == 1

      assert {:ok, _done, resume_evs} = Engine.handle_action(paused, :alice, {:respond, :keep})
      refute Enum.any?(resume_evs, &match?(%Events.LifeChange{}, &1))
      assert Enum.any?(resume_evs, &match?(%Events.CreateSpellCopy{}, &1))
    end

    test "EventPipeline.handle_replacement_choice does not re-emit prior_events on resume", %{
      store: store
    } do
      defmodule PipelineResumeHelper do
        def done(st, _ctx, evs), do: {:ok, st, evs}
      end

      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"tyrant" => "Twinflame Tyrant"}]},
            "bob" => %{
              "battlefield" => [%{"barricade" => "Crystal Barricade"}, %{"cub" => "Bear Cub"}]
            }
          },
          store
        )

      tyrant_oid = obj_id_for(state, labels, "tyrant")
      cub_oid = obj_id_for(state, labels, "cub")
      prior = [%Events.LifeChange{player_id: :alice, delta: 1, new_life: 21, reason: :effect}]

      assert {:awaiting_input, :bob, %Prompt{kind: :choose_replacement, options: opts}, paused,
              pause_evs} =
               EventPipeline.apply_all_and_continue(
                 state,
                 [
                   %Events.DealDamage{
                     source_id: tyrant_oid,
                     target: {:object, cub_oid},
                     amount: 2,
                     combat?: false
                   }
                 ],
                 {PipelineResumeHelper, :done, %{}},
                 prior
               )

      assert pause_evs == prior
      barricade_cand = Enum.find(opts.candidates, &(&1.source_name == "Crystal Barricade"))

      assert {:ok, _done, resume_evs} =
               Engine.handle_action(paused, :bob, {:respond, barricade_cand.id})

      refute Enum.any?(resume_evs, &match?(%Events.LifeChange{}, &1))
    end
  end

  describe "B6: Projection.for_player strips internal entity IDs from prompts and granted abilities" do
    test "strips source_entity_id from :choose_replacement, :choose_creature_type, and :from_entity_id from granted abilities",
         %{store: store} do
      defmodule ProjHelper do
        def done(st, _ctx, evs), do: {:ok, st, evs}
      end

      # 1. :choose_replacement
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"tyrant" => "Twinflame Tyrant"}]},
            "bob" => %{
              "battlefield" => [%{"barricade" => "Crystal Barricade"}, %{"cub" => "Bear Cub"}]
            }
          },
          store
        )

      tyrant_oid = obj_id_for(state, labels, "tyrant")
      cub_oid = obj_id_for(state, labels, "cub")

      {:awaiting_input, :bob, %Prompt{kind: :choose_replacement}, paused_repl, _} =
        EventPipeline.apply_all_and_continue(
          state,
          [
            %Events.DealDamage{
              source_id: tyrant_oid,
              target: {:object, cub_oid},
              amount: 2,
              combat?: false
            }
          ],
          {ProjHelper, :done, %{}}
        )

      bob_view = Projection.for_player(paused_repl, :bob)

      assert Enum.all?(
               bob_view.pending_prompt.options.candidates,
               &(not Map.has_key?(&1, :source_entity_id))
             )

      assert Enum.all?(
               Projection.omniscient(paused_repl).pending_prompt.options.candidates,
               &Map.has_key?(&1, :source_entity_id)
             )

      # 2. :choose_creature_type (Adaptive Automaton)
      {state2, labels2} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"p1" => "Plains"}, %{"p2" => "Plains"}, %{"p3" => "Plains"}],
              "hand" => [%{"auto" => "Adaptive Automaton"}]
            },
            "bob" => %{}
          },
          store
        )

      state2 =
        Enum.reduce(["p1", "p2", "p3"], state2, fn lbl, acc ->
          oid = obj_id_for(acc, labels2, lbl)
          ab = hd(Characteristics.get!(acc, oid).abilities).id
          {:ok, next, _} = Engine.handle_action(acc, :alice, {:activate_ability, oid, ab})
          next
        end)

      auto_oid = obj_id_for(state2, labels2, "auto")

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, state2, _} =
        Engine.handle_action(state2, :alice, {:cast_spell, auto_oid})

      {:ok, state2, _} = Engine.handle_action(state2, :alice, {:respond, :auto_pay})
      {:ok, state2, _} = Engine.handle_action(state2, :alice, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :choose_creature_type}, paused_ct, _} =
        Engine.handle_action(state2, :bob, :pass_priority)

      alice_ct_view = Projection.for_player(paused_ct, :alice)
      refute Map.has_key?(alice_ct_view.pending_prompt.options, :source_entity_id)

      # 3. Granted ability :from_entity_id stripped in Projection.for_player
      {state3, labels3} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"moon" => %{"card" => "Imprisoned in the Moon", "attached_to" => "cub"}}
              ]
            },
            "bob" => %{}
          },
          store
        )

      cub_oid3 = obj_id_for(state3, labels3, "cub")

      proj_cub =
        Enum.find(Projection.for_player(state3, :alice).battlefield, &(&1.object_id == cub_oid3))

      assert Enum.all?(proj_cub.abilities, &(not Map.has_key?(&1, :from_entity_id)))
    end
  end

  describe "B7: Replacements CR 614.12 look-ahead and source discovery" do
    test "discovers replacement ability granted by a ContinuousEffect when no printed global replacement exists",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store
        )

      cub_oid = obj_id_for(state, labels, "cub")

      grant_doubler = %ContinuousEffect{
        id: nil,
        timestamp: nil,
        controller_id: :alice,
        source_object_id: nil,
        duration: :permanent,
        affected_object_ids: MapSet.new([cub_oid]),
        modifications: [
          {:layer6,
           {:grant_ability,
            %{
              kind: :replacement,
              pattern: {:damage, %{source: {:controller, :you}, recipient: :any, combat: :any}},
              modification: {:multiply_amount, 2},
              source_zones: [:battlefield]
            }}}
        ]
      }

      {state, _} =
        EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{effect: grant_doubler})

      {next_state, _} =
        EventPipeline.apply_event(state, %Events.DealDamage{
          source_id: cub_oid,
          target: {:player, :bob},
          amount: 2,
          combat?: false
        })

      assert Map.fetch!(next_state.players, :bob).life == 16
    end

    test "entering_info uses prospective characteristics (CR 614.12) and MoveZone gets next_timestamp (CR 613.7d)",
         %{store: store} do
      # 1. Layer 6 static removing abilities from lands prevents a Guildgate from entering tapped.
      humility_lands = %CardDefinition{
        oracle_id: "test-land-humility",
        name: "Test Blank Lands",
        layout: "normal",
        mana_cost: %{generic: 2},
        mana_value: 2,
        types: [:enchantment],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: {:and, [:permanent, {:type, :land}]},
            modifications: [{:layer6, :lose_all_abilities}],
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      # 2. Timestamp ordering on prospective MoveZone:
      # Battlefield has an enchantment (later timestamp than card in hand) that turns lands into
      # non-Elf creatures (`{:set, ["Bear"]}`), while the entering land has a static turning itself
      # into an Elf (`{:set, ["Elf"]}`). Because the entering land gets `state.next_timestamp`
      # (NEWER than the enchantment), its own static wins in Layer 4, so an Elf-only ETB
      # replacement ("if an Elf enters, enter tapped") sees it as an Elf!
      make_bears = %CardDefinition{
        oracle_id: "test-make-bears",
        name: "Test Make Bears",
        layout: "normal",
        mana_cost: %{generic: 2},
        mana_value: 2,
        types: [:enchantment],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: {:and, [:permanent, {:type, :creature}]},
            modifications: [
              {:layer4, {:type_change, %{card_types: :keep, subtypes: {:set, ["Bear"]}}}}
            ],
            source_zones: [:battlefield]
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :replacement,
            pattern: {:put_counters, {:and, [:permanent, {:subtype, "Elf"}]}},
            modification: {:multiply_amount, 2},
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      self_elf_land = %CardDefinition{
        oracle_id: "test-self-elf-land",
        name: "Test Self Elf Land",
        layout: "normal",
        types: [:land, :creature],
        subtypes: ["Human"],
        power: 1,
        toughness: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: :self,
            modifications: [
              {:layer4, {:type_change, %{card_types: :keep, subtypes: {:set, ["Elf"]}}}}
            ],
            source_zones: [:battlefield]
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :replacement,
            event: :enters_battlefield,
            applies_to: :self,
            replace_with: {:enters_with_counters, "+1/+1", 1},
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store =
        store
        |> put_custom_card("Test Blank Lands", humility_lands)
        |> put_custom_card("Test Make Bears", make_bears)
        |> put_custom_card("Test Self Elf Land", self_elf_land)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"blank" => "Test Blank Lands"}],
              "hand" => [%{"gate" => "Rakdos Guildgate"}]
            },
            "bob" => %{}
          },
          store
        )

      gate_oid = obj_id_for(state, labels, "gate")
      {:ok, next_state, _} = Engine.handle_action(state, :alice, {:play_land, gate_oid})
      new_gate_oid = obj_id_for(next_state, labels, "gate")
      refute Map.fetch!(next_state.objects, new_gate_oid).tapped?

      # Timestamp ordering test: give hand card a LOWER timestamp (1) than battlefield enchantment (100).
      {state2, labels2} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"bears" => "Test Make Bears"}],
              "hand" => [%{"elf_land" => "Test Self Elf Land"}]
            },
            "bob" => %{}
          },
          store
        )

      bears_oid = obj_id_for(state2, labels2, "bears")
      elf_land_oid = obj_id_for(state2, labels2, "elf_land")

      # Ensure bears has a HIGHER timestamp than elf_land's hand timestamp, while next_timestamp > both.
      state2 = %{
        state2
        | counters: %{state2.counters | next_timestamp: 200},
          objects:
            state2.objects
            |> Map.update!(elf_land_oid, &%{&1 | timestamp: 1})
            |> Map.update!(bears_oid, &%{&1 | timestamp: 100})
      }

      {:ok, next_state2, _} = Engine.handle_action(state2, :alice, {:play_land, elf_land_oid})
      new_elf_oid = obj_id_for(next_state2, labels2, "elf_land")
      assert Map.fetch!(next_state2.objects, new_elf_oid).counters == %{"+1/+1" => 2}
    end
  end

  describe "B8: 'a creature you control' damage-source slot requires :permanent (CR 109.2)" do
    test "compiles with :permanent and Gratuitous Violence does not double damage from a creature spell on the stack",
         %{store: store, lib: lib} do
      slot_ctx = %{subjects: lib.subjects_by_domain, keywords: lib.keywords}

      assert {:ok, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}} =
               Slots.parse_value(:damage_source, "a creature you control", slot_ctx)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"gv" => "Gratuitous Violence"}],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      cub_oid = obj_id_for(state, labels, "cub")

      {state, _} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: cub_oid,
          to: :stack,
          controller_id: :alice,
          reason: :cast
        })

      stack_cub_oid = obj_id_for(state, labels, "cub")

      {next_state, _} =
        EventPipeline.apply_event(state, %Events.DealDamage{
          source_id: stack_cub_oid,
          target: {:player, :bob},
          amount: 2,
          combat?: false
        })

      assert Map.fetch!(next_state.players, :bob).life == 18
    end
  end

  describe "B9: CR 205.1b 'artifact creature' retains prior card types and non-creature subtypes" do
    test "type_phrase_mods handles bare and subtyped 'artifact creature' under :set", %{
      store: store,
      lib: lib
    } do
      slot_ctx = %{subjects: lib.subjects_by_domain, keywords: lib.keywords}

      {:ok, bare_tp} = Slots.parse_value(:type_phrase, "an artifact creature", slot_ctx)

      assert [
               {:layer4,
                {:type_change, %{card_types: {:add, [:artifact, :creature]}, subtypes: :keep}}}
             ] =
               Loader.type_phrase_mods(bare_tp, :set)

      {:ok, golem_tp} = Slots.parse_value(:type_phrase, "a 4/4 Golem artifact creature", slot_ctx)

      assert [
               {:layer4,
                {:type_change,
                 %{card_types: {:add, [:artifact, :creature]}, subtypes: {:set, ["Golem"]}}}},
               {:layer7b, {:set_base_pt, {4, 4}}}
             ] = Loader.type_phrase_mods(golem_tp, :set)

      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"forest" => "Forest"}]},
            "bob" => %{}
          },
          store
        )

      forest_oid = obj_id_for(state, labels, "forest")

      eff = %ContinuousEffect{
        id: nil,
        timestamp: nil,
        controller_id: :alice,
        source_object_id: nil,
        duration: :permanent,
        affected_object_ids: MapSet.new([forest_oid]),
        modifications: Loader.type_phrase_mods(golem_tp, :set)
      }

      {state, _} = EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{effect: eff})
      chars = Characteristics.get!(state, forest_oid)
      assert :land in chars.types
      assert :artifact in chars.types
      assert :creature in chars.types
      assert "Forest" in chars.subtypes
      assert "Golem" in chars.subtypes
      assert chars.power == 4 and chars.toughness == 4
    end
  end

  describe "B10: 'if it wasn't a <CreatureType>' restricted to :self_dies_condition" do
    test "rejected in general :if_condition contexts, accepted on self-dies trigger", %{lib: lib} do
      slot_ctx = %{subjects: lib.subjects_by_domain, keywords: lib.keywords}
      creature_info = %{name: "Test Card", types: [:creature], subtypes: ["Human"]}
      spell_info = %{name: "Test Spell", types: [:sorcery], subtypes: []}

      assert {:error, _} = Slots.parse_value(:if_condition, "if it wasn't a Demon", slot_ctx)

      assert {:ok, {:not, {:lki_matches, :self, {:subtype, "Demon"}}}} =
               Slots.parse_value(:self_dies_condition, "if it wasn't a Demon", slot_ctx)

      assert {:unsupported, _} =
               Templates.compile(
                 "When this creature enters, if it wasn't a Demon, draw a card.",
                 creature_info,
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile("Draw a card if it wasn't a Demon.", spell_info, lib)

      assert {:ok, [%{kind: :triggered, event: :dies, filter: :self}]} =
               Templates.compile(
                 "When this creature dies, if it wasn't a Demon, draw a card.",
                 creature_info,
                 lib
               )
    end
  end

  describe "B11: Explicit pay: resolves hybrid costs and :add_mana_tracked abilities" do
    test "cast with explicit pay: chooses second color on dual land for hybrid spell", %{
      store: store
    } do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"isl" => "Island"}, %{"gate" => "Rakdos Guildgate"}],
              "hand" => [%{"teach" => "Teach by Example"}]
            },
            "bob" => %{}
          },
          "steps" => [
            %{"cast" => %{"card" => "teach", "pay" => ["isl", "gate"]}},
            %{"pass_until" => "stack_empty"},
            %{"expect" => %{"teach" => %{"zone" => "graveyard"}}}
          ]
        })

      assert res.status == :pass, "expected pass, got: #{inspect(res)}"
    end

    test "cast with explicit pay: accounts for Pyromancer's Goggles (:add_mana_tracked) mana", %{
      store: store
    } do
      ru_spell = %CardDefinition{
        oracle_id: "test-ru-spell",
        name: "Test RU Spell",
        layout: "normal",
        mana_cost: %{R: 1, U: 1},
        mana_value: 2,
        types: [:sorcery],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            targets: [],
            effect: {:draw_cards, :controller, 1}
          }
        ],
        supported?: true
      }

      ru_land = %CardDefinition{
        oracle_id: "test-ru-land",
        name: "Test RU Land",
        layout: "normal",
        types: [:land],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [:tap],
            targets: [],
            effect: {:add_mana_choice, [:R, :U], 1},
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store_ru =
        store
        |> put_custom_card("Test RU Spell", ru_spell)
        |> put_custom_card("Test RU Land", ru_land)

      res =
        run(store_ru, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"goggles" => "Pyromancer's Goggles"},
                %{"dual" => "Test RU Land"}
              ],
              "hand" => [%{"spell" => "Test RU Spell"}]
            },
            "bob" => %{}
          },
          "steps" => [
            %{"cast" => %{"card" => "spell", "pay" => ["goggles", "dual"]}},
            %{"pass_until" => "stack_empty"},
            %{"expect" => %{"spell" => %{"zone" => "graveyard"}}}
          ]
        })

      assert res.status == :pass, "expected pass, got: #{inspect(res)}"
    end
  end

  describe "B12: mana ability records max_per_object via EventPipeline" do
    test "CR 602.5b: 'Activate only once' mana ability emits ActivateAbility and blocks a second activation on a later turn",
         %{store: store} do
      once_mana = %CardDefinition{
        oracle_id: "test-once-mana",
        name: "Test Once Rock",
        layout: "normal",
        mana_cost: %{generic: 1},
        mana_value: 1,
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [],
            targets: [],
            effect: {:add_mana, %{G: 1}, 1},
            max_per_object: 1,
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Test Once Rock", once_mana)

      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"rock" => "Test Once Rock"}]},
            "bob" => %{}
          },
          store
        )

      rock_oid = obj_id_for(state, labels, "rock")

      assert {:ok, state, evs} =
               Engine.handle_action(state, :alice, {:activate_ability, rock_oid, {:line, 1}})

      assert Enum.any?(
               evs,
               &match?(
                 %Events.ActivateAbility{
                   source_object_id: ^rock_oid,
                   stack_object_id: nil,
                   limits: [:per_object]
                 },
                 &1
               )
             )

      assert Map.fetch!(state.objects, rock_oid).activations == %{{:line, 1} => 1}

      assert {:error, :activation_limit_reached} =
               Engine.handle_action(state, :alice, {:activate_ability, rock_oid, {:line, 1}})

      next_turn_state = %{state | turn_history: Preme.TurnHistory.new()}

      assert {:error, :activation_limit_reached} =
               Engine.handle_action(
                 next_turn_state,
                 :alice,
                 {:activate_ability, rock_oid, {:line, 1}}
               )
    end
  end

  describe "B13: Layer edge cases (post-Layer-4 loyalty and live Layer-2 controller)" do
    test "CR 306.5: planeswalker losing :planeswalker type in Layer 4 has loyalty == nil", %{
      store: store
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"pw" => "Ajani, Caller of the Pride"},
                %{"moon" => %{"card" => "Imprisoned in the Moon", "attached_to" => "pw"}}
              ]
            },
            "bob" => %{}
          },
          store
        )

      pw_oid = obj_id_for(state, labels, "pw")
      chars = Characteristics.get!(state, pw_oid)
      refute :planeswalker in chars.types
      assert chars.loyalty == nil
    end

    test "CR 613.8a: Layer 2 static filter and condition read live working controller", %{
      store: store
    } do
      stealer_def = %CardDefinition{
        oracle_id: "test-l2-stealer",
        name: "Test L2 Stealer",
        layout: "normal",
        mana_cost: %{generic: 3},
        mana_value: 3,
        types: [:enchantment],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: {:and, [:permanent, {:type, :artifact}, {:controller, :opponent}]},
            condition:
              {:exists,
               {:objects_in, :battlefield,
                {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}},
            modifications: [{:layer2, {:set_controller, :source_controller}}],
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Test L2 Stealer", stealer_def)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"p2" => "Test L2 Stealer"},
                %{"pick" => "Goldvein Pick"}
              ]
            },
            "bob" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"confiscate" => %{"card" => "Confiscate", "attached_to" => "p2"}}
              ]
            }
          },
          store
        )

      p2_oid = obj_id_for(state, labels, "p2")
      pick_oid = obj_id_for(state, labels, "pick")

      assert Characteristics.get!(state, p2_oid).controller_id == :bob
      assert Characteristics.get!(state, pick_oid).controller_id == :bob
    end
  end

  # ============================================================================
  # Code Review Findings (R1 – R8)
  # ============================================================================

  describe "R1: activate_auto_pay_lands skips summoning-sick animated lands (CR 302.6)" do
    test "casts spell without pay: by skipping a summoning-sick creature-land and tapping a healthy land",
         %{store: store} do
      sick_creature_land = %CardDefinition{
        oracle_id: "test-sick-creature-land",
        name: "Test Dryad Land",
        layout: "normal",
        types: [:land, :creature],
        subtypes: ["Forest", "Dryad"],
        power: 1,
        toughness: 1,
        abilities: [],
        supported?: true
      }

      store = put_custom_card(store, "Test Dryad Land", sick_creature_land)

      # Put the summoning-sick creature-land FIRST in battlefield order, followed by a healthy Swamp.
      # Omitting `pay:` must skip the sick creature-land and tap the Swamp for Stab!
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"sick_land" => %{"card" => "Test Dryad Land", "sick" => true}},
                %{"swamp" => "Swamp"}
              ],
              "hand" => [%{"stab" => "Stab"}]
            },
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          "steps" => [
            %{"cast" => %{"card" => "stab", "targets" => ["cub"]}},
            %{"pass_until" => "stack_empty"},
            %{
              "expect" => %{
                "cub" => %{"zone" => "graveyard"},
                "sick_land" => %{"tapped" => false}
              }
            }
          ]
        })

      assert res.status == :pass, "expected pass, got: #{inspect(res)}"

      # And under illegal pay_cost: true against Ward {1} with a sick creature-land first + a healthy
      # Island, the adapter must skip the sick land, tap the healthy Island, and catch the legal pay!
      ward1 = %CardDefinition{
        oracle_id: "test-ward-1-r1",
        name: "Test Ward One",
        layout: "normal",
        mana_cost: %{generic: 1},
        mana_value: 1,
        types: [:creature],
        subtypes: ["Bear"],
        power: 2,
        toughness: 2,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :keyword,
            keywords: [{:ward, [{:mana, %{generic: 1}}]}]
          }
        ],
        supported?: true
      }

      store2 = put_custom_card(store, "Test Ward One", ward1)

      res_ill =
        run(store2, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"swamp" => "Swamp"},
                %{"sick_land" => %{"card" => "Test Dryad Land", "sick" => true}},
                %{"isl" => "Island"}
              ],
              "hand" => [%{"stab" => "Stab"}]
            },
            "bob" => %{"battlefield" => [%{"w1" => "Test Ward One"}]}
          },
          "steps" => [
            %{"cast" => %{"card" => "stab", "targets" => ["w1"], "pay" => ["swamp"]}},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{
                "alice" => %{"illegal" => %{"pay_cost" => true}, "pay_cost" => false}
              }
            }
          ]
        })

      assert res_ill.status == :fail
      assert res_ill.reason =~ "illegal choice alice.illegal.pay_cost was accepted"
    end
  end

  describe "R2: CR 208.3 noncreature permanent on battlefield has nil power and toughness" do
    test "creature losing :creature in Layer 4 and uncrewed Vehicle on battlefield have nil P/T, while off-battlefield keeps printed P/T",
         %{store: store} do
      vehicle_def = %CardDefinition{
        oracle_id: "test-vehicle-r2",
        name: "Test Vehicle R2",
        layout: "normal",
        mana_cost: %{generic: 2},
        mana_value: 2,
        types: [:artifact],
        subtypes: ["Vehicle"],
        power: 4,
        toughness: 4,
        abilities: [],
        supported?: true
      }

      store = put_custom_card(store, "Test Vehicle R2", vehicle_def)

      # 1. Fast path: Vehicle on battlefield has nil P/T; Vehicle in hand keeps printed 4/4.
      {fast_state, fast_labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"veh_bf" => "Test Vehicle R2"}],
              "hand" => [%{"veh_hand" => "Test Vehicle R2"}]
            },
            "bob" => %{}
          },
          store
        )

      veh_bf_chars =
        Characteristics.get!(fast_state, obj_id_for(fast_state, fast_labels, "veh_bf"))

      veh_hand_chars =
        Characteristics.get!(fast_state, obj_id_for(fast_state, fast_labels, "veh_hand"))

      assert veh_bf_chars.power == nil and veh_bf_chars.toughness == nil
      assert veh_hand_chars.power == 4 and veh_hand_chars.toughness == 4

      # 2. Layer path: Bear Cub enchanted by Imprisoned in the Moon loses :creature -> nil P/T!
      {layer_state, layer_labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"moon" => %{"card" => "Imprisoned in the Moon", "attached_to" => "cub"}}
              ]
            },
            "bob" => %{}
          },
          store
        )

      cub_chars = Characteristics.get!(layer_state, obj_id_for(layer_state, layer_labels, "cub"))
      refute :creature in cub_chars.types
      assert cub_chars.power == nil and cub_chars.toughness == nil
    end
  end

  describe "R3: type_phrase_mods :replace mode for 'loses all other card types' templates" do
    test "static_is_with_ability_loses_others replaces card types even for 'an artifact creature'",
         %{lib: lib} do
      slot_ctx = %{subjects: lib.subjects_by_domain, keywords: lib.keywords}
      {:ok, ac_tp} = Slots.parse_value(:type_phrase, "an artifact creature", slot_ctx)

      assert [
               {:layer4,
                {:type_change, %{card_types: {:set, [:artifact, :creature]}, subtypes: :keep}}}
             ] =
               Loader.type_phrase_mods(ac_tp, :replace)

      aura_info = %{name: "Test Aura", types: [:enchantment], subtypes: ["Aura"]}

      assert {:ok, [%{kind: :static, modifications: mods}]} =
               Templates.compile(
                 "Enchanted permanent is an artifact creature with \"{T}: Add {C}.\" and loses all other card types and abilities.",
                 aura_info,
                 lib
               )

      assert {:layer4,
              {:type_change, %{card_types: {:set, [:artifact, :creature]}, subtypes: :keep}}} in mods
    end
  end

  describe "R4: Replacements.prospective includes MoveZone.entering_effects (CR 611.2e, 614.12)" do
    test "entering-counter replacement matching 'Demon' sees CR 611.2e entering Demon type", %{
      store: store
    } do
      demon_doubler = %CardDefinition{
        oracle_id: "test-demon-doubler",
        name: "Test Demon Doubler",
        layout: "normal",
        mana_cost: %{generic: 3},
        mana_value: 3,
        types: [:enchantment],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :replacement,
            pattern: {:put_counters, {:and, [:permanent, {:subtype, "Demon"}]}},
            modification: {:multiply_amount, 2},
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Test Demon Doubler", demon_doubler)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"doubler" => "Test Demon Doubler"}],
              "graveyard" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      cub_oid = obj_id_for(state, labels, "cub")

      entering_demon = %ContinuousEffect{
        id: nil,
        timestamp: nil,
        controller_id: :alice,
        source_object_id: nil,
        duration: :permanent,
        affected_object_ids: nil,
        modifications: [
          {:layer4, {:type_change, %{card_types: :keep, subtypes: {:add, ["Demon"]}}}}
        ]
      }

      move = %Events.MoveZone{
        object_id: cub_oid,
        to: :battlefield,
        controller_id: :alice,
        reason: :effect,
        enters_with_counters: %{"+1/+1" => 2},
        entering_effects: [entering_demon]
      }

      {next_state, _} = EventPipeline.apply_event(state, move)
      new_cub_oid = obj_id_for(next_state, labels, "cub")
      assert Map.fetch!(next_state.objects, new_cub_oid).counters == %{"+1/+1" => 4}
    end
  end

  describe "R5: Layer 6 {:grant_ability, %{kind: :keyword}} synthesizes keyword triggers" do
    test "granting Ward via :grant_ability triggers when targeted by opponent", %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"swamp" => "Swamp"}],
              "hand" => [%{"stab" => "Stab"}]
            },
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          store
        )

      cub_oid = obj_id_for(state, labels, "cub")

      grant_ward = %ContinuousEffect{
        id: nil,
        timestamp: nil,
        controller_id: :bob,
        source_object_id: nil,
        duration: :permanent,
        affected_object_ids: MapSet.new([cub_oid]),
        modifications: [
          {:layer6,
           {:grant_ability,
            %{
              id: {:line, 1},
              line: 1,
              kind: :keyword,
              keywords: [{:ward, [{:mana, %{generic: 2}}]}]
            }}}
        ]
      }

      {state, _} =
        EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{effect: grant_ward})

      chars = Characteristics.get!(state, cub_oid)

      assert Enum.any?(
               chars.abilities,
               &match?(%{kind: :triggered, event: :becomes_targeted}, &1)
             )

      # Cast Stab targeting cub -> Ward must trigger!
      swamp_oid = obj_id_for(state, labels, "swamp")
      swamp_ab = hd(Characteristics.get!(state, swamp_oid).abilities).id

      {:ok, state, _} =
        Engine.handle_action(state, :alice, {:activate_ability, swamp_oid, swamp_ab})

      stab_oid = obj_id_for(state, labels, "stab")

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, stab_oid})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, state, _} =
        Engine.handle_action(state, :alice, {:respond, [{:object, cub_oid}]})

      {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, :auto_pay})
      # Stack has Ward trigger on top of Stab (2 objects on stack).
      assert length(Projection.omniscient(state).stack) == 2
    end
  end

  describe "R6: IR.Validator closes layer2 static/slot, :add_mana_tracked, and player-static condition holes" do
    test "rejects unbound/static {:set_controller, ...}, non-positive/trigger-ref :add_mana_tracked mult, and trigger refs in player-static condition" do
      alias Preme.IR.Validator

      # 1a. {:layer2, {:set_controller, {:slot, :t1}}} rejected in :static abilities.
      assert {:error, _} =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :static,
                 filter: :self,
                 modifications: [{:layer2, {:set_controller, {:slot, :t1}}}]
               })

      # 1b. {:layer2, {:set_controller, :controller}} rejected in :static abilities.
      assert {:error, _} =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :static,
                 filter: :self,
                 modifications: [{:layer2, {:set_controller, :controller}}]
               })

      # 1c. {:layer2, {:set_controller, {:slot, :t2}}} rejected in :register_effect when :t2 not declared.
      assert {:error, _} =
               Validator.validate_effect(
                 {:register_effect, :continuous,
                  %{
                    duration: :until_end_of_turn,
                    target: {:slot, :t1},
                    modifications: [{:layer2, {:set_controller, {:slot, :t2}}}]
                  }},
                 MapSet.new([:t1])
               )

      # 2a. :add_mana_tracked rejects 0 or negative literal multiplier.
      delayed_spec = %{
        filter: {:and, [:spell, {:type, :instant}]},
        body: %{targets: [], effect: {:draw_cards, :controller, 1}}
      }

      assert {:error, _} =
               Validator.validate_effect({:add_mana_tracked, %{R: 1}, 0, delayed_spec})

      assert {:error, _} =
               Validator.validate_effect({:add_mana_tracked, %{R: 1}, -1, delayed_spec})

      # 2b. :add_mana_tracked rejects :triggering_object in mult outside a trigger context.
      assert {:error, _} =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :activated,
                 cost: [:tap],
                 effect:
                   {:add_mana_tracked, %{R: 1}, {:object_stat, :power, :triggering_object},
                    delayed_spec}
               })

      # 3. Player-targeting :static rejects :triggering_object in condition.
      assert {:error, _} =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :static,
                 filter: {:player, :you},
                 condition: {:exists, :triggering_object},
                 modifications: [{:player, {:grant_keyword, :hexproof}}]
               })
    end
  end

  describe "R7: strict anaphora for 'that creature' vs 'that creature or planeswalker'" do
    test "'that creature' cannot bind to 'target creature or planeswalker' and 'that creature or planeswalker' cannot bind to creature-only targets",
         %{lib: lib} do
      spell_info = %{name: "Test Spell", types: [:sorcery], subtypes: []}

      # Valid: creature or planeswalker -> that creature or planeswalker
      assert {:ok, [%{kind: :spell}]} =
               Templates.compile(
                 "Test Spell deals 3 damage to target creature or planeswalker. If that creature or planeswalker would die this turn, exile it instead.",
                 spell_info,
                 lib
               )

      # Invalid: creature or planeswalker -> creature-only "that creature"
      assert {:unsupported, _} =
               Templates.compile(
                 "Test Spell deals 3 damage to target creature or planeswalker. If that creature would die this turn, exile it instead.",
                 spell_info,
                 lib
               )

      # Invalid: creature-only -> "that creature or planeswalker"
      assert {:unsupported, _} =
               Templates.compile(
                 "Test Spell deals 3 damage to target creature. If that creature or planeswalker would die this turn, exile it instead.",
                 spell_info,
                 lib
               )
    end
  end

  describe "R8: Replacements.own_candidates does not fabricate text when ab.text is nil" do
    test "two untexted ETB replacements on a permanent are not treated as interchangeable", %{
      store: store
    } do
      untexted_card = %CardDefinition{
        oracle_id: "test-untexted-etb",
        name: "Test Untexted ETB",
        layout: "normal",
        types: [:land],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :replacement,
            event: :enters_battlefield,
            applies_to: :self,
            replace_with: :enters_tapped
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :replacement,
            event: :enters_battlefield,
            applies_to: :self,
            replace_with: :enters_tapped
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Test Untexted ETB", untexted_card)

      {state, labels} =
        build_state(
          %{
            "alice" => %{"hand" => [%{"u" => "Test Untexted ETB"}]},
            "bob" => %{}
          },
          store
        )

      u_oid = obj_id_for(state, labels, "u")

      # With text: nil (not fabricated), the two candidates are NOT interchangeable -> engine asks!
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_replacement, options: opts}, _, _} =
               Engine.handle_action(state, :alice, {:play_land, u_oid})

      assert Enum.all?(opts.candidates, &is_nil(&1.text))
    end
  end
end
