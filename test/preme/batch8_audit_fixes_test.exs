defmodule Preme.Batch8AuditFixesTest do
  @moduledoc """
  Regression unit tests for Batch 8 Audit Findings C1 and C3–C12
  (C2 is tested directly in `test/preme/batch8_test.exs`).
  """

  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.CostModifiers
  alias Preme.Engine
  alias Preme.IR.Validator
  alias Preme.Layers
  alias Preme.Layers.DependencySolver
  alias Preme.ManaCost
  alias Preme.Oracle.StepExecutor
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.TargetSpec
  alias Preme.Templates.Loader
  alias Preme.TestCardStore
  alias Preme.Turn

  defp basic_land_def(subtype) do
    %CardDefinition{
      oracle_id: "audit-land-#{subtype}",
      name: subtype,
      layout: "normal",
      mana_cost: nil,
      mana_value: 0,
      supertypes: [:basic],
      types: [:land],
      subtypes: [subtype],
      colors: [],
      supported?: true
    }
  end

  defp creature_def(name, mana_cost, p, t, opts \\ []) do
    %CardDefinition{
      oracle_id: "audit-creature-#{name}",
      name: name,
      layout: "normal",
      mana_cost: mana_cost,
      mana_value: ManaCost.mana_value(mana_cost),
      supertypes: Keyword.get(opts, :supertypes, []),
      types: [:creature],
      subtypes: Keyword.get(opts, :subtypes, ["Bear"]),
      colors: ManaCost.colors(mana_cost),
      power: p,
      toughness: t,
      abilities: Keyword.get(opts, :abilities, []),
      supported?: true
    }
  end

  defp spell_def(name, mana_cost, abilities, opts \\ []) do
    %CardDefinition{
      oracle_id: "audit-spell-#{name}",
      name: name,
      layout: "normal",
      mana_cost: mana_cost,
      mana_value: ManaCost.mana_value(mana_cost),
      types: [Keyword.get(opts, :type, :sorcery)],
      colors: ManaCost.colors(mana_cost),
      abilities: abilities,
      supported?: true
    }
  end

  defp artifact_def(name, mana_cost, abilities) do
    %CardDefinition{
      oracle_id: "audit-artifact-#{name}",
      name: name,
      layout: "normal",
      mana_cost: mana_cost,
      mana_value: ManaCost.mana_value(mana_cost),
      types: [:artifact],
      colors: ManaCost.colors(mana_cost),
      abilities: abilities,
      supported?: true
    }
  end

  defp base_setup(alice_spec, bob_spec \\ %{}, opts \\ []) do
    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: Keyword.get(opts, :active, :alice),
        step: Keyword.get(opts, :step, :precombat_main),
        seed: Keyword.get(opts, :seed, 1),
        players: %{
          alice: Map.put(alice_spec, :name, "alice"),
          bob: Map.put(bob_spec, :name, "bob")
        }
      })

    {state, labels}
  end

  describe "C1: StepExecutor illegal choose_x ceiling accounts for multi-mana sources, reducers, and unbounded mana" do
    test "multi-mana sources raise X ceiling so legal X=4 is caught under illegal" do
      # Two {T}: Add {C}{C} rocks + 1 Mountain = 5 mana from only 3 permanents.
      # Old count_illegal_x_ceiling capped at 3 and falsely passed illegal on a 4-MV target.
      mana_rock =
        artifact_def("Double Rock", %{generic: 4}, [
          %{
            id: :ab1,
            kind: :activated,
            line: 1,
            cost: [:tap],
            targets: [],
            effect: {:add_mana, %{C: 2}, 1}
          }
        ])

      x_kill =
        spell_def("Exact X Destroy", %{X: 1, R: 1}, [
          %{
            id: :spell,
            kind: :spell,
            line: 1,
            targets: [
              %TargetSpec{
                id: :t1,
                filter: {:and, [{:type, :creature}, {:mana_value_eq, :x}]},
                count: 1
              }
            ],
            effect: {:destroy, {:slot, :t1}}
          }
        ])

      vamp = creature_def("Four Drop", %{generic: 3, B: 1}, 4, 3)

      {state, labels} =
        base_setup(
          %{
            battlefield: [
              %{card_def: mana_rock, label: "r1"},
              %{card_def: mana_rock, label: "r2"},
              %{card_def: basic_land_def("Mountain"), label: "m1"}
            ],
            hand: [%{card_def: x_kill, label: "kill"}]
          },
          %{
            battlefield: [%{card_def: vamp, label: "vamp"}]
          }
        )

      steps = [
        %{
          "illegal" => %{
            "cast" => %{"card" => "kill", "targets" => ["vamp"], "pay" => ["r1", "r2", "m1"]}
          }
        }
      ]

      assert {:fail, msg} = StepExecutor.run_steps(state, steps, labels)
      assert msg =~ "illegal step was accepted"
    end

    test "cost reductions raise X ceiling so legal X=2 with 1 Mountain is caught under illegal" do
      reducer =
        artifact_def("Cost Reducer", %{generic: 2}, [
          %{
            id: :red,
            kind: :static,
            line: 1,
            scope: :players,
            filter: {:player, :you},
            modifications: [{:rule, {:cost_reduction, %{amount: 2}}}]
          }
        ])

      x_kill =
        spell_def("Exact X Destroy", %{X: 1, R: 1}, [
          %{
            id: :spell,
            kind: :spell,
            line: 1,
            targets: [
              %TargetSpec{
                id: :t1,
                filter: {:and, [{:type, :creature}, {:mana_value_eq, :x}]},
                count: 1
              }
            ],
            effect: {:destroy, {:slot, :t1}}
          }
        ])

      cub = creature_def("Two Drop", %{generic: 1, G: 1}, 2, 2)

      {state, labels} =
        base_setup(
          %{
            battlefield: [
              %{card_def: reducer, label: "red"},
              %{card_def: basic_land_def("Mountain"), label: "m1"}
            ],
            hand: [%{card_def: x_kill, label: "kill"}]
          },
          %{
            battlefield: [%{card_def: cub, label: "cub"}]
          }
        )

      steps = [%{"illegal" => %{"cast" => %{"card" => "kill", "targets" => ["cub"]}}}]
      assert {:fail, msg} = StepExecutor.run_steps(state, steps, labels)
      assert msg =~ "illegal step was accepted"
    end

    test "unbounded mana source under illegal without explicit x fails loudly" do
      free_mana =
        artifact_def("Infinite Rock", %{generic: 0}, [
          %{
            id: :ab1,
            kind: :activated,
            line: 1,
            cost: [],
            targets: [],
            effect: {:add_mana, %{C: 1}, 1}
          }
        ])

      x_kill =
        spell_def("Exact X Destroy", %{X: 1, R: 1}, [
          %{
            id: :spell,
            kind: :spell,
            line: 1,
            targets: [
              %TargetSpec{
                id: :t1,
                filter: {:and, [{:type, :creature}, {:mana_value_eq, :x}]},
                count: 1
              }
            ],
            effect: {:destroy, {:slot, :t1}}
          }
        ])

      {state, labels} =
        base_setup(%{
          battlefield: [%{card_def: free_mana, label: "inf"}],
          hand: [%{card_def: x_kill, label: "kill"}]
        })

      steps = [%{"illegal" => %{"cast" => %{"card" => "kill"}}}]
      assert {:fail, msg} = StepExecutor.run_steps(state, steps, labels)
      assert msg =~ "unbounded choose_x prompt under illegal"
    end

    test "mana ability bounded by max_per_turn / max_per_object is bounded (not spurious :unbounded)" do
      limited_rock =
        artifact_def("Limited Rock", %{generic: 2}, [
          %{
            id: :ab1,
            kind: :activated,
            line: 1,
            cost: [],
            max_per_turn: 2,
            max_per_object: 3,
            targets: [],
            effect: {:add_mana, %{C: 1}, 1}
          }
        ])

      x_kill =
        spell_def("Exact X Destroy", %{X: 1, R: 1}, [
          %{
            id: :spell,
            kind: :spell,
            line: 1,
            targets: [
              %TargetSpec{
                id: :t1,
                filter: {:and, [{:type, :creature}, {:mana_value_eq, :x}]},
                count: 1
              }
            ],
            effect: {:destroy, {:slot, :t1}}
          }
        ])

      # No red mana available, so casting is genuinely illegal for every X in 0..2.
      # With max_per_turn recognized, illegal succeeds instead of failing as :unbounded.
      {state, labels} =
        base_setup(%{
          battlefield: [%{card_def: limited_rock, label: "lim"}],
          hand: [%{card_def: x_kill, label: "kill"}]
        })

      assert :ok =
               StepExecutor.run_steps(
                 state,
                 [%{"illegal" => %{"cast" => %{"card" => "kill"}}}],
                 labels
               )
    end
  end

  describe "C3: IR.Validator enforces lexical scoping and kind of :let / :let_objects variables" do
    test "rejects unbound {:var, k} in subjects, count_destroyed, count_moved, and conditions" do
      assert {:error, {:unbound_let_var, :typo, _}} =
               Validator.validate_effect({:destroy, {:var, :typo}})

      assert {:error, {:unbound_let_var, :typo, _}} =
               Validator.validate_effect(
                 {:change_life, :gain, {:controller_of, {:var, :typo}}, 1}
               )

      assert {:error, {:unbound_let_var, :typo, _}} =
               Validator.validate_effect({:draw_cards, :controller, {:count, {:var, :typo}}})

      assert {:error, {:unbound_let_var, :typo, _}} =
               Validator.validate_effect(
                 {:change_life, :gain, :controller, {:count_destroyed, {:var, :typo}, :any}}
               )

      assert {:error, {:unbound_let_var, :typo, _}} =
               Validator.validate_effect(
                 {:draw_cards, :controller, {:count_moved, {:var, :typo}, :any, :graveyard}}
               )

      assert {:error, {:unbound_let_var, :typo, _}} =
               Validator.validate_effect(
                 {:if, {:exists, {:var, :typo}}, {:draw_cards, :controller, 1}, nil}
               )
    end

    test "enforces lexical boundaries (producer, sibling seq, reflexive trigger) and binding kinds" do
      # Used in producer_op before binding exists
      assert {:error, {:unbound_let_var, :x, _}} =
               Validator.validate_effect(
                 {:let, :x, {:destroy, {:var, :x}}, {:draw_cards, :controller, 1}}
               )

      # Used in sibling after :let ends
      assert {:error, {:unbound_let_var, :x, _}} =
               Validator.validate_effect(
                 {:seq,
                  [
                    {:let, :x, {:destroy, {:objects_in, :battlefield, {:type, :creature}}},
                     {:draw_cards, :controller, 1}},
                    {:destroy, {:var, :x}}
                  ]}
               )

      # Used inside reflexive trigger body (runs later in a fresh env)
      assert {:error, {:unbound_let_var, :objs, _}} =
               Validator.validate_effect(
                 {:let_objects, :objs, {:objects_in, :battlefield, {:type, :creature}},
                  {:may_pay_cost, :controller, [{:mana, %{generic: 1}}],
                   {:reflexive_trigger, %{targets: [], effect: {:destroy, {:var, :objs}}}}}}
               )

      # Wrong binding kind: :let_objects var used in :count_destroyed (requires :events)
      assert {:error, {:wrong_let_var_kind, :objs, :events, :objects, _}} =
               Validator.validate_effect(
                 {:let_objects, :objs, {:objects_in, :battlefield, {:type, :creature}},
                  {:change_life, :gain, :controller, {:count_destroyed, {:var, :objs}, :any}}}
               )

      # Valid :let and :let_objects bindings pass
      assert :ok =
               Validator.validate_effect(
                 {:let, :d, {:destroy, {:objects_in, :battlefield, {:type, :creature}}},
                  {:change_life, :gain, :controller,
                   {:count_destroyed, {:var, :d}, {:type, :creature}}}}
               )

      assert :ok =
               Validator.validate_effect(
                 {:let_objects, :objs, {:objects_in, :battlefield, {:type, :creature}},
                  {:draw_cards, :controller, {:count, {:var, :objs}}}}
               )
    end
  end

  describe "C4: Layers.apply_player_rule_mods honors :amount, omitted :filter, and CR 118.7a-d mana derivation" do
    test "supports :amount and omitted :filter (defaulting to :any)" do
      mod = {:rule, {:cost_reduction, %{amount: 2}}}
      ab = %{id: :s1, kind: :static, line: 1, filter: {:player, :you}, modifications: [mod]}
      assert :ok = Validator.validate_ability(ab)

      reducer = artifact_def("Amount Reducer", %{generic: 2}, [ab])
      bear = creature_def("Big Bear", %{generic: 3, G: 1}, 4, 4)

      {state, labels} =
        base_setup(%{
          battlefield: [%{card_def: reducer, label: "red"}],
          hand: [%{card_def: bear, label: "bear"}]
        })

      snapshot = Layers.evaluate_snapshot(state)
      bear_oid = Projection.omniscient(state).entity_to_object[labels["bear"]]
      bear_chars = Map.fetch!(snapshot.chars, bear_oid)

      res =
        CostModifiers.compute_total_cost(state, :alice, {bear_oid, bear_chars},
          base_mana: bear_chars.mana_cost,
          snapshot: snapshot
        )

      assert res.mana == %{generic: 1, G: 1}
    end

    test "rejects :reduces_colored? override and derives colored vs generic reduction from mana keys" do
      ab_colored = %{
        id: :s1,
        kind: :static,
        line: 1,
        filter: {:player, :you},
        modifications: [
          {:rule, {:cost_reduction, %{filter: {:type, :creature}, mana: %{G: 2}}}}
        ]
      }

      assert :ok = Validator.validate_ability(ab_colored)

      # :reduces_colored? override and unknown keys are rejected (no silent no-op per CR 118.7b-d)
      assert {:error, _} =
               Validator.validate_ability(%{
                 ab_colored
                 | modifications: [
                     {:rule,
                      {:cost_reduction,
                       %{filter: {:type, :creature}, mana: %{G: 1}, reduces_colored?: false}}}
                   ]
               })

      assert {:error, _} =
               Validator.validate_ability(%{
                 ab_colored
                 | modifications: [{:rule, {:cost_reduction, %{amount: 1, bogus: true}}}]
               })

      bear = creature_def("Bear", %{generic: 2, G: 1}, 2, 2)

      {state, labels} =
        base_setup(%{
          battlefield: [%{card_def: artifact_def("R1", %{generic: 1}, [ab_colored]), label: "r1"}],
          hand: [%{card_def: bear, label: "bear"}]
        })

      snap = Layers.evaluate_snapshot(state)
      oid = Projection.omniscient(state).entity_to_object[labels["bear"]]

      # CR 118.7c: {G}{G} reduces {G} to 0 and spills 1 into :generic ({2}{G} -> {1})
      res =
        CostModifiers.compute_total_cost(state, :alice, {oid, snap.chars[oid]},
          base_mana: %{generic: 2, G: 1},
          snapshot: snap
        )

      assert res.mana == %{generic: 1}
    end
  end

  describe "C5: :choose_cast_plan exposes distinct plan IDs and StepExecutor branches all matching plans" do
    test "second alternative plan is selectable and caught under illegal when first is unpayable" do
      # First :alternative cost ({B}{B}{B}) is unpayable with 1 Plains,
      # second :alternative cost ({1}) IS payable with 1 Plains.
      dual_alt_spell =
        spell_def("Dual Alt", %{generic: 5, B: 1}, [
          %{id: :alt1, kind: :alternative_cost, line: 1, cost: [{:mana, %{B: 3}}]},
          %{id: :alt2, kind: :alternative_cost, line: 2, cost: [{:mana, %{generic: 1}}]},
          %{id: :spell, kind: :spell, line: 3, targets: [], effect: {:draw_cards, :controller, 1}}
        ])

      {state, labels} =
        base_setup(%{
          battlefield: [%{card_def: basic_land_def("Plains"), label: "plains"}],
          hand: [%{card_def: dual_alt_spell, label: "sp"}],
          library: [%{card_def: basic_land_def("Plains"), label: "p1"}]
        })

      sp_oid = Projection.omniscient(state).entity_to_object[labels["sp"]]

      # Raw engine prompt exposes distinct structured plan entries with 0-based IDs
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_cast_plan} = pr, st_prompt, _evs} =
               Engine.handle_action(state, :alice, {:cast_spell, sp_oid})

      assert Enum.map(pr.options.plans, &{&1.id, &1.using}) == [
               {0, :normal},
               {1, :alternative},
               {2, :alternative}
             ]

      # Ambiguous atom :alternative is rejected; index 2 selects the second alternative plan
      assert {:error, :ambiguous_cast_plan} =
               Engine.handle_action(st_prompt, :alice, {:respond, :alternative})

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = pay_pr, _st_pay, _} =
               Engine.handle_action(st_prompt, :alice, {:respond, 2})

      assert pay_pr.options.cost == %{generic: 1}

      # StepExecutor normal cast with using: "alternative" falls through to the payable 2nd plan
      assert :ok =
               StepExecutor.run_steps(
                 state,
                 [
                   %{"cast" => %{"card" => "sp", "using" => "alternative"}},
                   %{"pass_until" => "stack_empty"},
                   %{"expect" => %{"alice" => %{"hand" => %{"count" => 1}}}}
                 ],
                 labels
               )

      # StepExecutor `illegal` with using: "alternative" branches ALL matching plans and catches
      # that the second alternative cost IS legal (must NOT falsely pass!)
      assert {:fail, msg} =
               StepExecutor.run_steps(
                 state,
                 [
                   %{"illegal" => %{"cast" => %{"card" => "sp", "using" => "alternative"}}}
                 ],
                 labels
               )

      assert msg =~ "illegal step was accepted"

      # When truly unpayable under all plans, `illegal` passes cleanly
      {no_mana_state, no_mana_labels} =
        base_setup(%{
          hand: [%{card_def: dual_alt_spell, label: "sp"}]
        })

      assert :ok =
               StepExecutor.run_steps(
                 no_mana_state,
                 [
                   %{"illegal" => %{"cast" => %{"card" => "sp", "using" => "alternative"}}}
                 ],
                 no_mana_labels
               )
    end
  end

  describe "C6: DependencySolver recognizes {:stat_cmp, :power | :toughness, op, n} in Layer 7c" do
    test "any_pt_filter? disables fast path and CR 613.8 resolves dependency order" do
      eff_dependent = %{
        id: :e1,
        timestamp: 1,
        filter: {:and, [{:type, :creature}, {:stat_cmp, :power, :gte, 3}]},
        modifications: [{:layer7c, {:modify_pt, {2, 2}}}]
      }

      eff_provider = %{
        id: :e2,
        timestamp: 2,
        filter: {:type, :creature},
        modifications: [{:layer7c, {:modify_pt, {1, 1}}}]
      }

      refute DependencySolver.dependency_free_group?(:layer7c, [eff_dependent, eff_provider])

      eff_toughness = %{
        id: :e3,
        timestamp: 1,
        filter: {:stat_cmp, :toughness, :lte, 2},
        modifications: [{:layer7c, {:modify_pt, {0, 3}}}]
      }

      refute DependencySolver.dependency_free_group?(:layer7c, [eff_toughness, eff_provider])

      # Full Layers CR 613.8 test: Effect A (ts 1: power >= 3 gets +2/+2) depends on
      # Effect B (ts 2: all creatures get +1/+1). On a 2/2 creature:
      # Without fix -> timestamp order gives 3/3. With fix -> B then A gives 5/5!
      art_a =
        artifact_def("Threshold Anthem", %{generic: 2}, [
          %{
            id: :s1,
            kind: :static,
            line: 1,
            scope: :permanents,
            filter: {:and, [{:type, :creature}, {:stat_cmp, :power, :gte, 3}]},
            modifications: [{:layer7c, {:modify_pt, {2, 2}}}]
          }
        ])

      art_b =
        artifact_def("Base Anthem", %{generic: 2}, [
          %{
            id: :s1,
            kind: :static,
            line: 1,
            scope: :permanents,
            filter: {:type, :creature},
            modifications: [{:layer7c, {:modify_pt, {1, 1}}}]
          }
        ])

      cub = creature_def("Cub", %{generic: 1, G: 1}, 2, 2)

      {state, labels} =
        base_setup(%{
          battlefield: [
            %{card_def: art_a, label: "a"},
            %{card_def: art_b, label: "b"},
            %{card_def: cub, label: "cub"}
          ]
        })

      cub_oid = Projection.omniscient(state).entity_to_object[labels["cub"]]
      chars = Characteristics.get!(state, cub_oid)
      assert {chars.power, chars.toughness} == {5, 5}
    end
  end

  describe "C7: CR 601.2b hybrid nonhybrid announcement before CR 601.2f colored cost reduction" do
    test "colored cost reduction reduces chosen hybrid half or spills into generic per CR 118.7b-c" do
      {:ok, hybrid_cost} = ManaCost.parse("{1}{G/W}")
      hybrid_creature = creature_def("Hybrid Bear", hybrid_cost, 2, 2)

      green_reducer =
        artifact_def("Green Reducer", %{generic: 2}, [
          %{
            id: :s1,
            kind: :static,
            line: 1,
            scope: :players,
            filter: {:player, :you},
            modifications: [{:rule, {:cost_reduction, %{filter: :any, mana: %{G: 1}}}}]
          }
        ])

      {state, labels} =
        base_setup(%{
          battlefield: [
            %{card_def: green_reducer, label: "red"},
            %{card_def: basic_land_def("Swamp"), label: "swamp"}
          ],
          hand: [%{card_def: hybrid_creature, label: "hb"}]
        })

      hb_oid = Projection.omniscient(state).entity_to_object[labels["hb"]]

      # CR 601.2b: Engine prompts :choose_hybrid before CR 601.2f total cost calculation.
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_hybrid} = pr, st1, _} =
               Engine.handle_action(state, :alice, {:cast_spell, hb_oid})

      assert MapSet.new(pr.options.alternatives) ==
               MapSet.new([%{generic: 1, W: 1}, %{generic: 1, G: 1}])

      # Choosing {1}{G}: {G} reducer reduces {G} -> total cost is {1} (payable with Swamp!)
      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = pay_g, _st2, _} =
               Engine.handle_action(st1, :alice, {:respond, %{generic: 1, G: 1}})

      assert pay_g.options.cost == %{generic: 1}

      # Choosing {1}{W}: {G} reducer has no {G} to reduce -> spills into :generic -> total cost is {W}
      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = pay_w, _st3, _} =
               Engine.handle_action(st1, :alice, {:respond, %{generic: 1, W: 1}})

      assert pay_w.options.cost == %{W: 1}

      # Through StepExecutor, Alice casts {1}{G/W} with only a Swamp thanks to the {G} reducer!
      assert :ok =
               StepExecutor.run_steps(
                 state,
                 [
                   %{"cast" => %{"card" => "hb"}},
                   %{"pass_until" => "stack_empty"},
                   %{
                     "expect" => %{
                       "hb" => %{"zone" => "battlefield", "colors" => ["white", "green"]}
                     }
                   }
                 ],
                 labels
               )
    end

    test "CostModifiers.subtract_mana fails loud if given unexpanded hybrid keys with reduces_colored?: true" do
      assert_raise ArgumentError, ~r/CR 601\.2b/, fn ->
        CostModifiers.subtract_mana(%{{:hybrid, :W, :G} => 1, generic: 1}, %{G: 1}, true)
      end
    end

    test "StepExecutor :choose_hybrid spends pooled mana first before tapping fresh lands" do
      {:ok, ur_cost} = ManaCost.parse("{U/R}{U/R}")
      ur_creature = creature_def("UR Bear", ur_cost, 2, 2)

      {state, labels} =
        base_setup(%{
          battlefield: [
            %{card_def: basic_land_def("Mountain"), label: "m1"},
            %{card_def: basic_land_def("Island"), label: "i1"},
            %{card_def: basic_land_def("Island"), label: "i2"}
          ],
          hand: [%{card_def: ur_creature, label: "ur"}]
        })

      # Tap Mountain to float {R}, then cast {U/R}{U/R} without explicit pay:
      # Per SCENARIOS.md, pooled {R} must be spent first (choosing {U}{R} and leaving 1 Island untapped).
      assert :ok =
               StepExecutor.run_steps(
                 state,
                 [
                   %{"activate" => %{"card" => "m1", "line" => 1}},
                   %{"cast" => %{"card" => "ur"}},
                   %{
                     "expect" => %{
                       "alice" => %{"mana_pool" => %{}},
                       "i2" => %{"tapped" => false}
                     }
                   }
                 ],
                 labels
               )
    end
  end

  describe "C8: TargetSpec, IR.Validator, and Templates.Loader consistency for 0 and {:if_kicked, kicked_c, base_c}" do
    test "rejects {:range, 0, 0} and {:if_kicked, 0, 0} in Validator and Loader" do
      assert {:error, {:invalid_target_count, {:range, 0, 0}, _}} =
               Validator.validate_target_specs([
                 %TargetSpec{id: :t1, filter: {:type, :creature}, count: {:range, 0, 0}}
               ])

      assert {:error, {:invalid_target_count, {:if_kicked, 0, 0}, _}} =
               Validator.validate_target_specs([
                 %TargetSpec{id: :t1, filter: {:type, :creature}, count: {:if_kicked, 0, 0}}
               ])

      assert {:ok, _} = Loader.load()

      # Valid {:if_kicked, 1, 0}: 1 target when kicked, 0 targets when unkicked.
      spec = %TargetSpec{id: :t1, filter: {:type, :creature}, count: {:if_kicked, 1, 0}}
      assert :ok = Validator.validate_target_specs([spec])
      assert TargetSpec.count_bounds(spec) == {0, 0}
      assert TargetSpec.count_bounds(TargetSpec.resolve_for_kicker(spec, false)) == {0, 0}
      assert TargetSpec.count_bounds(TargetSpec.resolve_for_kicker(spec, true)) == {1, 1}
    end

    test "casting kicker spell with {:if_kicked, 1, 0} unkicked needs no target and does not crash" do
      kicker_spell =
        spell_def("Kicker Bonus Target", %{U: 1}, [
          %{id: :kick, kind: :kicker, line: 1, cost: [{:mana, %{generic: 2}}]},
          %{
            id: :spell,
            kind: :spell,
            line: 2,
            targets: [%TargetSpec{id: :t1, filter: {:type, :creature}, count: {:if_kicked, 1, 0}}],
            effect:
              {:seq,
               [
                 {:draw_cards, :controller, 1},
                 {:if, {:paid_cost?, :kicker}, {:destroy, {:slot, :t1}}, nil}
               ]}
          }
        ])

      {state, labels} =
        base_setup(%{
          battlefield: [%{card_def: basic_land_def("Island"), label: "i1"}],
          hand: [%{card_def: kicker_spell, label: "ks"}],
          library: [%{card_def: basic_land_def("Plains"), label: "p1"}]
        })

      # No creatures on battlefield; casting unkicked resolves cleanly without crashing or prompting targets.
      assert :ok =
               StepExecutor.run_steps(
                 state,
                 [
                   %{"cast" => %{"card" => "ks"}},
                   %{"pass_until" => "stack_empty"},
                   %{"expect" => %{"alice" => %{"hand" => %{"count" => 1}}}}
                 ],
                 labels
               )
    end

    test "multi-slot unkicked kicker spell with one active slot and one {:if_kicked, 1, 0} slot resolves cleanly" do
      multi_kicker_spell =
        spell_def("Multi Kicker Destroy", %{B: 1}, [
          %{id: :kick, kind: :kicker, line: 1, cost: [{:mana, %{generic: 2}}]},
          %{
            id: :spell,
            kind: :spell,
            line: 2,
            targets: [
              %TargetSpec{id: :t1, filter: {:type, :creature}, count: 1},
              %TargetSpec{id: :t2, filter: {:type, :creature}, count: {:if_kicked, 1, 0}}
            ],
            effect:
              {:seq,
               [
                 {:destroy, {:slot, :t1}},
                 {:if, {:paid_cost?, :kicker}, {:destroy, {:slot, :t2}}, nil}
               ]}
          }
        ])

      cub = creature_def("Cub", %{generic: 1, G: 1}, 2, 2)

      {state, labels} =
        base_setup(
          %{
            battlefield: [%{card_def: basic_land_def("Swamp"), label: "s1"}],
            hand: [%{card_def: multi_kicker_spell, label: "mks"}]
          },
          %{
            battlefield: [%{card_def: cub, label: "cub"}]
          }
        )

      # Unkicked: :t1 is chosen and revalidated on resolution while :t2 is omitted per CR 702.33g.
      # Previously crashed with KeyError in Targeting.revalidate_targets/2!
      assert :ok =
               StepExecutor.run_steps(
                 state,
                 [
                   %{"cast" => %{"card" => "mks", "targets" => ["cub"]}},
                   %{"pass_until" => "stack_empty"},
                   %{"expect" => %{"cub" => %{"zone" => "graveyard"}}}
                 ],
                 labels
               )
    end
  end

  describe "C9: X-dependent target filters ({:mana_value_eq, :x}) work across cast, activate, and resolution" do
    test "spell with {:mana_value_eq, :x} defers satisfiability until after :choose_x and resolves without fizzling" do
      x_kill =
        spell_def("Exact X Destroy", %{X: 1, R: 1}, [
          %{
            id: :spell,
            kind: :spell,
            line: 1,
            targets: [
              %TargetSpec{
                id: :t1,
                filter: {:and, [{:type, :creature}, {:mana_value_eq, :x}]},
                count: 1
              }
            ],
            effect: {:destroy, {:slot, :t1}}
          }
        ])

      cub = creature_def("Cub", %{generic: 1, G: 1}, 2, 2)

      {state, labels} =
        base_setup(
          %{
            battlefield: [
              %{card_def: basic_land_def("Mountain"), label: "m1"},
              %{card_def: basic_land_def("Mountain"), label: "m2"},
              %{card_def: basic_land_def("Mountain"), label: "m3"}
            ],
            hand: [%{card_def: x_kill, label: "kill"}]
          },
          %{
            battlefield: [%{card_def: cub, label: "cub"}]
          }
        )

      # X=1 must be rejected because Cub has MV 2
      assert :ok =
               StepExecutor.run_steps(
                 state,
                 [
                   %{
                     "illegal" => %{"cast" => %{"card" => "kill", "x" => 1, "targets" => ["cub"]}}
                   }
                 ],
                 labels
               )

      # X=2 succeeds AND resolves (does not fizzle in Targeting.revalidate_targets)
      assert :ok =
               StepExecutor.run_steps(
                 state,
                 [
                   %{"cast" => %{"card" => "kill", "x" => 2, "targets" => ["cub"]}},
                   %{"pass_until" => "stack_empty"},
                   %{"expect" => %{"cub" => %{"zone" => "graveyard"}}}
                 ],
                 labels
               )
    end

    test "activated ability with {:mana_value_eq, :x} uses announced X for targeting and resolution" do
      x_pinger =
        artifact_def("X Snare", %{generic: 1}, [
          %{
            id: :ab1,
            kind: :activated,
            line: 1,
            cost: [{:mana, %{X: 1}}],
            targets: [
              %TargetSpec{
                id: :t1,
                filter: {:and, [{:type, :creature}, {:mana_value_eq, :x}]},
                count: 1
              }
            ],
            effect: {:destroy, {:slot, :t1}}
          }
        ])

      cub = creature_def("Cub", %{generic: 1, G: 1}, 2, 2)

      {state, labels} =
        base_setup(
          %{
            battlefield: [
              %{card_def: x_pinger, label: "snare"},
              %{card_def: basic_land_def("Plains"), label: "p1"},
              %{card_def: basic_land_def("Plains"), label: "p2"},
              %{card_def: basic_land_def("Plains"), label: "p3"}
            ]
          },
          %{
            battlefield: [%{card_def: cub, label: "cub"}]
          }
        )

      # X=3 rejected (Cub MV is 2)
      assert :ok =
               StepExecutor.run_steps(
                 state,
                 [
                   %{
                     "illegal" => %{
                       "activate" => %{
                         "card" => "snare",
                         "line" => 1,
                         "x" => 3,
                         "targets" => ["cub"]
                       }
                     }
                   }
                 ],
                 labels
               )

      # X=2 succeeds and destroys Cub on resolution
      assert :ok =
               StepExecutor.run_steps(
                 state,
                 [
                   %{
                     "activate" => %{
                       "card" => "snare",
                       "line" => 1,
                       "x" => 2,
                       "targets" => ["cub"]
                     }
                   },
                   %{"pass_until" => "stack_empty"},
                   %{"expect" => %{"cub" => %{"zone" => "graveyard"}}}
                 ],
                 labels
               )
    end
  end

  describe "C10: StepExecutor fails cleanly on non-final :infinity target slot in flat targets list" do
    test "returns descriptive {:fail, _} instead of FunctionClauseError in Enum.take/2" do
      multi_slot_spell =
        spell_def("Multi Slot", %{R: 1}, [
          %{
            id: :spell,
            kind: :spell,
            line: 1,
            targets: [
              %TargetSpec{id: :t1, filter: {:type, :creature}, count: {:range, 0, :infinity}},
              %TargetSpec{id: :t2, filter: {:type, :creature}, count: {:range, 0, :infinity}}
            ],
            effect: {:seq, [{:destroy, {:slot, :t1}}, {:destroy, {:slot, :t2}}]}
          }
        ])

      cub = creature_def("Cub", %{generic: 1, G: 1}, 2, 2)

      {state, labels} =
        base_setup(
          %{
            battlefield: [%{card_def: basic_land_def("Mountain"), label: "m1"}],
            hand: [%{card_def: multi_slot_spell, label: "sp"}]
          },
          %{
            battlefield: [%{card_def: cub, label: "c1"}, %{card_def: cub, label: "c2"}]
          }
        )

      assert {:fail, msg} =
               StepExecutor.run_steps(
                 state,
                 [
                   %{"cast" => %{"card" => "sp", "targets" => ["c1", "c2"]}}
                 ],
                 labels
               )

      assert msg =~ "cannot partition flat targets list"
    end
  end

  describe "C11: Turn.advance_step leaves :beginning via leave_phase when skip_first_draw? is true" do
    test "honors extra phases anchored after :beginning when skipping the first draw step" do
      {state, _labels} = base_setup(%{}, %{}, step: :upkeep)

      state = %{
        state
        | turn_schedule: %{
            state.turn_schedule
            | skip_first_draw?: true,
              extra_phases_after: %{beginning: [:combat]}
          }
      }

      {:ok, after_upkeep, _evs} = Turn.advance_step(state, [])
      assert after_upkeep.turn_schedule.skip_first_draw? == false
      assert {after_upkeep.phase, after_upkeep.step} == {:combat, :beginning_of_combat}
      assert after_upkeep.turn_schedule.pending_phase_queue == [:precombat_main]
    end
  end

  describe "C12: VM.handle_may_pay_cost rejects non-empty allocation when {:pay_x, 0, alloc} has zero resolved cost" do
    test "rejects non-empty mana allocation when X=0 and accepts empty map" do
      store = TestCardStore.default!()
      {:ok, preserver_def} = CardStore.fetch_by_name(store, "Wildborn Preserver")
      {:ok, cub_def} = CardStore.fetch_by_name(store, "Bear Cub")
      {:ok, forest_def} = CardStore.fetch_by_name(store, "Forest")

      {state, labels} =
        base_setup(%{
          battlefield: [
            %{card_def: preserver_def, label: "preserver"},
            %{card_def: forest_def, label: "f1"},
            %{card_def: forest_def, label: "f2"},
            %{card_def: forest_def, label: "f3"}
          ],
          hand: [%{card_def: cub_def, label: "cub"}]
        })

      # Cast Bear Cub directly via Engine so we hold the state at :pay_optional_cost
      view = Projection.omniscient(state)
      cub_oid = view.entity_to_object[labels["cub"]]
      f1_oid = view.entity_to_object[labels["f1"]]
      f2_oid = view.entity_to_object[labels["f2"]]
      f1_ab = hd(view.objects[f1_oid].abilities).id
      f2_ab = hd(view.objects[f2_oid].abilities).id

      {:ok, st1, _} = Engine.handle_action(state, :alice, {:activate_ability, f1_oid, f1_ab})
      {:ok, st2, _} = Engine.handle_action(st1, :alice, {:activate_ability, f2_oid, f2_ab})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st3, _} =
        Engine.handle_action(st2, :alice, {:cast_spell, cub_oid})

      {:ok, st4, _} = Engine.handle_action(st3, :alice, {:respond, %{pay: %{G: 2}}})
      {:ok, st5, _} = Engine.handle_action(st4, :alice, :pass_priority)
      {:ok, st_after_cub, _} = Engine.handle_action(st5, :bob, :pass_priority)

      # Now Wildborn Preserver's trigger is on the stack; pass both players to hit :pay_optional_cost
      {:ok, st_p1, _} = Engine.handle_action(st_after_cub, :alice, :pass_priority)

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_optional_cost}, st_prompt, _} =
               Engine.handle_action(st_p1, :bob, :pass_priority)

      # Non-empty or bogus allocation with X=0 MUST be rejected
      assert {:error, :invalid_mana_payment} =
               Engine.handle_action(st_prompt, :alice, {:respond, {:pay_x, 0, %{G: 1}}})

      assert {:error, :invalid_mana_payment} =
               Engine.handle_action(st_prompt, :alice, {:respond, {:pay_x, 0, %{bogus: 99}}})

      # Empty allocation with X=0 succeeds
      assert {:ok, _done_st, _evs} =
               Engine.handle_action(st_prompt, :alice, {:respond, {:pay_x, 0, %{}}})
    end
  end

  describe "Review Findings 5 & 7: Validator rejects unsupported optional/spell costs, reflexive trigger referents, and unpaid cast_from_objects" do
    test "Finding 5: :may_pay_cost rejects non-optional costs and trigger referents inside reflexive body" do
      valid_reflexive =
        {:may_pay_cost, :controller, [{:mana, %{X: 1}}, {:pay_life, 2}],
         {:reflexive_trigger, %{targets: [], effect: {:draw_cards, :controller, 1}}}}

      assert :ok = Validator.validate_effect(valid_reflexive)

      # Unsupported optional costs (:tap, {:sacrifice, ...}, {:discard, ...}, {:loyalty, ...})
      assert {:error, {:unsupported_optional_cost_element, :tap}} =
               Validator.validate_effect(
                 {:may_pay_cost, :controller, [:tap],
                  {:reflexive_trigger, %{targets: [], effect: {:draw_cards, :controller, 1}}}}
               )

      assert {:error, {:unsupported_optional_cost_element, {:sacrifice, :self}}} =
               Validator.validate_effect(
                 {:may_pay_cost, :controller, [{:sacrifice, :self}],
                  {:reflexive_trigger, %{targets: [], effect: {:draw_cards, :controller, 1}}}}
               )

      # Trigger referents inside reflexive trigger body are rejected (VM leaves them nil)
      assert {:error, {:invalid_triggering_object_context, _}} =
               Validator.validate_effect(
                 {:may_pay_cost, :controller, [{:mana, %{X: 1}}],
                  {:reflexive_trigger, %{targets: [], effect: {:destroy, :triggering_object}}}}
               )

      assert {:error, {:invalid_triggering_player_context, _}} =
               Validator.validate_effect(
                 {:may_pay_cost, :controller, [{:mana, %{X: 1}}],
                  {:reflexive_trigger,
                   %{targets: [], effect: {:draw_cards, :triggering_player, 1}}}}
               )
    end

    test "Finding 7: :cast_from_objects requires without_paying?: true, and spell costs reject unsupported elements" do
      assert {:error, {:invalid_cast_from_objects_opts, _, _}} =
               Validator.validate_effect(
                 {:let, :exiled, {:exile_top, :each_player, 1},
                  {:cast_from_objects, :controller, {:var, :exiled}, %{without_paying?: false}}}
               )

      assert :ok =
               Validator.validate_effect(
                 {:let, :exiled, {:exile_top, :each_player, 1},
                  {:cast_from_objects, :controller, {:var, :exiled}, %{without_paying?: true}}}
               )

      # Spell costs (:flashback, :additional_cost, :alternative_cost) accept mana/sacrifice(pred, n)/discard(pred, n)
      assert :ok =
               Validator.validate_ability(%{
                 kind: :additional_cost,
                 cost: [{:mana, %{generic: 2}}, {:sacrifice, {:type, :creature}, 1}]
               })

      assert :ok =
               Validator.validate_ability(%{
                 kind: :flashback,
                 cost: [{:mana, %{U: 2}}, {:discard, :card, 1}]
               })

      # Reject unsupported cost elements (:tap, {:sacrifice, :self}, {:loyalty, n})
      assert {:error, {:unsupported_spell_cost_element, :tap}} =
               Validator.validate_ability(%{kind: :flashback, cost: [:tap]})

      assert {:error, {:unsupported_spell_cost_element, {:loyalty, 1}}} =
               Validator.validate_ability(%{kind: :additional_cost, cost: [{:loyalty, 1}]})

      assert {:error, {:unsupported_spell_cost_element, {:sacrifice, :self}}} =
               Validator.validate_ability(%{kind: :alternative_cost, cost: [{:sacrifice, :self}]})
    end
  end
end
