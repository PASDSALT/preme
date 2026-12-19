defmodule Preme.QualityGateRun3ReviewFixesTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Engine
  alias Preme.Oracle.Expectations
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.TestCardStore

  setup_all do
    {:ok, store: TestCardStore.default!()}
  end

  describe "Finding 1: interchangeable_signature includes stack target and source references" do
    test "two unlabeled creatures where one is targeted on the stack are not interchangeable", %{
      store: store
    } do
      # Alice has 2 unlabeled Bear Cubs and casts Stab targeting cub #1. While Stab is on the
      # stack, a sacrifice_objects prompt over both unlabeled cubs must NOT auto-pick one.
      scenario = %{
        "id" => "stack-target-breaks-interchangeability",
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"card" => "Bear Cub", "count" => 2},
              "Swamp"
            ],
            "hand" => [%{"stab" => "Stab"}]
          },
          "bob" => %{}
        },
        "steps" => []
      }

      {:ok, state, labels} = Setup.build(scenario, store)
      view = Projection.omniscient(state)

      [cub1_oid, cub2_oid] =
        view.battlefield
        |> Enum.filter(&(Map.fetch!(view.objects, &1).name == "Bear Cub"))

      stab_oid = Map.fetch!(view.entity_to_object, Map.fetch!(labels, "stab"))

      # Cast Stab targeting cub1_oid (leaving Stab on the stack).
      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, stab_oid, %{using: :normal}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, state, _} =
        Engine.handle_action(state, :alice, {:respond, [{:object, cub1_oid}]})

      swamp_oid =
        view.battlefield
        |> Enum.find(&(Map.fetch!(view.objects, &1).name == "Swamp"))

      swamp_ab_id = hd(Map.fetch!(view.objects, swamp_oid).abilities).id

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, state, _} =
        Engine.handle_action(state, :alice, {:activate_ability, swamp_oid, swamp_ab_id})

      {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, %{pay: %{B: 1}}})

      # Inject a mandatory sacrifice_objects prompt choosing 1 of the 2 unlabeled cubs.
      prompt = %Prompt{
        id: 999,
        player_id: :alice,
        kind: :sacrifice_objects,
        message: "Sacrifice a creature",
        continuation: nil,
        options: %{candidates: [cub1_oid, cub2_oid], min: 1, max: 1, optional?: false}
      }

      state_with_prompt = %{state | pending_prompt: prompt}

      assert {:fail, reason} =
               StepExecutor.resolve_pending_prompt(state_with_prompt, labels, %{})

      assert reason =~ "unanswered question: sacrifice"
    end

    test "two unlabeled permanents where one is the source of a stack ability are not interchangeable",
         %{store: store} do
      # Alice controls 2 unlabeled Llanowar Elves? Use an activated non-mana ability on the stack:
      # two unlabeled creatures where one activated a non-mana ability (or inject stack_data source_object_id).
      scenario = %{
        "id" => "stack-source-breaks-interchangeability",
        "setup" => %{
          "alice" => %{
            "battlefield" => [%{"card" => "Bear Cub", "count" => 2}]
          },
          "bob" => %{}
        },
        "steps" => []
      }

      {:ok, state, labels} = Setup.build(scenario, store)
      view = Projection.omniscient(state)
      [cub1_oid, cub2_oid] = view.battlefield

      # Place a synthetic stack ability whose source_object_id is cub1_oid.
      stack_oid = 9_999
      cub1_obj = Map.fetch!(state.objects, cub1_oid)

      stack_ability = %Preme.GameObject{
        object_id: stack_oid,
        entity_id: nil,
        kind: :ability,
        zone: :stack,
        owner_id: :alice,
        controller_id: :alice,
        timestamp: 100,
        base: cub1_obj.base,
        stack_data: %{
          kind: :triggered_ability,
          source_object_id: cub1_oid,
          source_entity_id: cub1_obj.entity_id,
          targets: %{}
        }
      }

      prompt = %Prompt{
        id: 998,
        player_id: :alice,
        kind: :sacrifice_objects,
        message: "Sacrifice a creature",
        continuation: nil,
        options: %{candidates: [cub1_oid, cub2_oid], min: 1, max: 1, optional?: false}
      }

      state_with_stack = %{
        state
        | objects: Map.put(state.objects, stack_oid, stack_ability),
          zones: Map.put(state.zones, :stack, [stack_oid]),
          pending_prompt: prompt
      }

      assert {:fail, reason} =
               StepExecutor.resolve_pending_prompt(state_with_stack, labels, %{})

      assert reason =~ "unanswered question: sacrifice"
    end
  end

  describe "Finding 2: strict validation of counters and mana_pool in Expectations and Setup" do
    test "Expectations rejects unknown mana keys, zero/negative/non-integer mana_pool and counter counts",
         %{store: store} do
      scenario = %{
        "id" => "strict-counters-mana",
        "setup" => %{
          "alice" => %{
            "battlefield" => [%{"cub" => "Bear Cub"}]
          },
          "bob" => %{}
        },
        "steps" => []
      }

      {:ok, state, labels} = Setup.build(scenario, store)

      assert {:fail, r1} =
               Expectations.check(state, %{"alice" => %{"mana_pool" => %{"Z" => 0}}}, labels, %{})

      assert r1 =~ "unknown mana key"

      assert {:fail, r2} =
               Expectations.check(state, %{"alice" => %{"mana_pool" => %{"R" => 0}}}, labels, %{})

      assert r2 =~ "invalid mana count"

      assert {:fail, r3} =
               Expectations.check(
                 state,
                 %{"alice" => %{"mana_pool" => %{"R" => "1"}}},
                 labels,
                 %{}
               )

      assert r3 =~ "invalid mana count"

      assert {:fail, r4} =
               Expectations.check(
                 state,
                 %{"alice" => %{"counters" => %{"poison" => 0}}},
                 labels,
                 %{}
               )

      assert r4 =~ "invalid counter count"

      assert {:fail, r5} =
               Expectations.check(
                 state,
                 %{"cub" => %{"counters" => %{"+1/+1" => "1"}}},
                 labels,
                 %{}
               )

      assert r5 =~ "invalid counter count"

      assert {:fail, r6} =
               Expectations.check(
                 state,
                 %{"cub" => %{"counters" => %{"+1/+1" => -1}}},
                 labels,
                 %{}
               )

      assert r6 =~ "invalid counter count"

      assert {:fail, r7} =
               Expectations.check(state, %{"cub" => %{"counters" => "none"}}, labels, %{})

      assert r7 =~ "expected map"
    end

    test "Setup rejects negative or non-integer counter counts while preserving loyalty: 0 override",
         %{store: store} do
      neg_obj_counters = %{
        "id" => "neg-obj-counters",
        "setup" => %{
          "alice" => %{
            "battlefield" => [%{"cub" => %{"card" => "Bear Cub", "counters" => %{"+1/+1" => -1}}}]
          }
        }
      }

      assert {:error, {:invalid_counter_count, "+1/+1", -1}} =
               Setup.build(neg_obj_counters, store)

      str_player_counters = %{
        "id" => "str-player-counters",
        "setup" => %{
          "alice" => %{"counters" => %{"poison" => "2"}}
        }
      }

      assert {:error, {:invalid_counter_count, "poison", "2"}} =
               Setup.build(str_player_counters, store)

      # Planeswalker loyalty: 0 override remains valid.
      zero_loyalty = %{
        "id" => "zero-loyalty-override",
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{
                "pw" => %{"card" => "Ajani, Caller of the Pride", "counters" => %{"loyalty" => 0}}
              }
            ]
          }
        }
      }

      assert {:ok, state, labels} = Setup.build(zero_loyalty, store)
      view = Projection.omniscient(state)
      pw_oid = Map.fetch!(view.entity_to_object, Map.fetch!(labels, "pw"))
      assert Map.fetch!(view.objects, pw_oid).counters == %{}
    end
  end

  describe "Finding 3: choose[].match respects shown_to" do
    test "matching_unlabeled evaluates shown_to against tracked shown_to map", %{store: store} do
      scenario = %{
        "id" => "match-shown-to",
        "setup" => %{
          "alice" => %{
            "hand" => [%{"card" => "Bear Cub", "count" => 2}]
          }
        }
      }

      {:ok, state, labels} = Setup.build(scenario, store)
      view = Projection.omniscient(state)
      [oid1, oid2] = view.players.alice.hand
      eid1 = Map.fetch!(view.objects, oid1).entity_id

      shown_to = %{eid1 => MapSet.new([:alice])}

      assert Expectations.matching_unlabeled(
               state,
               %{"shown_to" => ["alice"]},
               labels,
               [oid1, oid2],
               shown_to
             ) == [oid1]

      assert Expectations.matching_unlabeled(
               state,
               %{"shown_to" => []},
               labels,
               [oid1, oid2],
               shown_to
             ) == [oid2]
    end

    test "StepExecutor answers :choose_objects via choose[].match with shown_to", %{store: store} do
      {:ok, state, labels} =
        Setup.build(
          %{
            "id" => "step-executor-choose-match-shown-to",
            "setup" => %{
              "alice" => %{
                "graveyard" => ["Bear Cub"],
                "library" => ["Bear Cub"],
                "filler" => 0
              }
            }
          },
          store
        )

      view = Projection.omniscient(state)
      [unshown_gy_oid] = view.players.alice.graveyard
      unshown_eid = Map.fetch!(view.objects, unshown_gy_oid).entity_id
      [top_lib_oid] = view.players.alice.library
      shown_eid = Map.fetch!(view.objects, top_lib_oid).entity_id

      {soid, state} = Preme.GameState.allocate_object_id(state)
      {seid, state} = Preme.GameState.allocate_entity_id(state)
      {sts, state} = Preme.GameState.allocate_timestamp(state)

      trigger_obj = %Preme.GameObject{
        object_id: soid,
        entity_id: seid,
        kind: :ability,
        owner_id: :alice,
        controller_id: :alice,
        zone: :stack,
        timestamp: sts,
        stack_data: %{
          kind: :triggered_ability,
          controller_id: :alice,
          source_object_id: soid,
          source_entity_id: seid,
          line: 1,
          targets: %{},
          effect:
            {:seq,
             [
               {:reveal_until_and_move, :controller, {:type, :creature}, :graveyard},
               {:choose_and_move, :controller, :your_graveyard, {:type, :creature}, :exile,
                %{min: 1, max: 1, reason: :exile}}
             ]}
        }
      }

      state = %{
        state
        | objects: Map.put(state.objects, soid, trigger_obj),
          zones: Map.update!(state.zones, :stack, &[soid | &1])
      }

      # Label the unshown graveyard card as "unshown" and verify `choose[].match` with
      # `shown_to: ["alice", "bob"]` selects the revealed card into exile and leaves "unshown"
      # in the graveyard!
      labels_with_unshown = Map.put(labels, "unshown", unshown_eid)

      steps = [
        %{"pass" => "alice"},
        %{
          "pass" => "bob",
          "choices" => %{
            "alice" => %{
              "return" => [%{"match" => %{"shown_to" => ["alice", "bob"]}}]
            }
          }
        },
        %{
          "expect" => %{
            "unshown" => %{"zone" => "graveyard"},
            "alice" => %{"exile" => %{"count" => 1}}
          }
        }
      ]

      assert :ok = StepExecutor.run_steps(state, steps, labels_with_unshown)
      assert is_integer(shown_eid)
    end
  end

  describe "Finding 4: illegal.casts does not consume unrelated legal choices during trial" do
    test "illegal.casts final entry branches over all additional-cost options instead of using step's legal option",
         %{store: store} do
      # Alice attacks with Etali, exiling Eaten Alive ("sacrifice a creature or pay {3}{B}").
      # Alice controls Etali (a creature she CAN sacrifice!) and has no lands/mana.
      # Step provides legal `option: pay` alongside `illegal.casts: [{ card: eaten, targets: [bob_cub] }]`.
      # Because Eaten Alive CAN legally be cast via Etali by choosing `:sacrifice`, the illegal.casts
      # assertion MUST fail (accepted by engine), NOT falsely pass by consuming the step's `option: pay`.
      scenario = %{
        "id" => "illegal-casts-ignores-step-legal-option",
        "setup" => %{
          "alice" => %{
            "battlefield" => [%{"etali" => "Etali, Primal Storm"}],
            "library" => [%{"eaten" => "Eaten Alive"}]
          },
          "bob" => %{
            "battlefield" => [%{"bob_cub" => "Bear Cub"}],
            "library" => ["Plains"]
          }
        },
        "steps" => [
          %{"attack" => ["etali"]},
          %{
            "pass_until" => "stack_empty",
            "choices" => %{
              "alice" => %{
                "option" => "pay",
                "illegal" => %{
                  "casts" => [%{"card" => "eaten", "targets" => ["bob_cub"]}]
                },
                "casts" => []
              }
            }
          }
        ]
      }

      res = Runner.run_scenario(scenario, "test.yaml", store)
      assert res.status == :fail
      assert res.reason =~ "illegal choice alice.illegal.casts was accepted by engine"
    end
  end

  describe "Finding 5: Setup rejects unattachable attached_to and invalid count values" do
    test "Setup rejects attached_to on a creature (CR 701.3b) while allowing Aura/Equipment", %{
      store: store
    } do
      bad_attach = %{
        "id" => "creature-attached-to-creature",
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"host" => "Bear Cub"},
              %{"bad" => %{"card" => "Bear Cub", "attached_to" => "host"}}
            ]
          }
        }
      }

      assert {:error, {:unattachable_permanent, "Bear Cub"}} = Setup.build(bad_attach, store)

      good_attach = %{
        "id" => "aura-attached-to-creature",
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"host" => "Bear Cub"},
              %{"pac" => %{"card" => "Pacifism", "attached_to" => "host"}}
            ]
          }
        }
      }

      assert {:ok, _state, _labels} = Setup.build(good_attach, store)
    end

    test "Preflight and Setup reject count: 0, negative count, and non-integer count", %{
      store: store
    } do
      for bad_count <- [0, -1, "2"] do
        scenario = %{
          "id" => "bad-count",
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"card" => "Bear Cub", "count" => bad_count}]
            }
          },
          "steps" => []
        }

        assert {:blocked, msg} = Preflight.check(scenario, store)
        assert msg =~ "count value"
        assert {:error, {:invalid_count, ^bad_count}} = Setup.build(scenario, store)
      end
    end
  end

  describe "Finding 6: zone includes matches labeled entries before card-name entries" do
    test "includes succeeds when a card name appears before a label of the same card", %{
      store: store
    } do
      scenario = %{
        "id" => "includes-name-before-label",
        "setup" => %{
          "alice" => %{
            "hand" => [
              %{"cub_a" => "Bear Cub"},
              "Bear Cub"
            ]
          }
        }
      }

      {:ok, state, labels} = Setup.build(scenario, store)

      assert {:ok, _} =
               Expectations.check(
                 state,
                 %{"alice" => %{"hand" => %{"includes" => ["Bear Cub", "cub_a"]}}},
                 labels,
                 %{}
               )
    end

    test "includes still fails when only the single labeled copy exists", %{store: store} do
      scenario = %{
        "id" => "includes-single-labeled-copy",
        "setup" => %{
          "alice" => %{
            "hand" => [%{"cub_a" => "Bear Cub"}]
          }
        }
      }

      {:ok, state, labels} = Setup.build(scenario, store)

      assert {:fail, reason} =
               Expectations.check(
                 state,
                 %{"alice" => %{"hand" => %{"includes" => ["Bear Cub", "cub_a"]}}},
                 labels,
                 %{}
               )

      assert reason =~ "missing \"Bear Cub\""
    end
  end

  describe "Finding 7: Setup.build succeeds with filler: 0 even when Plains is absent from CardStore" do
    test "filler: 0 does not require Plains in minimal CardStore, while filler > 0 still does" do
      cub_def = %CardDefinition{
        oracle_id: "cub-only-id",
        name: "Bear Cub",
        layout: "normal",
        types: [:creature],
        subtypes: ["Bear"],
        colors: [:green],
        mana_cost: %{generic: 1, G: 1},
        mana_value: 2,
        power: 2,
        toughness: 2,
        abilities: [],
        supported?: true
      }

      minimal_store = CardStore.new([cub_def])

      zero_filler_scenario = %{
        "id" => "minimal-store-zero-filler",
        "setup" => %{
          "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}], "filler" => 0},
          "bob" => %{"filler" => 0}
        },
        "steps" => []
      }

      assert :ok = Preflight.check(zero_filler_scenario, minimal_store)
      assert {:ok, _state, %{"cub" => _}} = Setup.build(zero_filler_scenario, minimal_store)

      default_filler_scenario = %{
        "id" => "minimal-store-default-filler",
        "setup" => %{
          "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]},
          "bob" => %{"filler" => 0}
        },
        "steps" => []
      }

      assert {:error, :missing_filler_basic_land} =
               Setup.build(default_filler_scenario, minimal_store)
    end
  end
end
