defmodule Preme.BatchWTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.IR.Eval
  alias Preme.IR.Validator
  alias Preme.Layers
  alias Preme.LKI
  alias Preme.Oracle.ChoicePool
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.Setup
  alias Preme.Oracle.TokenIndex
  alias Preme.Predicate
  alias Preme.Projection.Events, as: ProjectionEvents
  alias Preme.RuleEffects
  alias Preme.SpecialActions
  alias Preme.Stack
  alias Preme.Templates
  alias Preme.Templates.Slots
  alias Preme.TestCardStore
  alias Preme.TurnHistory

  setup_all do
    {:ok, library} = Templates.load()
    store = TestCardStore.default!()
    {:ok, token_index} = TokenIndex.load_default()
    %{library: library, store: store, token_index: token_index}
  end

  defp build_state(setup_map, store, token_index) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store, token_index)
    {state, labels}
  end

  defp live_oid(state, labels, label) do
    eid = Map.fetch!(labels, label)

    state.objects
    |> Enum.find_value(fn {oid, obj} -> if obj.entity_id == eid, do: oid end)
  end

  describe "CR 702.61: split second on the stack" do
    test "split_second_on_stack? detects spell with split second and blocks suspend special action",
         %{store: store, token_index: token_index} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"card" => "Mountain", "count" => 3}],
              "hand" => [%{"shock" => "Sudden Shock"}, %{"rift" => "Rift Bolt"}]
            },
            "bob" => %{}
          },
          store,
          token_index
        )

      refute Stack.split_second_on_stack?(state)

      shock_oid = live_oid(state, labels, "shock")
      rift_oid = live_oid(state, labels, "rift")

      # Move Sudden Shock onto stack directly to check stack predicate and suspend block
      shock_obj = Map.fetch!(state.objects, shock_oid)

      on_stack_state = %{
        state
        | objects: Map.put(state.objects, shock_oid, %{shock_obj | zone: :stack}),
          zones:
            state.zones
            |> Map.put(:stack, [shock_oid])
            |> Map.update!({:hand, :alice}, &List.delete(&1, shock_oid))
      }

      assert Stack.split_second_on_stack?(on_stack_state)
      assert {:error, :split_second} = Stack.ensure_no_split_second(on_stack_state)

      assert {:error, :split_second} =
               SpecialActions.perform(on_stack_state, :alice, rift_oid, :suspend, %{})
    end
  end

  describe "CR 508.1c: per-player and planeswalker attack restrictions" do
    test "RuleEffects.can_attack_target?/4 separates player vs planeswalker restrictions" do
      rules = %RuleEffects{
        special_rules: %RuleEffects.SpecialRules{
          cant_attack_player: %{10 => MapSet.new([:bob])},
          cant_attack_planeswalkers_of: %{11 => MapSet.new([:bob])}
        }
      }

      chars_map = %{
        20 => %Characteristics{controller_id: :bob, types: [:planeswalker]}
      }

      refute RuleEffects.can_attack_target?(rules, 10, {:player, :bob}, chars_map)
      assert RuleEffects.can_attack_target?(rules, 10, {:object, 20}, chars_map)
      assert RuleEffects.can_attack_target?(rules, 11, {:player, :bob}, chars_map)
      refute RuleEffects.can_attack_target?(rules, 11, {:object, 20}, chars_map)
    end
  end

  describe "CR 205.2a / CR 208.2a / CR 604.3: count_card_types and 1+* stats" do
    test "count_card_types counts distinct card types across multi-type cards and skips tokens",
         %{
           store: store,
           token_index: token_index
         } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "graveyard" => [%{"ire" => "Giant's Ire"}, %{"cub" => "Bear Cub"}]
            },
            "bob" => %{
              "graveyard" => [%{"bolt" => "Burst Lightning"}, %{"m1" => "Mountain"}]
            }
          },
          store,
          token_index
        )

      # Inject a synthetic token object into Alice's graveyard to verify kind == :card filtering.
      cub_oid = live_oid(state, labels, "cub")
      cub_obj = Map.fetch!(state.objects, cub_oid)

      token_obj = %{
        cub_obj
        | object_id: 9999,
          entity_id: 9999,
          kind: :token,
          base: %{cub_obj.base | types: [:artifact, :enchantment]}
      }

      state_with_tok = %{
        state
        | objects: Map.put(state.objects, 9999, token_obj),
          zones: Map.update!(state.zones, {:graveyard, :alice}, &[9999 | &1])
      }

      ctx = %{controller_id: :alice, source_object_id: cub_oid}

      # Alice's GY cards: Kindred Sorcery (2) + Creature (1) = 3; token artifact/enchantment ignored.
      assert {:ok, 3} =
               Eval.eval_int_checked(state_with_tok, {:count_card_types, :your_graveyard}, ctx)

      # Bob's GY cards: Instant (1) + Land (1) = 2.
      assert {:ok, 2} =
               Eval.eval_int_checked(
                 state_with_tok,
                 {:count_card_types, :opponents_graveyards},
                 ctx
               )

      # All graveyards: Kindred, Sorcery, Creature, Instant, Land = 5.
      assert {:ok, 5} =
               Eval.eval_int_checked(state_with_tok, {:count_card_types, :all_graveyards}, ctx)
    end

    test "Tarmogoyf compiles with 1+* toughness and evaluates CDA in off-battlefield zones", %{
      store: store,
      token_index: token_index
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "hand" => [%{"goyf" => "Tarmogoyf"}],
              "graveyard" => [%{"tarfire" => "Tarfire"}]
            },
            "bob" => %{}
          },
          store,
          token_index
        )

      goyf_oid = live_oid(state, labels, "goyf")
      {:ok, chars} = Characteristics.get(state, goyf_oid)

      # Tarfire is Kindred Instant -> 2 card types -> 2/3 in hand (CR 604.3).
      assert chars.power == 2
      assert chars.toughness == 3
    end
  end

  describe "CR 707.2–707.9d: copy_base and Layers.apply_copy_exceptions/3" do
    test "effective_copy_base honors battlefield zone and face-down precedence" do
      printed = %CardDefinition{
        oracle_id: "printed",
        name: "Clone",
        layout: "normal",
        types: [:creature]
      }

      copied = %CardDefinition{
        oracle_id: "copied",
        name: "Bear Cub",
        layout: "normal",
        types: [:creature]
      }

      bf_obj = %GameObject{
        object_id: 1,
        owner_id: :alice,
        controller_id: :alice,
        timestamp: 1,
        zone: :battlefield,
        face_down?: false,
        base: printed,
        meta: %GameObject.Meta{copy_base: copied}
      }

      fd_obj = %{bf_obj | face_down?: true}
      gy_obj = %{bf_obj | zone: {:graveyard, :alice}}

      assert GameObject.effective_copy_base(bf_obj).name == "Bear Cub"
      assert GameObject.effective_copy_base(fd_obj).name == "Clone"
      assert GameObject.effective_copy_base(gy_obj).name == "Clone"

      lki_bf = %LKI{
        object_id: 1,
        owner_id: :alice,
        controller_id: :alice,
        timestamp: 1,
        characteristics: %Characteristics{},
        zone: :battlefield,
        face_down?: false,
        base: printed,
        copy_base: copied
      }

      lki_gy = %{lki_bf | zone: {:graveyard, :alice}}
      assert LKI.effective_copy_base(lki_bf).name == "Bear Cub"
      assert LKI.effective_copy_base(lki_gy).name == "Clone"
    end

    test "apply_copy_exceptions keeps copiable P/T & CDAs on replace_types and strips P/T CDAs on set_pt",
         %{store: store, token_index: token_index} do
      cda_ability = %{
        id: {:line, 1},
        line: 1,
        kind: :static,
        filter: :self,
        modifications: [
          {:layer7a, {:set_pt_cda_pair, {:count_card_types, :all_graveyards}, 1}}
        ],
        source_zones: [:battlefield]
      }

      changeling_ab = %{
        id: {:line, 2},
        line: 2,
        kind: :keyword,
        keywords: [:changeling]
      }

      base = %CardDefinition{
        oracle_id: "goyf",
        name: "Tarmogoyf",
        layout: "normal",
        types: [:creature],
        subtypes: ["Lhurgoyf"],
        power: "*",
        toughness: "1+*",
        abilities: [cda_ability, changeling_ab]
      }

      # CR 707.9d: Replacing card types to [:artifact] without setting P/T or subtypes retains
      # P/T, P/T CDAs, and Changeling in copiable values; creature subtypes are pruned per CR 205.3d.
      artifact_copy = Layers.apply_copy_exceptions(base, %{replace_types: [:artifact]})
      assert artifact_copy.types == [:artifact]
      assert artifact_copy.subtypes == []
      assert artifact_copy.power == "*"
      assert artifact_copy.toughness == "1+*"
      assert artifact_copy.abilities == [cda_ability, changeling_ab]

      # On the battlefield, CR 208.3 / CR 205.3d suppress P/T and Changeling creature subtypes
      # on the noncreature artifact permanent.
      {base_st, _} = build_state(%{"alice" => %{}, "bob" => %{}}, store, token_index)

      obj = %GameObject{
        object_id: 9001,
        entity_id: 9001,
        owner_id: :alice,
        controller_id: :alice,
        zone: :battlefield,
        timestamp: 9001,
        base: base,
        meta: %GameObject.Meta{copy_base: artifact_copy}
      }

      state = %{
        base_st
        | objects: Map.put(base_st.objects, 9001, obj),
          zones: Map.update!(base_st.zones, :battlefield, &[9001 | &1])
      }

      chars = Characteristics.all(state)[9001]
      assert chars.types == [:artifact]
      assert chars.subtypes == []
      assert chars.power == nil
      assert chars.toughness == nil

      # CR 707.9d: Setting P/T strips P/T CDAs while keeping Changeling.
      fixed_pt_copy = Layers.apply_copy_exceptions(base, %{set_pt: {7, 7}})
      assert fixed_pt_copy.power == 7
      assert fixed_pt_copy.toughness == 7
      assert fixed_pt_copy.abilities == [changeling_ab]
    end
  end

  describe "CR 702.143a / D13: CardForetold projection redaction and TurnHistory investigate counts" do
    test "Projection.Events redacts CardForetold card identity for opponent and spectator", %{
      store: store,
      token_index: token_index
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "exile" => [%{"cub" => %{"card" => "Bear Cub", "face_down" => true}}]
            },
            "bob" => %{}
          },
          store,
          token_index
        )

      cub_oid = live_oid(state, labels, "cub")
      cub_eid = Map.fetch!(labels, "cub")

      ev = %Events.CardForetold{player_id: :alice, object_id: cub_oid, entity_id: cub_eid}

      [alice_ev] = ProjectionEvents.filter([ev], state, state, :alice)
      [bob_ev] = ProjectionEvents.filter([ev], state, state, :bob)
      [spec_ev] = ProjectionEvents.filter([ev], state, state, :spectator)

      assert alice_ev.type == :card_foretold
      assert alice_ev.player_id == :alice
      assert alice_ev.card != nil
      assert alice_ev.card.name == "Bear Cub"
      assert bob_ev.card == nil
      assert spec_ev.card == nil

      # Hidden BecomeRenowned emits card: nil matching Oracle.Checks and AddCounter/RemoveCounter
      renown_ev = %Events.BecomeRenowned{object_id: 999_999}

      assert [%{type: :become_renowned, card: nil}] =
               ProjectionEvents.filter([renown_ev], state, state, :bob)
    end

    test "TurnHistory tracks per-player investigate counts independently" do
      {1, history} = TurnHistory.record_investigate(%TurnHistory{}, :alice)
      {2, history} = TurnHistory.record_investigate(history, :alice)
      {1, _history} = TurnHistory.record_investigate(history, :bob)
    end
  end

  describe "IR.Validator and Slots Batch W coverage" do
    test "Validator accepts new Batch W IR nodes" do
      assert :ok =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :replacement,
                 pattern: {:put_counters_by, :opponent, :permanent_or_player, :any},
                 modification: :halve_floor,
                 source_zones: [:battlefield]
               })

      assert :ok =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :prevention,
                 pattern:
                   {:damage, %{source: {:color, :red}, recipient: :controller, combat: :any}},
                 modification: {:prevent_amount, 2},
                 source_zones: [:battlefield]
               })

      assert :ok =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :replacement,
                 event: :enters_battlefield,
                 applies_to: :self,
                 replace_with:
                   {:enter_as_copy, {:and, [:permanent, {:type, :creature}]}, %{}, nil}
               })

      assert :ok =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :spell,
                 targets: [],
                 effect: {:add_mana_choice, [:W, :U, :B, :R, :G], 2, %{any_combination?: true}}
               })

      assert :ok =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :triggered,
                 event: :sacrificed_batch,
                 filter: {:predicate, {:and, [:permanent, :token, {:subtype, "Blood"}]}},
                 sacrificer: :controller,
                 targets: [],
                 effect: {:draw_cards, :controller, 1},
                 source_zones: [:battlefield]
               })
    end

    test "Slots enforces strict capitalization on sentence_if_condition and distinguishes Clue vs Blood token",
         %{library: library} do
      assert {:ok,
              {:exists,
               {:objects_in, :battlefield,
                {:and, [:permanent, {:subtype, "Giant"}, {:controller, :you}]}}}} =
               Slots.parse_value(:sentence_if_condition, "If you control a Giant", %{})

      assert {:error, _} =
               Slots.parse_value(:sentence_if_condition, "if you control a Giant", %{})

      assert {:error, _} = Slots.parse_value(:sentence_if_condition, "If it was kicked", %{})

      assert {:ok, {:predicate, {:and, [:permanent, {:subtype, "Clue"}]}}} =
               Slots.parse_value(:sacrifice_trigger_filter, "a Clue", %{})

      assert {:ok, {:predicate, {:and, [:permanent, :token, {:subtype, "Blood"}]}}} =
               Slots.parse_value(:sacrifice_trigger_filter, "a Blood token", %{})

      assert {:ok, {:cmp, :gte, {:sum_stat, :power, _}, 8}} =
               Slots.parse_value(
                 :activation_condition,
                 "creatures you control have total power 8 or greater",
                 %{}
               )

      slot_ctx = %{library: library, keywords: library.keywords, subjects: library.subjects}

      assert {:ok, %{add_subtypes: ["Dragon"], add_keywords: [:flying]}} =
               Slots.parse_value(
                 :copy_exceptions,
                 "it's a Dragon in addition to its other types and it has flying.",
                 slot_ctx
               )
    end

    test "Black Tom Cassidy conditional-life mana ability stays classified as a mana ability", %{
      store: store
    } do
      card = Map.fetch!(store.by_name, "Black Tom Cassidy")
      assert card.supported?
      assert Enum.any?(card.abilities, &Characteristics.mana_ability?/1)
    end

    test "Predicate handles stack-ability can_match_stack? and controller player matching" do
      assert Predicate.can_match_stack?(:activated_ability)
      assert Predicate.can_match_stack?(:triggered_ability)
      assert Predicate.matches_player?(:alice, :controller, %{controller_id: :alice})
      refute Predicate.matches_player?(:bob, :controller, %{controller_id: :alice})
    end
  end

  describe "Oracle adapter 2026-12-07 format additions" do
    test "ChoicePool.pop_legal_choose/2 consumes sequential each lists and exhausts cleanly" do
      pool =
        ChoicePool.new(%{
          "alice" => %{
            "choose" => %{"each" => [["isamaru"], ["clone"]]},
            "mana" => ["R", "G"]
          }
        })

      assert {:ok, ["isamaru"], pool} = ChoicePool.pop_legal_choose(pool, :alice)
      assert {:ok, ["clone"], pool} = ChoicePool.pop_legal_choose(pool, :alice)
      assert :exhausted = ChoicePool.pop_legal_choose(pool, :alice)
      assert {:ok, ["R", "G"], pool} = ChoicePool.pop_legal(pool, :alice, "mana")
      assert :ok = ChoicePool.check_all_used(pool)
    end

    test "Preflight accepts choose.each, choices.mana, and activate.mana lists, and refuses illegal.choose.each",
         %{store: store} do
      valid_scenario = %{
        "id" => "test-valid",
        "setup" => %{
          "alice" => %{"battlefield" => [%{"p1" => "Plains"}]},
          "bob" => %{}
        },
        "steps" => [
          %{
            "pass" => "alice",
            "choices" => %{
              "alice" => %{
                "choose" => %{"each" => [["p1"], []]},
                "mana" => ["R", "G"],
                "illegal" => %{"mana" => ["R", "C"]}
              }
            }
          },
          %{"activate" => %{"card" => "p1", "line" => 1, "mana" => ["W", "U"]}}
        ]
      }

      assert :ok = Preflight.check(valid_scenario, store)

      bad_illegal_each = %{
        "id" => "test-bad-illegal-each",
        "setup" => %{"alice" => %{}, "bob" => %{}},
        "steps" => [
          %{
            "pass" => "alice",
            "choices" => %{
              "alice" => %{
                "illegal" => %{"choose" => %{"each" => [["a"], ["b"]]}}
              }
            }
          }
        ]
      }

      assert {:blocked, _} = Preflight.check(bad_illegal_each, store)
    end
  end
end
