defmodule Preme.Batch14AuditFixesTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.GameObject
  alias Preme.ManaPool
  alias Preme.Oracle.Runner
  alias Preme.Prompt
  alias Preme.Templates
  alias Preme.TestCardStore
  alias Preme.Turn
  alias Preme.Zones

  setup_all do
    {:ok, library} = Templates.load()
    store = TestCardStore.default!()
    %{library: library, store: store}
  end

  defp vanilla_creature(id, name, p \\ 2, t \\ 2) do
    %CardDefinition{
      oracle_id: id,
      name: name,
      layout: "normal",
      types: [:creature],
      subtypes: ["Elf"],
      colors: [:green],
      mana_cost: %{generic: 1, G: 1},
      mana_value: 2,
      power: p,
      toughness: t,
      supported?: true
    }
  end

  defp three_player_state(alice_bf, bob_bf, carol_bf, opts \\ []) do
    turn_order = Keyword.get(opts, :turn_order, [:alice, :bob, :carol])
    active = Keyword.get(opts, :active, hd(turn_order))

    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: turn_order,
        active_player_id: active,
        step: :precombat_main,
        players: %{
          alice: %{name: "Alice", life: 20, battlefield: alice_bf},
          bob: %{name: "Bob", life: 20, battlefield: bob_bf},
          carol: %{name: "Carol", life: 20, battlefield: carol_bf}
        }
      })

    {state, labels}
  end

  defp object_id_for_label(state, labels, label) do
    eid = Map.fetch!(labels, label)

    Enum.find_value(state.objects, fn
      {oid, %GameObject{entity_id: ^eid}} -> oid
      _ -> nil
    end)
  end

  defp add_layer2_control(state, target_oid, new_controller, eff_id \\ 9001) do
    eff = %ContinuousEffect{
      id: eff_id,
      source_object_id: nil,
      source_entity_id: nil,
      controller_id: new_controller,
      timestamp: state.counters.next_timestamp,
      duration: :permanent,
      affected_object_ids: MapSet.new([target_oid]),
      modifications: [{:layer2, {:set_controller, {:player, new_controller}}}]
    }

    %{
      state
      | continuous_effects: state.continuous_effects ++ [eff],
        counters: %{state.counters | next_timestamp: state.counters.next_timestamp + 1}
    }
  end

  describe "D1: Deferred sacrifice payments and choices track payer_id and check Characteristics" do
    test "may_pay_branch_players drops a conceding Layer-2 controller's sacrifice of another player's creature" do
      alice_cre = vanilla_creature("a1", "Alice Creature")
      carol_cre = vanilla_creature("c1", "Carol Creature")

      {state, labels} =
        three_player_state(
          [%{card_def: alice_cre, label: "a_cre"}],
          [],
          [%{card_def: carol_cre, label: "c_cre"}]
        )

      a_oid = object_id_for_label(state, labels, "a_cre")
      state = add_layer2_control(state, a_oid, :bob)
      assert {:ok, %{controller_id: :bob}} = Characteristics.get(state, a_oid)
      # Raw GameObject.controller_id is still :alice (owner), only Layer 2 gives Bob control.
      assert state.objects[a_oid].controller_id == :alice

      op =
        {:may_pay_cost, :each_opponent, [{:sacrifice, {:type, :creature}, 1}],
         %{if_paid: {:change_life, :gain, :controller, 5}, if_not_paid: nil}}

      # Bob is prompted first; Bob chooses to sacrifice Alice's stolen creature.
      assert {:awaiting_input, :bob, %Prompt{kind: :sacrifice_objects} = p_bob, st1, _} =
               VM.run(
                 state,
                 op,
                 %{controller_id: :alice},
                 {Preme.Turn, :grant_priority_with_sba, :alice}
               )

      assert a_oid in p_bob.options.candidates

      assert {:awaiting_input, :carol, %Prompt{kind: :sacrifice_objects}, st2, _} =
               Engine.handle_action(st1, :bob, {:respond, [a_oid]})

      # Bob concedes while Carol is prompted (CR 800.4a / CR 800.4f).
      assert {:awaiting_input, :carol, %Prompt{kind: :sacrifice_objects}, st3, _} =
               Engine.handle_action(st2, :bob, :concede)

      # Carol declines.
      assert {:ok, st4, _} = Engine.handle_action(st3, :carol, {:respond, []})

      # Bob's sacrifice must NOT execute, Alice's creature stays on battlefield, and if_paid must not run.
      assert Map.has_key?(st4.objects, a_oid)
      assert st4.objects[a_oid].zone == :battlefield
      assert st4.players[:alice].life == 20
      assert Zones.ids(st4, {:graveyard, :alice}) == []
    end

    test "may_pay_branch_players excludes a live payer from paid_list (and moves to unpaid_list) if their deferred sacrifice becomes invalid before execution" do
      alice_cre = vanilla_creature("a1", "Alice Creature")
      carol_cre = vanilla_creature("c1", "Carol Creature")

      {state, labels} =
        three_player_state(
          [%{card_def: alice_cre, label: "a_cre"}],
          [],
          [%{card_def: carol_cre, label: "c_cre"}]
        )

      a_oid = object_id_for_label(state, labels, "a_cre")
      state = add_layer2_control(state, a_oid, :bob)

      op =
        {:may_pay_cost, :each_opponent, [{:sacrifice, {:type, :creature}, 1}],
         %{
           if_paid: {:change_life, :gain, :controller, 5},
           if_not_paid: {:change_life, :lose, :controller, 3},
           bind_players?: true
         }}

      # Bob is prompted first and chooses to sacrifice Alice's stolen creature.
      assert {:awaiting_input, :bob, %Prompt{kind: :sacrifice_objects}, st1, _} =
               VM.run(
                 state,
                 op,
                 %{controller_id: :alice},
                 {Preme.Turn, :grant_priority_with_sba, :alice}
               )

      assert {:awaiting_input, :carol, %Prompt{kind: :sacrifice_objects}, st2, _} =
               Engine.handle_action(st1, :bob, {:respond, [a_oid]})

      # Bob stays live, but his Layer-2 control effect ends before execution (CR 701.21a / CR 118.3 / CR 118.12).
      st3 = %{st2 | continuous_effects: []}
      assert {:ok, %{controller_id: :alice}} = Characteristics.get(st3, a_oid)

      # Carol declines.
      assert {:ok, st4, _} = Engine.handle_action(st3, :carol, {:respond, []})

      # Alice's creature stays on battlefield, if_paid must NOT run (Alice still at 20 life),
      # and Bob (now in unpaid_list) and Carol both lose 3 life from if_not_paid.
      assert Map.has_key?(st4.objects, a_oid)
      assert st4.objects[a_oid].zone == :battlefield
      assert st4.players[:alice].life == 20
      assert st4.players[:bob].life == 17
      assert st4.players[:carol].life == 17
    end

    test "gather_sacrifice_choices drops a conceding Layer-2 controller's choice after control reverts" do
      alice_cre = vanilla_creature("a1", "Alice Creature")
      carol_cre = vanilla_creature("c1", "Carol Creature")

      {state, labels} =
        three_player_state(
          [%{card_def: alice_cre, label: "a_cre"}],
          [],
          [%{card_def: carol_cre, label: "c_cre"}]
        )

      a_oid = object_id_for_label(state, labels, "a_cre")
      c_oid = object_id_for_label(state, labels, "c_cre")
      state = add_layer2_control(state, a_oid, :bob)

      op = {:choose_and_sacrifice, :each_opponent, {:type, :creature}, 1}

      assert {:awaiting_input, :bob, %Prompt{kind: :sacrifice_objects}, st1, _} =
               VM.run(
                 state,
                 op,
                 %{controller_id: :alice},
                 {Preme.Turn, :grant_priority_with_sba, :alice}
               )

      assert {:awaiting_input, :carol, %Prompt{kind: :sacrifice_objects}, st2, _} =
               Engine.handle_action(st1, :bob, {:respond, [a_oid]})

      # Bob concedes and his Layer-2 control effect ends automatically (CR 800.4a), reverting control to Alice.
      assert {:awaiting_input, :carol, %Prompt{kind: :sacrifice_objects}, st3, _} =
               Engine.handle_action(st2, :bob, :concede)

      assert {:ok, %{controller_id: :alice}} = Characteristics.get(st3, a_oid)

      # Carol sacrifices her own creature.
      assert {:ok, st4, _} = Engine.handle_action(st3, :carol, {:respond, [c_oid]})

      # Alice's creature must NOT be sacrificed even though control reverted to a live player.
      assert Map.has_key?(st4.objects, a_oid)
      assert st4.objects[a_oid].zone == :battlefield
      assert Zones.ids(st4, {:graveyard, :alice}) == []
      # Carol's creature was sacrificed normally.
      refute Map.has_key?(st4.objects, c_oid)
      assert length(Zones.ids(st4, {:graveyard, :carol})) == 1
    end

    test "gather_sacrifice_choices still executes a later live player's sacrifice of a reverted permanent" do
      alice_cre = vanilla_creature("a1", "Alice Creature")
      carol_cre = vanilla_creature("c1", "Carol Creature")

      {state, labels} =
        three_player_state(
          [%{card_def: alice_cre, label: "a_cre"}],
          [],
          [%{card_def: carol_cre, label: "c_cre"}],
          turn_order: [:bob, :carol, :alice],
          active: :bob
        )

      a_oid = object_id_for_label(state, labels, "a_cre")
      c_oid = object_id_for_label(state, labels, "c_cre")
      state = add_layer2_control(state, a_oid, :bob)

      op = {:choose_and_sacrifice, :each_player, {:type, :creature}, 1}

      assert {:awaiting_input, :bob, %Prompt{kind: :sacrifice_objects}, st1, _} =
               VM.run(
                 state,
                 op,
                 %{controller_id: :bob},
                 {Preme.Turn, :grant_priority_with_sba, :carol}
               )

      # Bob chooses a_oid, then concedes and his Layer-2 effect ends before Carol answers.
      assert {:awaiting_input, :carol, %Prompt{kind: :sacrifice_objects}, st2, _} =
               Engine.handle_action(st1, :bob, {:respond, [a_oid]})

      assert {:awaiting_input, :carol, %Prompt{kind: :sacrifice_objects}, st3, _} =
               Engine.handle_action(st2, :bob, :concede)

      assert {:ok, %{controller_id: :alice}} = Characteristics.get(st3, a_oid)

      # Carol chooses c_oid; now Alice controls a_oid and is prompted to sacrifice.
      assert {:awaiting_input, :alice, %Prompt{kind: :sacrifice_objects} = p_alice, st4, _} =
               Engine.handle_action(st3, :carol, {:respond, [c_oid]})

      assert p_alice.options.candidates == [a_oid]

      assert {:ok, st5, _} = Engine.handle_action(st4, :alice, {:respond, [a_oid]})
      refute Map.has_key?(st5.objects, a_oid)
      assert length(Zones.ids(st5, {:graveyard, :alice})) == 1
    end

    test "gather_keep_per_type_choices drops a conceding Layer-2 controller's non-kept permanent after control reverts" do
      alice_cre = vanilla_creature("a1", "Alice Creature")
      bob_cre = vanilla_creature("b1", "Bob Creature")
      carol_cre = vanilla_creature("c1", "Carol Creature")

      {state, labels} =
        three_player_state(
          [%{card_def: alice_cre, label: "a_cre"}],
          [%{card_def: bob_cre, label: "b_cre"}],
          [%{card_def: carol_cre, label: "c_cre"}]
        )

      a_oid = object_id_for_label(state, labels, "a_cre")
      b_oid = object_id_for_label(state, labels, "b_cre")
      c_oid = object_id_for_label(state, labels, "c_cre")
      state = add_layer2_control(state, a_oid, :bob)

      op = {:choose_keep_per_type_and_sacrifice, :each_opponent}

      assert {:awaiting_input, :bob, %Prompt{kind: :choose_keep_per_type}, st1, _} =
               VM.run(
                 state,
                 op,
                 %{controller_id: :alice},
                 {Preme.Turn, :grant_priority_with_sba, :alice}
               )

      # Bob keeps b_oid, putting Alice's stolen a_oid into the deferred sacrifice list.
      assert {:awaiting_input, :carol, %Prompt{kind: :choose_keep_per_type}, st2, _} =
               Engine.handle_action(st1, :bob, {:respond, %{creature: b_oid}})

      # Bob concedes and his Layer-2 control effect ends (CR 800.4a).
      assert {:awaiting_input, :carol, %Prompt{kind: :choose_keep_per_type}, st3, _} =
               Engine.handle_action(st2, :bob, :concede)

      assert {:ok, %{controller_id: :alice}} = Characteristics.get(st3, a_oid)

      # Carol keeps c_oid.
      assert {:ok, st4, _} = Engine.handle_action(st3, :carol, {:respond, %{creature: c_oid}})

      # Alice's creature must remain on the battlefield, never sacrificed for Bob.
      assert Map.has_key?(st4.objects, a_oid)
      assert st4.objects[a_oid].zone == :battlefield
      assert Zones.ids(st4, {:graveyard, :alice}) == []
    end
  end

  describe "D2: optional cost anaphora" do
    test "rejects 'it' after optional discard or sacrifice cost instead of binding to :self or earlier target",
         %{library: lib} do
      cre_info = %{name: "Test Creature", types: [:creature], supertypes: []}

      assert {:unsupported, _} =
               Templates.compile(
                 "When Test Creature enters, you may discard a card. If you do, exile it.",
                 cre_info,
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile(
                 "When Test Creature enters, you may sacrifice another creature. If you do, exile it.",
                 cre_info,
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile(
                 "When Test Creature enters, target creature gets +1/+1 until end of turn. You may discard a card. If you do, exile it.",
                 cre_info,
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile(
                 "When Test Creature enters, target creature gets +1/+1 until end of turn. You may sacrifice a land. If you do, exile it.",
                 cre_info,
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile(
                 "When Test Creature enters, discard a card. Exile it.",
                 cre_info,
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile(
                 "When Test Creature enters, target creature gets +1/+1 until end of turn. Discard a card. Exile it.",
                 cre_info,
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile(
                 "When Test Creature enters, draw a card. Exile it.",
                 cre_info,
                 lib
               )
    end

    test "still compiles optional discard/sacrifice wrappers with explicit non-anaphoric bodies",
         %{library: lib} do
      cre_info = %{name: "Test Creature", types: [:creature], supertypes: []}

      assert {:ok, [ab]} =
               Templates.compile(
                 "When Test Creature enters, you may discard a card. If you do, draw a card.",
                 cre_info,
                 lib
               )

      assert {:may_pay_cost, :controller, [{:discard, :card, 1}],
              %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}} = ab.effect

      assert {:ok, [ab2]} =
               Templates.compile(
                 "When Test Creature enters, you may sacrifice another creature. If you do, draw a card.",
                 cre_info,
                 lib
               )

      assert {:may_pay_cost, :controller, [{:sacrifice, _, 1}],
              %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}} = ab2.effect
    end
  end

  describe "D3: activated ability anaphora" do
    test "rejects activated abilities where 'it' could refer to a sacrificed or tapped cost object or has no self antecedent",
         %{library: lib} do
      cre_info = %{name: "Test Permanent", types: [:creature], supertypes: []}

      assert {:unsupported, _} =
               Templates.compile("Sacrifice a creature: Exile it.", cre_info, lib)

      assert {:unsupported, _} =
               Templates.compile(
                 "{T}, Sacrifice a creature: It deals damage equal to its power to any target.",
                 cre_info,
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile(
                 "Tap two untapped Elves you control: Untap it.",
                 cre_info,
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile(
                 "Sacrifice Test Permanent, Sacrifice a creature: Exile it.",
                 cre_info,
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile("{T}: Untap it.", cre_info, lib)
    end

    test "still compiles activated abilities whose cost names {SELF} without introducing another object, or whose prior clause names {SELF}",
         %{library: lib} do
      cre_info = %{name: "Test Permanent", types: [:creature], supertypes: []}

      assert {:ok, [ab1]} =
               Templates.compile(
                 "{R}, Sacrifice Test Permanent: It deals damage equal to its power to target creature or planeswalker.",
                 cre_info,
                 lib
               )

      assert {:deal_damage_from, :self, {:slot, :t1}, {:object_stat, :power, :self}} = ab1.effect

      assert {:ok, [ab2]} =
               Templates.compile(
                 "Remove a +1/+1 counter from Test Permanent: It deals 1 damage to any target.",
                 cre_info,
                 lib
               )

      assert {:deal_damage_from, :self, {:slot, :t1}, 1} = ab2.effect

      assert {:ok, [ab3]} =
               Templates.compile(
                 "{3}: Tap Test Permanent. It gains indestructible until end of turn.",
                 cre_info,
                 lib
               )

      assert {:seq, [{:tap, :self}, {:register_effect, :continuous, %{target: :self}}]} =
               ab3.effect
    end
  end

  describe "D4: Oracle adapter handles :pay_cost_objects during explicit pay: mana source activation" do
    test "answers :pay_cost_objects from choices when activating a sacrifice-for-mana ability in pay:",
         %{store: store} do
      altar_def = %CardDefinition{
        oracle_id: "test-phyrexian-altar",
        name: "Test Mana Altar",
        layout: "normal",
        types: [:artifact],
        mana_cost: %{generic: 3},
        mana_value: 3,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            text: Preme.TestText.line!(:sacrifice_mana),
            cost: [{:sacrifice, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, 1}],
            effect: {:add_mana_choice, [:W, :U, :B, :R, :G], 1},
            targets: [],
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store_with_altar = CardStore.put(store, altar_def)

      scenario = %{
        "id" => "d4_altar_pay_explicit_choice",
        "setup" => %{
          "turn" => %{"active" => "alice", "step" => "precombat_main"},
          "alice" => %{
            "battlefield" => [
              %{"altar" => "Test Mana Altar"},
              %{"cub_a" => "Bear Cub"},
              %{"cub_b" => "Bear Cub"},
              %{"forest" => "Forest"}
            ],
            "hand" => [%{"cub_hand" => "Bear Cub"}]
          },
          "bob" => %{}
        },
        "steps" => [
          %{
            "cast" => %{
              "card" => "cub_hand",
              "pay" => [%{"ability" => "altar", "line" => 1}, "forest"]
            },
            "choices" => %{
              "alice" => %{"sacrifice" => ["cub_a"]}
            }
          },
          %{
            "expect" => %{
              "stack" => [%{"spell" => "cub_hand"}],
              "alice" => %{
                "graveyard" => %{"includes" => ["cub_a"]},
                "battlefield" => %{"includes" => ["cub_b", "altar"]}
              }
            }
          }
        ]
      }

      assert %{status: :pass} = Runner.run_scenario(scenario, "d4_test.yaml", store_with_altar)
    end

    test "fails cleanly (no CaseClauseError) when :pay_cost_objects in pay: is unanswered with multiple distinct candidates",
         %{store: store} do
      altar_def = %CardDefinition{
        oracle_id: "test-ashnod-altar",
        name: "Test Colorless Altar",
        layout: "normal",
        types: [:artifact],
        mana_cost: %{generic: 3},
        mana_value: 3,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            text: "Sacrifice a creature: Add {C}{C}.",
            cost: [{:sacrifice, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, 1}],
            effect: {:add_mana, %{C: 2}, 1},
            targets: [],
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store_with_altar = CardStore.put(store, altar_def)

      scenario = %{
        "id" => "d4_altar_unanswered",
        "setup" => %{
          "turn" => %{"active" => "alice", "step" => "precombat_main"},
          "alice" => %{
            "battlefield" => [
              %{"altar" => "Test Colorless Altar"},
              %{"cub_a" => "Bear Cub"},
              %{"cub_b" => "Bear Cub"},
              %{"forest" => "Forest"}
            ],
            "hand" => [%{"cub_hand" => "Bear Cub"}]
          },
          "bob" => %{}
        },
        "steps" => [
          %{
            "cast" => %{
              "card" => "cub_hand",
              "pay" => [%{"ability" => "altar", "line" => 1}, "forest"]
            }
          }
        ]
      }

      assert %{status: :fail, reason: msg} =
               Runner.run_scenario(scenario, "d4_test.yaml", store_with_altar)

      assert msg =~ "unanswered pay_cost_objects (sacrifice)"
    end

    test "handles tap_objects mana ability in pay: and tests choices.illegal.choose",
         %{store: store} do
      druid_def = %CardDefinition{
        oracle_id: "test-heritage-druid",
        name: "Test Heritage Druid",
        layout: "normal",
        types: [:creature],
        subtypes: ["Elf", "Druid"],
        colors: [:green],
        mana_cost: %{G: 1},
        mana_value: 1,
        power: 1,
        toughness: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            text: "Tap two untapped Elves you control: Add {G}{G}.",
            cost: [
              {:tap_objects, {:and, [:permanent, {:subtype, "Elf"}, {:controller, :you}]}, 2}
            ],
            effect: {:add_mana, %{G: 2}, 1},
            targets: [],
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store_with_druid = CardStore.put(store, druid_def)

      scenario = %{
        "id" => "d4_druid_tap_objects_pay",
        "setup" => %{
          "turn" => %{"active" => "alice", "step" => "precombat_main"},
          "alice" => %{
            "battlefield" => [
              %{"druid" => "Test Heritage Druid"},
              %{"elf_a" => "Llanowar Elves"},
              %{"elf_b" => "Llanowar Elves"},
              %{"cub" => "Bear Cub"}
            ],
            "hand" => [%{"cub_hand" => "Bear Cub"}]
          },
          "bob" => %{}
        },
        "steps" => [
          %{
            "cast" => %{
              "card" => "cub_hand",
              "pay" => [%{"ability" => "druid", "line" => 1}]
            },
            "choices" => %{
              "alice" => %{
                "illegal" => %{"choose" => ["cub", "elf_a"]},
                "choose" => ["elf_a", "elf_b"]
              }
            }
          },
          %{
            "expect" => %{
              "stack" => [%{"spell" => "cub_hand"}],
              "elf_a" => %{"tapped" => true},
              "elf_b" => %{"tapped" => true},
              "druid" => %{"tapped" => false}
            }
          }
        ]
      }

      assert %{status: :pass} = Runner.run_scenario(scenario, "d4_test.yaml", store_with_druid)
    end
  end

  describe "D5: improper list validation" do
    test "handle_activate_pay_cost_objects rejects improper list" do
      sac_ab_def = %CardDefinition{
        oracle_id: "test-sac-ab",
        name: "Sac Engine",
        layout: "normal",
        types: [:artifact],
        mana_cost: %{generic: 1},
        mana_value: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            text: "Sacrifice a creature: Draw a card.",
            cost: [{:sacrifice, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, 1}],
            effect: {:draw_cards, :controller, 1},
            targets: [],
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      cre = vanilla_creature("c1", "Elf")

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob],
          active_player_id: :alice,
          step: :precombat_main,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [
                %{card_def: sac_ab_def, label: "engine"},
                %{card_def: cre, label: "elf"}
              ]
            },
            bob: %{name: "Bob", life: 20}
          }
        })

      eng_oid = object_id_for_label(state, labels, "engine")
      elf_oid = object_id_for_label(state, labels, "elf")

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects}, st1, _} =
               Engine.handle_action(state, :alice, {:activate_ability, eng_oid, {:line, 1}})

      assert {:error, :invalid_cost_objects} ==
               Engine.handle_action(st1, :alice, {:respond, [elf_oid | :bad]})
    end

    test "handle_mana_ability_pay_cost_objects rejects improper list" do
      altar_def = %CardDefinition{
        oracle_id: "test-mana-sac",
        name: "Mana Altar",
        layout: "normal",
        types: [:artifact],
        mana_cost: %{generic: 3},
        mana_value: 3,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            text: "Sacrifice a creature: Add {C}{C}.",
            cost: [{:sacrifice, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, 1}],
            effect: {:add_mana, %{C: 2}, 1},
            targets: [],
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      cre = vanilla_creature("c1", "Elf")

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob],
          active_player_id: :alice,
          step: :precombat_main,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [
                %{card_def: altar_def, label: "altar"},
                %{card_def: cre, label: "elf"}
              ]
            },
            bob: %{name: "Bob", life: 20}
          }
        })

      altar_oid = object_id_for_label(state, labels, "altar")
      elf_oid = object_id_for_label(state, labels, "elf")

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects}, st1, _} =
               Engine.handle_action(state, :alice, {:activate_ability, altar_oid, {:line, 1}})

      assert {:error, :invalid_cost_objects} ==
               Engine.handle_action(st1, :alice, {:respond, [elf_oid | :bad]})
    end

    test "all list-accepting prompt handlers (Stack, VM, LibraryActions, Turn, Combat, ManaPool) reject improper lists",
         %{store: store} do
      cre = vanilla_creature("c1", "Elf")
      {:ok, cub_def} = CardStore.fetch_by_name(store, "Bear Cub")
      {:ok, bolt_def} = CardStore.fetch_by_name(store, "Burst Lightning")

      spell_with_sac = %CardDefinition{
        oracle_id: "test-sac-spell",
        name: "Sac Spell",
        layout: "normal",
        types: [:sorcery],
        colors: [:black],
        mana_cost: %{B: 1},
        mana_value: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :additional_cost,
            cost: [{:sacrifice, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, 1}]
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :spell,
            text: "Draw a card.",
            effect: {:draw_cards, :controller, 1},
            targets: []
          }
        ],
        supported?: true
      }

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob],
          active_player_id: :alice,
          step: :precombat_main,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [%{card_def: cre, label: "elf", tapped: true}],
              hand: [%{card_def: spell_with_sac, label: "spell"}],
              graveyard: [%{card_def: cub_def, label: "gy_cub"}],
              library: [
                %{card_def: cub_def, label: "lib_cub"},
                %{card_def: bolt_def, label: "lib_bolt"}
              ]
            },
            bob: %{
              name: "Bob",
              life: 20,
              battlefield: [%{card_def: cub_def, label: "bob_cub"}]
            }
          }
        })

      elf_oid = object_id_for_label(state, labels, "elf")
      spell_oid = object_id_for_label(state, labels, "spell")
      gy_cub_oid = object_id_for_label(state, labels, "gy_cub")
      lib_cub_oid = object_id_for_label(state, labels, "lib_cub")
      bob_cub_oid = object_id_for_label(state, labels, "bob_cub")
      state = put_in(state.players[:alice].mana_pool, ManaPool.add(ManaPool.new(), :B, 1))

      # Stack.handle_pay_cost_objects
      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st_pay, _} =
               Engine.handle_action(state, :alice, {:cast_spell, spell_oid})

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects}, st_pco, _} =
               Engine.handle_action(st_pay, :alice, {:respond, %{pay: %{B: 1}}})

      assert {:error, :invalid_cost_objects} ==
               Engine.handle_action(st_pco, :alice, {:respond, [elf_oid | :bad]})

      # VM.handle_sacrifice_objects
      assert {:awaiting_input, :alice, %Prompt{kind: :sacrifice_objects}, st_sac, _} =
               VM.run(
                 state,
                 {:choose_and_sacrifice, :controller, {:type, :creature}, 1},
                 %{controller_id: :alice},
                 {Preme.Turn, :grant_priority_with_sba, :alice}
               )

      assert {:error, :invalid_sacrifice_choice} ==
               Engine.handle_action(st_sac, :alice, {:respond, [elf_oid | :bad]})

      # VM.handle_choose_and_untap
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_objects}, st_untap, _} =
               VM.run(
                 state,
                 {:choose_and_untap, :controller, {:type, :creature}, {:up_to, 1}},
                 %{controller_id: :alice},
                 {Preme.Turn, :grant_priority_with_sba, :alice}
               )

      assert {:error, :invalid_choose_objects} ==
               Engine.handle_action(st_untap, :alice, {:respond, [elf_oid | :bad]})

      # VM.handle_choose_and_move
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_objects}, st_move, _} =
               VM.run(
                 state,
                 {:choose_and_move, :controller, :your_graveyard, {:type, :creature}, :hand,
                  %{max: 1}},
                 %{controller_id: :alice},
                 {Preme.Turn, :grant_priority_with_sba, :alice}
               )

      assert {:error, :invalid_object_choice} ==
               Engine.handle_action(st_move, :alice, {:respond, [gy_cub_oid | :bad]})

      # VM.handle_new_targets
      assert {:error, {:invalid_new_targets, [{:object, ^elf_oid} | :bad]}} =
               VM.handle_new_targets(
                 state,
                 %Prompt{
                   id: 1,
                   player_id: :alice,
                   kind: :choose_new_targets,
                   message: "",
                   options: %{},
                   continuation: nil
                 },
                 [{:object, elf_oid} | :bad],
                 %{
                   copy: %{object_id: 999, stack_data: %{}},
                   slots: [%{slot_id: :t1, current: [{:object, bob_cub_oid}]}],
                   frames: [],
                   ctx: %{controller_id: :alice},
                   env: %{},
                   on_complete: {Preme.Turn, :grant_priority_with_sba, :alice}
                 }
               )

      # LibraryActions.handle_search_library
      assert {:awaiting_input, :alice, %Prompt{kind: :search_library}, st_search, _} =
               VM.run(
                 state,
                 {:search_library, :controller, {:type, :creature},
                  %{max: 1, destination: :hand, shuffle?: true}},
                 %{controller_id: :alice},
                 {Preme.Turn, :grant_priority_with_sba, :alice}
               )

      assert {:error, :invalid_search_choice} ==
               Engine.handle_action(st_search, :alice, {:respond, [lib_cub_oid | :bad]})

      # LibraryActions.handle_choose_objects (look_top_and_pick)
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_objects}, st_look, _} =
               VM.run(
                 state,
                 {:look_top_and_pick, :controller, 2, {:type, :creature},
                  %{max: 1, destination: :hand, rest_destination: :bottom}},
                 %{controller_id: :alice},
                 {Preme.Turn, :grant_priority_with_sba, :alice}
               )

      assert {:error, :invalid_object_choice} ==
               Engine.handle_action(st_look, :alice, {:respond, [lib_cub_oid | :bad]})

      # Combat.handle_declare_blockers (improper list in blocker assignment)
      {:ok, combat_st, combat_labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob],
          active_player_id: :alice,
          step: :beginning_of_combat,
          players: %{
            alice: %{name: "Alice", life: 20, battlefield: [%{card_def: cub_def, label: "atk"}]},
            bob: %{name: "Bob", life: 20, battlefield: [%{card_def: cub_def, label: "blk"}]}
          }
        })

      atk_oid = object_id_for_label(combat_st, combat_labels, "atk")
      blk_oid = object_id_for_label(combat_st, combat_labels, "blk")
      {:ok, combat_st, _} = Engine.handle_action(combat_st, :alice, :pass_priority)

      assert {:awaiting_input, :alice, %Prompt{kind: :declare_attackers}, st_atk, _} =
               Engine.handle_action(combat_st, :bob, :pass_priority)

      {:ok, st_atk2, _} =
        Engine.handle_action(st_atk, :alice, {:respond, %{atk_oid => {:player, :bob}}})

      {:ok, st_atk3, _} = Engine.handle_action(st_atk2, :alice, :pass_priority)

      assert {:awaiting_input, :bob, %Prompt{kind: :declare_blockers}, st_blk, _} =
               Engine.handle_action(st_atk3, :bob, :pass_priority)

      assert {:error, {:illegal_block_assignment, ^blk_oid, [^atk_oid | :bad]}} =
               Engine.handle_action(st_blk, :bob, {:respond, %{blk_oid => [atk_oid | :bad]}})

      # ManaPool.answer_tags
      assert {:error, :invalid_mana_tags} == ManaPool.answer_tags(%{tags: [:a | :b]})

      # Turn.handle_cleanup_discard
      assert {:error, :invalid_cleanup_discard} ==
               Turn.handle_cleanup_discard(state, nil, [spell_oid | :bad], %{count: 1})
    end
  end
end
