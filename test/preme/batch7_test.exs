defmodule Preme.Batch7Test do
  use ExUnit.Case, async: true

  alias Preme.CardStore
  alias Preme.IR.Validator
  alias Preme.Layers.ControlReconciler
  alias Preme.ManaPool
  alias Preme.Oracle.Runner
  alias Preme.Subtypes
  alias Preme.Templates
  alias Preme.Templates.Loader
  alias Preme.Templates.Matcher
  alias Preme.Templates.Slots
  alias Preme.TestCardStore

  @batch_cards [
    "Confiscate",
    "Eaten by Piranhas",
    "Witness Protection",
    "Soulstone Sanctuary",
    "Doubling Season",
    "Twinflame Tyrant",
    "Fleeting Flight",
    "Scorching Dragonfire",
    "Angel of Vitality",
    "Angelic Destiny",
    "Adaptive Automaton",
    "Dryad Militant",
    "Valkyrie's Call",
    "Gratuitous Violence",
    "Extravagant Replication",
    "Fog Bank",
    "Mild-Mannered Librarian",
    "Obliterating Bolt",
    "Skyknight Squire",
    "Infernal Vessel",
    "Homunculus Horde",
    "Elspeth's Smite",
    "Crystal Barricade",
    "Involuntary Employment",
    "Harmless Offering",
    "Rite of Replication",
    "Imprisoned in the Moon",
    "Crawling Barrens",
    "Teach by Example",
    "Pyromancer's Goggles"
  ]

  setup_all do
    store = TestCardStore.default!()
    {:ok, lib} = Loader.load()
    %{store: store, lib: lib}
  end

  defp run(store, scenario),
    do: Runner.run_scenario(Map.put_new(scenario, "id", "t"), "test.yaml", store)

  describe "card support (D18: every ability of the batch's cards matches a template)" do
    test "all 30 batch cards are supported", %{store: store} do
      unsupported =
        for name <- @batch_cards,
            {:ok, defn} = CardStore.fetch_by_name(store, name),
            not defn.supported? do
          {name, defn.unsupported_reason}
        end

      assert unsupported == []
    end
  end

  describe "CR 205.1a subtype sets (Preme.Subtypes)" do
    test "a set of new subtypes replaces only subtypes of the same set" do
      assert Subtypes.replace_within_sets(["Human", "Equipment"], ["Werewolf"]) == [
               "Equipment",
               "Werewolf"
             ]

      assert Subtypes.set_of("Forest") == :land
      assert Subtypes.set_of("Aura") == :enchantment
      assert Subtypes.set_of("Treasure") == :artifact
    end

    test "subtypes whose card type is gone are removed; creature types stay with kindred" do
      assert Subtypes.prune_uncorrelated(["Bear", "Forest"], [:land]) == ["Forest"]
      assert Subtypes.prune_uncorrelated(["Bear"], [:kindred, :instant]) == ["Bear"]
    end
  end

  describe "CR 106.6 tagged mana (Preme.ManaPool)" do
    test "tagged units count as their type and are spent first by default" do
      pool = ManaPool.new() |> ManaPool.add(:R, 1) |> ManaPool.add_tagged(:R, 7)
      assert ManaPool.count(pool, :R) == 2
      assert {:ok, left, [7]} = ManaPool.spend_tracked(pool, %{R: 1}, nil)
      assert ManaPool.count(left, :R) == 1 and ManaPool.tags(left) == []
    end

    test "the payer may keep a tagged unit by naming none (Goggles ruling 070e7810)" do
      pool = ManaPool.new() |> ManaPool.add(:R, 1) |> ManaPool.add_tagged(:R, 7)
      assert {:ok, left, []} = ManaPool.spend_tracked(pool, %{R: 1}, [])
      assert ManaPool.tags(left) == [7]
    end

    test "emptying the pool drops tagged units" do
      pool = ManaPool.new() |> ManaPool.add_tagged(:R, 3)
      assert {emptied, %{R: 1}} = ManaPool.empty(pool)
      assert ManaPool.tags(emptied) == []
    end
  end

  describe "templates (D18)" do
    test "a delayed trigger's body is compiled in its own target scope", %{lib: lib} do
      assert {:ok,
              %{targets: [], effect: {:copy_spell, :triggering_object, %{new_targets?: true}}}} =
               Matcher.match_delayed_body(
                 lib,
                 "copy that spell. You may choose new targets for the copy."
               )
    end

    test "player keywords are closed: \"You have flying.\" matches no template", %{lib: lib} do
      assert {:ok, [%{kind: :static, filter: {:player, :you}}]} =
               Templates.compile(
                 "You have hexproof.",
                 %{name: "X", supertypes: [], types: [:artifact]},
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile(
                 "You have flying.",
                 %{name: "X", supertypes: [], types: [:artifact]},
                 lib
               )
    end

    test "\"becomes a Werewolf\" sets creature types and keeps the card types", %{lib: lib} do
      assert {:ok, [%{effect: {:register_effect, :continuous, %{modifications: mods}}}]} =
               Templates.compile(
                 "{1}: {SELF} becomes a Werewolf.",
                 %{name: "X", supertypes: [], types: [:creature]},
                 lib
               )

      assert mods == [
               {:layer4, {:type_change, %{card_types: :keep, subtypes: {:set, ["Werewolf"]}}}}
             ]
    end
  end

  describe "CR 205.1b \"It's still a land\" keeps every prior type (review finding 2)" do
    test "re-animating Crawling Barrens keeps the Angel type Angelic Destiny gave it", %{
      store: store
    } do
      scenario = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"barrens" => "Crawling Barrens"},
              %{"card" => "Plains", "count" => 12}
            ],
            "hand" => [%{"destiny" => "Angelic Destiny"}]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"activate" => %{"card" => "barrens", "line" => 2}},
          %{"pass_until" => "stack_empty", "choices" => %{"alice" => %{"may" => true}}},
          %{"cast" => %{"card" => "destiny", "targets" => ["barrens"]}},
          %{"pass_until" => "stack_empty"},
          %{"activate" => %{"card" => "barrens", "line" => 2}},
          %{"pass_until" => "stack_empty", "choices" => %{"alice" => %{"may" => true}}},
          %{
            "expect" => %{
              "barrens" => %{
                "types" => ["Land", "Creature"],
                "subtypes" => ["Elemental", "Angel"],
                "power" => 8,
                "toughness" => 8
              },
              "destiny" => %{"attached_to" => "barrens"}
            }
          }
        ]
      }

      assert %{status: :pass} = run(store, scenario)
    end
  end

  describe "CR 614.12 entering permanents seen under their entering controller (review finding 3)" do
    test "Doubling Season does not double a creature returned under its owner's control to the opponent",
         %{store: store} do
      scenario = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"season" => "Doubling Season"},
              %{"call" => "Valkyrie's Call"},
              %{"card" => "Island", "count" => 6},
              %{"card" => "Mountain", "count" => 2}
            ],
            "hand" => [%{"confiscate" => "Confiscate"}, %{"bolt" => "Burst Lightning"}]
          },
          "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
        },
        "steps" => [
          %{"cast" => %{"card" => "confiscate", "targets" => ["cub"]}},
          %{"pass_until" => "stack_empty"},
          %{"cast" => %{"card" => "bolt", "targets" => ["cub"]}},
          %{"pass_until" => "stack_empty"},
          %{
            "expect" => %{
              "cub" => %{
                "zone" => "battlefield",
                "controller" => "bob",
                "counters" => %{"+1/+1" => 1}
              }
            }
          }
        ]
      }

      assert %{status: :pass} = run(store, scenario)
    end
  end

  describe "adapter: activate without `from` never resolves a granted ability (review finding 4)" do
    test "a land that lost its {4} ability can't activate line 2 without `from`", %{store: store} do
      scenario = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"barrens" => "Crawling Barrens"},
              %{"i1" => "Island"},
              %{"i2" => "Island"},
              %{"i3" => "Island"},
              %{"card" => "Island", "count" => 4}
            ],
            "hand" => [%{"moon" => "Imprisoned in the Moon"}]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"cast" => %{"card" => "moon", "targets" => ["barrens"], "pay" => ["i1", "i2", "i3"]}},
          %{"pass_until" => "stack_empty"},
          %{"illegal" => %{"activate" => %{"card" => "barrens", "line" => 2}}},
          %{"activate" => %{"card" => "barrens", "line" => 2, "from" => "moon"}},
          %{"expect" => %{"alice" => %{"mana_pool" => %{"C" => 1}}}}
        ]
      }

      assert %{status: :pass} = run(store, scenario)
    end
  end

  describe "adapter: replacement_order usage (review finding 1, SCENARIOS.md)" do
    test "an answer the engine never asks for is unused and fails the scenario", %{store: store} do
      scenario = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [%{"tyrant" => "Twinflame Tyrant"}, %{"cub" => "Bear Cub"}]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"attack" => ["cub"]},
          %{
            "pass_until" => "combat_damage",
            "choices" => %{"bob" => %{"replacement_order" => ["tyrant", "cub"]}}
          }
        ]
      }

      assert %{status: :fail, reason: reason} = run(store, scenario)
      assert reason =~ "unused"
    end

    test "effects with one text are ordered by the engine; listing them is allowed", %{
      store: store
    } do
      scenario = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"tyrant_a" => "Twinflame Tyrant"},
              %{"tyrant_b" => "Twinflame Tyrant"},
              %{"cub" => "Bear Cub"}
            ]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"attack" => ["cub"]},
          %{
            "pass_until" => "combat_damage",
            "choices" => %{"bob" => %{"replacement_order" => ["tyrant_a", "tyrant_b"]}}
          },
          %{"expect" => %{"bob" => %{"life" => 12}}}
        ]
      }

      assert %{status: :pass} = run(store, scenario)
    end

    test "different-text effects must be ordered by the affected player (CR 616.1)", %{
      store: store
    } do
      scenario = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"tyrant" => "Twinflame Tyrant"},
              %{"violence" => "Gratuitous Violence"},
              %{"cub" => "Bear Cub"}
            ]
          },
          "bob" => %{}
        },
        "steps" => [%{"attack" => ["cub"]}, %{"pass_until" => "combat_damage"}]
      }

      assert %{status: :fail, reason: reason} = run(store, scenario)
      assert reason =~ "replacement_order"
    end
  end

  describe "CR 616.1 replacement order (Preme.Replacements)" do
    test "the affected player chooses among different-text doublers; a bad answer is refused",
         %{store: store} do
      defs = fn name -> CardStore.fetch_by_name(store, name) |> elem(1) end

      {:ok, state, labels} =
        Preme.Engine.from_setup(%{
          turn_order: [:alice, :bob],
          active_player_id: :alice,
          step: :precombat_main,
          players: %{
            alice: %{
              battlefield: [
                %{label: "tyrant", card_def: defs.("Twinflame Tyrant")},
                %{label: "violence", card_def: defs.("Gratuitous Violence")},
                %{label: "cub", card_def: defs.("Bear Cub")}
              ]
            },
            bob: %{}
          }
        })

      e2o = Preme.Projection.omniscient(state).entity_to_object
      cub = Map.fetch!(e2o, Map.fetch!(labels, "cub"))

      dmg = %Preme.Events.DealDamage{
        source_id: cub,
        target: {:player, :bob},
        amount: 2,
        combat?: true
      }

      assert {:choose, :bob, :choose_replacement, %{candidates: cands}, plan} =
               Preme.Replacements.plan_batch(state, [dmg])

      assert length(cands) == 2
      assert {:error, _} = Preme.Replacements.resume(state, plan, :not_a_candidate)

      # CR 616.1f: after the first applies, the second still applies (it is still applicable).
      assert {:done, [%Preme.Events.DealDamage{amount: 8}]} =
               Preme.Replacements.resume(state, plan, hd(cands).id)
    end
  end

  describe "CR 616.1 choices on paths that used to be synchronous (code review finding 1)" do
    test "an instant facing two players' same-text exile effects resolves; the engine reports the order",
         %{store: store} do
      base = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [%{"militant_a" => "Dryad Militant"}, %{"card" => "Mountain"}],
            "hand" => [%{"bolt" => "Burst Lightning"}]
          },
          "bob" => %{"battlefield" => [%{"militant_b" => "Dryad Militant"}]}
        }
      }

      steps = fn choices ->
        [
          %{"cast" => %{"card" => "bolt", "targets" => ["bob"]}},
          Map.merge(%{"pass_until" => "stack_empty"}, choices),
          %{"expect" => %{"bolt" => %{"zone" => "exile"}, "bob" => %{"life" => 18}}}
        ]
      end

      # Interchangeable whoever controls them (same text and modification): not asked.
      assert %{status: :pass} = run(store, Map.put(base, "steps", steps.(%{})))

      # Listing them is allowed: the engine's ReplacementsOrdered event names both.
      listed = %{
        "choices" => %{"alice" => %{"replacement_order" => ["militant_a", "militant_b"]}}
      }

      assert %{status: :pass} = run(store, Map.put(base, "steps", steps.(listed)))

      # A list that names only one of the competing effects is unused.
      partial = %{"choices" => %{"alice" => %{"replacement_order" => ["militant_a"]}}}

      assert %{status: :fail, reason: reason} =
               run(store, Map.put(base, "steps", steps.(partial)))

      assert reason =~ "unused"
    end

    test "a creature dying with two different spells' exile effects asks its controller during SBAs",
         %{store: store} do
      scenario = fn choices ->
        %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"card" => "Mountain", "count" => 5}],
              "hand" => [
                %{"dragonfire" => "Scorching Dragonfire"},
                %{"bolt" => "Obliterating Bolt"}
              ]
            },
            "bob" => %{"battlefield" => [%{"turtle" => "Aegis Turtle"}]}
          },
          "steps" => [
            %{"cast" => %{"card" => "dragonfire", "targets" => ["turtle"]}},
            %{"pass_until" => "stack_empty"},
            %{"expect" => %{"turtle" => %{"zone" => "battlefield", "damage" => 3}}},
            %{"cast" => %{"card" => "bolt", "targets" => ["turtle"]}},
            Map.merge(%{"pass_until" => "stack_empty"}, choices),
            %{"expect" => %{"turtle" => %{"zone" => "exile"}, "bolt" => %{"zone" => "graveyard"}}}
          ]
        }
      end

      ordered = %{"choices" => %{"bob" => %{"replacement_order" => ["bolt", "dragonfire"]}}}
      assert %{status: :pass} = run(store, scenario.(ordered))

      # CR 616.1: the affected player must be asked; the engine no longer raises here.
      assert %{status: :fail, reason: reason} = run(store, scenario.(%{}))
      assert reason =~ "replacement_order"
    end

    test "Stage 1 decides a surveilled card's graveyard move (Preme.Replacements)", %{
      store: store
    } do
      defs = fn name -> CardStore.fetch_by_name(store, name) |> elem(1) end

      {:ok, state, labels} =
        Preme.Engine.from_setup(%{
          turn_order: [:alice, :bob],
          players: %{
            alice: %{
              battlefield: [%{label: "militant", card_def: defs.("Dryad Militant")}],
              library: [%{label: "opt", card_def: defs.("Opt")}]
            },
            bob: %{battlefield: [%{label: "militant_b", card_def: defs.("Dryad Militant")}]}
          }
        })

      opt =
        Map.fetch!(Preme.Projection.omniscient(state).entity_to_object, Map.fetch!(labels, "opt"))

      surveil = %Preme.Events.SurveilCompleted{
        player_id: :alice,
        graveyard: [opt],
        looked_count: 1
      }

      assert {:done,
              [
                %Preme.Events.ReplacementsOrdered{player_id: :alice, candidates: [_, _]},
                %Preme.Events.SurveilCompleted{moves: [%Preme.Events.MoveZone{to: :exile}]}
              ]} = Preme.Replacements.plan_batch(state, [surveil])
    end
  end

  describe "adapter: replacement_order names every competing effect (code review finding 2)" do
    test "a first prompt with a candidate the list leaves out fails the scenario", %{store: store} do
      scenario = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"tyrant" => "Twinflame Tyrant"},
              %{"violence" => "Gratuitous Violence"},
              %{"cub" => "Bear Cub"}
            ]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"attack" => ["cub"]},
          %{
            "pass_until" => "combat_damage",
            "choices" => %{"bob" => %{"replacement_order" => ["tyrant"]}}
          }
        ]
      }

      assert %{status: :fail, reason: reason} = run(store, scenario)
      assert reason =~ "omits"
    end

    test "same-text effects listed in a step where they never compete are unused", %{store: store} do
      scenario = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"tyrant_a" => "Twinflame Tyrant"},
              %{"tyrant_b" => "Twinflame Tyrant"}
            ]
          },
          "bob" => %{}
        },
        "steps" => [
          %{
            "pass_until" => "end",
            "choices" => %{"bob" => %{"replacement_order" => ["tyrant_a", "tyrant_b"]}}
          }
        ]
      }

      assert %{status: :fail, reason: reason} = run(store, scenario)
      assert reason =~ "unused"
    end
  end

  describe "CR 115.7d–e / CR 707.10c a copy's new targets (code review finding 3)" do
    test "a changed target can't break the slot's different-controllers constraint", %{
      store: store
    } do
      scenario = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"card" => "Island", "count" => 5},
              %{"a1" => "Bear Cub"},
              %{"a2" => "Bear Cub"}
            ],
            "hand" => [%{"teach" => "Teach by Example"}, %{"run" => "Run Away Together"}]
          },
          "bob" => %{"battlefield" => [%{"b1" => "Bear Cub"}, %{"b2" => "Bear Cub"}]}
        },
        "steps" => [
          %{"cast" => %{"card" => "teach"}},
          %{"pass_until" => "stack_empty"},
          %{"cast" => %{"card" => "run", "targets" => ["a1", "b1"]}},
          %{
            "pass_until" => "stack_empty",
            "choices" => %{
              "alice" => %{
                "new_targets" => ["a2", "b2"],
                "illegal" => %{"new_targets" => ["a1", "a2"]}
              }
            }
          },
          %{
            "expect" => %{
              "a1" => %{"zone" => "hand"},
              "a2" => %{"zone" => "hand"},
              "b1" => %{"zone" => "hand"},
              "b2" => %{"zone" => "hand"}
            }
          }
        ]
      }

      assert %{status: :pass} = run(store, scenario)
    end

    test "Targeting.validate_changed_targets judges only the final set", %{store: store} do
      {:ok, cub} = CardStore.fetch_by_name(store, "Bear Cub")

      {:ok, state, labels} =
        Preme.Engine.from_setup(%{
          turn_order: [:alice, :bob],
          players: %{
            alice: %{battlefield: [%{label: "a1", card_def: cub}, %{label: "a2", card_def: cub}]},
            bob: %{battlefield: [%{label: "b1", card_def: cub}]}
          }
        })

      e2o = Preme.Projection.omniscient(state).entity_to_object

      [a1, a2, b1] =
        Enum.map(["a1", "a2", "b1"], &{:object, Map.fetch!(e2o, Map.fetch!(labels, &1))})

      spec = %Preme.TargetSpec{
        id: :t,
        filter: {:and, [:permanent, {:type, :creature}]},
        count: 2,
        constraint: :different_controllers
      }

      ctx = %{controller_id: :alice, source_object_id: nil, stack_object_id: nil}
      check = &Preme.Targeting.validate_changed_targets(state, spec, &1, [a1, b1], ctx)

      assert check.([a1, b1]) == :ok
      assert check.([a2, b1]) == :ok
      assert check.([b1, a2]) == :ok

      assert {:error, {:new_target_breaks_constraint, :different_controllers, _}} =
               check.([a1, a2])

      assert {:error, {:duplicate_new_target, _}} = check.([b1, b1])
    end
  end

  describe "CR 106.6 tagged mana when paying for an ability (code review finding 4)" do
    test "the payer may keep Goggles-style tagged mana while paying an activated ability", %{
      store: store
    } do
      defs = fn name -> CardStore.fetch_by_name(store, name) |> elem(1) end

      {:ok, state, labels} =
        Preme.Engine.from_setup(%{
          turn_order: [:alice, :bob],
          players: %{
            alice: %{
              battlefield: [
                %{label: "goggles", card_def: defs.("Pyromancer's Goggles")},
                %{label: "mountain", card_def: defs.("Mountain")},
                %{label: "dragon", card_def: defs.("Shivan Dragon")}
              ]
            },
            bob: %{}
          }
        })

      e2o = Preme.Projection.omniscient(state).entity_to_object
      oid = &Map.fetch!(e2o, Map.fetch!(labels, &1))

      ability = fn label, pred ->
        state
        |> Preme.Characteristics.get!(oid.(label))
        |> Map.fetch!(:abilities)
        |> Enum.find(pred)
      end

      mana? = &Preme.Characteristics.mana_ability?/1
      goggles_ab = ability.("goggles", mana?).id
      mountain_ab = ability.("mountain", mana?).id
      pump_ab = ability.("dragon", &(&1.kind == :activated and not mana?.(&1))).id

      {:ok, state, _} =
        Preme.Engine.handle_action(
          state,
          :alice,
          {:activate_mana_ability, oid.("goggles"), goggles_ab}
        )

      {:ok, state, _} =
        Preme.Engine.handle_action(
          state,
          :alice,
          {:activate_mana_ability, oid.("mountain"), mountain_ab}
        )

      assert [_tag] = Preme.ManaPool.tags(state.players.alice.mana_pool)

      {:awaiting_input, :alice, %{kind: :pay_mana}, paying, _} =
        Preme.Engine.handle_action(state, :alice, {:activate_ability, oid.("dragon"), pump_ab})

      # Naming no tagged unit spends the untagged {R} and keeps the tagged one.
      {:ok, kept, _} =
        Preme.Engine.handle_action(paying, :alice, {:respond, %{pay: %{R: 1}, tags: []}})

      assert [_tag] = Preme.ManaPool.tags(kept.players.alice.mana_pool)

      # By default a type's tagged units are spent first.
      {:ok, spent, _} = Preme.Engine.handle_action(paying, :alice, {:respond, %{pay: %{R: 1}}})
      assert Preme.ManaPool.tags(spent.players.alice.mana_pool) == []
    end
  end

  describe "code review findings 6–10" do
    test "an activation limit is recorded by executing the ActivateAbility event (finding 6)", %{
      store: store
    } do
      {:ok, cub} = CardStore.fetch_by_name(store, "Bear Cub")

      {:ok, state, labels} =
        Preme.Engine.from_setup(%{
          turn_order: [:alice, :bob],
          players: %{alice: %{battlefield: [%{label: "cub", card_def: cub}]}, bob: %{}}
        })

      cub_oid =
        Map.fetch!(Preme.Projection.omniscient(state).entity_to_object, Map.fetch!(labels, "cub"))

      ev = %Preme.Events.ActivateAbility{
        player_id: :alice,
        source_object_id: cub_oid,
        ability_id: {:line, 2},
        stack_object_id: 999,
        limits: [:per_object]
      }

      {state, _} = Preme.EventPipeline.apply_all(state, [ev])
      assert state.objects[cub_oid].activations == %{{:line, 2} => 1}
    end

    test "\":affected\" is refused in a static replacement pattern (finding 7)" do
      static = %{
        kind: :replacement,
        pattern: {:zone_move, %{object: :affected, from: :any, to: :graveyard}},
        modification: {:redirect, :exile}
      }

      assert {:error, {:affected_outside_floating_effect, _}} =
               Validator.validate_ability(static)

      assert :ok =
               Validator.validate_ability(%{
                 static
                 | pattern: {:zone_move, %{object: :card, from: :any, to: :graveyard}}
               })
    end

    test "unknown subtypes are errors, and an unchosen type matches nothing (finding 7)" do
      assert {:error, {:invalid_subtype, "Gizmo", _}} =
               Slots.parse_value(
                 :permanent_trigger_filter,
                 "a non-Gizmo creature you control",
                 %{}
               )

      assert {:ok,
              {:predicate,
               {:and,
                [:permanent, {:not, {:subtype, "Angel"}}, {:type, :creature}, {:controller, :you}]}}} =
               Slots.parse_value(
                 :permanent_trigger_filter,
                 "a non-Angel creature you control",
                 %{}
               )

      refute Preme.Predicate.matches_object?(%{}, {:unchosen, :creature_type}, %{})
    end

    test "type phrases keep creature types with creature, and card filters have no article (finding 8)",
         %{lib: lib} do
      assert {:error, {:uncorrelated_subtypes, ["Elemental"], [:land], _}} =
               Slots.parse_value(:type_phrase, "an Elemental land", %{})

      assert {:ok, %{subtypes: ["Elemental"], card_types: [:creature]}} =
               Slots.parse_value(:type_phrase, "a 0/0 Elemental creature", %{})

      assert {:error, _} =
               Slots.parse_value(:card_filter, "an instant or sorcery card", %{})

      # "it" must be the source: a condition about something else does not match.
      assert {:unsupported, _} =
               Templates.compile(
                 "As long as you have 25 or more life, it has flying and is a Knight in addition to its other types.",
                 %{name: "X", supertypes: [], types: [:creature]},
                 lib
               )
    end

    test "a floating effect carries its spell's text, not an engine-made one (finding 9)", %{
      store: store
    } do
      defs = fn name -> CardStore.fetch_by_name(store, name) |> elem(1) end

      {:ok, state, labels} =
        Preme.Engine.from_setup(%{
          turn_order: [:alice, :bob],
          players: %{
            alice: %{
              battlefield: [
                %{label: "m1", card_def: defs.("Mountain")},
                %{label: "m2", card_def: defs.("Mountain")}
              ],
              hand: [%{label: "dragonfire", card_def: defs.("Scorching Dragonfire")}]
            },
            bob: %{battlefield: [%{label: "turtle", card_def: defs.("Aegis Turtle")}]}
          }
        })

      e2o = Preme.Projection.omniscient(state).entity_to_object
      oid = &Map.fetch!(e2o, Map.fetch!(labels, &1))

      tap = fn st, label ->
        ab = st |> Preme.Characteristics.get!(oid.(label)) |> Map.fetch!(:abilities) |> hd()

        {:ok, st, _} =
          Preme.Engine.handle_action(st, :alice, {:activate_mana_ability, oid.(label), ab.id})

        st
      end

      state = state |> tap.("m1") |> tap.("m2")

      {:awaiting_input, :alice, %{kind: :choose_targets}, st, _} =
        Preme.Engine.handle_action(state, :alice, {:cast_spell, oid.("dragonfire")})

      {:awaiting_input, :alice, %{kind: :pay_mana}, st, _} =
        Preme.Engine.handle_action(st, :alice, {:respond, {:object, oid.("turtle")}})

      {:ok, st, _} = Preme.Engine.handle_action(st, :alice, {:respond, :auto_pay})
      {:ok, st, _} = Preme.Engine.handle_action(st, :alice, :pass_priority)
      {:ok, st, _} = Preme.Engine.handle_action(st, :bob, :pass_priority)

      {:ok, defn} = CardStore.fetch_by_name(store, "Scorching Dragonfire")
      [%{text: spell_text}] = Enum.filter(defn.abilities, &(&1.kind == :spell))

      assert [%Preme.ReplacementEffect{text: ^spell_text}] = st.replacement_effects
      assert spell_text =~ "exile it instead"
    end

    test "a delayed trigger's body does not decide mana-ability status (finding 10)" do
      ab = %{
        kind: :activated,
        targets: [],
        cost: [:tap],
        effect:
          {:add_mana_tracked, %{R: 1}, 1,
           %{filter: :any, body: %{targets: [], effect: {:draw_cards, :controller, 1}}}}
      }

      assert Preme.Characteristics.mana_ability?(ab)
    end
  end

  describe "CR 302.6 / CR 506.4 control changes (Preme.Layers.ControlReconciler)" do
    test "control lost and regained in one turn leaves the creature summoning sick", %{
      store: store
    } do
      {:ok, cub_def} = CardStore.fetch_by_name(store, "Bear Cub")

      {:ok, state, labels} =
        Preme.Engine.from_setup(%{
          turn_order: [:alice, :bob],
          active_player_id: :bob,
          step: :precombat_main,
          players: %{alice: %{}, bob: %{battlefield: [%{label: "cub", card_def: cub_def}]}}
        })

      cub =
        Preme.Projection.omniscient(state).entity_to_object
        |> Map.fetch!(Map.fetch!(labels, "cub"))

      refute Preme.Characteristics.summoning_sick?(state, cub)

      steal = %Preme.ContinuousEffect{
        id: 1,
        timestamp: 999,
        controller_id: :alice,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([cub]),
        modifications: [{:layer2, {:set_controller, {:player, :alice}}}]
      }

      stolen = %{state | continuous_effects: [steal]}

      # Detection is pure; the change is executed as an event (all mutations through events).
      assert [%Preme.Events.ControlChanged{from: :bob, to: :alice} = taken] =
               ControlReconciler.detect(stolen)

      assert {stolen, [^taken]} = Preme.EventPipeline.apply_all(stolen, [taken])
      assert ControlReconciler.detect(stolen) == []

      returned = %{stolen | continuous_effects: []}

      assert [%Preme.Events.ControlChanged{from: :alice, to: :bob}] =
               ControlReconciler.detect(returned)

      # The pipeline turns the change an effect's end causes into the event by itself.
      assert {returned, [%Preme.Events.ControlChanged{from: :alice, to: :bob}]} =
               Preme.EventPipeline.apply_all(returned, [
                 %Preme.Events.PhaseChanged{phase: :precombat_main}
               ])
               |> then(fn {s, evs} ->
                 {s, Enum.filter(evs, &match?(%Preme.Events.ControlChanged{}, &1))}
               end)

      # Bob is active but hasn't controlled the Cub continuously since his turn began.
      assert Preme.Characteristics.summoning_sick?(returned, cub)
      assert ControlReconciler.detect(returned) == []
    end
  end
end
