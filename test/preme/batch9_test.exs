defmodule Preme.Batch9Test do
  use ExUnit.Case, async: true

  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.Subtypes
  alias Preme.Templates
  alias Preme.TestCardStore
  alias Preme.TurnHistory

  @batch_cards [
    "Alesha, Who Laughs at Fate",
    "Ambush Wolf",
    "Archmage of Runes",
    "Balmor, Battlemage Captain",
    "Brineborn Cutthroat",
    "Cemetery Recruitment",
    "Consuming Aberration",
    "Crackling Cyclops",
    "Deadly Brew",
    "Diamond Mare",
    "Driver of the Dead",
    "Elvish Regrower",
    "Fiendish Panda",
    "Firebrand Archer",
    "Firespitter Whelp",
    "Flamewake Phoenix",
    "Gate Colossus",
    "Gnarlback Rhino",
    "Guttersnipe",
    "Immersturm Predator",
    "Kykar, Zephyr Awakener",
    "Macabre Waltz",
    "Mindsparker",
    "Mold Adder",
    "Muldrotha, the Gravetide",
    "Ovika, Enigma Goliath",
    "Painful Quandary",
    "Primeval Bounty",
    "Quilled Greatwurm",
    "Raise the Past",
    "Ramos, Dragon Engine",
    "Reassembling Skeleton",
    "Rite of the Dragoncaller",
    "Scavenging Ooze",
    "Soul-Guide Lantern",
    "Suspicious Shambler",
    "Thousand-Year Storm",
    "Tinybones, Bauble Burglar",
    "Vampire Soulcaller",
    "Zombify"
  ]

  setup_all do
    store = TestCardStore.default!()
    {:ok, library} = Templates.load()
    %{store: store, library: library}
  end

  defp run(store, scenario),
    do: Runner.run_scenario(Map.put_new(scenario, "id", "b9"), "batch9_test.yaml", store)

  defp parse_mana!(str) do
    {:ok, m} = ManaCost.parse(str)
    m
  end

  describe "card support (D18: all 40 Batch 9 cards supported)" do
    test "all 40 Batch 9 cards are supported", %{store: store} do
      unsupported =
        for name <- @batch_cards,
            {:ok, defn} = CardStore.fetch_by_name(store, name),
            not defn.supported? do
          {name, defn.unsupported_reason}
        end

      assert unsupported == []
    end
  end

  describe "closed permanent subtype membership (CR 205.3g-m, Review Finding #2)" do
    test "accepts creature, land, artifact, enchantment, and planeswalker subtypes" do
      for st <- [
            "Gate",
            "Goblin",
            "Dragon",
            "Food",
            "Treasure",
            "Aura",
            "Equipment",
            "Forest",
            "Ajani"
          ] do
        assert Subtypes.permanent_subtype?(st)
      end
    end

    test "rejects spell subtypes and arbitrary strings" do
      for bad <- ["Adventure", "Arcane", "Lesson", "Omen", "Trap", "NotASubtype", ""] do
        refute Subtypes.permanent_subtype?(bad)
      end
    end

    test "singularizes plural permanent subtypes strictly" do
      assert {:ok, "Gate"} = Subtypes.singularize_permanent_subtype("Gates")
      assert {:ok, "Dragon"} = Subtypes.singularize_permanent_subtype("Dragons")
      assert {:ok, "Elf"} = Subtypes.singularize_permanent_subtype("Elves")
      assert :error = Subtypes.singularize_permanent_subtype("Arcanes")
      assert :error = Subtypes.singularize_permanent_subtype("Frogses")
    end

    test "plural_number slot rejects singular '1' and 'one' in templates", %{library: lib} do
      assert {:unsupported, _} =
               Templates.compile(
                 "Return up to one target creature cards from your graveyard to your hand.",
                 %{name: "Test", supertypes: [], types: [:sorcery]},
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile(
                 "You may cast Test from your graveyard by removing one counters from among creatures you control in addition to paying its other costs.",
                 %{name: "Test", supertypes: [], types: [:creature]},
                 lib
               )
    end
  end

  describe "structural CR 113.6 zone derivation (Review Finding #8)" do
    test "derives zones structurally from ability IR" do
      exile_gy_ab = %{
        kind: :activated,
        cost: [{:mana, %{B: 2}}, {:exile_from_graveyard, :self}],
        targets: [],
        effect: {:draw_cards, :controller, 1}
      }

      assert Characteristics.source_zones(exile_gy_ab) == [:graveyard]
      assert Characteristics.functions_in_zone?(exile_gy_ab, :graveyard)
      refute Characteristics.functions_in_zone?(exile_gy_ab, :battlefield)

      return_self_gy_ab = %{
        kind: :activated,
        cost: [{:mana, %{generic: 1, B: 1}}],
        targets: [],
        effect: {:move_zone, :self, :battlefield, %{from: :graveyard, tapped?: true}}
      }

      assert Characteristics.source_zones(return_self_gy_ab) == [:graveyard]

      may_return_trig = %{
        kind: :triggered,
        event: :enters_battlefield,
        filter: {:predicate, {:and, [{:subtype, "Gate"}, {:controller, :you}]}},
        targets: [],
        effect:
          {:may, :controller, {:move_zone, :self, :library, %{from: :graveyard, position: :top}}}
      }

      assert Characteristics.source_zones(may_return_trig) == [:graveyard]

      # CR 113.6c / 603.10a: a dies trigger itself puts the object in the graveyard, so it
      # functions on the battlefield, not from the graveyard.
      dies_trig = %{
        kind: :triggered,
        event: :dies,
        filter: :self,
        targets: [],
        effect: {:move_zone, :self, :hand, %{from: :graveyard}}
      }

      assert Characteristics.source_zones(dies_trig) == [:battlefield]

      cda_ab = %{
        kind: :static,
        filter: :self,
        modifications: [{:layer7a, {:set_pt_cda, 3}}]
      }

      for z <- [:battlefield, :graveyard, :hand, :library, :exile, :stack] do
        assert Characteristics.functions_in_zone?(cda_ab, z)
      end

      cast_perm_ab = %{kind: :cast_permission, from: :your_graveyard, additional_cost: []}
      assert Characteristics.functions_in_zone?(cast_perm_ab, :graveyard)

      emblem_ab = %{kind: :triggered, event: :cast_spell, filter: :any, source_zones: [:command]}
      assert Characteristics.source_zones(emblem_ab) == [:command]
    end
  end

  describe "ManaPool any_type?: true (CR 609.4b)" do
    test "allows paying colored and colorless symbols with mana of any type while preserving spent types" do
      pool =
        ManaPool.new()
        |> ManaPool.add_tagged(:C, %{source_id: 10})
        |> ManaPool.add_tagged(:B, %{source_id: 11})

      cost = parse_mana!("{W}{W}")

      refute ManaPool.can_pay?(pool, cost)
      assert ManaPool.can_pay?(pool, cost, any_type?: true)
      assert {:ok, %{C: 1, B: 1}} = ManaPool.unambiguous_payment(pool, cost, any_type?: true)

      assert {:ok, %{C: 1, B: 1}} =
               ManaPool.validate_payment(pool, cost, %{C: 1, B: 1}, any_type?: true)

      assert {:ok, new_pool, spent_tags} = ManaPool.spend_tracked(pool, %{C: 1, B: 1})
      assert ManaPool.total(new_pool) == 0
      assert Enum.sort_by(spent_tags, & &1.source_id) == [%{source_id: 10}, %{source_id: 11}]
    end
  end

  describe "TurnHistory spells_cast and permission_uses (CR 400.7, Review Finding #7)" do
    test "tracks cast_seq and isolates permission uses by object_id" do
      {seq1, th} =
        TurnHistory.record_spell_cast(TurnHistory.new(), 100, :alice, :card, %{types: [:instant]})

      {seq2, th} = TurnHistory.record_spell_cast(th, 101, :alice, :card, %{types: [:creature]})
      {seq3, th} = TurnHistory.record_spell_cast(th, 102, :alice, :card, %{types: [:sorcery]})
      {seq4, th} = TurnHistory.record_spell_cast(th, 103, :bob, :card, %{types: [:instant]})

      assert [seq1, seq2, seq3, seq4] == [1, 2, 3, 4]
      assert length(th.spells_cast) == 4

      prior_is =
        Enum.count(th.spells_cast, fn entry ->
          entry.player_id == :alice and entry.seq < seq3 and
            (:instant in entry.characteristics.types or :sorcery in entry.characteristics.types)
        end)

      assert prior_is == 1

      th = TurnHistory.record_permission_use(th, 50, :creature)
      assert TurnHistory.permission_type_used?(th, 50, :creature)
      refute TurnHistory.permission_type_used?(th, 50, :artifact)
      # New object_id (e.g. re-entered permanent under CR 400.7) has fresh per-type uses.
      refute TurnHistory.permission_type_used?(th, 51, :creature)
    end
  end

  describe "Layer 7a CDA in all zones (CR 604.3, CR 208.3)" do
    test "Consuming Aberration P/T tracks opponents' graveyards in hand, graveyard, exile, and library",
         %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "hand" => [%{"ab_hand" => "Consuming Aberration"}],
              "graveyard" => [%{"ab_gy" => "Consuming Aberration"}],
              "exile" => [%{"ab_ex" => "Consuming Aberration"}],
              "library" => [%{"ab_lib" => "Consuming Aberration"}]
            },
            "bob" => %{
              "graveyard" => ["Plains", "Mountain", "Island"]
            }
          },
          "steps" => [
            %{
              "expect" => %{
                "ab_hand" => %{"power" => 3, "toughness" => 3},
                "ab_gy" => %{"power" => 3, "toughness" => 3},
                "ab_ex" => %{"power" => 3, "toughness" => 3},
                "ab_lib" => %{"power" => 3, "toughness" => 3}
              }
            }
          ]
        })

      assert %{status: :pass} = res
    end
  end

  describe "zone cast permission + alternative cost composition (CR 118.9, Review Finding #1)" do
    test "Tinybones can cast Blasphemous Edict from exile using its {B} alternative cost with mana of any type",
         %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"tinybones" => "Tinybones, Bauble Burglar"},
                %{"card" => "Plains", "count" => 1},
                %{"card" => "Bear Cub", "count" => 12}
              ]
            },
            "bob" => %{
              "exile" => [
                %{"edict" => %{"card" => "Blasphemous Edict", "counters" => %{"stash" => 1}}}
              ]
            }
          },
          "steps" => [
            %{"cast" => %{"card" => "edict", "using" => "alternative"}},
            %{"pass_until" => "stack_empty"},
            %{
              "expect" => %{
                "edict" => %{"zone" => "graveyard", "owner" => "bob"},
                "alice" => %{"battlefield" => %{"count" => 1}}
              }
            }
          ]
        })

      assert %{status: :pass} = res
    end
  end

  describe "Projection.for_player strips internal entity_id from choose_cast_plan (Review Finding #4)" do
    test "for_player strips entity_id from permission_source while omniscient retains it" do
      state = %Preme.GameState{
        seed: 1,
        rng: :rand.seed_s(:exsss, 1),
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        priority_player_id: :alice,
        players: %{
          alice: %Preme.Player{id: :alice, name: "Alice"},
          bob: %Preme.Player{id: :bob, name: "Bob"}
        },
        zones: %{
          {:hand, :alice} => [],
          {:library, :alice} => [],
          {:graveyard, :alice} => [],
          {:hand, :bob} => [],
          {:library, :bob} => [],
          {:graveyard, :bob} => [],
          battlefield: [],
          stack: [],
          exile: [],
          command: []
        },
        pending_prompt: %Prompt{
          id: 1,
          player_id: :alice,
          kind: :choose_cast_plan,
          message: "Choose cast plan",
          continuation: {Preme.Stack, :handle_cast_plan, %{}},
          options: %{
            source_entity_id: 99,
            plans: [
              %{
                id: 0,
                using: :normal,
                permission_source: %{
                  object_id: 12,
                  entity_id: 42,
                  name: "Muldrotha, the Gravetide"
                }
              }
            ]
          }
        }
      }

      pview = Projection.for_player(state, :alice)
      [plan] = pview.pending_prompt.options.plans
      assert plan.permission_source == %{object_id: 12, name: "Muldrotha, the Gravetide"}
      refute Map.has_key?(plan.permission_source, :entity_id)
      refute Map.has_key?(pview.pending_prompt.options, :source_entity_id)

      oview = Projection.omniscient(state)
      [oplan] = oview.pending_prompt.options.plans
      assert oplan.permission_source.entity_id == 42
    end
  end

  describe "CR 105.4 color choice validation and CR 118.12a optional discard strictness (Review Finding #3)" do
    test "Diamond Mare rejects 'colorless' as an illegal color choice", %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"card" => "Plains", "count" => 2}],
              "hand" => [%{"mare" => "Diamond Mare"}]
            },
            "bob" => %{}
          },
          "steps" => [
            %{"cast" => %{"card" => "mare"}},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{
                "alice" => %{
                  "illegal" => %{"color" => "colorless"},
                  "color" => "blue"
                }
              }
            },
            %{"expect" => %{"mare" => %{"zone" => "battlefield"}}}
          ]
        })

      assert %{status: :pass} = res
    end

    test "optional discard (Painful Quandary) with 1 card in hand fails if scenario omits discard",
         %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{"battlefield" => [%{"quandary" => "Painful Quandary"}]},
            "bob" => %{
              "battlefield" => ["Mountain"],
              "hand" => [%{"bolt" => "Burst Lightning"}, %{"cub" => "Bear Cub"}]
            }
          },
          "steps" => [
            %{"pass" => "alice"},
            %{"cast" => %{"card" => "bolt", "targets" => ["alice"]}},
            %{"pass_until" => "stack_empty"}
          ]
        })

      assert %{status: :fail, reason: msg} = res
      assert msg =~ "unanswered question: optional discard"
    end

    test "casting an artifact creature via Muldrotha without `as` fails as ambiguous (Review Finding #9)",
         %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"muldrotha" => "Muldrotha, the Gravetide"},
                %{"card" => "Plains", "count" => 2}
              ],
              "graveyard" => [%{"barrier" => "Gleaming Barrier"}]
            },
            "bob" => %{}
          },
          "steps" => [
            %{"cast" => %{"card" => "barrier"}},
            %{"pass_until" => "stack_empty"}
          ]
        })

      assert %{status: :fail, reason: msg} = res
      assert msg =~ "ambiguous choose_cast_plan"
    end
  end

  describe "CR 734.1 rollback on :remove_counters cancellation" do
    test "cancelling a graveyard cast at :remove_counters restores counters and card zone", %{
      store: store
    } do
      {:ok, state, labels} =
        Setup.build(
          %{
            "setup" => %{
              "alice" => %{
                "battlefield" => [
                  %{"cub" => %{"card" => "Bear Cub", "counters" => %{"+1/+1" => 7}}},
                  %{"card" => "Forest", "count" => 6}
                ],
                "graveyard" => [%{"wurm" => "Quilled Greatwurm"}]
              },
              "bob" => %{}
            }
          },
          store
        )

      view = Projection.omniscient(state)
      wurm_oid = Map.fetch!(view.entity_to_object, Map.fetch!(labels, "wurm"))
      cub_oid = Map.fetch!(view.entity_to_object, Map.fetch!(labels, "cub"))

      # Begin casting Quilled Greatwurm from graveyard; reaches :pay_mana, then pay and reach :remove_counters.
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, wurm_oid, %{using: :normal}})

      # Tap all 6 Forests during CR 601.2g
      forests =
        state
        |> Projection.omniscient()
        |> then(fn v ->
          Enum.filter(v.battlefield, &(Map.fetch!(v.objects, &1).name == "Forest"))
        end)

      state =
        Enum.reduce(forests, state, fn f_oid, st ->
          {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st2, _} =
            Engine.handle_action(
              st,
              :alice,
              {:activate_ability, f_oid, {:intrinsic_mana, "Forest"}}
            )

          st2
        end)

      {:awaiting_input, :alice, %Prompt{kind: :remove_counters}, state, _} =
        Engine.handle_action(state, :alice, {:respond, %{pay: %{G: 6}}})

      # Cancel at :remove_counters -> CR 734.1 rollback restores zone and counters.
      {:ok, rolled_back, _} = Engine.handle_action(state, :alice, {:respond, :cancel})
      after_view = Projection.omniscient(rolled_back)

      assert after_view.objects[wurm_oid].zone == :graveyard
      assert after_view.objects[cub_oid].counters == %{"+1/+1" => 7}
      assert after_view.pending_prompt == nil
    end
  end

  describe "Batch 9 code review fixes" do
    test "Finding 1: omitting `return` on Deadly Brew with a legal graveyard card fails", %{
      store: store
    } do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [%{"cub" => "Bear Cub"}, "Swamp", "Forest"],
              "hand" => [%{"brew" => "Deadly Brew"}],
              "graveyard" => [%{"gear" => "Adventuring Gear"}]
            },
            "bob" => %{
              "battlefield" => [%{"bob_cub" => "Bear Cub"}]
            }
          },
          "steps" => [
            %{"cast" => %{"card" => "brew"}},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{
                "alice" => %{"sacrifice" => ["cub"]},
                "bob" => %{"sacrifice" => ["bob_cub"]}
              }
            }
          ]
        })

      assert %{status: :fail, reason: msg} = res
      assert msg =~ "unanswered question: return for alice"
    end

    test "Finding 2: player_loses_life_unless_discards rejects plural subjects like 'Each player'",
         %{library: lib} do
      assert {:unsupported, _} =
               Templates.compile(
                 "Each player loses 5 life unless they discard a card.",
                 %{name: "Test", supertypes: [], types: [:sorcery]},
                 lib
               )

      assert {:ok, [%{effect: {:may_pay_cost, :triggering_player, [{:discard, :any, 1}], _}}]} =
               Templates.compile(
                 Preme.TestText.line!(:opponent_spell),
                 %{name: "Test", supertypes: [], types: [:enchantment]},
                 lib
               )
    end

    test "Finding 2 & 3: :choose_and_move iterates all players in APNAP order and honors min & prompt_reason",
         %{store: store} do
      {:ok, state, labels} =
        Setup.build(
          %{
            "setup" => %{
              "alice" => %{"graveyard" => [%{"a_cub" => "Bear Cub"}]},
              "bob" => %{"graveyard" => [%{"b_cub" => "Bear Cub"}]}
            }
          },
          store
        )

      view = Projection.omniscient(state)
      a_oid = Map.fetch!(view.entity_to_object, Map.fetch!(labels, "a_cub"))
      b_oid = Map.fetch!(view.entity_to_object, Map.fetch!(labels, "b_cub"))

      effect =
        {:choose_and_move, :each_player, :your_graveyard, :permanent_card, :hand,
         %{min: 1, max: 1, prompt_reason: :choose}}

      ctx = %{controller_id: :alice, source_object_id: nil, source_entity_id: nil}

      {:awaiting_input, :alice, %Prompt{kind: :choose_objects} = p1, state1, _} =
        VM.run(state, effect, ctx, nil)

      assert p1.options.min == 1
      assert p1.options.reason == :choose
      # Mandatory min: 1 must reject declining with [].
      assert {:error, :invalid_object_choice} =
               Engine.handle_action(state1, :alice, {:respond, []})

      # Alice answers, then Bob is prompted in APNAP order before simultaneous move.
      {:awaiting_input, :bob, %Prompt{kind: :choose_objects} = p2, state2, _} =
        Engine.handle_action(state1, :alice, {:respond, [a_oid]})

      assert p2.options.candidates == [b_oid]
      {:ok, final_state, _} = Engine.handle_action(state2, :bob, {:respond, [b_oid]})
      final_view = Projection.omniscient(final_state)
      a_new_oid = Map.fetch!(final_view.entity_to_object, Map.fetch!(labels, "a_cub"))
      b_new_oid = Map.fetch!(final_view.entity_to_object, Map.fetch!(labels, "b_cub"))
      assert final_view.objects[a_new_oid].zone == :hand
      assert final_view.objects[b_new_oid].zone == :hand
    end

    test "Finding 4: Ramos with 5 +1/+1 counters and no lands makes Ward payable (no false auto-decline)",
         %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{
              "battlefield" => [
                %{"ramos" => %{"card" => "Ramos, Dragon Engine", "counters" => %{"+1/+1" => 5}}},
                %{"mountain" => "Mountain"}
              ],
              "hand" => [%{"bolt" => "Burst Lightning"}]
            },
            "bob" => %{
              "battlefield" => [%{"ovika" => "Ovika, Enigma Goliath"}]
            }
          },
          "steps" => [
            %{"cast" => %{"card" => "bolt", "targets" => ["ovika"], "pay" => ["mountain"]}},
            %{"pass_until" => "stack_empty"}
          ]
        })

      assert %{status: :fail, reason: msg} = res
      assert msg =~ "unanswered question: pay_optional_cost for alice"
    end

    test "Finding 5: Projection.for_player projects :choose_objects candidates, :remove_counters, and strips source_entity_id",
         %{store: store} do
      {:ok, state, labels} =
        Setup.build(
          %{
            "setup" => %{
              "alice" => %{
                "hand" => [%{"cub" => "Bear Cub"}],
                "battlefield" => [
                  %{"lions" => %{"card" => "Savannah Lions", "counters" => %{"+1/+1" => 2}}}
                ]
              },
              "bob" => %{}
            }
          },
          store
        )

      oview = Projection.omniscient(state)
      cub_oid = Map.fetch!(oview.entity_to_object, Map.fetch!(labels, "cub"))
      lions_oid = Map.fetch!(oview.entity_to_object, Map.fetch!(labels, "lions"))

      # :choose_objects with :candidates
      p_choose = %Prompt{
        id: 1,
        player_id: :alice,
        kind: :choose_objects,
        message: "Choose",
        continuation: {Preme.Effects.VM, :handle_choose_and_move, %{}},
        options: %{candidates: [cub_oid], min: 0, max: 1, reason: :return, source_entity_id: 77}
      }

      v1 = Projection.for_player(%{state | pending_prompt: p_choose}, :alice)
      refute Map.has_key?(v1.pending_prompt.options, :source_entity_id)
      assert [%{object_id: ^cub_oid, name: "Bear Cub"}] = v1.pending_prompt.options.candidates
      refute Map.has_key?(hd(v1.pending_prompt.options.candidates), :entity_id)

      # :discard strips source_entity_id
      p_disc = %Prompt{
        id: 2,
        player_id: :alice,
        kind: :discard,
        message: "Discard",
        continuation: {Preme.Effects.VM, :handle_optional_discard_cost, %{}},
        options: %{hand: [cub_oid], count: 1, optional?: true, source_entity_id: 77}
      }

      v2 = Projection.for_player(%{state | pending_prompt: p_disc}, :alice)
      refute Map.has_key?(v2.pending_prompt.options, :source_entity_id)

      # :remove_counters projects candidate objects and strips source_entity_id
      p_rem = %Prompt{
        id: 3,
        player_id: :alice,
        kind: :remove_counters,
        message: "Remove counters",
        continuation: {Preme.Stack, :handle_pay_remove_counters, %{}},
        options: %{
          total: 1,
          source_entity_id: 77,
          candidates: [%{object_id: lions_oid, counters: %{"+1/+1" => 2}, available: 2}]
        }
      }

      v3 = Projection.for_player(%{state | pending_prompt: p_rem}, :alice)
      refute Map.has_key?(v3.pending_prompt.options, :source_entity_id)
      [cand] = v3.pending_prompt.options.candidates
      assert cand.object.name == "Savannah Lions"
      refute Map.has_key?(cand.object, :entity_id)
    end

    test "Finding 6: post-move inspection scopes only its single conditional sentence", %{
      library: lib
    } do
      assert {:ok, [%{effect: {:seq, [let_op, {:draw_cards, :controller, 1}]}}]} =
               Templates.compile(
                 "Exile target card from a graveyard. If it was a creature card, you gain 1 life. Draw a card.",
                 %{name: "Test", supertypes: [], types: [:sorcery]},
                 lib
               )

      assert {:let, :moved, {:move_zone, {:slot, :t1}, :exile, %{from: :graveyard}},
              {:if,
               {:moved_matches?, {:var, :moved}, {:and, [:card, {:type, :creature}]}, :before},
               {:change_life, :gain, :controller, 1}, nil}} = let_op
    end

    test "Finding 7: delayed return trigger does not track objects moved outside exile", %{
      store: store
    } do
      {:ok, state, labels} =
        Setup.build(
          %{
            "setup" => %{
              "alice" => %{
                "battlefield" => [%{"cub" => "Bear Cub"}],
                "graveyard" => [%{"lions" => "Savannah Lions"}]
              },
              "bob" => %{}
            }
          },
          store
        )

      oview = Projection.omniscient(state)
      cub_oid = Map.fetch!(oview.entity_to_object, Map.fetch!(labels, "cub"))
      lions_oid = Map.fetch!(oview.entity_to_object, Map.fetch!(labels, "lions"))

      # Moving `cub` to hand (hidden zone, not exile) must not register a delayed return trigger
      # expecting `tracked_zone: :exile`.
      let_op =
        {:let, :exiled, {:move_zone, {:slot, :t1}, :hand, %{}},
         {:create_delayed_trigger,
          %{
            event: {:step_begins, :end_step},
            tracked_var: :exiled,
            tracked_zone: :exile,
            expires: :never,
            once?: true,
            body: %{
              targets: [],
              effect:
                {:move_zone, {:tracked, 0}, :battlefield, %{from: :exile, controller: :owner}}
            }
          }}}

      ctx = %{
        controller_id: :alice,
        source_object_id: nil,
        source_entity_id: nil,
        targets: %{t1: [{:object, cub_oid}]}
      }

      {:ok, next_state, _evs} = VM.run(state, let_op, ctx, nil)

      assert next_state.delayed_triggers == []

      # Even if a delayed trigger already tracks an object, `from: :exile` prevents returning a
      # card currently in a graveyard.
      {:ok, after_return, _} =
        VM.run(
          state,
          {:move_zone, {:tracked, 0}, :battlefield, %{from: :exile, controller: :owner}},
          Map.put(ctx, :tracked_object_ids, [lions_oid]),
          nil
        )

      assert Projection.omniscient(after_return).objects[lions_oid].zone == :graveyard
    end

    test "Finding 8: Gate Colossus exposes :affinity in Characteristics.keywords", %{store: store} do
      res =
        run(store, %{
          "setup" => %{
            "alice" => %{"battlefield" => [%{"colossus" => "Gate Colossus"}]},
            "bob" => %{}
          },
          "steps" => [
            %{"expect" => %{"colossus" => %{"has" => ["affinity"]}}}
          ]
        })

      assert %{status: :pass} = res
    end
  end
end
