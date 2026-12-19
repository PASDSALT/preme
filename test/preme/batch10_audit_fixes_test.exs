defmodule Preme.Batch10AuditFixesTest do
  @moduledoc """
  Regression tests for every finding from the Batch 10 audit (D1–D18 and D19
  parts 1–4). Each test fails without its corresponding fix.
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.DelayedTrigger
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.IR.Eval
  alias Preme.IR.Validator
  alias Preme.Layers
  alias Preme.ManaCost
  alias Preme.ModeSpec
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.PendingTrigger
  alias Preme.Predicate
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.Templates.Checker
  alias Preme.Templates.Loader
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Normalizer.NormalizedAbility
  alias Preme.Templates.Slots
  alias Preme.TestCardStore
  alias Preme.Triggers

  @doc false
  def on_flush_done(state, _ctx, events), do: {:ok, state, events}

  @doc false
  def on_sba_done(state, _ctx, events, _any_fired?), do: {:ok, state, events}

  setup_all do
    store = TestCardStore.default!()
    {:ok, lib} = Templates.load()
    fdn = "data/derived/fdn.json" |> File.read!() |> :json.decode()
    %{store: store, lib: lib, fdn: fdn}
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

  defp parse_mana!(str) do
    {:ok, m} = ManaCost.parse(str)
    m
  end

  defp run(store, scenario) do
    Runner.run_scenario(Map.put_new(scenario, "id", "b10-audit"), "b10_audit.yaml", store)
  end

  # ============================================================================
  # D1: Adapter :cannot_pay fallbacks submit cost-sized allocations from raw_pool
  # ============================================================================

  describe "D1: Adapter :cannot_pay fallbacks exercise engine CR 106.6 restriction checks" do
    test "non-illegal cast with oversized restricted pool fails on :insufficient_mana, not :mana_allocation_wrong_total",
         %{store: store} do
      restricted_source = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d1-restricted-land",
        name: "Test Restricted Land",
        types: [:land],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [:tap],
            effect: {:add_mana, :W, 2, %{only_for: {:and, [:spell, {:type, :creature}]}}}
          }
        ],
        supported?: true
      }

      noncreature_w = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d1-noncreature-w",
        name: "Test White Instant",
        types: [:instant],
        mana_cost: parse_mana!("{W}"),
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
        ],
        supported?: true
      }

      custom_store =
        store
        |> put_custom_card("Test Restricted Land", restricted_source)
        |> put_custom_card("Test White Instant", noncreature_w)

      scenario = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [%{"rland" => "Test Restricted Land"}],
            "hand" => [%{"spell" => "Test White Instant"}]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"activate" => %{"card" => "rland", "line" => 1}},
          %{"cast" => %{"card" => "spell", "pay" => []}}
        ]
      }

      res = run(custom_store, scenario)
      assert res.status == :fail
      assert res.reason =~ ":insufficient_mana"
      refute res.reason =~ ":mana_allocation_wrong_total"
    end

    test "optional cost with oversized restricted pool submits cost-sized allocation and fails on :insufficient_mana",
         %{store: store} do
      restricted_source = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d1-restricted-land-opt",
        name: "Test Restricted Land Opt",
        types: [:land],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [:tap],
            effect: {:add_mana, :W, 2, %{only_for: {:and, [:spell, {:type, :creature}]}}}
          }
        ],
        supported?: true
      }

      opt_spell = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d1-opt-spell",
        name: "Test Opt Spell",
        types: [:sorcery],
        mana_cost: %{},
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            effect:
              {:may_pay_cost, :controller, [{:mana, %{generic: 1}}],
               %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}}
          }
        ],
        supported?: true
      }

      custom_store =
        store
        |> put_custom_card("Test Restricted Land Opt", restricted_source)
        |> put_custom_card("Test Opt Spell", opt_spell)

      scenario = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [%{"rland" => "Test Restricted Land Opt"}],
            "hand" => [%{"spell" => "Test Opt Spell"}]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"activate" => %{"card" => "rland", "line" => 1}},
          %{"cast" => %{"card" => "spell", "pay" => []}},
          %{"pass_until" => "stack_empty", "choices" => %{"alice" => %{"pay_cost" => true}}}
        ]
      }

      res = run(custom_store, scenario)
      assert res.status == :fail
      assert res.reason =~ ":insufficient_mana"
      refute res.reason =~ ":mana_allocation_wrong_total"
    end
  end

  # ============================================================================
  # D2: Auto-pay and explicit pay consider all simple tap mana abilities on a land
  # ============================================================================

  describe "D2: Auto-pay and explicit pay consider a land's second tap mana ability" do
    test "omitted pay and explicit pay both use a land's second tap mana ability", %{
      store: store
    } do
      dual_tap_land = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d2-dual-tap-land",
        name: "Test Dual Tap Land",
        types: [:land],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :activated, cost: [:tap], effect: {:add_mana, :G, 1}},
          %{
            id: {:line, 2},
            line: 2,
            kind: :activated,
            cost: [:tap],
            effect: {:add_mana_choice, [:W, :U, :B, :R, :G], 2}
          }
        ],
        supported?: true
      }

      uu_spell = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d2-uu-spell",
        name: "Test UU Spell",
        types: [:instant],
        mana_cost: parse_mana!("{U}{U}"),
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 2}}
        ],
        supported?: true
      }

      custom_store =
        store
        |> put_custom_card("Test Dual Tap Land", dual_tap_land)
        |> put_custom_card("Test UU Spell", uu_spell)

      base_setup = %{
        "alice" => %{
          "battlefield" => [%{"forest" => "Test Dual Tap Land"}],
          "hand" => [%{"spell" => "Test UU Spell"}]
        },
        "bob" => %{}
      }

      # 1. Omitted `pay` (auto-pay) uses the land's second tap ability (D1 choice-of-bundles).
      auto_res =
        run(custom_store, %{
          "setup" => base_setup,
          "steps" => [
            %{"cast" => %{"card" => "spell"}},
            %{"pass_until" => "stack_empty"},
            %{"expect" => %{"alice" => %{"life" => 22}}}
          ]
        })

      assert auto_res.status == :pass,
             "expected choice-of-bundles auto-pay pass, got: #{inspect(auto_res)}"

      # 1b. For a D1 two-ability tap land ({T}: Add {G} / {T}: Add {U}), omitted `pay` uses the second ability.
      d1_dual_land = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d2-d1-dual-tap-land",
        name: "Test D1 Dual Tap Land",
        types: [:land],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :activated, cost: [:tap], effect: {:add_mana, :G, 1}},
          %{id: {:line, 2}, line: 2, kind: :activated, cost: [:tap], effect: {:add_mana, :U, 1}}
        ],
        supported?: true
      }

      u_spell = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d2-u-spell",
        name: "Test U Spell",
        types: [:instant],
        mana_cost: parse_mana!("{U}"),
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 2}}
        ],
        supported?: true
      }

      d1_store =
        store
        |> put_custom_card("Test D1 Dual Tap Land", d1_dual_land)
        |> put_custom_card("Test U Spell", u_spell)

      d1_auto_res =
        run(d1_store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"land" => "Test D1 Dual Tap Land"}],
              "hand" => [%{"spell" => "Test U Spell"}]
            },
            "bob" => %{}
          },
          "steps" => [
            %{"cast" => %{"card" => "spell"}},
            %{"pass_until" => "stack_empty"},
            %{"expect" => %{"alice" => %{"life" => 22}}}
          ]
        })

      assert d1_auto_res.status == :pass,
             "expected D1 auto-pay pass, got: #{inspect(d1_auto_res)}"

      # 2. Explicit `pay: [forest]` casts {U}{U} using the Forest's second ability.
      explicit_res =
        run(custom_store, %{
          "setup" => base_setup,
          "steps" => [
            %{"cast" => %{"card" => "spell", "pay" => ["forest"]}},
            %{"pass_until" => "stack_empty"},
            %{"expect" => %{"alice" => %{"life" => 22}}}
          ]
        })

      assert explicit_res.status == :pass,
             "expected explicit-pay pass, got: #{inspect(explicit_res)}"

      # 3. `illegal: { cast: ... }` MUST fail because the spell IS legally castable.
      illegal_res =
        run(custom_store, %{
          "setup" => base_setup,
          "steps" => [
            %{"illegal" => %{"cast" => %{"card" => "spell"}}}
          ]
        })

      assert illegal_res.status == :fail
      assert illegal_res.reason =~ "accepted by engine"

      d1_illegal_res =
        run(d1_store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"land" => "Test D1 Dual Tap Land"}],
              "hand" => [%{"spell" => "Test U Spell"}]
            },
            "bob" => %{}
          },
          "steps" => [
            %{"illegal" => %{"cast" => %{"card" => "spell"}}}
          ]
        })

      assert d1_illegal_res.status == :fail
      assert d1_illegal_res.reason =~ "accepted by engine"
    end
  end

  # ============================================================================
  # D3: optional_cost_payable?/3 counts repeatable non-exclusive mana abilities
  # ============================================================================

  describe "D3: optional_cost_payable?/3 counts repeatable non-exclusive mana abilities" do
    test "does not auto-decline {2} optional cost when repeatable counter mana ability can activate twice",
         %{store: store} do
      battery = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d3-counter-battery",
        name: "Test Counter Battery",
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [{:remove_counters, :self, "+1/+1", 1}],
            effect: {:add_mana, :G, 1}
          }
        ],
        supported?: true
      }

      opt_2 = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d3-opt-2",
        name: "Test Opt Two",
        types: [:sorcery],
        mana_cost: %{},
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            effect:
              {:may_pay_cost, :controller, [{:mana, %{generic: 2}}],
               %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}}
          }
        ],
        supported?: true
      }

      custom_store =
        store
        |> put_custom_card("Test Counter Battery", battery)
        |> put_custom_card("Test Opt Two", opt_2)

      # With 2 counters, player CAN pay {2}: omitting pay_cost MUST fail as unanswered.
      payable_res =
        run(custom_store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"bat" => %{"card" => "Test Counter Battery", "counters" => %{"+1/+1" => 2}}}
              ],
              "hand" => [%{"spell" => "Test Opt Two"}]
            },
            "bob" => %{}
          },
          "steps" => [
            %{"cast" => %{"card" => "spell", "pay" => []}},
            %{"pass_until" => "stack_empty"}
          ]
        })

      assert payable_res.status == :fail
      assert payable_res.reason =~ "unanswered question: pay_optional_cost"

      # With only 1 counter, player genuinely CANNOT pay {2}: auto-declining succeeds.
      unpayable_res =
        run(custom_store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"bat" => %{"card" => "Test Counter Battery", "counters" => %{"+1/+1" => 1}}}
              ],
              "hand" => [%{"spell" => "Test Opt Two"}]
            },
            "bob" => %{}
          },
          "steps" => [
            %{"cast" => %{"card" => "spell", "pay" => []}},
            %{"pass_until" => "stack_empty"},
            %{"expect" => %{"alice" => %{"hand" => %{"count" => 0}}}}
          ]
        })

      assert unpayable_res.status == :pass
    end
  end

  # ============================================================================
  # D4: Strict stack target translation ({spell}, from:, ambiguity)
  # ============================================================================

  describe "D4: Strict stack target translation and Preflight support for from:" do
    test "Preflight accepts from: on ability and trigger stack targets", %{store: store} do
      scenario = %{
        "setup" => %{"alice" => %{}, "bob" => %{}},
        "steps" => [
          %{
            "cast" => %{
              "card" => "bend",
              "targets" => [%{"ability" => "cub", "from" => "pole", "line" => 1}]
            }
          },
          %{
            "cast" => %{
              "card" => "bend2",
              "targets" => [%{"trigger" => "copy", "from" => "dup", "line" => 1}]
            }
          }
        ]
      }

      assert :ok == Preflight.check(scenario, store)
    end

    test "{ spell: lbl } fails when lbl is a battlefield permanent, not a spell on the stack", %{
      store: store
    } do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"cub" => "Bear Cub"}, "Mountain", "Mountain"],
              "hand" => [%{"bolt" => "Burst Lightning"}]
            },
            "bob" => %{}
          },
          "steps" => [
            %{"cast" => %{"card" => "bolt", "targets" => [%{"spell" => "cub"}]}}
          ]
        })

      assert res.status == :fail
      assert res.reason =~ "not a spell on the stack"
    end

    test "granted ability stack target requires from: when line is specified, and matches with from:",
         %{store: store} do
      # Equipment that grants a 1-target activated ability so Bolt Bend can legally target it.
      ping_equip = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d4-ping-equip",
        name: "Test Ping Equip",
        types: [:artifact],
        subtypes: ["Equipment"],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: :attached,
            modifications: [
              {:layer6,
               {:grant_ability,
                %{
                  id: {:line, 1},
                  line: 1,
                  kind: :activated,
                  cost: [:tap],
                  targets: [%TargetSpec{id: :t1, filter: :player, count: 1}],
                  effect: {:deal_damage, {:slot, :t1}, 1}
                }}}
            ]
          }
        ],
        supported?: true
      }

      custom_store = put_custom_card(store, "Test Ping Equip", ping_equip)

      granted_setup = %{
        "alice" => %{
          "battlefield" => [
            %{"cub" => "Bear Cub"},
            %{"pole" => %{"card" => "Test Ping Equip", "attached_to" => "cub"}},
            "Mountain",
            "Mountain",
            "Mountain",
            "Mountain"
          ],
          "hand" => [%{"bend" => "Bolt Bend"}]
        },
        "bob" => %{}
      }

      # Without `from:`, `{ ability: cub, line: 1 }` must NOT match the granted ability.
      no_from_res =
        run(custom_store, %{
          "setup" => granted_setup,
          "steps" => [
            %{
              "activate" => %{
                "card" => "cub",
                "from" => "pole",
                "line" => 1,
                "targets" => ["bob"]
              }
            },
            %{
              "cast" => %{
                "card" => "bend",
                "targets" => [%{"ability" => "cub", "line" => 1}]
              }
            }
          ]
        })

      assert no_from_res.status == :fail
      assert no_from_res.reason =~ "not found on stack"

      # With `from: pole, line: 1`, target translation succeeds and Bolt Bend retargets it!
      with_from_res =
        run(custom_store, %{
          "setup" => granted_setup,
          "steps" => [
            %{
              "activate" => %{
                "card" => "cub",
                "from" => "pole",
                "line" => 1,
                "targets" => ["bob"]
              }
            },
            %{
              "cast" => %{
                "card" => "bend",
                "targets" => [%{"ability" => "cub", "from" => "pole", "line" => 1}]
              }
            },
            %{
              "pass_until" => "stack_empty",
              "choices" => %{"alice" => %{"new_targets" => ["alice"]}}
            },
            %{"expect" => %{"alice" => %{"life" => 19}, "bob" => %{"life" => 20}}}
          ]
        })

      assert with_from_res.status == :pass, "got: #{inspect(with_from_res)}"
    end

    test "ambiguous stack trigger target fails when two matching triggers are on the stack", %{
      store: store
    } do
      double_trigger = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d4-double-trig",
        name: "Test Double Trig",
        types: [:creature],
        power: 2,
        toughness: 2,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :triggered,
            event: :cast_spell,
            filter: :any,
            targets: [%TargetSpec{id: :t1, filter: :player, count: 1}],
            effect: {:change_life, :lose, {:slot, :t1}, 1}
          }
        ],
        supported?: true
      }

      free_instant = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d4-free-inst",
        name: "Test Free Inst",
        types: [:instant],
        mana_cost: %{},
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
        ],
        supported?: true
      }

      custom_store =
        store
        |> put_custom_card("Test Double Trig", double_trigger)
        |> put_custom_card("Test Free Inst", free_instant)

      res =
        run(custom_store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"dt" => "Test Double Trig"},
                "Mountain",
                "Mountain",
                "Mountain",
                "Mountain"
              ],
              "hand" => [
                %{"i1" => "Test Free Inst"},
                %{"i2" => "Test Free Inst"},
                %{"bend" => "Bolt Bend"}
              ]
            },
            "bob" => %{}
          },
          "steps" => [
            %{
              "cast" => %{"card" => "i1", "pay" => []},
              "choices" => %{
                "alice" => %{"trigger_targets" => [%{"trigger" => "dt", "targets" => ["bob"]}]}
              }
            },
            %{
              "cast" => %{"card" => "i2", "pay" => []},
              "choices" => %{
                "alice" => %{"trigger_targets" => [%{"trigger" => "dt", "targets" => ["bob"]}]}
              }
            },
            %{
              "cast" => %{
                "card" => "bend",
                "targets" => [%{"trigger" => "dt"}]
              }
            }
          ]
        })

      assert res.status == :fail
      assert res.reason =~ "ambiguous stack triggered_ability target"
    end
  end

  # ============================================================================
  # D5: Nested mana abilities propagate non_reversible?: true (CR 734.1)
  # ============================================================================

  describe "D5: Nested mana abilities propagate non_reversible?: true" do
    defp nested_mana_store(store) do
      # Sacrifice-for-mana permanent with a Darksteel-Colossus-style reveal+shuffle replacement:
      # a genuine CR 605.1a mana ability whose execution moves the card into library and shuffles (CR 734.1).
      shuffle_mana = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d5-shuffle-mana",
        name: "Test Shuffle Mana",
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [{:sacrifice, :self}],
            effect: {:add_mana, :C, 1}
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :replacement,
            source_zones: [:battlefield, :hand, :graveyard, :exile, :stack, :library, :command],
            pattern: {:zone_move, %{object: :self, from: :any, to: :graveyard}},
            modification: {:redirect, :owner_library, %{reveal?: true, shuffle?: true}}
          }
        ],
        supported?: true
      }

      filter_mana = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d5-filter-mana",
        name: "Test Filter Mana",
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [{:mana, %{generic: 1}}, :tap],
            effect: {:add_mana, :W, 1}
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :activated,
            cost: [{:mana, %{generic: 1}}, :tap],
            effect: {:add_mana_choice, [:W, :U], 1}
          }
        ],
        supported?: true
      }

      store
      |> put_custom_card("Test Shuffle Mana", shuffle_mana)
      |> put_custom_card("Test Filter Mana", filter_mana)
    end

    test "cancelling inner mana ability after non-reversible library mana ability marks outer :pay_mana non-reversible",
         %{store: store} do
      custom_store = nested_mana_store(store)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"shuf" => "Test Shuffle Mana"},
                %{"filt" => "Test Filter Mana"}
              ],
              "hand" => [%{"lions" => "Savannah Lions"}],
              "library" => [%{"top" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          custom_store
        )

      lions_oid = obj_id_for(state, labels, "lions")
      filt_oid = obj_id_for(state, labels, "filt")
      shuf_oid = obj_id_for(state, labels, "shuf")
      lib_before = length(state.zones[{:library, :alice}])

      # Start casting Lions -> outer :pay_mana
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, lions_oid})

      # Activate inner filter mana ability -> inner :pay_mana
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s2, _} =
        Engine.handle_action(s1, :alice, {:activate_ability, filt_oid, {:line, 1}})

      # Activate non-reversible shuffle mana ability -> shuffles into library, returns to inner :pay_mana
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s3, _} =
        Engine.handle_action(s2, :alice, {:activate_ability, shuf_oid, {:line, 1}})

      assert length(s3.zones[{:library, :alice}]) == lib_before + 1

      # Cancel inner mana ability -> restores outer :pay_mana with non_reversible?: true
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana, continuation: {_, _, outer_ctx}}, s4, _} =
        Engine.handle_action(s3, :alice, {:respond, :cancel})

      assert outer_ctx.non_reversible? == true

      # Cancel outer cast -> shuffled permanent stays in library (NOT rolled back to battlefield)
      {:ok, s5, _} = Engine.handle_action(s4, :alice, {:respond, :cancel})
      assert length(s5.zones[{:library, :alice}]) == lib_before + 1
    end

    test "completing inner mana ability after non-reversible library mana ability marks outer :pay_mana non-reversible",
         %{store: store} do
      custom_store = nested_mana_store(store)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"shuf" => "Test Shuffle Mana"},
                %{"filt" => "Test Filter Mana"}
              ],
              "hand" => [%{"cub" => "Bear Cub"}],
              "library" => [%{"top" => "Savannah Lions"}]
            },
            "bob" => %{}
          },
          custom_store
        )

      cub_oid = obj_id_for(state, labels, "cub")
      filt_oid = obj_id_for(state, labels, "filt")
      shuf_oid = obj_id_for(state, labels, "shuf")
      lib_before = length(state.zones[{:library, :alice}])

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, cub_oid})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s2, _} =
        Engine.handle_action(s1, :alice, {:activate_ability, filt_oid, {:line, 1}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s3, _} =
        Engine.handle_action(s2, :alice, {:activate_ability, shuf_oid, {:line, 1}})

      # Complete inner filter mana ability by spending {C}
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana, continuation: {_, _, outer_ctx}}, s4, _} =
        Engine.handle_action(s3, :alice, {:respond, %{pay: %{C: 1}}})

      assert outer_ctx.non_reversible? == true

      # Cancel outer cast -> shuffled card stays in library
      {:ok, s5, _} = Engine.handle_action(s4, :alice, {:respond, :cancel})
      assert length(s5.zones[{:library, :alice}]) == lib_before + 1
    end

    test "CR 734.1 cancels the filter and keeps the nested library mana ability",
         %{store: store} do
      custom_store = nested_mana_store(store)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"shuf" => "Test Shuffle Mana"},
                %{"filt" => "Test Filter Mana"}
              ],
              "library" => [%{"top" => "Savannah Lions"}]
            },
            "bob" => %{}
          },
          custom_store
        )

      filt_oid = obj_id_for(state, labels, "filt")
      shuf_oid = obj_id_for(state, labels, "shuf")

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s1, _} =
        Engine.handle_action(state, :alice, {:activate_ability, filt_oid, {:line, 2}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s2, _} =
        Engine.handle_action(s1, :alice, {:activate_ability, shuf_oid, {:line, 1}})

      {:awaiting_input, :alice, %Prompt{kind: :choose_mana}, s3, _} =
        Engine.handle_action(s2, :alice, {:respond, %{pay: %{C: 1}}})

      assert {:ok, restored, _} = Engine.handle_action(s3, :alice, {:respond, :cancel})
      refute restored.objects[filt_oid].tapped?
      refute Map.has_key?(restored.objects, shuf_oid)
      assert restored.players.alice.mana_pool.mana[:C] == 1
      assert restored.zones[{:library, :alice}] == s2.zones[{:library, :alice}]
    end
  end

  # ============================================================================
  # D6: Static mana_of_any_type_spells re-evaluated at CR 601.2h
  # ============================================================================

  describe "D6: Static mana_of_any_type_spells is re-evaluated at CR 601.2h" do
    test "sacrificing static spend-any-mana permanent during CR 601.2g revokes any-type payment at CR 601.2h",
         %{store: store} do
      sac_vizier = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d6-sac-vizier",
        name: "Test Sac Vizier",
        types: [:creature],
        power: 2,
        toughness: 2,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: {:player, :you},
            modifications: [
              {:rule, {:spend_any_mana, {:and, [:spell, {:type, :creature}]}}}
            ]
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :activated,
            cost: [{:sacrifice, :self}],
            effect: {:add_mana, :R, 2}
          }
        ],
        supported?: true
      }

      custom_store = put_custom_card(store, "Test Sac Vizier", sac_vizier)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"viz" => "Test Sac Vizier"}],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          custom_store
        )

      viz_oid = obj_id_for(state, labels, "viz")
      cub_oid = obj_id_for(state, labels, "cub")

      # Start casting Bear Cub ({1}{G}) while Vizier is on battlefield -> mana_of_any_type? is true
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana, options: opts1}, s1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, cub_oid})

      assert opts1.mana_of_any_type? == true

      # During CR 601.2g, sacrifice Vizier to add {R}{R}
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana, options: opts2}, s2, _} =
        Engine.handle_action(s1, :alice, {:activate_ability, viz_oid, {:line, 2}})

      assert opts2.mana_of_any_type? == false

      # At CR 601.2h, paying {1}{G} with {R}{R} must now be rejected!
      assert {:error, :mana_allocation_does_not_satisfy_cost} =
               Engine.handle_action(s2, :alice, {:respond, %{pay: %{R: 2}}})
    end
  end

  # ============================================================================
  # D7: :counters_put triggers once for simultaneous AddCounter events on one permanent
  # ============================================================================

  describe "D7: :counters_put fires once for simultaneous AddCounter events on one permanent" do
    test "double_counters :each with two counter kinds triggers unfiltered :counters_put and :any_of once",
         %{store: store} do
      watcher = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d7-watcher",
        name: "Test Counter Watcher",
        types: [:enchantment],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :triggered,
            event: :counters_put,
            filter: {:predicate, {:and, [:permanent, {:type, :creature}]}},
            effect: {:change_life, :gain, :controller, 1}
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :triggered,
            event: {:any_of, [:enters_battlefield, :counters_put]},
            filter: {:predicate, {:and, [:permanent, {:type, :creature}]}},
            effect: {:change_life, :gain, :controller, 1}
          }
        ],
        supported?: true
      }

      custom_store = put_custom_card(store, "Test Counter Watcher", watcher)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"w" => "Test Counter Watcher"},
                %{
                  "cub" => %{
                    "card" => "Bear Cub",
                    "counters" => %{"+1/+1" => 1, "flying" => 1}
                  }
                }
              ]
            },
            "bob" => %{}
          },
          custom_store
        )

      cub_oid = obj_id_for(state, labels, "cub")

      {:ok, after_state, _evs} =
        VM.run(
          state,
          {:double_counters, {:slot, :t1}, :each},
          %{
            controller_id: :alice,
            source_object_id: cub_oid,
            targets: %{t1: [{:object, cub_oid}]}
          }
        )

      # Exactly 1 trigger from line 1 and 1 trigger from line 2 (total 2, not 4).
      assert length(after_state.pending_triggers) == 2
      assert Enum.count(after_state.pending_triggers, &(&1.ability_id == {:line, 1})) == 1
      assert Enum.count(after_state.pending_triggers, &(&1.ability_id == {:line, 2})) == 1
    end
  end

  # ============================================================================
  # D8: CR 601.2c–d preserves mandatory target counts at X=0
  # ============================================================================

  describe "D8: divide: :x with X == 0 respects minimum target counts" do
    test "activated ability with mandatory division rejects X=0", %{store: store} do
      div_act = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d8-div-act",
        name: "Test Div Activator",
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [{:mana, %{X: 1}}, :tap],
            targets: [
              %TargetSpec{
                id: :t1,
                filter: {:and, [:permanent, {:type, :creature}]},
                count: {:range, 1, :infinity},
                divide: :x
              }
            ],
            effect: {:deal_damage, {:slot, :t1}, {:divided, :t1}}
          }
        ],
        supported?: true
      }

      custom_store = put_custom_card(store, "Test Div Activator", div_act)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"act" => "Test Div Activator"}, %{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          custom_store
        )

      act_oid = obj_id_for(state, labels, "act")

      {:awaiting_input, :alice, %Prompt{kind: :choose_x}, s1, _} =
        Engine.handle_action(state, :alice, {:activate_ability, act_oid, {:line, 1}})

      assert {:error, :no_legal_targets} = Engine.handle_action(s1, :alice, {:respond, 0})
    end

    test "triggered ability with mandatory division is removed at X=0", %{
      store: store
    } do
      {state, labels} =
        build_state(
          %{"alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}, "bob" => %{}},
          store
        )

      cub_oid = obj_id_for(state, labels, "cub")
      cub_eid = Map.fetch!(labels, "cub")

      pt = %PendingTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: cub_oid,
        source_entity_id: cub_eid,
        source_name: "Bear Cub",
        ability_id: {:line, 1},
        line: 1,
        event: :enters_battlefield,
        filter: :self,
        x_value: 0,
        targets: [
          %TargetSpec{
            id: :t1,
            filter: {:and, [:permanent, {:type, :creature}]},
            count: {:range, 1, :infinity},
            divide: :x
          }
        ],
        effect: {:deal_damage, {:slot, :t1}, {:divided, :t1}}
      }

      state_with_pt = %{state | pending_triggers: [pt]}

      {:ok, stacked_state, _evs} =
        Triggers.flush_pending(state_with_pt, [], {__MODULE__, :on_flush_done, %{}})

      assert stacked_state.zones.stack == []
      assert stacked_state.pending_triggers == []
    end

    test "optional division still permits no targets at X=0", %{store: store} do
      {state, _} = build_state(%{"alice" => %{}, "bob" => %{}}, store)
      spec = %TargetSpec{id: :t1, filter: :player, count: {:range, 0, :infinity}, divide: :x}
      ctx = %{controller_id: :alice, source_object_id: 1, x_value: 0}
      assert Targeting.satisfiable?(state, [spec], ctx)
      assert {:ok, []} = Targeting.validate_slot_selection(state, spec, [], ctx)
    end

    test "Targeting.validate_slot_selection rejects bare non-list ref when count: 1, divide: :x has X=0",
         %{store: store} do
      {state, _labels} = build_state(%{"alice" => %{}, "bob" => %{}}, store)

      spec = %TargetSpec{id: :t1, filter: :player, count: 1, divide: :x}
      ctx = %{controller_id: :alice, source_object_id: 1, x_value: 0}

      assert {:error, {:invalid_target_count, min: 1, max: 0, got: 1}} =
               Targeting.validate_slot_selection(state, spec, {:player, :bob}, ctx)
    end
  end

  # ============================================================================
  # D9: Token copy exceptions use unique ability IDs and prune uncorrelated subtypes
  # ============================================================================

  describe "D9: Token copy exceptions avoid ability ID collisions and prune subtypes (CR 205.3d)" do
    test "copying a token copy with copy exceptions assigns distinct ability IDs", %{store: store} do
      {state, labels} =
        build_state(
          %{"alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}, "bob" => %{}},
          store
        )

      cub_oid = obj_id_for(state, labels, "cub")

      end_step_sac = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: {:step_begins, :end_step},
        filter: :any,
        effect: {:move_zone, :self, {:graveyard, :owner}, %{reason: :sacrifice}}
      }

      exc1 = %{add_keywords: [:haste], add_abilities: [end_step_sac]}
      exc2 = %{add_keywords: [:flying], add_abilities: [end_step_sac]}

      {:ok, s1, evs1} =
        VM.run(
          state,
          {:create_token, :controller, {:copy_of, {:slot, :t1}, exc1}, 1},
          %{
            controller_id: :alice,
            source_object_id: 901,
            line: 1,
            targets: %{t1: [{:object, cub_oid}]}
          }
        )

      [%Events.CreateToken{object_ids: [copy1_oid]}] =
        Enum.filter(evs1, &match?(%Events.CreateToken{}, &1))

      {:ok, s2, evs2} =
        VM.run(
          s1,
          {:create_token, :controller, {:copy_of, {:slot, :t1}, exc2}, 1},
          %{
            controller_id: :alice,
            source_object_id: 902,
            line: 1,
            targets: %{t1: [{:object, copy1_oid}]}
          }
        )

      [%Events.CreateToken{object_ids: [copy2_oid]}] =
        Enum.filter(evs2, &match?(%Events.CreateToken{}, &1))

      ab_ids = Enum.map(s2.objects[copy2_oid].base.abilities, & &1.id)
      assert length(ab_ids) == 4
      assert length(Enum.uniq(ab_ids)) == 4
    end

    test "noncreature copy with creature add_subtypes prunes uncorrelated subtype per CR 205.3d",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"caravan" => "Cultivator's Caravan"}]},
            "bob" => %{}
          },
          store
        )

      caravan_oid = obj_id_for(state, labels, "caravan")

      {:ok, s1, evs1} =
        VM.run(
          state,
          {:create_token, :controller, {:copy_of, {:slot, :t1}, %{add_subtypes: ["Nightmare"]}},
           1},
          %{
            controller_id: :alice,
            source_object_id: 903,
            line: 1,
            targets: %{t1: [{:object, caravan_oid}]}
          }
        )

      [%Events.CreateToken{object_ids: [copy_oid]}] =
        Enum.filter(evs1, &match?(%Events.CreateToken{}, &1))

      # Cultivator's Caravan's copiable types are [:artifact], so "Nightmare" (a creature subtype)
      # must be pruned per CR 205.3d while "Vehicle" (an artifact subtype) stays.
      assert "Vehicle" in s1.objects[copy_oid].base.subtypes
      refute "Nightmare" in s1.objects[copy_oid].base.subtypes
    end
  end

  # ============================================================================
  # D10: Layers.prospective/2 does not double-count entering card in origin zone
  # ============================================================================

  describe "D10: Layers.prospective/2 removes entering card from its origin zone" do
    test "graveyard-counting CDA does not double-count the card entering from the graveyard", %{
      store: store
    } do
      gy_cda = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d10-gy-cda",
        name: "Test GY CDA",
        types: [:creature],
        power: 0,
        toughness: 0,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: :self,
            source_zones: [:battlefield, :graveyard, :hand, :library, :exile, :stack, :command],
            modifications: [
              {:layer7a, {:set_pt_cda, {:count, {:objects_in, :your_graveyard, :card}}}}
            ]
          }
        ],
        supported?: true
      }

      custom_store = put_custom_card(store, "Test GY CDA", gy_cda)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "graveyard" => [%{"cda" => "Test GY CDA"}, %{"other" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          custom_store
        )

      cda_oid = obj_id_for(state, labels, "cda")
      cda_obj = Map.fetch!(state.objects, cda_oid)

      # There are 2 cards in graveyard now; once `cda` enters the battlefield, only 1 card
      # (`other`) remains in the graveyard! Prospective P/T must be 1/1, NOT 2/2.
      prosp = Layers.prospective(state, cda_obj)
      assert prosp.power == 1
      assert prosp.toughness == 1
    end
  end

  # ============================================================================
  # D11: {:player_sacrificed?, ...} respects CR 608.2b :no_information guard
  # ============================================================================

  describe "D11: {:player_sacrificed?, ...} returns :no_information for illegal target slots" do
    test "returns :no_information and propagates through {:not, ...} when target player is illegal",
         %{store: store} do
      {state, _labels} = build_state(%{"alice" => %{}, "bob" => %{}}, store)

      ctx = %{
        controller_id: :alice,
        source_object_id: 1,
        targets: %{t1: []},
        illegal_targets: %{t1: [{:player, :bob}]}
      }

      expr = {:player_sacrificed?, {:var, :sac}, {:slot, :t1}}
      assert :no_information == Eval.eval_bool_checked(state, expr, ctx, %{sac: []})
      assert :no_information == Eval.eval_bool_checked(state, {:not, expr}, ctx, %{sac: []})
    end
  end

  # ============================================================================
  # D12: Targeting.validate_retarget excludes prior targets from newly_targeted
  # ============================================================================

  describe "D12: Targeting.validate_retarget excludes prior targets from BecomesTargeted" do
    test "swapping [A, B] -> [B, A] emits zero newly_targeted refs; [A, B] -> [B, C] emits only C",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"a" => "Bear Cub"},
                %{"b" => "Savannah Lions"},
                %{"c" => "Aegis Turtle"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      a_oid = obj_id_for(state, labels, "a")
      b_oid = obj_id_for(state, labels, "b")
      c_oid = obj_id_for(state, labels, "c")

      spec1 = %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
      spec2 = %TargetSpec{id: :t2, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}

      stack_oid = 999

      stack_obj = %GameObject{
        object_id: stack_oid,
        entity_id: 999,
        kind: :card,
        owner_id: :alice,
        controller_id: :alice,
        zone: :stack,
        timestamp: 100,
        base: %CardDefinition{
          layout: :normal,
          oracle_id: "test-d12",
          name: "Test Dual",
          types: [:instant]
        },
        stack_data: %{
          kind: :spell,
          controller_id: :alice,
          target_specs: [spec1, spec2],
          targets: %{t1: [{:object, a_oid}], t2: [{:object, b_oid}]}
        }
      }

      st = %{
        state
        | objects: Map.put(state.objects, stack_oid, stack_obj),
          zones: Map.put(state.zones, :stack, [stack_oid])
      }

      # Swapping [A, B] -> [B, A]: neither A nor B is newly targeted!
      assert {:ok, %{t1: [{:object, ^b_oid}], t2: [{:object, ^a_oid}]}, [], :alice} =
               Targeting.validate_retarget(st, stack_oid, [{:object, b_oid}, {:object, a_oid}])

      # Changing [A, B] -> [B, C]: only C is newly targeted (B was already targeted)!
      assert {:ok, %{t1: [{:object, ^b_oid}], t2: [{:object, ^c_oid}]}, [{:object, ^c_oid}],
              :alice} =
               Targeting.validate_retarget(st, stack_oid, [{:object, b_oid}, {:object, c_oid}])
    end
  end

  # ============================================================================
  # D13: Matcher.introduces_object_op?/1 prevents misbinding "it" to :self
  # ============================================================================

  describe "D13: Matcher.introduces_object_op?/1 rejects unresolved anaphoric 'it' after library/move ops" do
    test "search_library followed by 'Exile it.' does not miscompile to {:move_zone, :self, :exile, %{}}",
         %{lib: lib} do
      text =
        "{T}: #{Preme.TestText.line!(:search_basic)} Exile it."

      norm = %NormalizedAbility{line: 1, raw: text, text: text, bullets: nil}
      assert :nomatch == Matcher.match(lib, norm)
    end

    test "look_top_and_pick followed by 'Exile it.' does not miscompile to :self", %{lib: lib} do
      text =
        "{T}: Look at the top 4 cards of your library. You may reveal a creature card from among them and put it into your hand. Put the rest on the bottom of your library in a random order. Exile it."

      norm = %NormalizedAbility{line: 1, raw: text, text: text, bullets: nil}
      assert :nomatch == Matcher.match(lib, norm)
    end

    test "choose_and_move, exile_top, reveal_until_and_move, and remove_counter_if_you_do reject trailing 'Exile it.'",
         %{lib: lib} do
      cases = [
        "{T}: Return an instant or sorcery card from your graveyard to your hand.",
        "{T}: Exile the top 2 cards of your library. Choose one. You may play that card this turn.",
        "{T}: Each opponent reveals cards from the top of their library until they reveal a land card, then puts those cards into their graveyard.",
        "{T}: Remove a bait counter from {SELF}. If you do, create a 1/1 blue Fish creature token."
      ]

      for base_text <- cases do
        base_norm = %NormalizedAbility{line: 1, raw: base_text, text: base_text, bullets: nil}
        assert {:ok, _, _} = Matcher.match(lib, base_norm), "expected base to match: #{base_text}"

        with_it = base_text <> " Exile it."
        it_norm = %NormalizedAbility{line: 1, raw: with_it, text: with_it, bullets: nil}

        assert :nomatch == Matcher.match(lib, it_norm),
               "expected trailing 'Exile it.' to fail on: #{with_it}"
      end
    end
  end

  # ============================================================================
  # D14: Template slot and subject-domain boundary enforcement
  # ============================================================================

  describe "D14: Over-permissive template slots and subject-domain leaks are rejected" do
    test "distribute_and_double_counters rejects planeswalker target phrase and singular '1 counters'",
         %{lib: lib} do
      bad_pw =
        "Distribute three +1/+1 counters among any number of target creatures and/or planeswalkers, then double the number of +1/+1 counters on each of those creatures."

      assert :nomatch ==
               Matcher.match(
                 lib,
                 %NormalizedAbility{line: 1, raw: bad_pw, text: bad_pw, bullets: nil},
                 spell_card?: true
               )

      bad_one =
        "Distribute 1 +1/+1 counters among one, two, or three target creatures, then double the number of +1/+1 counters on each of those creatures."

      assert :nomatch ==
               Matcher.match(
                 lib,
                 %NormalizedAbility{line: 1, raw: bad_one, text: bad_one, bullets: nil},
                 spell_card?: true
               )
    end

    test "singular object clauses reject multi-target plural subjects", %{lib: lib} do
      bad_copy = "Create a token that's a copy of each of up to two target creatures you control."

      assert :nomatch ==
               Matcher.match(
                 lib,
                 %NormalizedAbility{line: 1, raw: bad_copy, text: bad_copy, bullets: nil},
                 spell_card?: true
               )

      bad_flicker =
        "Exile up to two target creatures and/or artifacts you control. Return it to the battlefield under your control at the beginning of the next end step."

      assert :nomatch ==
               Matcher.match(
                 lib,
                 %NormalizedAbility{line: 1, raw: bad_flicker, text: bad_flicker, bullets: nil},
                 spell_card?: true
               )
    end

    test "exile_gy_copy_except_exile_other_tokens rejects mass 'each opponent's graveyard'", %{
      lib: lib
    } do
      bad_mass =
        "{T}: Exile each opponent's graveyard. Create a token that's a copy of it, except it's a Nightmare in addition to its other types. Then exile all other Nightmare tokens you control."

      assert :nomatch ==
               Matcher.match(lib, %NormalizedAbility{
                 line: 1,
                 raw: bad_mass,
                 text: bad_mass,
                 bullets: nil
               })
    end

    test "copy_exceptions rejects non-grantable spell abilities like Kicker and normalizes 'this creature'",
         %{lib: lib} do
      assert {:error, _} =
               Slots.parse_value(:copy_exceptions, ~s(it has haste and "Kicker {2}"), %{
                 library: lib
               })

      assert {:error, {:ungrantable_copy_exception_ability, _, _}} =
               Validator.validate_effect(
                 {:create_token, :controller,
                  {:copy_of, :self, %{add_abilities: [%{kind: :kicker, cost: %{generic: 2}}]}}, 1}
               )

      assert {:ok, %{add_keywords: [:haste], add_abilities: [%{kind: :triggered}]}} =
               Slots.parse_value(
                 :copy_exceptions,
                 ~s(it has haste and "When this creature dies, draw a card."),
                 %{library: lib}
               )
    end
  end

  # ============================================================================
  # D15: Checker.check_no_card_names catches apostrophe/hyphen snake_case IDs & clause targets
  # ============================================================================

  describe "D15: Checker.check_no_card_names catches normalized card names and clause targets" do
    test "flags snake_case IDs with dropped apostrophes or hyphens and card names in clause targets",
         %{lib: lib, fdn: fdn} do
      base_clause = hd(lib.clauses)

      for bad_id <- [
            "mazes_end_search",
            "garruks_uprising_draw",
            "cultivators_caravan_crew",
            "thousand_year_storm_copy"
          ] do
        mutated = %{lib | clauses: [%{base_clause | id: bad_id} | tl(lib.clauses)]}
        assert {:error, errors} = Checker.check_all(mutated, fdn)

        assert Enum.any?(errors, fn
                 {:card_name_in_template, {:clauses, ^bad_id, _, _}} -> true
                 _ -> false
               end),
               "expected #{bad_id} to be caught, got: #{inspect(errors)}"
      end

      target_clause = %{base_clause | raw_targets: [%{"note" => "Bear Cub"}]}
      mutated_t = %{lib | clauses: [target_clause | tl(lib.clauses)]}
      assert {:error, errors_t} = Checker.check_all(mutated_t, fdn)

      assert Enum.any?(errors_t, fn
               {:card_name_in_template, {:clauses, _, _, "Bear Cub"}} -> true
               _ -> false
             end)
    end
  end

  # ============================================================================
  # D16: Normalizer self-granting quotes vs {GRANTOR}, and Validator allow_grantor?
  # ============================================================================

  describe "D16: Normalizer self-granting quotes & Validator allow_grantor? on non-activated abilities" do
    test "Normalizer rewrites self-granting quotes to {SELF} and other-object grants to {GRANTOR}" do
      kellan_text =
        Preme.TestText.line!(:kellan_grant)

      [kellan_ab] =
        Normalizer.normalize(kellan_text, %{
          name: "Kellan, Planar Trailblazer",
          supertypes: [:legendary]
        })

      assert kellan_ab.text =~ ~s("Whenever {SELF} deals combat damage)
      refute kellan_ab.text =~ "{GRANTOR}"

      pole_text =
        Preme.TestText.line!(:fishing_pole)

      [pole_ab] = Normalizer.normalize(pole_text, %{name: "Fishing Pole", supertypes: []})
      assert pole_ab.text =~ ~s(Tap {GRANTOR}: Put a bait counter on {GRANTOR})

      # Negative regressions (CR 201.5a): {SELF} earlier in a trigger/condition does not turn
      # other-object grants ("creatures you control gain/have", "target creature gains") into {SELF}.
      for other_grant <- [
            ~s(When Test Pole enters, creatures you control gain "{T}, Tap Test Pole: Draw a card."),
            ~s(As long as Test Pole is tapped, creatures you control have "{T}, Tap Test Pole: Draw a card."),
            ~s(When Test Pole enters, target creature gains "{T}, Tap Test Pole: Draw a card."),
            ~s(Create a token that's a copy of Test Pole, except it has haste and "When this token dies, tap Test Pole.")
          ] do
        [ab] = Normalizer.normalize(other_grant, %{name: "Test Pole", supertypes: []})
        assert ab.text =~ "{GRANTOR}", "expected {GRANTOR} in: #{ab.text}"
        refute ab.text =~ ~r/"[^"]*\{SELF\}[^"]*"/, "unexpected {SELF} inside quote: #{ab.text}"
      end

      # Positive self-grants (CR 201.5): direct {SELF} subject with singular gains/has.
      for self_grant <- [
            ~s({1}{R}: Test Pole gains "Whenever Test Pole attacks, draw a card."),
            ~s(As long as you control a Mountain, Test Pole has "Whenever Test Pole attacks, draw a card.")
          ] do
        [ab] = Normalizer.normalize(self_grant, %{name: "Test Pole", supertypes: []})
        assert ab.text =~ ~s("Whenever {SELF} attacks), "expected {SELF} in: #{ab.text}"
        refute ab.text =~ "{GRANTOR}"
      end
    end

    test "Validator accepts :grantor in granted :triggered and :static abilities, rejects outside" do
      granted_trig = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :attacks,
        filter: :self,
        effect: {:modify_counters, :add, :grantor, "+1/+1", 1}
      }

      assert {:error, {:grantor_outside_granted_ability, _}} =
               Validator.validate_ability(granted_trig)

      assert :ok == Validator.validate_ability(granted_trig, allow_grantor?: true)

      granting_static = %{
        id: {:line, 1},
        line: 1,
        kind: :static,
        filter: :attached,
        modifications: [{:layer6, {:grant_ability, granted_trig}}]
      }

      assert :ok == Validator.validate_ability(granting_static)
    end
  end

  # ============================================================================
  # D17: IR.Validator scope leaks and silent-no-op validation gaps
  # ============================================================================

  describe "D17: IR.Validator scope boundaries and VM alignment" do
    test "divided ref validation stops at nested scopes, checks nested bodies, and checks subj match" do
      # Nested reflexive trigger with divided ref on a non-divided inner slot must fail.
      bad_reflexive = %{
        kind: :spell,
        targets: [%TargetSpec{id: :t1, filter: :player, count: {:range, 1, 2}, divide: 2}],
        effect:
          {:seq,
           [
             {:deal_damage, {:slot, :t1}, {:divided, :t1}},
             {:may_pay_cost, :controller, [{:mana, %{generic: 1}}],
              {:reflexive_trigger,
               %{
                 targets: [%TargetSpec{id: :t1, filter: :player, count: 1}],
                 effect: {:deal_damage, {:slot, :t1}, {:divided, :t1}}
               }}}
           ]}
      }

      assert {:error, {:divided_on_non_divided_slot, :t1, _}} =
               Validator.validate_ability(bad_reflexive)

      # Valid inner reflexive trigger with its own divided slot must NOT fail against outer scope.
      good_reflexive = %{
        kind: :spell,
        targets: [],
        effect:
          {:may_pay_cost, :controller, [{:mana, %{generic: 1}}],
           {:reflexive_trigger,
            %{
              targets: [%TargetSpec{id: :t1, filter: :player, count: {:range, 1, 2}, divide: 2}],
              effect: {:deal_damage, {:slot, :t1}, {:divided, :t1}}
            }}}
      }

      assert :ok == Validator.validate_ability(good_reflexive)

      # Subject mismatch on {:deal_damage, subj, {:divided, :t1}} and :modify_counters must fail.
      bad_dmg_subj = %{
        kind: :spell,
        targets: [
          %TargetSpec{
            id: :t1,
            filter: {:and, [:permanent, {:type, :creature}]},
            count: {:range, 1, 2},
            divide: 2
          },
          %TargetSpec{id: :t2, filter: :player, count: 1}
        ],
        effect: {:deal_damage, {:slot, :t2}, {:divided, :t1}}
      }

      assert {:error, {:divided_subject_mismatch, {:slot, :t2}, :t1, _}} =
               Validator.validate_ability(bad_dmg_subj)

      bad_ctr_subj = %{
        kind: :spell,
        targets: [
          %TargetSpec{
            id: :t1,
            filter: {:and, [:permanent, {:type, :creature}]},
            count: {:range, 1, 2},
            divide: 2
          },
          %TargetSpec{id: :t2, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
        ],
        effect: {:modify_counters, :add, {:slot, :t2}, "+1/+1", {:divided, :t1}}
      }

      assert {:error, {:divided_subject_mismatch, {:slot, :t2}, :t1, _}} =
               Validator.validate_ability(bad_ctr_subj)
    end

    test "static replacement validates trigger referents in modification" do
      bad_rep = %{
        kind: :replacement,
        pattern: {:enters, {:and, [:permanent, {:type, :creature}]}},
        modification: {:enters_with_counters, "+1/+1", :triggering_damage_amount}
      }

      assert {:error, {:invalid_triggering_damage_amount_context, _}} =
               Validator.validate_ability(bad_rep)
    end

    test "delayed end_step trigger rejects :objects var from :let_objects" do
      bad_delayed =
        {:let_objects, :those, :self,
         {:create_delayed_trigger,
          %{
            event: {:step_begins, :end_step},
            tracked_var: :those,
            tracked_zone: :exile,
            body: %{effect: {:move_zone, {:tracked, 0}, :battlefield, %{from: :exile}}}
          }}}

      assert {:error, {:wrong_let_var_kind, :those, :events, :objects, _}} =
               Validator.validate_effect(bad_delayed)
    end

    test "aligned VM constraints: :may_pay_cost, exclude_from_var, floating continuous mods, :add_mana opts" do
      # :may_pay_cost reflexive rejects :discard
      assert {:error, {:unsupported_optional_cost_element, {:discard, :card, 1}}} =
               Validator.validate_effect(
                 {:may_pay_cost, :controller, [{:discard, :card, 1}],
                  {:reflexive_trigger, %{effect: {:draw_cards, :controller, 1}}}}
               )

      # :may_pay_cost branch rejects :X in mana cost and combined discard+life
      assert {:error, _} =
               Validator.validate_effect(
                 {:may_pay_cost, :controller, [{:mana, %{X: 1}}],
                  %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}}
               )

      assert {:error, _} =
               Validator.validate_effect(
                 {:may_pay_cost, :controller, [{:discard, :card, 1}, {:pay_life, 1}],
                  %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}}
               )

      # :choose_and_move exclude_from_var rejects non-:controller player subject
      assert {:error, {:invalid_exclude_from_var, {:var, :sac, :each_opponent}, _}} =
               Validator.validate_effect(
                 {:let, :sac, {:choose_and_sacrifice, :controller, :permanent, 1},
                  {:choose_and_move, :controller, :your_graveyard, :card, :hand,
                   %{exclude_from_var: {:var, :sac, :each_opponent}}}}
               )

      # Floating continuous effect rejects player-scoped modifications
      assert {:error, {:object_continuous_forbids_player_modifications, _}} =
               Validator.validate_effect(
                 {:register_effect, :continuous,
                  %{
                    duration: :until_end_of_turn,
                    target: :self,
                    modifications: [{:player, {:grant_keyword, :hexproof}}]
                  }}
               )

      # :add_mana opts rejects unknown extra keys
      assert {:error, {:unknown_add_mana_opts, [:bogus], _}} =
               Validator.validate_effect({:add_mana, :G, 1, %{only_for: :creature, bogus: true}})
    end
  end

  # ============================================================================
  # D18: Parameterized :crew and :protection in Characteristics and Predicate
  # ============================================================================

  describe "D18: :crew and :protection recognized by Characteristics and Predicate" do
    test "Vehicle with {:crew, 3} matches :crew and Progenitus with {:protection, :everything} matches :protection",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"caravan" => "Cultivator's Caravan"},
                %{"prog" => "Progenitus"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      caravan_oid = obj_id_for(state, labels, "caravan")
      prog_oid = obj_id_for(state, labels, "prog")

      assert Characteristics.has_keyword?(state, caravan_oid, :crew)
      caravan_chars = Characteristics.get!(state, caravan_oid)
      assert Predicate.matches_object?(caravan_chars, {:keyword, :crew}, %{})

      assert Characteristics.has_keyword?(state, prog_oid, :protection)
      prog_chars = Characteristics.get!(state, prog_oid)
      assert Predicate.matches_object?(prog_chars, {:keyword, :protection}, %{})
    end
  end

  # ============================================================================
  # D19 (parts 1–4): Minor rules, edge-case, and adapter nits
  # ============================================================================

  describe "D19 part 1: modal pre-removal reason and unique_modes_per_object after source leaves" do
    test "pre-removed modal trigger emits :no_legal_modes and back-to-back triggers after LTB track chosen modes",
         %{store: store} do
      {state, labels} =
        build_state(
          %{"alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}, "bob" => %{}},
          store
        )

      cub_oid = obj_id_for(state, labels, "cub")
      cub_eid = Map.fetch!(labels, "cub")

      # 1. Modal trigger with no legal modes emits reason: :no_legal_modes during APNAP pre-removal.
      unplayable_modal = %PendingTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: cub_oid,
        source_entity_id: cub_eid,
        source_name: "Bear Cub",
        ability_id: {:line, 1},
        line: 1,
        event: :enters_battlefield,
        filter: :self,
        mode_count: 1,
        modes: [
          %ModeSpec{
            id: 1,
            label: "Destroy target artifact",
            targets: [
              %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :artifact}]}, count: 1}
            ],
            effect: {:move_zone, {:slot, :t1}, {:graveyard, :owner}, %{reason: :destroy}}
          }
        ]
      }

      {:ok, _s1, evs1} =
        Triggers.flush_pending(
          %{state | pending_triggers: [unplayable_modal]},
          [],
          {__MODULE__, :on_flush_done, %{}}
        )

      assert [%Events.TriggerRemoved{reason: :no_legal_modes}] =
               Enum.filter(evs1, &match?(%Events.TriggerRemoved{}, &1))

      # 2. Two back-to-back unique_modes_per_object?: true triggers from a source that left bf.
      gone_oid = 777

      m1 = %ModeSpec{
        id: 1,
        label: "Gain 1 life",
        targets: [],
        effect: {:change_life, :gain, :controller, 1}
      }

      m2 = %ModeSpec{
        id: 2,
        label: "Gain 2 life",
        targets: [],
        effect: {:change_life, :gain, :controller, 2}
      }

      pt1 = %PendingTrigger{
        id: 10,
        controller_id: :alice,
        source_object_id: gone_oid,
        source_entity_id: 777,
        source_name: "Gone Source",
        ability_id: {:line, 1},
        line: 1,
        event: :dies,
        filter: :self,
        mode_count: 1,
        unique_modes: %{per_object?: true, prior_chosen: MapSet.new()},
        modes: [m1, m2]
      }

      pt2 = %{pt1 | id: 11}

      # Order triggers first, then choose mode 1 for pt1 -> pt2 must ONLY allow mode 2!
      {:awaiting_input, :alice, %Prompt{kind: :order_triggers}, s_ord, _} =
        Triggers.flush_pending(
          %{state | pending_triggers: [pt1, pt2]},
          [],
          {__MODULE__, :on_flush_done, %{}}
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_modes, options: opts_m1}, s_m1, _} =
        Engine.handle_action(s_ord, :alice, {:respond, [10, 11]})

      assert Enum.sort(opts_m1.legal_modes) == [1, 2]

      {:awaiting_input, :alice, %Prompt{kind: :choose_modes, options: opts_m2}, _s_m2, _} =
        Engine.handle_action(s_m1, :alice, {:respond, 1})

      assert opts_m2.legal_modes == [2]
    end
  end

  describe "D19 part 2: :battle included in permanent types (CR 110.4)" do
    test "Predicate :permanent_card matches :battle and VM keep_per_type includes :battle", %{
      store: store
    } do
      battle_chars = %Characteristics{
        name: "Test Battle",
        types: [:battle],
        supertypes: [],
        subtypes: [],
        colors: [],
        keywords: MapSet.new(),
        controller_id: :alice
      }

      assert Predicate.matches_object?(battle_chars, :permanent_card, %{zone: :hand, kind: :card})

      battle_def = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d19-battle",
        name: "Test Battle",
        types: [:battle],
        subtypes: ["Siege"],
        defense: 3,
        supported?: true
      }

      custom_store = put_custom_card(store, "Test Battle", battle_def)

      {state, _labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"b1" => "Test Battle"}, %{"b2" => "Test Battle"}]},
            "bob" => %{}
          },
          custom_store
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_keep_per_type, options: opts}, _s1, _} =
        VM.run(state, {:choose_keep_per_type_and_sacrifice, :controller}, %{
          controller_id: :alice,
          source_object_id: 1
        })

      assert Map.has_key?(opts.candidates_by_type, :battle)
      assert length(opts.candidates_by_type[:battle]) == 2
    end
  end

  describe "D19 part 3: EventPipeline.extract_exile_link_returns ignores bf->bf MoveZone" do
    test "MoveZone with from: :battlefield, to: :battlefield does not trigger exile-link return",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"light" => "Banishing Light"}],
              "exile" => [%{"exiled" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      light_oid = obj_id_for(state, labels, "light")
      exiled_oid = obj_id_for(state, labels, "exiled")

      linked_state = %{
        state
        | exile_links: [%{source_object_id: light_oid, exiled_object_id: exiled_oid}]
      }

      # Simulate a battlefield -> battlefield MoveZone event on the source.
      noop_bf_move = %Events.MoveZone{
        object_id: light_oid,
        from: :battlefield,
        to: :battlefield,
        controller_id: :alice
      }

      {after_state, emitted} = EventPipeline.apply_all(linked_state, [noop_bf_move])
      # Exiled Bear Cub must NOT return to battlefield!
      refute Enum.any?(
               emitted,
               &match?(%Events.MoveZone{object_id: ^exiled_oid, to: :battlefield}, &1)
             )

      assert length(after_state.exile_links) == 1
    end
  end

  describe "D19 part 4: Projection prompt options, LibraryActions reveal? default, illegal shown_to" do
    test "Projection.for_player projects :cleanup_discard hand and :choose_objects candidates alongside cards",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"hand" => [%{"c1" => "Bear Cub"}, %{"c2" => "Savannah Lions"}]},
            "bob" => %{}
          },
          store
        )

      c1_oid = obj_id_for(state, labels, "c1")
      c2_oid = obj_id_for(state, labels, "c2")

      cleanup_prompt = %Prompt{
        id: 1,
        player_id: :alice,
        kind: :cleanup_discard,
        message: "Discard",
        options: %{count: 1, hand: [c1_oid, c2_oid]},
        continuation: {__MODULE__, :noop, %{}}
      }

      proj_cleanup = Projection.for_player(%{state | pending_prompt: cleanup_prompt}, :alice)
      assert Enum.all?(proj_cleanup.pending_prompt.options.hand, &is_map/1)
      refute Enum.any?(proj_cleanup.pending_prompt.options.hand, &Map.has_key?(&1, :entity_id))

      choose_prompt = %Prompt{
        id: 2,
        player_id: :alice,
        kind: :choose_objects,
        message: "Choose",
        options: %{cards: [c1_oid, c2_oid], candidates: [c1_oid]},
        continuation: {__MODULE__, :noop, %{}}
      }

      proj_choose = Projection.for_player(%{state | pending_prompt: choose_prompt}, :alice)
      assert Enum.all?(proj_choose.pending_prompt.options.cards, &is_map/1)
      assert Enum.all?(proj_choose.pending_prompt.options.candidates, &is_map/1)

      refute Enum.any?(
               proj_choose.pending_prompt.options.candidates,
               &Map.has_key?(&1, :entity_id)
             )
    end

    test "LibraryActions :look_top_and_pick with omitted :reveal? defaults to false (no reveal event)",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"library" => [%{"cub" => "Bear Cub"}, "Plains"]},
            "bob" => %{}
          },
          store
        )

      cub_oid = obj_id_for(state, labels, "cub")

      {:awaiting_input, :alice, %Prompt{kind: :choose_objects}, s1, _evs1} =
        VM.run(
          state,
          {:look_top_and_pick, :controller, 2, {:and, [:card, {:type, :creature}]},
           %{max: 1, destination: :hand, rest_destination: :bottom_random}},
          %{controller_id: :alice, source_object_id: 1}
        )

      {:ok, _s2, evs2} = Engine.handle_action(s1, :alice, {:respond, [cub_oid]})
      refute Enum.any?(evs2, &match?(%Events.CardsShown{reason: :reveal}, &1))
    end

    test "StepExecutor.run_illegal_step does not leak CardsShown from a cancelled illegal step",
         %{
           store: store
         } do
      # A true CR 605.1a mana ability that reveals the opponent's hand (no library move,
      # reversible CardsShown) then adds {W}: when activated while attempting an unaffordable
      # illegal cast, cancelling the cast rolls back both state and shown_to.
      peek_mana = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d19-peek-mana",
        name: "Test Peek Mana",
        types: [:land],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [:tap],
            effect:
              {:seq,
               [
                 {:reveal_hand_and_choose_discard, :controller, :each_opponent,
                  {:and, [:card, {:type, :planeswalker}]}},
                 {:add_mana, :W, 1}
               ]}
          }
        ],
        supported?: true
      }

      assert Characteristics.mana_ability?(hd(peek_mana.abilities))
      custom_store = put_custom_card(store, "Test Peek Mana", peek_mana)

      # Verify the mana ability genuinely emits a reversible CardsShown event before rollback.
      {:ok, probe_state, probe_labels} =
        Setup.build(
          %{
            "setup" => %{
              "alice" => %{
                "battlefield" => [%{"land" => "Test Peek Mana"}],
                "hand" => [%{"cub" => "Bear Cub"}],
                "filler" => 0
              },
              "bob" => %{"hand" => [%{"bob_plains" => "Plains"}], "filler" => 0}
            }
          },
          custom_store
        )

      land_oid = Projection.omniscient(probe_state).entity_to_object[probe_labels["land"]]

      {:ok, _after_mana, mana_evs} =
        Engine.handle_action(probe_state, :alice, {:activate_ability, land_oid, {:line, 1}})

      assert Enum.any?(mana_evs, &match?(%Events.CardsShown{reason: :reveal}, &1))
      refute Enum.any?(mana_evs, &Events.non_reversible?/1)

      res =
        run(custom_store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"land" => "Test Peek Mana"}],
              "hand" => [%{"cub" => "Bear Cub"}],
              "filler" => 0
            },
            "bob" => %{"hand" => [%{"bob_plains" => "Plains"}], "filler" => 0}
          },
          "steps" => [
            %{"illegal" => %{"cast" => %{"card" => "cub", "pay" => ["land"]}}},
            %{"expect" => %{"bob_plains" => %{"shown_to" => []}}}
          ]
        })

      assert res.status == :pass, "got: #{inspect(res)}"
    end
  end

  # ============================================================================
  # Code review follow-up fixes (Findings 3–6)
  # ============================================================================

  describe "Review Finding 3: CR 734.1 library-reveal prong in Events.non_reversible?/1" do
    test "Events.non_reversible?/1 flags library reveals and ignores non-library reveals/looks" do
      lib_reveal = %Events.CardsShown{
        entity_ids: [10],
        viewers: [:alice, :bob],
        reason: :reveal,
        from_library?: true
      }

      hand_reveal = %Events.CardsShown{
        entity_ids: [10],
        viewers: [:alice, :bob],
        reason: :reveal,
        from_library?: false
      }

      lib_look = %Events.CardsShown{
        entity_ids: [10],
        viewers: [:alice],
        reason: :look,
        from_library?: true
      }

      assert Events.non_reversible?([lib_reveal])
      refute Events.non_reversible?([hand_reveal])
      refute Events.non_reversible?([lib_look])
    end

    test "LibraryActions marks library reveal events with from_library?: true", %{store: store} do
      {state, _labels} =
        build_state(
          %{
            "alice" => %{"library" => [%{"cub" => "Bear Cub"}, "Plains"]},
            "bob" => %{}
          },
          store
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_objects}, _s1, evs} =
        VM.run(
          state,
          {:look_top_and_pick, :controller, 2, {:and, [:card, {:type, :creature}]},
           %{
             max: 1,
             destination: :hand,
             reveal?: true,
             reveal_all?: true,
             rest_destination: :graveyard
           }},
          %{controller_id: :alice, source_object_id: 1}
        )

      assert Enum.any?(
               evs,
               &match?(
                 %Events.CardsShown{reason: :reveal, from_library?: true, entity_ids: [_ | _]},
                 &1
               )
             )

      assert Events.non_reversible?(evs)
    end
  end

  describe "Review Finding 4: :battle permanent-type support in Stack, StepExecutor, and Preflight" do
    test "casting a :battle spell resolves onto the battlefield and keep/cast_as accept battle",
         %{
           store: store
         } do
      battle_def = %CardDefinition{
        layout: :normal,
        oracle_id: "test-rf4-battle",
        name: "Test Siege Battle",
        types: [:battle],
        subtypes: ["Siege"],
        defense: 4,
        mana_cost: %{},
        abilities: [],
        supported?: true
      }

      keep_spell = %CardDefinition{
        layout: :normal,
        oracle_id: "test-rf4-keep-spell",
        name: "Test Keep Spell",
        types: [:sorcery],
        mana_cost: %{},
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            effect: {:choose_keep_per_type_and_sacrifice, :controller}
          }
        ],
        supported?: true
      }

      custom_store =
        store
        |> put_custom_card("Test Siege Battle", battle_def)
        |> put_custom_card("Test Keep Spell", keep_spell)

      # Preflight accepts `as: battle` on cast.
      assert :ok ==
               Preflight.check(
                 %{
                   "setup" => %{"alice" => %{}, "bob" => %{}},
                   "steps" => [%{"cast" => %{"card" => "b1", "as" => "battle"}}]
                 },
                 custom_store
               )

      # Cast a Battle -> resolves to battlefield; then keep_per_type with `keep: { battle: b1 }`
      # keeps b1 and sacrifices b2!
      res =
        run(custom_store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"b2" => "Test Siege Battle"}],
              "hand" => [%{"b1" => "Test Siege Battle"}, %{"ks" => "Test Keep Spell"}]
            },
            "bob" => %{}
          },
          "steps" => [
            %{"cast" => %{"card" => "b1", "pay" => []}},
            %{"pass_until" => "stack_empty"},
            %{"expect" => %{"b1" => %{"zone" => "battlefield"}}},
            %{"cast" => %{"card" => "ks", "pay" => []}},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{"alice" => %{"keep" => %{"battle" => "b1"}}}
            },
            %{
              "expect" => %{
                "b1" => %{"zone" => "battlefield"},
                "b2" => %{"zone" => "graveyard"}
              }
            }
          ]
        })

      assert res.status == :pass, "got: #{inspect(res)}"
    end
  end

  describe "D70: Battle defense and attachment SBAs (CR 310.4b–c, 310.6–8, 310.10, 704.5p, 704.5v–w)" do
    test "zero-defense non-Siege battles leave the battlefield on SBA even with indestructible or a triggered ability on the stack",
         %{store: store} do
      non_siege_battle = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d70-non-siege-battle",
        name: "Test Non-Siege Battle",
        types: [:battle],
        subtypes: [],
        defense: nil,
        mana_cost: %{},
        abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:indestructible]}],
        supported?: true
      }

      custom_store = put_custom_card(store, "Test Non-Siege Battle", non_siege_battle)

      # Cast and resolve a zero-defense non-Siege battle while another sits on the battlefield:
      # both go to their owner's graveyard on SBA (CR 310.4c, 704.5w), ignoring indestructible.
      res =
        run(custom_store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"b2" => "Test Non-Siege Battle"}],
              "hand" => [%{"b1" => "Test Non-Siege Battle"}]
            },
            "bob" => %{}
          },
          "steps" => [
            %{"cast" => %{"card" => "b1", "pay" => []}},
            %{"pass_until" => "stack_empty"},
            %{
              "expect" => %{
                "b1" => %{"zone" => "graveyard"},
                "b2" => %{"zone" => "graveyard"}
              }
            }
          ]
        })

      assert res.status == :pass, "got: #{inspect(res)}"

      # Even when a non-Siege battle is the source of a triggered ability on the stack,
      # CR 704.5w still puts it into its owner's graveyard (only Sieges get the CR 704.5v exception).
      {state0, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"b" => "Test Non-Siege Battle"}]},
            "bob" => %{}
          },
          custom_store
        )

      b_oid = obj_id_for(state0, labels, "b")

      pending = %PendingTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: b_oid,
        source_entity_id: Map.fetch!(labels, "b"),
        source_zone: :battlefield,
        source_name: "Test Non-Siege Battle",
        ability_id: {:line, 2},
        line: 2,
        event: :enters_battlefield,
        effect: {:change_life, :gain, :controller, 1}
      }

      st_with_pending = %{state0 | pending_triggers: [pending]}

      {:ok, after_sba, _evs} =
        Preme.SBA.check_and_continue(
          st_with_pending,
          [],
          {__MODULE__, :on_sba_done, %{}},
          flush_triggers?: false
        )

      assert {:graveyard, :alice} ==
               Map.fetch!(after_sba.objects, obj_id_for(after_sba, labels, "b")).zone
    end

    test "zero-defense Siege survives SBA only while its triggered ability is pending or on the stack (CR 704.5v)",
         %{store: store} do
      zero_siege = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d70-zero-siege",
        name: "Test Zero Siege",
        types: [:battle],
        subtypes: ["Siege"],
        defense: nil,
        mana_cost: %{},
        abilities: [],
        supported?: true
      }

      custom_store = put_custom_card(store, "Test Zero Siege", zero_siege)

      {state0, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"s" => "Test Zero Siege"}]},
            "bob" => %{}
          },
          custom_store
        )

      s_oid = obj_id_for(state0, labels, "s")
      s_eid = Map.fetch!(labels, "s")

      # 1. With no pending/stacked triggered ability, CR 704.5v puts the zero-defense Siege in graveyard.
      {:ok, after_no_trig, _} =
        Preme.SBA.check_and_continue(state0, [], {__MODULE__, :on_sba_done, %{}},
          flush_triggers?: false
        )

      assert {:graveyard, :alice} ==
               Map.fetch!(after_no_trig.objects, obj_id_for(after_no_trig, labels, "s")).zone

      # 2. With a pending triggered ability from this Siege, CR 704.5v keeps it on the battlefield.
      pending = %PendingTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: s_oid,
        source_entity_id: s_eid,
        source_zone: :battlefield,
        source_name: "Test Zero Siege",
        ability_id: {:line, 1},
        line: 1,
        event: :enters_battlefield,
        effect: {:change_life, :gain, :controller, 1}
      }

      {:ok, after_pending, _} =
        Preme.SBA.check_and_continue(
          %{state0 | pending_triggers: [pending]},
          [],
          {__MODULE__, :on_sba_done, %{}},
          flush_triggers?: false
        )

      assert :battlefield == Map.fetch!(after_pending.objects, s_oid).zone

      # 3. With a triggered ability from this Siege on :stack, CR 704.5v keeps it on the battlefield;
      #    with an ACTIVATED ability from this Siege on :stack, CR 704.5v still removes it.
      trig_stack_obj = %GameObject{
        object_id: 99_001,
        kind: :ability,
        owner_id: :alice,
        controller_id: :alice,
        zone: :stack,
        timestamp: 99_001,
        stack_data: %{kind: :triggered_ability, source_object_id: s_oid}
      }

      st_trig_stack = %{
        state0
        | objects: Map.put(state0.objects, 99_001, trig_stack_obj),
          zones: Map.update!(state0.zones, :stack, &[99_001 | &1])
      }

      {:ok, after_trig_stack, _} =
        Preme.SBA.check_and_continue(st_trig_stack, [], {__MODULE__, :on_sba_done, %{}},
          flush_triggers?: false
        )

      assert :battlefield == Map.fetch!(after_trig_stack.objects, s_oid).zone

      act_stack_obj = %{
        trig_stack_obj
        | stack_data: %{kind: :activated_ability, source_object_id: s_oid}
      }

      st_act_stack = %{
        state0
        | objects: Map.put(state0.objects, 99_001, act_stack_obj),
          zones: Map.update!(state0.zones, :stack, &[99_001 | &1])
      }

      {:ok, after_act_stack, _} =
        Preme.SBA.check_and_continue(st_act_stack, [], {__MODULE__, :on_sba_done, %{}},
          flush_triggers?: false
        )

      assert {:graveyard, :alice} ==
               Map.fetch!(after_act_stack.objects, obj_id_for(after_act_stack, labels, "s")).zone
    end

    test "battle enters with printed defense counters (CR 310.4b), damage removes them (CR 310.6), and attached battles unattach (CR 310.10 / 704.5p)",
         %{store: store} do
      battle_3 = %CardDefinition{
        layout: :normal,
        oracle_id: "test-d70-battle-3",
        name: "Test Defense Three Battle",
        types: [:battle],
        subtypes: ["Siege"],
        defense: 3,
        mana_cost: %{},
        abilities: [],
        supported?: true
      }

      custom_store = put_custom_card(store, "Test Defense Three Battle", battle_3)

      # Cast battle -> enters with 3 defense counters (CR 310.4b).
      {s0, labels} =
        build_state(
          %{
            "alice" => %{
              "hand" => [%{"b" => "Test Defense Three Battle"}],
              "battlefield" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          custom_store
        )

      b_hand_oid = obj_id_for(s0, labels, "b")

      {:ok, s1, _} =
        Engine.handle_action(s0, :alice, {:cast_spell, b_hand_oid, %{using: :normal}})

      {:ok, s2, _} = Engine.handle_action(s1, :alice, :pass_priority)
      {:ok, s3, _} = Engine.handle_action(s2, :bob, :pass_priority)

      b_bf_oid = obj_id_for(s3, labels, "b")
      b_obj = Map.fetch!(s3.objects, b_bf_oid)
      assert b_obj.zone == :battlefield
      assert b_obj.counters == %{"defense" => 3}

      # CR 310.10 / 704.5p: If a battle is attached to a permanent, SBA unattaches it.
      cub_oid = obj_id_for(s3, labels, "cub")
      st_attached = put_in(s3.objects[b_bf_oid].attached_to, cub_oid)

      {:ok, st_unattached, _} =
        Preme.SBA.check_and_continue(st_attached, [], {__MODULE__, :on_sba_done, %{}},
          flush_triggers?: false
        )

      assert Map.fetch!(st_unattached.objects, b_bf_oid).attached_to == nil
      assert Map.fetch!(st_unattached.objects, b_bf_oid).zone == :battlefield

      # CR 120.3h / CR 310.6: Dealing 2 damage removes 2 defense counters (1 left -> survives);
      # dealing 2 more damage removes the last defense counter (excess 1) -> SBA sends to graveyard.
      dmg2 = %Events.DealDamage{
        source_id: cub_oid,
        target: {:object, b_bf_oid},
        amount: 2,
        combat?: false
      }

      {st_dmg1, dmg1_evs} = EventPipeline.apply_event(st_unattached, dmg2)
      assert Enum.any?(dmg1_evs, &match?(%Events.DealDamage{excess: 0}, &1))
      assert Map.fetch!(st_dmg1.objects, b_bf_oid).counters == %{"defense" => 1}

      {:ok, st_dmg1_sba, _} =
        Preme.SBA.check_and_continue(st_dmg1, [], {__MODULE__, :on_sba_done, %{}},
          flush_triggers?: false
        )

      assert Map.fetch!(st_dmg1_sba.objects, b_bf_oid).zone == :battlefield

      {st_dmg2, dmg2_evs} = EventPipeline.apply_event(st_dmg1_sba, dmg2)
      assert Enum.any?(dmg2_evs, &match?(%Events.DealDamage{excess: 1}, &1))
      assert Map.fetch!(st_dmg2.objects, b_bf_oid).counters == %{}

      {:ok, st_dmg2_sba, _} =
        Preme.SBA.check_and_continue(st_dmg2, [], {__MODULE__, :on_sba_done, %{}},
          flush_triggers?: false
        )

      assert {:graveyard, :alice} ==
               Map.fetch!(st_dmg2_sba.objects, obj_id_for(st_dmg2_sba, labels, "b")).zone
    end
  end

  describe "Review Finding 5: Delayed :end_step triggers populate :triggering_player" do
    test "delayed end_step trigger resolves :triggering_player to active player", %{store: store} do
      {state, _labels} = build_state(%{"alice" => %{}, "bob" => %{}}, store)

      dt = %DelayedTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: 1,
        source_entity_id: 1,
        source_name: "Test Delayed",
        line: 1,
        event: {:step_begins, :end_step},
        once?: true,
        expires: :never,
        targets: [],
        effect: {:change_life, :lose, :triggering_player, 2}
      }

      st = %{state | delayed_triggers: [dt]}

      step_ev = %Events.StepChanged{phase: :ending, step: :end_step}
      {after_collect, _evs} = Triggers.collect(st, [step_ev], st)

      assert [%PendingTrigger{triggering_subject: {:player, :alice}} = pt] =
               after_collect.pending_triggers

      {:ok, after_resolve, _} =
        VM.run(after_collect, pt.effect, %{
          controller_id: pt.controller_id,
          source_object_id: pt.source_object_id,
          triggering_event: pt.triggering_event,
          triggering_subject: pt.triggering_subject
        })

      assert after_resolve.players[:alice].life == 18
      assert after_resolve.players[:bob].life == 20
    end
  end

  describe "Review Finding 6: Validator silent-no-op guards and Loader :reveal? default" do
    test "Validator rejects :affected play_permission in :static scope and non-positive counter literals" do
      bad_static_perm = %{
        kind: :static,
        filter: {:player, :you},
        modifications: [{:rule, {:play_permission, %{from: :exile, filter: :affected}}}]
      }

      assert {:error, {:affected_outside_floating_effect, _}} =
               Validator.validate_ability(bad_static_perm)

      bad_choose_etb = %{
        kind: :replacement,
        event: :enters_battlefield,
        applies_to: :self,
        replace_with: {:choose_and_enters_with_counters, :creature_type, "+1/+1", 0}
      }

      assert {:error, {:non_positive_literal, 0, _}} = Validator.validate_ability(bad_choose_etb)

      bad_static_rep = %{
        kind: :replacement,
        pattern: {:enters, {:and, [:permanent, {:type, :creature}]}},
        modification: {:enters_with_counters, "+1/+1", -1}
      }

      assert {:error, {:non_positive_literal, -1, _}} = Validator.validate_ability(bad_static_rep)
    end

    test "Loader.load defaults omitted look_top_and_pick reveal option to false" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "preme_rf6_loader_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)

      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      File.write!(Path.join(tmp_dir, "manifest.yaml"), """
      schema_version: 1
      library_version: "0.0.1"
      """)

      File.write!(Path.join(tmp_dir, "keywords.yaml"), "keywords: []\n")
      File.write!(Path.join(tmp_dir, "subjects.yaml"), "subjects: []\n")
      File.write!(Path.join(tmp_dir, "prefixes.yaml"), "prefixes: []\n")
      File.write!(Path.join(tmp_dir, "abilities.yaml"), "abilities: []\n")

      File.write!(Path.join(tmp_dir, "clauses.yaml"), """
      clauses:
        - id: "test_look_no_reveal"
          pattern: "Look at the top 3 cards of your library."
          ir:
            - "look_top_and_pick"
            - "controller"
            - 3
            - ["and", ["card", ["type", "creature"]]]
            - max: 1
              destination: "hand"
              rest_destination: "bottom_random"
      """)

      assert {:ok, loaded} = Loader.load(tmp_dir)
      assert [%{ir: {:look_top_and_pick, :controller, 3, _, %{reveal?: false}}}] = loaded.clauses
    end
  end
end
