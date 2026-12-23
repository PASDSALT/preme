defmodule Preme.Batch9AuditFixesTest do
  @moduledoc """
  Regression tests for every finding from the Batch 9 audit (D1–D8, including all
  four parts of D8) plus related general-case invariants. Each test fails without
  its corresponding fix.
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.IR.Validator
  alias Preme.ManaCost
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.Runner
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.Subtypes
  alias Preme.Templates
  alias Preme.TestCardStore
  alias Preme.TurnHistory

  setup_all do
    store = TestCardStore.default!()
    {:ok, lib} = Templates.load()
    %{store: store, lib: lib}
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
    Runner.run_scenario(Map.put_new(scenario, "id", "b9-audit"), "b9_audit.yaml", store)
  end

  # ============================================================================
  # D1: :triggering_damage_amount & trigger-context referent gating
  # ============================================================================

  describe "D1: Validator gates :triggering_damage_amount and :spells_cast_before_this_turn" do
    test "Ageless Entity compiles with :triggering_life_amount while Quilled Greatwurm stays supported with :triggering_damage_amount",
         %{store: store} do
      {:ok, ageless} = CardStore.fetch_by_name(store, "Ageless Entity")
      assert ageless.supported?

      assert Enum.any?(ageless.abilities, fn ab ->
               ab.kind == :triggered and ab.event == :life_gained and
                 ab.effect == {:modify_counters, :add, :self, "+1/+1", :triggering_life_amount}
             end)

      {:ok, wurm} = CardStore.fetch_by_name(store, "Quilled Greatwurm")
      assert wurm.supported?
    end

    test "rejects :triggering_damage_amount outside combat-damage triggers" do
      effect = {:modify_counters, :add, :self, "+1/+1", :triggering_damage_amount}

      for bad_event <- [:life_gained, :dies, :enters_battlefield, :attacks, :cast_spell] do
        filter =
          case bad_event do
            :life_gained -> :controller
            :cast_spell -> :any
            _ -> :self
          end

        ab = %{
          id: {:line, 1},
          line: 1,
          kind: :triggered,
          event: bad_event,
          filter: filter,
          effect: effect,
          targets: [],
          source_zones: [:battlefield]
        }

        assert {:error, {:invalid_triggering_damage_amount_context, _}} =
                 Validator.validate_ability(ab)
      end

      # Non-trigger abilities must also reject :triggering_damage_amount
      assert {:error, {:invalid_triggering_damage_amount_context, _}} =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :spell,
                 targets: [],
                 effect: effect
               })

      assert {:error, {:invalid_triggering_damage_amount_context, _}} =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :activated,
                 cost: [:tap],
                 targets: [],
                 effect: effect,
                 source_zones: [:battlefield]
               })

      assert {:error, {:invalid_triggering_damage_amount_context, _}} =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :cost_reduction,
                 amount: :triggering_damage_amount
               })

      assert {:error, {:invalid_triggering_damage_amount_context, _}} =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :static,
                 filter: :self,
                 modifications: [{:layer7a, {:set_pt_cda, :triggering_damage_amount}}],
                 source_zones: [:battlefield]
               })

      # Combat-damage triggers remain accepted
      for ok_event <- [{:damage, {:combat, :any}}, {:damage, {:combat, :player}}] do
        ab = %{
          id: {:line, 1},
          line: 1,
          kind: :triggered,
          event: ok_event,
          filter: :self,
          effect: effect,
          targets: [],
          source_zones: [:battlefield]
        }

        assert :ok = Validator.validate_ability(ab)
      end
    end

    test "general case: rejects :spells_cast_before_this_turn outside :cast_spell triggers" do
      expr = {:spells_cast_before_this_turn, :controller, {:type, :instant}}
      effect = {:modify_counters, :add, :self, "+1/+1", expr}

      assert {:error, {:invalid_spells_cast_before_context, _}} =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :triggered,
                 event: :dies,
                 filter: :self,
                 effect: effect,
                 targets: [],
                 source_zones: [:battlefield]
               })

      assert {:error, {:invalid_spells_cast_before_context, _}} =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :spell,
                 targets: [],
                 effect: effect
               })

      assert :ok =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :triggered,
                 event: :cast_spell,
                 filter: :any,
                 effect: effect,
                 targets: [],
                 source_zones: [:battlefield]
               })
    end
  end

  # ============================================================================
  # D2: Characteristics.source_zones/1 (CR 113.6m)
  # ============================================================================

  describe "D2: Characteristics.source_zones/1 honors CR 113.6m for :dies and activated costs" do
    test "classifies non-self :dies graveyard return triggers as [:graveyard], not [:battlefield]" do
      return_op =
        {:may_pay_cost, :controller, [{:mana, %{B: 1}}],
         %{if_paid: {:move_zone, :self, :battlefield, %{from: :graveyard}}, if_not_paid: nil}}

      other_dies = %{
        kind: :triggered,
        event: :dies,
        filter: {:predicate, {:and, [:other, {:type, :creature}]}},
        effect: return_op,
        source_zones: [:battlefield]
      }

      assert Characteristics.source_zones(other_dies) == [:graveyard]

      # Self :dies trigger puts self into graveyard, so it functions on :battlefield
      self_dies = %{other_dies | filter: :self}
      assert Characteristics.source_zones(self_dies) == [:battlefield]

      # Aura enchanted-creature :dies trigger puts Aura into graveyard via SBA 704.5m -> :battlefield
      attached_dies = %{
        other_dies
        | filter: {:predicate, {:and, [:attached, {:type, :creature}]}}
      }

      assert Characteristics.source_zones(attached_dies, subtypes: ["Aura"]) == [:battlefield]
      # Non-Aura attached permanent (e.g. Equipment) does not go to graveyard on SBA -> :graveyard
      assert Characteristics.source_zones(attached_dies) == [:graveyard]

      # Aura enchanted-permanent :leaves_battlefield -> :battlefield
      attached_ltb = %{attached_dies | event: :leaves_battlefield}
      assert Characteristics.source_zones(attached_ltb, subtypes: ["Aura"]) == [:battlefield]
    end

    test "activated ability with prior {:sacrifice, :self} cost stays [:battlefield]" do
      return_from_gy = {:move_zone, :self, :battlefield, %{from: :graveyard}}

      sac_then_return = %{
        kind: :activated,
        cost: [{:sacrifice, :self}],
        effect: return_from_gy,
        source_zones: [:battlefield]
      }

      assert Characteristics.source_zones(sac_then_return) == [:battlefield]

      mana_return = %{
        kind: :activated,
        cost: [{:mana, %{B: 1}}],
        effect: return_from_gy,
        source_zones: [:battlefield]
      }

      assert Characteristics.source_zones(mana_return) == [:graveyard]
    end

    test "non-self :dies graveyard trigger fires from graveyard and not from battlefield",
         %{store: store} do
      recurs = %CardDefinition{
        oracle_id: "test-d2-graveyard-trigger",
        name: "Graveyard Returner",
        layout: :normal,
        mana_cost: parse_mana!("{1}{B}"),
        mana_value: 2,
        types: [:creature],
        subtypes: ["Zombie"],
        colors: [:black],
        power: 2,
        toughness: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :triggered,
            event: :dies,
            filter: {:predicate, {:and, [:other, {:type, :creature}]}},
            effect: {:move_zone, :self, :battlefield, %{from: :graveyard}},
            targets: [],
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Graveyard Returner", recurs)

      # Case 1: In graveyard when another creature dies -> triggers and returns!
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"fodder" => "Bear Cub"}],
              "graveyard" => [%{"ret" => "Graveyard Returner"}]
            },
            "bob" => %{}
          },
          store
        )

      fodder_oid = obj_id_for(state, labels, "fodder")

      {state, _} =
        EventPipeline.apply_event(state, %Events.DestroyPermanent{object_id: fodder_oid})

      assert length(state.pending_triggers) == 1

      # Case 2: On battlefield when another creature dies -> must NOT trigger!
      {state_bf, labels_bf} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"fodder" => "Bear Cub"}, %{"ret" => "Graveyard Returner"}]
            },
            "bob" => %{}
          },
          store
        )

      fodder_bf = obj_id_for(state_bf, labels_bf, "fodder")

      {state_bf, _} =
        EventPipeline.apply_event(state_bf, %Events.DestroyPermanent{object_id: fodder_bf})

      assert state_bf.pending_triggers == []
    end
  end

  # ============================================================================
  # D3: Stack.activate_mana_ability/4 timing & {:sacrifice, pred, count} costs
  # ============================================================================

  describe "D3: Stack.activate_mana_ability/4 enforces timing and interactive sacrifice costs" do
    test "enforces sorcery and instant timing on mana abilities (CR 602.5d-e / CR 605.3a)",
         %{store: store} do
      sorcery_rock = %CardDefinition{
        oracle_id: "test-d3-sorcery-mana",
        name: "Sorcery Mana Rock",
        layout: :normal,
        mana_cost: parse_mana!("{0}"),
        mana_value: 0,
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [:tap],
            effect: {:add_mana, %{G: 2}, 1},
            targets: [],
            timing: :sorcery,
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Sorcery Mana Rock", sorcery_rock)

      # Rejected during combat
      {combat_state, labels} =
        build_state(
          %{
            "turn" => %{"active" => "alice", "step" => "beginning_of_combat"},
            "alice" => %{"battlefield" => [%{"rock" => "Sorcery Mana Rock"}]},
            "bob" => %{}
          },
          store
        )

      rock_oid = obj_id_for(combat_state, labels, "rock")

      assert {:error, :sorcery_timing_not_main_phase} =
               Engine.handle_action(
                 combat_state,
                 :alice,
                 {:activate_mana_ability, rock_oid, {:line, 1}}
               )

      # Rejected while paying mana for a spell (no priority & spell on stack)
      {main_state, labels2} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"rock" => "Sorcery Mana Rock"}],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      rock2 = obj_id_for(main_state, labels2, "rock")
      cub2 = obj_id_for(main_state, labels2, "cub")

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, paying_state, _} =
        Engine.handle_action(main_state, :alice, {:cast_spell, cub2})

      assert {:error, :sorcery_timing_requires_priority} =
               Engine.handle_action(
                 paying_state,
                 :alice,
                 {:activate_mana_ability, rock2, {:line, 1}}
               )

      # Accepted with priority in main phase on empty stack
      assert {:ok, after_mana, _} =
               Engine.handle_action(
                 main_state,
                 :alice,
                 {:activate_mana_ability, rock2, {:line, 1}}
               )

      assert Projection.omniscient(after_mana).players[:alice].mana_pool == %{G: 2}
    end

    test "prompts :pay_cost_objects and sacrifices chosen creature for sacrifice mana ability",
         %{store: store} do
      altar = %CardDefinition{
        oracle_id: "test-d3-sac-altar",
        name: "Sacrifice Mana Altar",
        layout: :normal,
        mana_cost: parse_mana!("{3}"),
        mana_value: 3,
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [{:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1}],
            effect: {:add_mana, %{C: 2}, 1},
            targets: [],
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Sacrifice Mana Altar", altar)

      # Unpayable with no creatures
      {empty_state, elabels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"altar" => "Sacrifice Mana Altar"}]},
            "bob" => %{}
          },
          store
        )

      altar_empty = obj_id_for(empty_state, elabels, "altar")

      assert {:error, :unpayable_cost} =
               Engine.handle_action(
                 empty_state,
                 :alice,
                 {:activate_mana_ability, altar_empty, {:line, 1}}
               )

      # With a creature: prompts :pay_cost_objects, supports :cancel, then sacrifices & adds {C}{C}
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"altar" => "Sacrifice Mana Altar"},
                %{"cub" => "Bear Cub"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      altar_oid = obj_id_for(state, labels, "altar")
      cub_oid = obj_id_for(state, labels, "cub")

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects} = pr, waiting_state, _} =
               Engine.handle_action(
                 state,
                 :alice,
                 {:activate_mana_ability, altar_oid, {:line, 1}}
               )

      assert pr.options.cost_kind == :sacrifice
      assert pr.options.candidates == [cub_oid]

      # Cancel rolls back cleanly
      assert {:ok, cancelled_state, _} =
               Engine.handle_action(waiting_state, :alice, {:respond, :cancel})

      assert cancelled_state.players[:alice].mana_pool == state.players[:alice].mana_pool
      assert Map.has_key?(cancelled_state.objects, cub_oid)

      # Re-activate and pay by sacrificing cub
      {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects}, waiting2, _} =
        Engine.handle_action(
          cancelled_state,
          :alice,
          {:activate_mana_ability, altar_oid, {:line, 1}}
        )

      assert {:ok, after_sac, _} =
               Engine.handle_action(waiting2, :alice, {:respond, [cub_oid]})

      view = Projection.omniscient(after_sac)
      assert view.players[:alice].mana_pool == %{C: 2}
      cub_new_oid = view.entity_to_object[labels["cub"]]
      assert view.objects[cub_new_oid].zone == :graveyard
    end
  end

  # ============================================================================
  # D4: CR 400.7j (Pre-War Formalwear) & CR 303.4f/g (Screams from Within)
  # ============================================================================

  describe "D4: CR 400.7j effect zone-change tracking and CR 303.4f/g non-spell Aura entry" do
    test "CR 400.7j: Pre-War Formalwear ETB returns creature and attaches to the new permanent",
         %{store: store} do
      {:ok, formalwear} = CardStore.fetch_by_name(store, "Pre-War Formalwear")
      assert formalwear.supported?

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "hand" => [%{"suit" => "Pre-War Formalwear"}],
              "graveyard" => [%{"cub" => "Bear Cub"}],
              "battlefield" => [
                %{"p1" => "Plains"},
                %{"p2" => "Plains"},
                %{"p3" => "Plains"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      suit_oid = obj_id_for(state, labels, "suit")
      cub_gy_oid = obj_id_for(state, labels, "cub")
      p1 = obj_id_for(state, labels, "p1")
      p2 = obj_id_for(state, labels, "p2")
      p3 = obj_id_for(state, labels, "p3")

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s, _} =
        Engine.handle_action(state, :alice, {:cast_spell, suit_oid})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s, _} =
        Engine.handle_action(s, :alice, {:activate_mana_ability, p1, {:intrinsic_mana, "Plains"}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s, _} =
        Engine.handle_action(s, :alice, {:activate_mana_ability, p2, {:intrinsic_mana, "Plains"}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s, _} =
        Engine.handle_action(s, :alice, {:activate_mana_ability, p3, {:intrinsic_mana, "Plains"}})

      {:ok, s, _} = Engine.handle_action(s, :alice, {:respond, :auto_pay})

      # Resolve Pre-War Formalwear spell -> enters battlefield -> ETB trigger asks target
      {:ok, s, _} = Engine.handle_action(s, :alice, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, s, _} =
        Engine.handle_action(s, :bob, :pass_priority)

      {:ok, s, _} = Engine.handle_action(s, :alice, {:respond, [{:object, cub_gy_oid}]})

      # Resolve ETB trigger -> returns Bear Cub to battlefield AND attaches Pre-War Formalwear to it
      {:ok, s, _} = Engine.handle_action(s, :alice, :pass_priority)
      {:ok, s, _} = Engine.handle_action(s, :bob, :pass_priority)

      view = Projection.omniscient(s)
      suit_bf_oid = view.entity_to_object[labels["suit"]]
      cub_bf_oid = view.entity_to_object[labels["cub"]]

      assert view.objects[cub_bf_oid].zone == :battlefield
      assert view.objects[suit_bf_oid].zone == :battlefield
      assert view.objects[suit_bf_oid].attached_to == cub_bf_oid
      assert view.objects[cub_bf_oid].power == 4
      assert view.objects[cub_bf_oid].toughness == 4
      assert :vigilance in view.objects[cub_bf_oid].keywords
    end

    test "CR 303.4f & CR 303.4g: Screams from Within attaches to hexproof host or stays in graveyard when no creatures exist",
         %{store: store} do
      {:ok, screams} = CardStore.fetch_by_name(store, "Screams from Within")
      assert screams.supported?

      hex_creature = %CardDefinition{
        oracle_id: "test-d4-hexproof-bear-2",
        name: "Hexproof Bear",
        layout: :normal,
        mana_cost: parse_mana!("{1}{G}"),
        mana_value: 2,
        types: [:creature],
        subtypes: ["Bear"],
        colors: [:green],
        power: 3,
        toughness: 3,
        abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:hexproof]}],
        supported?: true
      }

      store = put_custom_card(store, "Hexproof Bear", hex_creature)

      # Case 1 (CR 303.4f): Opponent controls Hexproof Bear -> legal attachment target!
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"screams" => %{"card" => "Screams from Within", "attached_to" => "cub"}},
                %{"plains" => "Plains"}
              ]
            },
            "bob" => %{
              "battlefield" => [%{"hex" => "Hexproof Bear"}]
            }
          },
          store
        )

      cub_oid = obj_id_for(state, labels, "cub")
      plains_oid = obj_id_for(state, labels, "plains")
      hex_oid = obj_id_for(state, labels, "hex")

      {s, _} = EventPipeline.apply_event(state, %Events.DestroyPermanent{object_id: cub_oid})
      {:ok, s, _} = Preme.Turn.grant_priority_with_sba(s, :alice, [])

      # Screams from Within went to graveyard via SBA 704.5m and its trigger is on stack
      assert length(s.zones[:stack]) == 1

      {:ok, s, _} = Engine.handle_action(s, :alice, :pass_priority)

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_attach} = pr, s, _} =
               Engine.handle_action(s, :bob, :pass_priority)

      assert pr.options.legal_targets == [{:object, hex_oid}]
      # Projection strips internal aura_entity_id
      proj = Projection.for_player(s, :alice)
      refute Map.has_key?(proj.pending_prompt.options, :aura_entity_id)

      # Rejects illegal non-creature host (Plains)
      assert {:error, :illegal_attachment_target} =
               Engine.handle_action(s, :alice, {:respond, {:object, plains_oid}})

      # Accepts opponent's Hexproof Bear (CR 303.4f does not target!)
      assert {:ok, s, _} = Engine.handle_action(s, :alice, {:respond, {:object, hex_oid}})

      view = Projection.omniscient(s)
      screams_new = view.entity_to_object[labels["screams"]]
      assert view.objects[screams_new].zone == :battlefield
      assert view.objects[screams_new].attached_to == hex_oid
      assert view.objects[hex_oid].power == 2
      assert view.objects[hex_oid].toughness == 2

      # Case 2 (CR 303.4g): No creatures remain -> stays in graveyard without prompting!
      {state2, labels2} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"screams" => %{"card" => "Screams from Within", "attached_to" => "cub"}}
              ]
            },
            "bob" => %{}
          },
          store
        )

      cub2 = obj_id_for(state2, labels2, "cub")
      {s2, _} = EventPipeline.apply_event(state2, %Events.DestroyPermanent{object_id: cub2})
      {:ok, s2, _} = Preme.Turn.grant_priority_with_sba(s2, :alice, [])

      {:ok, s2, _} = Engine.handle_action(s2, :alice, :pass_priority)
      assert {:ok, s2, _} = Engine.handle_action(s2, :bob, :pass_priority)

      view2 = Projection.omniscient(s2)
      screams2_oid = view2.entity_to_object[labels2["screams"]]
      assert view2.objects[screams2_oid].zone == :graveyard
    end
  end

  # ============================================================================
  # D5: `casts` entries reject `as` and `with` in Preflight and StepExecutor
  # ============================================================================

  describe "D5: casts entries reject 'as' and 'with' in Preflight and StepExecutor" do
    test "Preflight blocks 'as' and 'with' in casts entries while allowing them on top-level cast",
         %{store: store} do
      for bad_key <- ["as", "with"] do
        bad_val = if bad_key == "as", do: "creature", else: "muldrotha"

        scenario = %{
          "setup" => %{"alice" => %{}, "bob" => %{}},
          "steps" => [
            %{
              "pass" => "alice",
              "choices" => %{
                "alice" => %{
                  "casts" => [%{"card" => "cub", bad_key => bad_val}]
                }
              }
            }
          ]
        }

        assert {:blocked, msg} = Preflight.check(scenario, store)
        assert msg =~ "unsupported casts key(s)"
        assert msg =~ bad_key
      end

      # Top-level cast still allows both "as" and "with"
      top_cast_scenario = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [%{"m" => "Muldrotha, the Gravetide"}],
            "graveyard" => [%{"cub" => "Bear Cub"}]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"cast" => %{"card" => "cub", "as" => "creature", "with" => "m"}}
        ]
      }

      assert :ok = Preflight.check(top_cast_scenario, store)
    end

    test "StepExecutor fails on unrecognized keys in casts entry even if Preflight is bypassed",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{"exile" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store
        )

      cub_oid = obj_id_for(state, labels, "cub")
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: :alice,
        kind: :choose_cast_from_exile,
        message: "Cast from exile",
        allow_mana_abilities?: false,
        options: %{cards: [cub_oid]},
        continuation: {Preme.Effects.VM, :handle_cast_from_objects, %{}}
      }

      waiting = %{state | priority_player_id: nil, pending_prompt: prompt}

      for bad_entry <- [
            %{"card" => "cub", "as" => "creature"},
            %{"card" => "cub", "with" => "src"}
          ] do
        assert {:fail, reason} =
                 StepExecutor.resolve_pending_prompt(
                   waiting,
                   labels,
                   %{"alice" => %{"casts" => [bad_entry]}}
                 )

        assert reason =~ "unsupported casts key(s)"
      end
    end
  end

  # ============================================================================
  # D6: optional_cost_payable?/3 handles {1}, {T} mana filters without double-counting
  # ============================================================================

  describe "D6: StepExecutor.optional_cost_payable?/3 handles Crystal Grotto filter lands accurately" do
    defmodule OptionalCostHelper do
      def finish(st, _arg, evs), do: {:ok, %{st | priority_player_id: :alice}, evs}
    end

    defp make_optional_red_prompt(state) do
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: :alice,
        kind: :pay_optional_cost,
        message: "You may pay {R}.",
        allow_mana_abilities?: true,
        options: %{
          cost: [{:mana, %{R: 1}}],
          mana_cost: %{R: 1},
          life_cost: 0,
          non_mana_payable?: true,
          pool: %{},
          reason: :optional_cost,
          stack_object_ids: []
        },
        continuation: {
          Preme.Effects.VM,
          :handle_pay_optional_cost,
          %{
            costs: [{:mana, %{R: 1}}],
            mana_cost: %{R: 1},
            life_cost: 0,
            stack_oids: [],
            frames: [],
            ctx: %{controller_id: :alice},
            env: %{},
            on_complete: {OptionalCostHelper, :finish, nil}
          }
        }
      }

      %{state | priority_player_id: nil, pending_prompt: prompt}
    end

    test "does NOT auto-decline {R} when player controls Plains + untapped Crystal Grotto",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"p" => "Plains"}, %{"grotto" => "Crystal Grotto"}]
            },
            "bob" => %{}
          },
          store
        )

      waiting = make_optional_red_prompt(state)

      # With no pay_cost answer, StepExecutor must NOT auto-decline (player CAN pay {R} via
      # tapping Plains for {W} and activating Crystal Grotto's {1}, {T}: Add any color!).
      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(waiting, labels, %{})
      assert reason =~ "unanswered question: pay_optional_cost"
    end

    test "auto-declines when neither a lone dual-ability land nor a lone filter can supply red",
         %{store: store} do
      # CR 605.3c, 701.26a. The land cannot filter itself or tap twice.
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"grotto" => "Crystal Grotto"}]
            },
            "bob" => %{}
          },
          store
        )

      waiting = make_optional_red_prompt(state)

      assert {:ok, _final} = StepExecutor.resolve_pending_prompt(waiting, labels, %{})

      # A D1 1-for-1 filter alone (Three Tree Mascot, no lands/pool) proves exact :cannot_pay
      # and DOES auto-decline.
      {st_mascot, lbl_mascot} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"mascot" => "Three Tree Mascot"}]
            },
            "bob" => %{}
          },
          store
        )

      waiting_mascot = make_optional_red_prompt(st_mascot)
      assert {:ok, _final} = StepExecutor.resolve_pending_prompt(waiting_mascot, lbl_mascot, %{})
    end

    test "DOES auto-decline {R} when Crystal Grotto is tapped alongside Plains", %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"p" => "Plains"},
                %{"grotto" => %{"card" => "Crystal Grotto", "tapped" => true}}
              ]
            },
            "bob" => %{}
          },
          store
        )

      waiting = make_optional_red_prompt(state)

      assert {:ok, _final} = StepExecutor.resolve_pending_prompt(waiting, labels, %{})
    end

    test "conservatively refuses to auto-decline when an unhandled activatable mana ability exists",
         %{store: store} do
      sac_red = %CardDefinition{
        oracle_id: "test-d6-sac-red",
        name: "Red Sacrifice Source",
        layout: :normal,
        mana_cost: parse_mana!("{1}"),
        mana_value: 1,
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [{:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1}],
            effect: {:add_mana, %{R: 1}, 1},
            targets: [],
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Red Sacrifice Source", sac_red)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"src" => "Red Sacrifice Source"}, %{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      waiting = make_optional_red_prompt(state)

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(waiting, labels, %{})
      assert reason =~ "unanswered question: pay_optional_cost"
    end
  end

  # ============================================================================
  # D7: cast_permission.additional_cost supports {:mana, cost}
  # ============================================================================

  describe "D7: Stack.build_cast_plans/5 routes mana in cast_permission.additional_cost to additional_mana" do
    test "casts a card from graveyard whose cast_permission carries {:mana, _} and non-mana additional costs",
         %{store: store} do
      gy_caster = %CardDefinition{
        oracle_id: "test-d7-gy-mana-perm",
        name: "Graveyard Mana Perm Creature",
        layout: :normal,
        mana_cost: parse_mana!("{G}"),
        mana_value: 1,
        types: [:creature],
        subtypes: ["Zombie"],
        colors: [:green],
        power: 2,
        toughness: 2,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :cast_permission,
            from: :your_graveyard,
            additional_cost: [{:mana, %{generic: 2}}, {:discard, :any, 1}]
          }
        ],
        supported?: true
      }

      assert :ok = Validator.validate_ability(hd(gy_caster.abilities))

      store = put_custom_card(store, "Graveyard Mana Perm Creature", gy_caster)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "hand" => [%{"fodder" => "Plains"}],
              "graveyard" => [%{"z" => "Graveyard Mana Perm Creature"}],
              "battlefield" => [
                %{"f1" => "Forest"},
                %{"f2" => "Forest"},
                %{"f3" => "Forest"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      z_oid = obj_id_for(state, labels, "z")
      fodder_oid = obj_id_for(state, labels, "fodder")
      f1 = obj_id_for(state, labels, "f1")
      f2 = obj_id_for(state, labels, "f2")
      f3 = obj_id_for(state, labels, "f3")

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = pr, s, _} =
               Engine.handle_action(state, :alice, {:cast_spell, z_oid})

      # Total mana cost must be base {G} + additional {2} = {2}{G}!
      assert pr.options.cost == %{generic: 2, G: 1}

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s, _} =
        Engine.handle_action(s, :alice, {:activate_mana_ability, f1, {:intrinsic_mana, "Forest"}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s, _} =
        Engine.handle_action(s, :alice, {:activate_mana_ability, f2, {:intrinsic_mana, "Forest"}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, s, _} =
        Engine.handle_action(s, :alice, {:activate_mana_ability, f3, {:intrinsic_mana, "Forest"}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects}, s, _} =
        Engine.handle_action(s, :alice, {:respond, :auto_pay})

      assert {:ok, s, _} = Engine.handle_action(s, :alice, {:respond, [fodder_oid]})
      assert length(s.zones[:stack]) == 1
      view = Projection.omniscient(s)
      fodder_new = view.entity_to_object[labels["fodder"]]
      assert view.objects[fodder_new].zone == :graveyard
    end
  end

  # ============================================================================
  # D8: All four parts
  # ============================================================================

  describe "D8(a): Projection and interchangeable_signature include must_attack? and cant_be_blocked_by" do
    test "two unlabeled identical creatures differing only by must_attack or cant_be_blocked_by are NOT interchangeable",
         %{store: store} do
      for rule_mod <- [
            {:rule, :must_attack},
            {:rule,
             {:cant_be_blocked_by,
              {:and, [:permanent, {:type, :creature}, {:stat_cmp, :power, :lte, 2}]}}}
          ] do
        {state, labels} =
          build_state(
            %{
              "alice" => %{
                "battlefield" => [
                  %{"card" => "Bear Cub", "count" => 2}
                ]
              },
              "bob" => %{}
            },
            store
          )

        [cub1, cub2] = state.zones[:battlefield]

        ce = %ContinuousEffect{
          id: nil,
          timestamp: nil,
          controller_id: :alice,
          source_object_id: cub1,
          source_name: "Test",
          duration: :until_end_of_turn,
          affected_object_ids: MapSet.new([cub1]),
          modifications: [rule_mod]
        }

        {state, _} =
          EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{effect: ce})

        view = Projection.omniscient(state)
        assert Map.has_key?(view.objects[cub1], :must_attack?)
        assert Map.has_key?(view.objects[cub1], :cant_be_blocked_by)

        # Prompt alice to sacrifice 1 of the 2 unlabeled Bear Cubs with no choice given:
        # because cub1 has a rule effect that cub2 lacks, they are NOT interchangeable!
        {prompt_id, state} = GameState.allocate_prompt_id(state)

        prompt = %Prompt{
          id: prompt_id,
          player_id: :alice,
          kind: :sacrifice_objects,
          message: "Sacrifice a creature",
          allow_mana_abilities?: false,
          options: %{candidates: [cub1, cub2], count: 1, min: 1, max: 1},
          continuation: {Preme.Effects.VM, :handle_sacrifice_objects, %{}}
        }

        waiting = %{state | priority_player_id: nil, pending_prompt: prompt}

        assert {:fail, reason} = StepExecutor.resolve_pending_prompt(waiting, labels, %{})

        assert reason =~ "unanswered question: sacrifice"
      end
    end
  end

  describe "D8(b): answer_choose_color rejects mixed-case color strings" do
    test "rejects 'Blue' and accepts lowercase 'blue' (SCENARIOS.md)", %{store: store} do
      bad_scenario = %{
        "setup" => %{
          "alice" => %{
            "hand" => [%{"mare" => "Diamond Mare"}],
            "battlefield" => [%{"p1" => "Plains"}, %{"p2" => "Plains"}]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"cast" => %{"card" => "mare"}},
          %{
            "pass_until" => "stack_empty",
            "choices" => %{"alice" => %{"color" => "Blue"}}
          }
        ]
      }

      assert %{status: :blocked} = run(store, bad_scenario)

      good_scenario = %{
        "setup" => %{
          "alice" => %{
            "hand" => [%{"mare" => "Diamond Mare"}],
            "battlefield" => [%{"p1" => "Plains"}, %{"p2" => "Plains"}]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"cast" => %{"card" => "mare"}},
          %{
            "pass_until" => "stack_empty",
            "choices" => %{"alice" => %{"color" => "blue"}}
          },
          %{"expect" => %{"mare" => %{"zone" => "battlefield"}}}
        ]
      }

      assert %{status: :pass} = run(store, good_scenario)
    end
  end

  describe "D8(c): Subtypes.singularize_permanent_subtype/1 handles invariant and irregular plurals" do
    test "handles invariant-plural and irregular-plural permanent subtypes", %{lib: lib} do
      for inv <- ["Plains", "Fish", "Brushwagg", "Equipment", "Merfolk", "Eldrazi"] do
        assert {:ok, ^inv} = Subtypes.singularize_permanent_subtype(inv)
      end

      assert {:ok, "Mouse"} = Subtypes.singularize_permanent_subtype("Mice")
      assert {:ok, "Ox"} = Subtypes.singularize_permanent_subtype("Oxen")
      assert {:ok, "Fungus"} = Subtypes.singularize_permanent_subtype("Fungi")
      assert {:ok, "Locus"} = Subtypes.singularize_permanent_subtype("Loci")

      # Rejects singular non-invariant subtypes, double plurals, spell subtypes, and garbage
      for bad <- [
            "Gate",
            "Elf",
            "Goblin",
            "Island",
            "Treasure",
            "Plainses",
            "Equipments",
            "Mouses",
            "Oxes",
            "Arcane",
            "Arcanes",
            "Frogses"
          ] do
        assert :error = Subtypes.singularize_permanent_subtype(bad), "expected :error for #{bad}"
      end

      # Compiles "Affinity for Plains" cleanly
      assert {:ok, [%{kind: :cost_reduction, affinity?: true}]} =
               Templates.compile(
                 "Affinity for Plains",
                 %{name: "Test Golem", supertypes: [], types: [:artifact, :creature]},
                 lib
               )
    end
  end

  describe "D8(d): Engine play_land supports explicit with: and prompts on overlapping permissions" do
    test "selects explicit with: permission or prompts :choose_play_permission when overlapping",
         %{store: store} do
      unrestricted_gy_lands = %CardDefinition{
        oracle_id: "test-d8d-crucible",
        name: "Crucible Proxy",
        layout: :normal,
        mana_cost: parse_mana!("{3}"),
        mana_value: 3,
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: {:player, :you},
            modifications: [
              {:rule,
               {:play_permission,
                %{
                  from: :your_graveyard,
                  allow_lands?: true,
                  filter: {:and, [:card, {:type, :land}]},
                  per_permanent_type_per_turn?: false,
                  mana_of_any_type?: false
                }}}
            ],
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Crucible Proxy", unrestricted_gy_lands)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"muldrotha" => "Muldrotha, the Gravetide"},
                %{"crucible" => "Crucible Proxy"}
              ],
              "graveyard" => [%{"gy_plains" => "Plains"}]
            },
            "bob" => %{}
          },
          store
        )

      muld_oid = obj_id_for(state, labels, "muldrotha")
      cruc_oid = obj_id_for(state, labels, "crucible")
      gy_plains = obj_id_for(state, labels, "gy_plains")

      # Without `with:`, overlapping permissions (one tracking per-type) pause with :choose_play_permission
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_play_permission} = pr, waiting, _} =
               Engine.handle_action(state, :alice, {:play_land, gy_plains})

      assert length(pr.options.permissions) == 2

      # Projection sanitizes internal source_entity_id
      proj = Projection.for_player(waiting, :alice)

      for p <- proj.pending_prompt.options.permissions do
        refute Map.has_key?(p, :source_entity_id)
      end

      # Choosing Crucible via prompt does NOT consume Muldrotha's :land slot
      assert {:ok, after_cruc_prompt, _} =
               Engine.handle_action(waiting, :alice, {:respond, {:with, cruc_oid}})

      refute TurnHistory.permission_type_used?(after_cruc_prompt.turn_history, muld_oid, :land)

      # Explicit `with: muld_oid` commits directly and consumes Muldrotha's :land slot
      assert {:ok, after_muld_with, _} =
               Engine.handle_action(state, :alice, {:play_land, gy_plains, %{with: muld_oid}})

      assert TurnHistory.permission_type_used?(after_muld_with.turn_history, muld_oid, :land)

      # Explicit `with: cruc_oid` commits directly and preserves Muldrotha's :land slot
      assert {:ok, after_cruc_with, _} =
               Engine.handle_action(state, :alice, {:play_land, gy_plains, %{with: cruc_oid}})

      refute TurnHistory.permission_type_used?(after_cruc_with.turn_history, muld_oid, :land)

      # Invalid `with:` source is rejected
      assert {:error, :invalid_play_permission_source} =
               Engine.handle_action(state, :alice, {:play_land, gy_plains, %{with: gy_plains}})
    end
  end

  # ============================================================================
  # Code Review Follow-Up Findings (1 – 8)
  # ============================================================================

  describe "Review Finding 1: Delayed-trigger bodies and {:create_emblem, ...} trigger-referent validation" do
    test "validates trigger referents on {:step_begins, :end_step} and :mana_spent delayed triggers" do
      # End-step delayed trigger rejects :triggering_damage_amount, :triggering_object, :spells_cast_before_this_turn
      for bad_body <- [
            {:modify_counters, :add, :self, "+1/+1", :triggering_damage_amount},
            {:destroy, :triggering_object},
            {:modify_counters, :add, :self, "+1/+1",
             {:spells_cast_before_this_turn, :controller, {:type, :instant}}}
          ] do
        ab = %{
          id: {:line, 1},
          line: 1,
          kind: :spell,
          targets: [],
          effect:
            {:let, :exiled, {:move_zone, :self, :exile, %{}},
             {:create_delayed_trigger,
              %{
                event: {:step_begins, :end_step},
                tracked_var: :exiled,
                tracked_zone: :exile,
                expires: :end_of_turn,
                body: %{effect: bad_body}
              }}}
        }

        assert {:error, _} = Validator.validate_ability(ab)
      end

      # :add_mana_tracked (:mana_spent) rejects :triggering_player and :spells_cast_before_this_turn
      for bad_tracked_body <- [
            {:draw_cards, :triggering_player, 1},
            {:modify_counters, :add, :self, "+1/+1",
             {:spells_cast_before_this_turn, :controller, {:type, :instant}}}
          ] do
        ab = %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          cost: [:tap],
          targets: [],
          source_zones: [:battlefield],
          effect:
            {:add_mana_tracked, %{R: 1}, 1,
             %{
               filter: {:type, :instant},
               expires: :end_of_turn,
               body: %{effect: bad_tracked_body}
             }}
        }

        assert {:error, _} = Validator.validate_ability(ab)
      end

      # :add_mana_tracked still accepts :triggering_object
      ok_tracked = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [:tap],
        targets: [],
        source_zones: [:battlefield],
        effect:
          {:add_mana_tracked, %{R: 1}, 1,
           %{
             filter: {:type, :instant},
             expires: :end_of_turn,
             body: %{effect: {:copy_spell, :triggering_object, %{new_targets?: true}}}
           }}
      }

      assert :ok = Validator.validate_ability(ok_tracked)
    end

    test "allows {:create_emblem, ...} carrying a triggered emblem with trigger referents inside a loyalty ability" do
      emblem_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: {:damage, {:combat, :any}},
        filter: {:predicate, {:and, [{:type, :creature}, {:controller, :you}]}},
        effect: {:modify_counters, :add, :triggering_object, "+1/+1", :triggering_damage_amount},
        targets: [],
        source_zones: [:command]
      }

      loyalty_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [{:loyalty, -5}],
        targets: [],
        effect: {:create_emblem, :controller, emblem_ab},
        source_zones: [:battlefield]
      }

      assert :ok = Validator.validate_ability(loyalty_ab)
    end
  end

  describe "Review Finding 3: optional_cost_payable? handles non-exclusive mana abilities on one permanent" do
    defmodule Review3Helper do
      def finish(st, _arg, evs), do: {:ok, %{st | priority_player_id: :alice}, evs}
    end

    defp make_optional_cost_prompt(state, mana_cost) do
      {prompt_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: prompt_id,
        player_id: :alice,
        kind: :pay_optional_cost,
        message: "Pay optional cost.",
        allow_mana_abilities?: true,
        options: %{
          cost: [{:mana, mana_cost}],
          mana_cost: mana_cost,
          life_cost: 0,
          non_mana_payable?: true,
          pool: %{},
          reason: :optional_cost,
          stack_object_ids: []
        },
        continuation:
          {Preme.Effects.VM, :handle_pay_optional_cost,
           %{
             costs: [{:mana, mana_cost}],
             mana_cost: mana_cost,
             life_cost: 0,
             stack_oids: [],
             frames: [],
             ctx: %{controller_id: :alice},
             env: %{},
             on_complete: {Review3Helper, :finish, nil}
           }}
      }

      %{state | priority_player_id: nil, pending_prompt: prompt}
    end

    test "permanent with {T}: Add {C} and {1}: Add {R} funds its own {1} (does not auto-decline {R})",
         %{store: store} do
      self_funder = %CardDefinition{
        oracle_id: "test-r3-self-funder",
        name: "Self Funding Filter",
        layout: :normal,
        mana_cost: parse_mana!("{2}"),
        mana_value: 2,
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [:tap],
            effect: {:add_mana, %{C: 1}, 1},
            targets: [],
            source_zones: [:battlefield]
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :activated,
            cost: [{:mana, %{generic: 1}}],
            effect: {:add_mana, %{R: 1}, 1},
            targets: [],
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Self Funding Filter", self_funder)

      {state, labels} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"f" => "Self Funding Filter"}]},
            "bob" => %{}
          },
          store
        )

      waiting = make_optional_cost_prompt(state, %{R: 1})
      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(waiting, labels, %{})
      assert reason =~ "unanswered question: pay_optional_cost"
    end

    test "permanent with both :tap mana ability and non-tap counter-removal mana ability is not mutually exclusive",
         %{store: store} do
      dual_source = %CardDefinition{
        oracle_id: "test-r3-dual-free",
        name: "Dual Free Mana",
        layout: :normal,
        mana_cost: parse_mana!("{2}"),
        mana_value: 2,
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [:tap],
            effect: {:add_mana, %{W: 1}, 1},
            targets: [],
            source_zones: [:battlefield]
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :activated,
            cost: [{:remove_counters, :self, "+1/+1", 1}],
            effect: {:add_mana, %{R: 1}, 1},
            targets: [],
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Dual Free Mana", dual_source)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"d" => %{"card" => "Dual Free Mana", "counters" => %{"+1/+1" => 1}}}
              ]
            },
            "bob" => %{}
          },
          store
        )

      waiting = make_optional_cost_prompt(state, %{W: 1, R: 1})
      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(waiting, labels, %{})
      assert reason =~ "unanswered question: pay_optional_cost"
    end
  end

  describe "Review Finding 4 & 5: :choose_and_move Aura entry, player hosts, and StepExecutor prompt handling" do
    defmodule Review4Helper do
      def finish(st, _arg, evs), do: {:ok, %{st | priority_player_id: :alice}, evs}
    end

    test ":choose_and_move to :battlefield runs CR 303.4f Aura attachment and StepExecutor auto-answers unique host",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"cub" => "Bear Cub"}],
              "graveyard" => [%{"pac" => "Pacifism"}]
            },
            "bob" => %{}
          },
          store
        )

      pac_oid = obj_id_for(state, labels, "pac")
      cub_oid = obj_id_for(state, labels, "cub")

      op =
        {:choose_and_move, :controller, :your_graveyard, {:type, :enchantment}, :battlefield,
         %{min: 1, max: 1}}

      {:awaiting_input, :alice, %Prompt{kind: :choose_objects}, s, _} =
        VM.run(
          state,
          op,
          %{controller_id: :alice},
          {Review4Helper, :finish, nil}
        )

      # Choosing Pacifism triggers CR 303.4f :choose_attach instead of entering unattached!
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_attach} = pr, waiting, _} =
               Engine.handle_action(s, :alice, {:respond, [pac_oid]})

      assert pr.options.legal_targets == [{:object, cub_oid}]

      # StepExecutor auto-answers the unique legal host (Finding 5)
      assert {:ok, final_state} = StepExecutor.resolve_pending_prompt(waiting, labels, %{})
      view = Projection.omniscient(final_state)
      pac_new = view.entity_to_object[labels["pac"]]
      assert view.objects[pac_new].zone == :battlefield
      assert view.objects[pac_new].attached_to == cub_oid
    end

    test "CR 303.4f supports Enchant player Auras and survives SBA 704.5m", %{store: store} do
      curse = %CardDefinition{
        oracle_id: "test-r4-enchant-player",
        name: "Test Curse",
        layout: :normal,
        mana_cost: parse_mana!("{1}{B}"),
        mana_value: 2,
        types: [:enchantment],
        subtypes: ["Aura"],
        colors: [:black],
        abilities: [%{id: {:line, 1}, line: 1, kind: :enchant, filter: :player}],
        supported?: true
      }

      store = put_custom_card(store, "Test Curse", curse)

      {state, labels} =
        build_state(
          %{
            "alice" => %{"graveyard" => [%{"c" => "Test Curse"}]},
            "bob" => %{}
          },
          store
        )

      c_oid = obj_id_for(state, labels, "c")

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_attach} = pr, waiting, _} =
               VM.run(
                 state,
                 {:move_zone, {:slot, :t1}, :battlefield, %{from: :graveyard}},
                 %{controller_id: :alice, targets: %{t1: [{:object, c_oid}]}},
                 {Review4Helper, :finish, nil}
               )

      assert {:player, :alice} in pr.options.legal_targets
      assert {:player, :bob} in pr.options.legal_targets

      assert {:ok, after_attach, _} =
               Engine.handle_action(waiting, :alice, {:respond, {:player, :bob}})

      {:ok, after_sba, _} = Preme.Turn.grant_priority_with_sba(after_attach, :alice, [])

      view = Projection.omniscient(after_sba)
      c_new = view.entity_to_object[labels["c"]]
      assert view.objects[c_new].zone == :battlefield
      assert view.objects[c_new].attached_to == {:player, :bob}
    end

    test "StepExecutor handles :choose_play_permission cleanly (fails unanswered when ambiguous)",
         %{store: store} do
      unrestricted_gy_lands = %CardDefinition{
        oracle_id: "test-r5-crucible",
        name: "Crucible Proxy R5",
        layout: :normal,
        mana_cost: parse_mana!("{3}"),
        mana_value: 3,
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: {:player, :you},
            modifications: [
              {:rule,
               {:play_permission,
                %{
                  from: :your_graveyard,
                  allow_lands?: true,
                  filter: {:and, [:card, {:type, :land}]},
                  per_permanent_type_per_turn?: false,
                  mana_of_any_type?: false
                }}}
            ],
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Crucible Proxy R5", unrestricted_gy_lands)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"m" => "Muldrotha, the Gravetide"},
                %{"c" => "Crucible Proxy R5"}
              ],
              "graveyard" => [%{"p" => "Plains"}]
            },
            "bob" => %{}
          },
          store
        )

      p_oid = obj_id_for(state, labels, "p")

      {:awaiting_input, :alice, %Prompt{kind: :choose_play_permission}, waiting, _} =
        Engine.handle_action(state, :alice, {:play_land, p_oid})

      assert {:fail, reason} = StepExecutor.resolve_pending_prompt(waiting, labels, %{})
      assert reason =~ "unanswered question: choose_play_permission"
    end
  end

  describe "Review Finding 6: CR 400.7f requires simultaneous batch or SBA 704.5m for Aura lookup" do
    test "does NOT find Aura destroyed in a separate sequential batch before SBAs, but DOES find simultaneous board-wipe Aura",
         %{store: store} do
      # Case 1: Enchanted Bear Cub dies in batch 1, then Screams from Within is destroyed in batch 2
      # (NOT simultaneous and NOT SBA 704.5m) -> CR 400.7f must NOT find Screams in graveyard!
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"screams" => %{"card" => "Screams from Within", "attached_to" => "cub"}}
              ]
            },
            "bob" => %{
              "battlefield" => [%{"other" => "Bear Cub"}]
            }
          },
          store
        )

      cub_oid = obj_id_for(state, labels, "cub")
      screams_oid = obj_id_for(state, labels, "screams")

      {s1, _} = EventPipeline.apply_event(state, %Events.DestroyPermanent{object_id: cub_oid})
      {s2, _} = EventPipeline.apply_event(s1, %Events.DestroyPermanent{object_id: screams_oid})
      {:ok, s3, _} = Preme.Turn.grant_priority_with_sba(s2, :alice, [])

      # Trigger resolves -> must NOT prompt :choose_attach or return Screams!
      {:ok, s4, _} = Engine.handle_action(s3, :alice, :pass_priority)
      assert {:ok, s5, _} = Engine.handle_action(s4, :bob, :pass_priority)
      view = Projection.omniscient(s5)
      screams_new = view.entity_to_object[labels["screams"]]
      assert view.objects[screams_new].zone == :graveyard

      # Case 2: Both destroyed simultaneously in one batch (e.g. Planar Cleansing) -> CR 400.7f DOES find it!
      {sb, lb} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"screams" => %{"card" => "Screams from Within", "attached_to" => "cub"}}
              ]
            },
            "bob" => %{
              "battlefield" => [%{"other" => "Bear Cub"}]
            }
          },
          store
        )

      cub_b = obj_id_for(sb, lb, "cub")
      screams_b = obj_id_for(sb, lb, "screams")
      other_b = obj_id_for(sb, lb, "other")

      {sb1, _} =
        EventPipeline.apply_all(sb, [
          %Events.DestroyPermanent{object_id: cub_b},
          %Events.DestroyPermanent{object_id: screams_b}
        ])

      {:ok, sb2, _} = Preme.Turn.grant_priority_with_sba(sb1, :alice, [])
      {:ok, sb3, _} = Engine.handle_action(sb2, :alice, :pass_priority)

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_attach} = pr, _sb4, _} =
               Engine.handle_action(sb3, :bob, :pass_priority)

      assert pr.options.legal_targets == [{:object, other_b}]
    end
  end

  describe "Review Finding 7: Characteristics.source_zones AST branching & Aura vs Equipment :attached" do
    test "sibling branch putting :self in graveyard does not suppress [:graveyard] in other branch" do
      return_op = {:move_zone, :self, :battlefield, %{from: :graveyard}}

      branch_if = %{
        kind: :activated,
        cost: [{:mana, %{B: 1}}],
        effect: {:if, :during_your_turn, {:sacrifice, :self}, return_op},
        source_zones: [:battlefield]
      }

      assert Characteristics.source_zones(branch_if) == [:graveyard]

      branch_may_pay = %{
        kind: :activated,
        cost: [{:mana, %{B: 1}}],
        effect:
          {:may_pay_cost, :controller, [{:mana, %{R: 1}}],
           %{if_paid: {:sacrifice, :self}, if_not_paid: return_op}},
        source_zones: [:battlefield]
      }

      assert Characteristics.source_zones(branch_may_pay) == [:graveyard]

      # Sequential sacrifice BEFORE return stays [:battlefield]
      seq_sac_then_return = %{
        kind: :activated,
        cost: [{:mana, %{B: 1}}],
        effect: {:seq, [{:sacrifice, :self}, return_op]},
        source_zones: [:battlefield]
      }

      assert Characteristics.source_zones(seq_sac_then_return) == [:battlefield]
    end

    test "CR 113.6m :attached exemption applies to Auras and NOT Equipment" do
      attached_dies = %{
        kind: :triggered,
        event: :dies,
        filter: {:predicate, {:and, [:attached, {:type, :creature}]}},
        effect: {:move_zone, :self, :battlefield, %{from: :graveyard}},
        source_zones: [:battlefield]
      }

      assert Characteristics.source_zones(attached_dies, subtypes: ["Aura"]) == [:battlefield]
      assert Characteristics.source_zones(attached_dies, subtypes: ["Equipment"]) == [:graveyard]
    end
  end

  describe "Review Finding 8: :choose_cast_plan prompt exposes additional_mana" do
    test "includes additional_mana on cast_permission plan entries", %{store: store} do
      gy_caster = %CardDefinition{
        oracle_id: "test-r8-gy-plan",
        name: "Graveyard Plan Creature",
        layout: :normal,
        mana_cost: parse_mana!("{G}"),
        mana_value: 1,
        types: [:creature],
        subtypes: ["Zombie"],
        colors: [:green],
        power: 2,
        toughness: 2,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :cast_permission,
            from: :your_graveyard,
            additional_cost: [{:mana, %{generic: 2}}]
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Graveyard Plan Creature", gy_caster)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"m" => "Muldrotha, the Gravetide"}],
              "graveyard" => [%{"z" => "Graveyard Plan Creature"}]
            },
            "bob" => %{}
          },
          store
        )

      z_oid = obj_id_for(state, labels, "z")

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_cast_plan} = pr, _waiting, _} =
               Engine.handle_action(state, :alice, {:cast_spell, z_oid})

      assert Enum.any?(pr.options.plans, &(&1.additional_mana == %{generic: 2}))
      assert Enum.any?(pr.options.plans, &(&1.additional_mana == %{}))
    end
  end
end
