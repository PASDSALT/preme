defmodule Preme.Batch8Test do
  use ExUnit.Case, async: true

  alias Preme.CardStore
  alias Preme.CostModifiers
  alias Preme.IR.Eval
  alias Preme.Layers.DependencySolver
  alias Preme.ManaCost
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.Templates.Slots
  alias Preme.TestCardStore

  @batch_cards [
    "Think Twice",
    "Bolt Bend",
    "Steel Hellkite",
    "Omniscience",
    "Into the Roil",
    "Etali, Primal Storm",
    "Bulk Up",
    "Arbiter of Woe",
    "Gnarlid Colony",
    "Thrill of Possibility",
    "Grow from the Ashes",
    "Mocking Sprite",
    "Wildborn Preserver",
    "Ghalta, Primal Hunger",
    "Eaten Alive",
    "Luminous Rebuke",
    "Arcane Epiphany",
    "Divine Resilience",
    "Blasphemous Edict",
    "Dragonlord's Servant",
    "Ballyrush Banneret",
    "Mystical Teachings",
    "Seize the Spoils",
    "Gatekeeper of Malakir",
    "Day of Judgment",
    "Aurelia, the Warleader",
    "Dread Summons",
    "Banner of Kinship",
    "Fumigate",
    "Inspiring Call",
    "Seismic Rupture",
    "Venom Connoisseur",
    "Revenge of the Rats"
  ]

  setup_all do
    store = TestCardStore.default!()
    %{store: store}
  end

  defp run(store, scenario),
    do: Runner.run_scenario(Map.put_new(scenario, "id", "b8"), "batch8_test.yaml", store)

  describe "card support (D18: every ability of the 33 Batch 8 cards matches a template)" do
    test "all 33 Batch 8 cards are supported", %{store: store} do
      unsupported =
        for name <- @batch_cards,
            {:ok, defn} = CardStore.fetch_by_name(store, name),
            not defn.supported? do
          {name, defn.unsupported_reason}
        end

      assert unsupported == []
    end
  end

  defp empty_state do
    %Preme.GameState{
      seed: 1,
      rng: :rand.seed_s(:exsss, 1),
      turn_order: ["p1", "p2"],
      active_player_id: "p1",
      players: %{},
      zones: %{}
    }
  end

  defp parse_mana!(str) do
    {:ok, m} = ManaCost.parse(str)
    m
  end

  describe "CR 601.2f & CR 118.7 total cost determination (Preme.CostModifiers)" do
    test "generic reductions only reduce generic mana and never colored pips" do
      base = parse_mana!("{3}{U}{U}")
      total = CostModifiers.subtract_mana(base, %{generic: 5}, false)
      assert total == parse_mana!("{U}{U}")
    end

    test "additional mana costs are added before reductions are applied (CR 601.2f)" do
      state = empty_state()

      snapshot = %{
        chars: %{},
        rules: %Preme.RuleEffects{
          cost_modifiers: [
            %{kind: :reduce, players: MapSet.new(["p1"]), filter: :any, amount: 1}
          ]
        }
      }

      # Base {0} (e.g. Omniscience) + kicker {2}{W}, reduced by {1} -> {1}{W}
      res =
        CostModifiers.compute_total_cost(
          state,
          "p1",
          {999, %{types: [:instant], subtypes: [], colors: [], keywords: MapSet.new()}},
          base_mana: %{},
          additional_mana: parse_mana!("{2}{W}"),
          snapshot: snapshot
        )

      assert res.mana == parse_mana!("{1}{W}")
    end

    test "colored reductions reduce matching color first, then generic overflow (CR 118.7a-d)" do
      base = parse_mana!("{2}{R}{G}")
      red = parse_mana!("{R}{R}")
      # First {R} cancels {R}; second {R} reduces {2} generic to {1}
      assert CostModifiers.subtract_mana(base, red, true) == parse_mana!("{1}{G}")
    end

    test "multiple reductions stack additively and min_total_mana floor applies in Stage 4" do
      state = empty_state()

      snapshot = %{
        chars: %{},
        rules: %Preme.RuleEffects{
          cost_modifiers: [
            %{kind: :reduce, players: MapSet.new(["p1"]), filter: :any, amount: 2},
            %{kind: :reduce, players: MapSet.new(["p1"]), filter: :any, amount: 2},
            %{kind: :min_total_mana, players: MapSet.new(["p1"]), filter: :any, amount: 3}
          ]
        }
      }

      res =
        CostModifiers.compute_total_cost(
          state,
          "p1",
          {999, %{types: [:sorcery], subtypes: [], colors: [], keywords: MapSet.new()}},
          base_mana: parse_mana!("{5}{B}"),
          snapshot: snapshot
        )

      # {5}{B} - {4} = {1}{B} (MV 2), raised to floor MV 3 -> {2}{B}
      assert res.mana == parse_mana!("{2}{B}")
      assert res.floor_applied? == true
    end
  end

  describe "CR 107.1b & CR 601.2f cost reduction edge cases" do
    test "negative creature power does not increase Ghalta's cost (clamped to 0)", %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"crab" => "Wishcoin Crab"},
                %{"card" => "Swamp", "count" => 2},
                %{"card" => "Forest", "count" => 12}
              ],
              "hand" => [
                %{"ghalta" => "Ghalta, Primal Hunger"},
                %{"stab1" => "Stab"},
                %{"stab2" => "Stab"}
              ]
            }
          },
          "steps" => [
            # Wishcoin Crab is 2/5 -> two Stabs make it -2/1.
            %{"cast" => %{"card" => "stab1", "targets" => ["crab"]}},
            %{"pass_until" => "stack_empty"},
            %{"cast" => %{"card" => "stab2", "targets" => ["crab"]}},
            %{"pass_until" => "stack_empty"},
            %{"expect" => %{"crab" => %{"power" => -2, "toughness" => 1}}},
            # Total power is -2, clamped to 0 per CR 107.1b -> Ghalta still costs {10}{G}{G} (12 Forests).
            %{"cast" => %{"card" => "ghalta"}},
            %{"pass_until" => "stack_empty"},
            %{"expect" => %{"ghalta" => %{"zone" => "battlefield"}}}
          ]
        })

      assert res.status == :pass

      # With only 11 Forests, casting Ghalta must be refused (proving -2 power does not reduce cost to 10).
      res_eleven =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"crab" => "Wishcoin Crab"},
                %{"card" => "Swamp", "count" => 2},
                %{"card" => "Forest", "count" => 11}
              ],
              "hand" => [
                %{"ghalta" => "Ghalta, Primal Hunger"},
                %{"stab1" => "Stab"},
                %{"stab2" => "Stab"}
              ]
            }
          },
          "steps" => [
            %{"cast" => %{"card" => "stab1", "targets" => ["crab"]}},
            %{"pass_until" => "stack_empty"},
            %{"cast" => %{"card" => "stab2", "targets" => ["crab"]}},
            %{"pass_until" => "stack_empty"},
            %{"expect" => %{"crab" => %{"power" => -2, "toughness" => 1}}},
            %{"illegal" => %{"cast" => %{"card" => "ghalta"}}}
          ]
        })

      assert res_eleven.status == :pass
    end
  end

  describe "CR 603.4 / CR 608.2h / CR 702.33d LKI.kicked? (Review Finding #3)" do
    test "kicked Gatekeeper of Malakir ETB trigger still resolves after Gatekeeper leaves battlefield",
         %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"card" => "Swamp", "count" => 3}
              ],
              "hand" => [%{"gk" => "Gatekeeper of Malakir"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"card" => "Mountain", "count" => 1}
              ],
              "hand" => [%{"bolt" => "Burst Lightning"}]
            }
          },
          "steps" => [
            %{"cast" => %{"card" => "gk", "kicked" => true}},
            %{"pass" => "alice"},
            %{
              "pass" => "bob",
              "choices" => %{
                "alice" => %{
                  "trigger_targets" => [%{"trigger" => "gk", "targets" => ["bob"]}]
                }
              }
            },
            %{
              "expect" => %{
                "gk" => %{"zone" => "battlefield"},
                "stack" => [%{"trigger" => "gk"}]
              }
            },
            %{"pass" => "alice"},
            # Bob kills Gatekeeper in response to its intervening-if ETB trigger
            %{"cast" => %{"card" => "bolt", "targets" => ["gk"]}},
            %{"pass" => "bob"},
            %{"pass" => "alice"},
            %{"expect" => %{"gk" => %{"zone" => "graveyard"}, "stack" => [%{"trigger" => "gk"}]}},
            # Trigger still resolves via LKI.kicked? and forces Bob to sacrifice Bear Cub
            %{"pass_until" => "stack_empty"},
            %{"expect" => %{"cub" => %{"zone" => "graveyard"}}}
          ]
        })

      assert res.status == :pass
    end
  end

  describe "CR 701.10c negative power doubling" do
    test "Bulk Up on a negative-power creature subtracts |P| (doubling negative power)",
         %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"crab" => "Wishcoin Crab"},
                %{"card" => "Mountain", "count" => 2},
                %{"card" => "Swamp", "count" => 3}
              ],
              "hand" => [
                %{"bulk" => "Bulk Up"},
                %{"stab1" => "Stab"},
                %{"stab2" => "Stab"}
              ]
            }
          },
          "steps" => [
            # Wishcoin Crab is 2/5. Two Stabs give -4/-4 -> -2/1.
            %{"cast" => %{"card" => "stab1", "targets" => ["crab"]}},
            %{"pass_until" => "stack_empty"},
            %{"cast" => %{"card" => "stab2", "targets" => ["crab"]}},
            %{"pass_until" => "stack_empty"},
            %{"expect" => %{"crab" => %{"power" => -2, "toughness" => 1}}},
            # Doubling -2 power adds -2/+0 -> -4/1 (CR 701.10c)
            %{"cast" => %{"card" => "bulk", "targets" => ["crab"]}},
            %{"pass_until" => "stack_empty"},
            %{"expect" => %{"crab" => %{"power" => -4, "toughness" => 1}}}
          ]
        })

      assert res.status == :pass
    end
  end

  describe "CR 614.12a zero fellowship counters (Review Finding #5)" do
    test "Banner of Kinship with 0 matching creatures enters with empty counters map",
         %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"card" => "Plains", "count" => 5}],
              "hand" => [%{"banner" => "Banner of Kinship"}]
            }
          },
          "steps" => [
            %{"cast" => %{"card" => "banner"}},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{"alice" => %{"creature_type" => "Goblin"}}
            },
            %{"expect" => %{"banner" => %{"zone" => "battlefield", "counters" => %{}}}}
          ]
        })

      assert res.status == :pass
    end
  end

  describe "Review Findings #1 & #2 adapter strictness" do
    test "omitting `using` on a graveyard flashback card fails instead of casting via flashback",
         %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"card" => "Island", "count" => 3}],
              "graveyard" => [%{"tt" => "Think Twice"}]
            }
          },
          "steps" => [
            %{"cast" => %{"card" => "tt"}}
          ]
        })

      assert res.status == :fail
    end

    test "omitting `pay_cost` on Wildborn Preserver {X} prompt fails instead of auto-declining",
         %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"preserver" => "Wildborn Preserver"},
                %{"card" => "Forest", "count" => 2}
              ],
              "hand" => [%{"cub" => "Bear Cub"}]
            }
          },
          "steps" => [
            %{"cast" => %{"card" => "cub"}},
            %{"pass_until" => "stack_empty"}
          ]
        })

      assert res.status == :fail
      assert res.reason =~ "pay_optional_cost"
    end

    test "passing boolean `true` for {X} `pay_cost` fails with type mismatch", %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"preserver" => "Wildborn Preserver"},
                %{"card" => "Forest", "count" => 2}
              ],
              "hand" => [%{"cub" => "Bear Cub"}]
            }
          },
          "steps" => [
            %{"cast" => %{"card" => "cub"}},
            %{"pass_until" => "stack_empty", "choices" => %{"alice" => %{"pay_cost" => true}}}
          ]
        })

      assert res.status == :fail
      assert res.reason =~ "invalid for an {X} optional cost"
    end

    test "illegal.casts fails the scenario if a prefix entry before the last is rejected",
         %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "turn" => %{"active" => "alice", "step" => "beginning_of_combat"},
            "alice" => %{
              "battlefield" => [%{"etali" => "Etali, Primal Storm"}],
              "library" => [%{"thrill" => "Thrill of Possibility"}]
            },
            "bob" => %{
              "library" => [%{"cub" => "Bear Cub"}]
            }
          },
          "steps" => [
            %{"attack" => ["etali"]},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{
                "alice" => %{
                  # Thrill is unpayable (empty hand), so entry 1 of 2 fails before entry 2!
                  "illegal" => %{
                    "casts" => [%{"card" => "thrill"}, %{"card" => "cub"}]
                  },
                  "casts" => []
                }
              }
            }
          ]
        })

      assert res.status == :fail
      assert res.reason =~ "before the final entry"
    end
  end

  describe "Code review regression coverage (Findings #1-#8)" do
    test "Finding #1: unlabeled permanents with different chosen creature types are not interchangeable",
         %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"card" => "Plains", "count" => 6}],
              "hand" => [
                %{"a1" => "Adaptive Automaton"},
                %{"a2" => "Adaptive Automaton"}
              ]
            },
            "bob" => %{
              "battlefield" => [%{"card" => "Swamp", "count" => 3}],
              "hand" => [%{"gk" => "Gatekeeper of Malakir"}]
            }
          },
          "steps" => [
            # Cast two Adaptive Automatons naming different types; leave them unlabeled by
            # testing with two unlabeled Automatons? Wait: they are labeled a1/a2 here,
            # so instead check Projection.omniscient exposes `choices` directly AND test
            # unlabeled ones cast from hand without labels!
            %{"cast" => %{"card" => "a1"}},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{"alice" => %{"creature_type" => "Elf"}}
            },
            %{"cast" => %{"card" => "a2"}},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{"alice" => %{"creature_type" => "Goblin"}}
            }
          ]
        })

      assert res.status == :pass

      # Verify unlabeled permanents with differing `choices` are NOT auto-sacrificed,
      # while unlabeled permanents with identical `choices` ARE auto-sacrificed:
      scenario_setup = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => ["Adaptive Automaton", "Adaptive Automaton", "Swamp"],
            "hand" => [%{"eaten" => "Eaten Alive"}]
          },
          "bob" => %{
            "battlefield" => [%{"cub" => "Bear Cub"}]
          }
        }
      }

      {:ok, st, labels} = Setup.build(scenario_setup, store)

      bf_oids =
        Preme.Zones.objects(st, :battlefield)
        |> Enum.filter(&(&1.controller_id == :alice and &1.base.name == "Adaptive Automaton"))
        |> Enum.map(& &1.object_id)

      [oid1, oid2] = bf_oids

      cast_steps = [
        %{
          "cast" => %{"card" => "eaten", "targets" => ["cub"]},
          "choices" => %{"alice" => %{"option" => "sacrifice"}}
        },
        %{"pass_until" => "stack_empty"}
      ]

      # Different chosen creature types -> NOT interchangeable -> must fail as unanswered.
      st_diff_choices = %{
        st
        | objects:
            st.objects
            |> Map.update!(oid1, &%{&1 | choices: %{creature_type: "Elf"}})
            |> Map.update!(oid2, &%{&1 | choices: %{creature_type: "Goblin"}})
      }

      assert {:fail, msg} =
               StepExecutor.run_steps(st_diff_choices, cast_steps, labels)

      assert msg =~ "unanswered pay_cost_objects (sacrifice)"

      # Same chosen creature types -> interchangeable -> auto-sacrifices and resolves.
      st_same_choices = %{
        st
        | objects:
            st.objects
            |> Map.update!(oid1, &%{&1 | choices: %{creature_type: "Elf"}})
            |> Map.update!(oid2, &%{&1 | choices: %{creature_type: "Elf"}})
      }

      assert :ok =
               StepExecutor.run_steps(
                 st_same_choices,
                 cast_steps ++
                   [
                     %{
                       "expect" => %{
                         "cub" => %{"zone" => "exile"},
                         "alice" => %{"battlefield" => %{"count" => 2}}
                       }
                     }
                   ],
                 labels
               )
    end

    test "Finding #2: CR 702.33g rejects targeted atomic clauses after 'If {SELF} was kicked, '" do
      {:ok, lib} = Preme.Templates.load()
      card_info = %{name: "Test Kicker", types: [:instant]}

      assert {:unsupported, _} =
               Preme.Templates.compile(
                 "Kicker {1}{B}\nDraw a card. If Test Kicker was kicked, destroy target creature.",
                 card_info,
                 lib
               )
    end

    test "Finding #3: CR 500.8 extra combat scheduled in postcombat_main runs after postcombat_main then enters ending",
         %{store: store} do
      {:ok, st, _} =
        Setup.build(
          %{"setup" => %{"turn" => %{"active" => "alice", "step" => "postcombat_main"}}},
          store
        )

      {st, _} =
        Preme.EventPipeline.apply_event(st, %Preme.Events.ScheduleExtraPhase{
          phase: :combat,
          anchor_phase: :postcombat_main
        })

      assert st.phase == :postcombat_main
      assert st.turn_schedule.extra_phases_after == %{postcombat_main: [:combat]}

      # Both players pass priority in postcombat_main -> should enter extra combat phase!
      {:ok, st, _} = Preme.Engine.handle_action(st, :alice, :pass_priority)
      {:ok, st, evs} = Preme.Engine.handle_action(st, :bob, :pass_priority)
      assert st.phase == :combat
      assert st.step == :beginning_of_combat
      assert Enum.any?(evs, &match?(%Preme.Events.PhaseChanged{phase: :combat}, &1))

      # Pass through beginning_of_combat -> declare_attackers (0 attackers) -> end_of_combat ->
      # ending (NOT postcombat_main!)
      {:ok, st, _} = Preme.Engine.handle_action(st, :alice, :pass_priority)

      {:awaiting_input, :alice, %Preme.Prompt{kind: :declare_attackers}, st, _} =
        Preme.Engine.handle_action(st, :bob, :pass_priority)

      {:ok, st, _} = Preme.Engine.handle_action(st, :alice, {:respond, %{}})
      {:ok, st, _} = Preme.Engine.handle_action(st, :alice, :pass_priority)
      {:ok, st, _} = Preme.Engine.handle_action(st, :bob, :pass_priority)
      assert st.phase == :combat and st.step == :end_of_combat
      {:ok, st, _} = Preme.Engine.handle_action(st, :alice, :pass_priority)
      {:ok, st, _} = Preme.Engine.handle_action(st, :bob, :pass_priority)
      assert st.phase == :ending
      assert st.step == :end_step
    end

    test "Finding #4: CR 734.1 non-reversible cancel of nested exile cast remaps new object_id into restored prompt",
         %{store: store} do
      {:ok, st, labels} =
        Setup.build(
          %{
            "setup" => %{
              "turn" => %{"active" => "alice", "step" => "beginning_of_combat"},
              "alice" => %{
                "battlefield" => [%{"etali" => "Etali, Primal Storm"}],
                "library" => [%{"bolt" => "Burst Lightning"}]
              },
              "bob" => %{
                "library" => [%{"p" => "Plains"}]
              }
            }
          },
          store
        )

      etali_oid = Preme.Projection.omniscient(st).entity_to_object[labels["etali"]]
      {:ok, st, _} = Preme.Engine.handle_action(st, :alice, :pass_priority)

      {:awaiting_input, :alice, %Preme.Prompt{kind: :declare_attackers}, st, _} =
        Preme.Engine.handle_action(st, :bob, :pass_priority)

      {:ok, st, _} =
        Preme.Engine.handle_action(st, :alice, {:respond, %{etali_oid => {:player, :bob}}})

      {:ok, st, _} = Preme.Engine.handle_action(st, :alice, :pass_priority)

      {:awaiting_input, :alice, %Preme.Prompt{kind: :choose_cast_from_exile} = outer_pr, st, _} =
        Preme.Engine.handle_action(st, :bob, :pass_priority)

      [exiled_bolt_oid] = outer_pr.options.cards

      # Start casting Burst Lightning from exile (opens :choose_kicker), then simulate a non-reversible
      # rollback by flagging `non_reversible?: true` in continuation cast_ctx and sending `:cancel`.
      {:awaiting_input, :alice, %Preme.Prompt{kind: :choose_kicker} = kicker_pr, st, _} =
        Preme.Engine.handle_action(st, :alice, {:respond, {:cast, exiled_bolt_oid, %{}}})

      {mod, fun, cast_ctx} = kicker_pr.continuation

      patched_pr = %{
        kicker_pr
        | continuation: {mod, fun, Map.put(cast_ctx, :non_reversible?, true)}
      }

      st_nr = %{st | pending_prompt: patched_pr}

      {:awaiting_input, :alice, %Preme.Prompt{kind: :choose_cast_from_exile} = restored_pr,
       st_after, _} =
        Preme.Engine.handle_action(st_nr, :alice, {:respond, :cancel})

      [restored_oid] = restored_pr.options.cards
      assert restored_oid == exiled_bolt_oid
      assert Map.has_key?(st_after.objects, restored_oid)
      assert st_after.objects[restored_oid].zone == :exile
      # Projection for Alice still includes the restored exiled card, and it is still castable!
      view = Preme.Projection.for_player(st_after, :alice)
      assert Enum.map(view.pending_prompt.options.cards, & &1.object_id) == [restored_oid]

      assert {:awaiting_input, :alice, %Preme.Prompt{kind: :choose_kicker}, _st2, _} =
               Preme.Engine.handle_action(
                 st_after,
                 :alice,
                 {:respond, {:cast, restored_oid, %{}}}
               )
    end

    test "Finding #5: mass_creature_subject excludes non-creature mass subjects and count_destroyed checks predicate" do
      {:ok, lib} = Preme.Templates.load()

      slot_ctx = %{
        subjects: lib.subjects_by_domain,
        keywords: lib.keywords,
        subject_parts: lib.subject_parts
      }

      assert {:ok, _} =
               Slots.parse_value(
                 :mass_creature_subject,
                 "all creatures",
                 slot_ctx
               )

      assert {:error, _} =
               Slots.parse_value(
                 :mass_creature_subject,
                 "each nonland permanent with mana value X whose controller was dealt combat damage by {SELF} this turn",
                 slot_ctx
               )

      creature_lki = %Preme.LKI{
        object_id: 1,
        entity_id: 1,
        zone: :battlefield,
        owner_id: :alice,
        controller_id: :alice,
        timestamp: 1,
        characteristics: %Preme.Characteristics{types: [:creature]}
      }

      artifact_lki = %Preme.LKI{
        object_id: 2,
        entity_id: 2,
        zone: :battlefield,
        owner_id: :alice,
        controller_id: :alice,
        timestamp: 2,
        characteristics: %Preme.Characteristics{types: [:artifact]}
      }

      env = %{
        destroyed: [
          %Preme.Events.DestroyPermanent{object_id: 1, lki_snapshot: creature_lki},
          %Preme.Events.DestroyPermanent{object_id: 2, lki_snapshot: artifact_lki}
        ]
      }

      assert {:ok, 1} =
               Eval.eval_int_checked(
                 empty_state(),
                 {:count_destroyed, {:var, :destroyed}, {:type, :creature}},
                 %{controller_id: :alice},
                 env
               )
    end

    test "Finding #6: Bolt Bend auto-answers unique other legal target when original target is still legal",
         %{store: store} do
      # Only two creatures on battlefield (cub, lions). Bob casts Stab on cub; Alice casts Bolt Bend
      # omitting `new_targets`. Since `cub` is disallowed (current target) and `lions` is the ONLY
      # other legal target, the adapter must auto-answer `[lions]` (SCENARIOS.md unique legal answer).
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"lions" => "Savannah Lions"},
                %{"card" => "Mountain", "count" => 4}
              ],
              "hand" => [%{"bend" => "Bolt Bend"}]
            },
            "bob" => %{
              "battlefield" => [%{"card" => "Swamp", "count" => 1}],
              "hand" => [%{"stab" => "Stab"}]
            }
          },
          "steps" => [
            %{"pass" => "alice"},
            %{"cast" => %{"card" => "stab", "targets" => ["cub"]}},
            %{"pass" => "bob"},
            %{"cast" => %{"card" => "bend", "targets" => ["stab"]}},
            %{"pass_until" => "stack_empty"},
            %{
              "expect" => %{
                "cub" => %{"zone" => "battlefield"},
                "lions" => %{"zone" => "graveyard"}
              }
            }
          ]
        })

      assert res.status == :pass
    end

    test "Finding #7: CR 613.8 DependencySolver does not treat :modify_pt_scaled in Layer 7c as dependency-free" do
      e1 = %{
        id: 1,
        modifications: [{:layer7c, {:modify_pt, {1, 1}}}],
        filter: {:type, :creature},
        condition: nil
      }

      e2 = %{
        id: 2,
        modifications: [
          {:layer7c,
           {:modify_pt_scaled, {1, 1}, {:object_stat, {:counters, "fellowship"}, :self}}}
        ],
        filter: {:type, :creature},
        condition: nil
      }

      assert DependencySolver.dependency_free_group?(:layer7c, [e1, e1]) == true
      assert DependencySolver.dependency_free_group?(:layer7c, [e1, e2]) == false
    end

    test "Finding #8: illegal.casts: [] fails because :done is accepted", %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "turn" => %{"active" => "alice", "step" => "beginning_of_combat"},
            "alice" => %{
              "battlefield" => [%{"etali" => "Etali, Primal Storm"}],
              "library" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{
              "library" => [%{"p" => "Plains"}]
            }
          },
          "steps" => [
            %{"attack" => ["etali"]},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{
                "alice" => %{
                  "illegal" => %{"casts" => []},
                  "casts" => []
                }
              }
            }
          ]
        })

      assert res.status == :fail
      assert res.reason =~ "illegal.casts ([]) was accepted"
    end
  end
end
