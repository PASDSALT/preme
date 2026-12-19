defmodule Preme.BatchXTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.CostModifiers
  alias Preme.CostSolver
  alias Preme.Engine
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.LegalActions
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.Oracle.Checks
  alias Preme.Oracle.PlainDataCheck
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.Setup
  alias Preme.Oracle.TokenIndex
  alias Preme.PaymentPlanner.D1Solver
  alias Preme.Predicate
  alias Preme.Projection
  alias Preme.Projection.Descriptions
  alias Preme.Prompt
  alias Preme.TestCardStore

  setup_all do
    store = TestCardStore.default!()
    {:ok, token_index} = TokenIndex.load_default()
    %{store: store, token_index: token_index}
  end

  defp build_state(setup_map, store, token_index) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store, token_index)
    {state, labels}
  end

  defp put_synthetic_card(state, card_def, owner_id, zone) do
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      definition_id: card_def.oracle_id,
      owner_id: owner_id,
      controller_id: owner_id,
      zone: zone,
      base: card_def,
      timestamp: ts,
      controlled_since_turn_start: if(zone == :battlefield, do: owner_id, else: nil)
    }

    next_state = %{
      state
      | objects: Map.put(state.objects, oid, obj),
        zones: Map.update!(state.zones, zone, &(&1 ++ [oid]))
    }

    {oid, next_state}
  end

  defp live_oid(state, labels, label) do
    eid = Map.fetch!(labels, label)

    state.objects
    |> Enum.find_value(fn {oid, obj} -> if obj.entity_id == eid, do: oid end)
  end

  describe "CR 107.4h / CR 118.7g: snow mana cost and reductions" do
    test "ManaCost parses {S}, counts MV 1, adds no colors, and preserves {S} across reductions" do
      assert {:ok, %{S: 1}} = ManaCost.parse("{S}")
      assert {:ok, %{generic: 1, G: 1, S: 2}} = ManaCost.parse("{1}{G}{S}{S}")
      assert ManaCost.mana_value(%{S: 1}) == 1
      assert ManaCost.mana_value(%{generic: 1, G: 1, S: 2}) == 4
      assert ManaCost.colors(%{S: 2}) == []

      # CR 118.7a: generic cost reduction does NOT reduce {S}.
      assert CostModifiers.subtract_mana(%{S: 1}, %{generic: 2}) == %{S: 1}
      assert CostModifiers.subtract_mana(%{generic: 1, S: 1}, %{generic: 2}) == %{S: 1}

      # CR 118.7g: reducing a cost by {S} reduces generic mana by {1}.
      assert CostModifiers.subtract_mana(%{generic: 3, R: 2}, %{S: 1}) == %{generic: 2, R: 2}
      assert CostModifiers.subtract_mana(%{R: 2}, %{S: 1}) == %{R: 2}
    end

    test "ManaPool.validate_payment_with_units/4 materializes legal snow witness for {G}{S}" do
      # Pool: G(snow), G(nonsnow), R(snow), R(nonsnow).
      # Cost: {G}{S}. Plain allocation: %{G: 1, R: 1}.
      # G must pay {G}, so only R(snow) can pay {S}; G(snow) MUST remain in pool!
      pool =
        ManaPool.new()
        |> ManaPool.add_special(:G, 1, snow_source?: true)
        |> ManaPool.add(:G, 1)
        |> ManaPool.add_special(:R, 1, snow_source?: true)
        |> ManaPool.add(:R, 1)

      assert {:ok, %{G: 1, R: 1}, witness} =
               ManaPool.validate_payment_with_units(pool, %{G: 1, S: 1}, %{G: 1, R: 1})

      assert Map.get(witness, {:R, nil, true}) == 1

      assert Map.get(witness, {:G, nil, false}, 0) == 1 or
               Map.get(witness, {:G, nil, true}, 0) == 0

      assert {:ok, after_pool, _tags, _effects, snow_spent} =
               ManaPool.spend_tracked_detailed(pool, %{G: 1, R: 1}, nil, nil, witness)

      assert snow_spent == 1
      assert ManaPool.usable_snow_by_type(after_pool)[:G] == 1
      assert ManaPool.usable_snow_by_type(after_pool)[:R] == 0
    end

    test "ManaPool.validate_payment_with_units/4 rejects nonsnow for {S} even with any_type?: true" do
      nonsnow_pool = ManaPool.new() |> ManaPool.add(:G, 2)

      assert {:error, :mana_allocation_does_not_satisfy_cost} =
               ManaPool.validate_payment_with_units(
                 nonsnow_pool,
                 %{S: 1},
                 %{G: 1},
                 mana_of_any_type?: true
               )

      snow_pool = ManaPool.new() |> ManaPool.add_special(:G, 1, snow_source?: true)

      assert {:ok, %{G: 1}, witness} =
               ManaPool.validate_payment_with_units(
                 snow_pool,
                 %{S: 1},
                 %{G: 1},
                 mana_of_any_type?: true
               )

      assert witness == %{{:G, nil, true} => 1}
    end

    test "ManaPool.expire_eot_persistence/1 preserves snow_source? flag on remaining units" do
      pool =
        ManaPool.new()
        |> ManaPool.add_special(:C, 1, persist_until_eot?: true, snow_source?: true)

      expired = ManaPool.expire_eot_persistence(pool)
      assert ManaPool.usable_snow_by_type(expired)[:C] == 1
      assert [%{persist_until_eot?: false, snow_source?: true}] = expired.units
    end
  end

  describe "D1Solver snow preference and feasibility" do
    test "prefers non-snow mana for generic {1} so snow mana stays available" do
      pool =
        ManaPool.new()
        |> ManaPool.add(:G, 1)
        |> ManaPool.add_special(:G, 1, snow_source?: true)

      spend_ctx = %{kind: :spell, chars: %{types: [:creature], subtypes: []}}

      assert {:ok, plan_gen} = D1Solver.solve(pool, [], %{generic: 1}, spend_ctx, false)
      assert plan_gen.unit_allocation == %{{:G, nil, false} => 1}

      assert {:ok, plan_snow} = D1Solver.solve(pool, [], %{S: 1}, spend_ctx, false)
      assert plan_snow.unit_allocation == %{{:G, nil, true} => 1}

      assert {:ok, plan_both} =
               D1Solver.solve(pool, [], %{G: 1, S: 1}, spend_ctx, false)

      assert plan_both.unit_allocation == %{{:G, nil, false} => 1, {:G, nil, true} => 1}
    end
  end

  describe "GameState v10 binary serialization round-trip" do
    test "round-trips fused split spell on stack, snow_mana_spent, snow pool, and manifest/cloak",
         %{store: store, token_index: token_index} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"bear" => "Bear Cub"},
                %{"elf" => "Llanowar Elves"},
                %{"strider" => "Berg Strider"}
              ],
              "hand" => [%{"wt" => "Wear // Tear"}]
            },
            "bob" => %{}
          },
          store,
          token_index
        )

      wt_oid = live_oid(state, labels, "wt")
      bear_oid = live_oid(state, labels, "bear")
      elf_oid = live_oid(state, labels, "elf")
      strider_oid = live_oid(state, labels, "strider")

      wt_obj = %{state.objects[wt_oid] | zone: :stack, active_face: :both}

      bear_obj = %{
        state.objects[bear_oid]
        | face_down?: true,
          meta: %{state.objects[bear_oid].meta | face_down_kind: :manifest}
      }

      elf_obj = %{
        state.objects[elf_oid]
        | face_down?: true,
          meta: %{state.objects[elf_oid].meta | face_down_kind: :cloak}
      }

      strider_obj = %{
        state.objects[strider_oid]
        | meta: %{state.objects[strider_oid].meta | snow_mana_spent: 2}
      }

      snow_pool = ManaPool.new() |> ManaPool.add_special(:C, 2, snow_source?: true)

      mutated = %{
        state
        | objects:
            state.objects
            |> Map.put(wt_oid, wt_obj)
            |> Map.put(bear_oid, bear_obj)
            |> Map.put(elf_oid, elf_obj)
            |> Map.put(strider_oid, strider_obj),
          zones:
            state.zones
            |> Map.put(:stack, [wt_oid])
            |> Map.update!({:hand, :alice}, &List.delete(&1, wt_oid)),
          players: Map.update!(state.players, :alice, &%{&1 | mana_pool: snow_pool})
      }

      bin = GameState.to_binary(mutated)
      assert {:ok, restored} = GameState.from_binary(bin)
      assert restored.objects[wt_oid].active_face == :both
      assert restored.objects[bear_oid].meta.face_down_kind == :manifest
      assert restored.objects[elf_oid].meta.face_down_kind == :cloak
      assert restored.objects[strider_oid].meta.snow_mana_spent == 2
      assert ManaPool.usable_snow_by_type(restored.players[:alice].mana_pool)[:C] == 2
    end
  end

  describe "CR 107.3g-h / CR 701.40b: turning manifested {X} creature face up" do
    test "treats {X} in printed mana cost as 0 without prompting :choose_x and rejects explicit x",
         %{store: store, token_index: token_index} do
      {state0, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"serpent" => "Stonecoil Serpent"}]
            },
            "bob" => %{}
          },
          store,
          token_index
        )

      serpent_oid = live_oid(state0, labels, "serpent")
      serpent_obj = Map.fetch!(state0.objects, serpent_oid)

      state = %{
        state0
        | objects:
            Map.put(state0.objects, serpent_oid, %{
              serpent_obj
              | face_down?: true,
                meta: %{serpent_obj.meta | face_down_kind: :manifest}
            })
      }

      actions = LegalActions.for_player(state, :alice)
      assert {:special_action, serpent_oid, :turn_face_up, %{using: :mana_cost}} in actions

      # Explicit x is rejected for :mana_cost turn-face-up.
      assert {:error, _} =
               Engine.handle_action(
                 state,
                 :alice,
                 {:special_action, serpent_oid, :turn_face_up, %{using: :mana_cost, x: 2}}
               )

      # Turning face up for {X} pays {0} directly (no :choose_x prompt) and enters face up.
      assert {:ok, next_state, _events} =
               Engine.handle_action(
                 state,
                 :alice,
                 {:special_action, serpent_oid, :turn_face_up, %{using: :mana_cost}}
               )

      # Stonecoil Serpent is 0/0 with no +1/+1 counters -> dies to SBAs immediately.
      refute Enum.member?(next_state.zones[:battlefield], serpent_oid)
    end
  end

  describe "CR 616.1: commuting additive ETB vs non-interchangeable replacements" do
    test "Oath of Gideon + Ajani auto-orders while Oath of Gideon + Doubling Season prompts",
         %{store: store, token_index: token_index} do
      # Oath of Gideon + Ajani alone: commuting additive loyalty ETBs -> no :choose_replacement.
      {state_oath, labels_oath} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"oath" => "Oath of Gideon"},
                %{"card" => "Plains", "count" => 4}
              ],
              "hand" => [%{"ajani" => "Ajani, Caller of the Pride"}]
            },
            "bob" => %{}
          },
          store,
          token_index
        )

      ajani_oid = live_oid(state_oath, labels_oath, "ajani")

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, pay_st, _} =
               Engine.handle_action(state_oath, :alice, {:cast_spell, ajani_oid})

      assert {:ok, cast_st, _} =
               Engine.handle_action(pay_st, :alice, {:respond, {:auto_pay, :lands_only}})

      assert {:ok, pass1, _} = Engine.handle_action(cast_st, :alice, :pass_priority)
      assert {:ok, resolved, _} = Engine.handle_action(pass1, :bob, :pass_priority)

      bf_ajani = live_oid(resolved, labels_oath, "ajani")
      assert resolved.objects[bf_ajani].counters["loyalty"] == 5

      # Oath of Gideon + Doubling Season: additive vs multiplicative -> MUST prompt :choose_replacement!
      {state_both, labels_both} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"oath" => "Oath of Gideon"},
                %{"ds" => "Doubling Season"},
                %{"card" => "Plains", "count" => 4}
              ],
              "hand" => [%{"ajani" => "Ajani, Caller of the Pride"}]
            },
            "bob" => %{}
          },
          store,
          token_index
        )

      ajani2_oid = live_oid(state_both, labels_both, "ajani")

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, pay_st2, _} =
               Engine.handle_action(state_both, :alice, {:cast_spell, ajani2_oid})

      assert {:ok, cast_st2, _} =
               Engine.handle_action(pay_st2, :alice, {:respond, {:auto_pay, :lands_only}})

      assert {:ok, pass2, _} = Engine.handle_action(cast_st2, :alice, :pass_priority)

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_replacement}, _prompt_st, _} =
               Engine.handle_action(pass2, :bob, :pass_priority)
    end
  end

  describe "Oracle.Preflight: 2026-12-08 format checks" do
    test "validates special.using and fused expect name lists",
         %{store: store, token_index: token_index} do
      bad_using_action = %{
        "setup" => %{"alice" => %{"battlefield" => [%{"c" => "Bear Cub"}]}, "bob" => %{}},
        "steps" => [
          %{
            "special" => %{
              "action" => "suspend",
              "card" => "c",
              "using" => "mana_cost"
            }
          }
        ]
      }

      assert {:blocked, _} = Preflight.check(bad_using_action, store, token_index)

      bad_using_value = %{
        "setup" => %{"alice" => %{"battlefield" => [%{"c" => "Bear Cub"}]}, "bob" => %{}},
        "steps" => [
          %{
            "special" => %{
              "action" => "turn_face_up",
              "card" => "c",
              "using" => "cycling"
            }
          }
        ]
      }

      assert {:blocked, _} = Preflight.check(bad_using_value, store, token_index)

      valid_fused_expect = %{
        "setup" => %{"alice" => %{"hand" => [%{"wt" => "Wear // Tear"}]}, "bob" => %{}},
        "steps" => [
          %{"expect" => %{"wt" => %{"name" => ["Wear", "Tear"]}}}
        ]
      }

      assert :ok = Preflight.check(valid_fused_expect, store, token_index)
    end
  end

  describe "Review Finding #1: snow-aware CostSolver with Convoke/Improvise/Delve + {S}" do
    test "validate_cost_helpers assigns convoke to preserve snow mana for {S} and rejects non-snow" do
      cost = %{W: 1, G: 1, S: 1}
      convoke_colors = [[:white, :green]]
      alloc = %{W: 1, G: 1}

      # W is non-snow, G is snow -> convoke MUST pay {G} so W pays {W} and snow G pays {S}.
      assert {:ok, %{W: 1, S: 1}} =
               CostSolver.validate_cost_helpers(cost, convoke_colors, 0, 0, alloc,
                 snow_pool: %{W: 0, G: 1}
               )

      # Verify ManaPool accepts the resulting residual cost with that exact pool.
      pool =
        ManaPool.new()
        |> ManaPool.add(:W, 1)
        |> ManaPool.add_special(:G, 1, snow_source?: true)

      assert {:ok, %{W: 1, G: 1}, %{{:G, nil, true} => 1}} =
               ManaPool.validate_payment_with_units(pool, %{W: 1, S: 1}, alloc)

      # With no snow mana in pool, {W}{G}{S} cannot be paid.
      assert {:error, :invalid_cost_helper_payment} =
               CostSolver.validate_cost_helpers(cost, convoke_colors, 0, 0, alloc,
                 snow_pool: %{W: 0, G: 0}
               )
    end

    test "engine casts {W}{G}{S} convoke spell using W/G creature + non-snow {W} + snow {G}",
         %{store: store, token_index: token_index} do
      {state0, _labels} =
        build_state(%{"alice" => %{}, "bob" => %{}}, store, token_index)

      wg_creature_def = %CardDefinition{
        oracle_id: "synth-wg-convoker",
        name: "Synthetic WG Convoker",
        layout: "normal",
        mana_cost: %{W: 1, G: 1},
        mana_value: 2,
        types: [:creature],
        subtypes: ["Elf"],
        colors: [:white, :green],
        power: 2,
        toughness: 2,
        abilities: [],
        supported?: true
      }

      snow_convoke_spell_def = %CardDefinition{
        oracle_id: "synth-wgs-convoke",
        name: "Synthetic Snow Convoke",
        layout: "normal",
        mana_cost: %{W: 1, G: 1, S: 1},
        mana_value: 3,
        types: [:sorcery],
        colors: [:white, :green],
        abilities: [
          %{id: {:line, 1}, kind: :keyword, keywords: [:convoke], line: 1, text: "Convoke"},
          %{
            id: {:line, 2},
            kind: :spell,
            line: 2,
            text: "You gain 1 life.",
            targets: [],
            effect: {:gain_life, :controller, 1}
          }
        ],
        supported?: true
      }

      {cre_oid, st1} =
        put_synthetic_card(state0, wg_creature_def, :alice, :battlefield)

      {spell_oid, st2} =
        put_synthetic_card(st1, snow_convoke_spell_def, :alice, {:hand, :alice})

      pool =
        ManaPool.new()
        |> ManaPool.add(:W, 1)
        |> ManaPool.add_special(:G, 1, snow_source?: true)

      st3 = %{st2 | players: Map.update!(st2.players, :alice, &%{&1 | mana_pool: pool})}

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, pay_st, _} =
               Engine.handle_action(st3, :alice, {:cast_spell, spell_oid})

      assert {:ok, cast_st, _} =
               Engine.handle_action(
                 pay_st,
                 :alice,
                 {:respond, %{pay: %{W: 1, G: 1}, convoke: [cre_oid], improvise: [], delve: []}}
               )

      spell_eid = st2.objects[spell_oid].entity_id
      assert Enum.any?(cast_st.zones[:stack], &(cast_st.objects[&1].entity_id == spell_eid))
      assert cast_st.objects[cre_oid].tapped? == true
    end

    test "solve_pool_with_helpers and select_lands_for_helpers pick snow mana and snow lands for {S}" do
      # Pool has non-snow W, non-snow G, snow R; cost {W}{G}{S} + convoke W/G -> must spend snow R!
      assert {:ok, alloc} =
               CostSolver.solve_pool_with_helpers(
                 %{W: 1, G: 1, S: 1},
                 [[:white, :green]],
                 0,
                 0,
                 %{W: 1, G: 1, R: 1},
                 snow_pool: %{R: 1}
               )

      assert alloc[:R] == 1
      assert Enum.sum(Map.values(alloc)) == 2

      assert :error =
               CostSolver.solve_pool_with_helpers(
                 %{W: 1, G: 1, S: 1},
                 [[:white, :green]],
                 0,
                 0,
                 %{W: 1, G: 1, R: 1},
                 snow_pool: %{}
               )

      # Land selection: non-snow Plains + Snow-Covered Island for {W}{S} with white convoker.
      assert {:ok, [{:snow_island, :U}]} =
               CostSolver.select_lands_for_helpers(
                 %{W: 1, S: 1},
                 [[:white]],
                 0,
                 0,
                 %{},
                 [{:plains, [:W], false}, {:snow_island, [:U], true}],
                 snow_pool: %{}
               )

      assert :error =
               CostSolver.select_lands_for_helpers(
                 %{W: 1, S: 1},
                 [[:white]],
                 0,
                 0,
                 %{},
                 [{:plains, [:W], false}, {:island, [:U], false}],
                 snow_pool: %{}
               )
    end
  end

  describe "Review Finding #2: LegalActions and Checks strictness on special.using" do
    test "morph permanent lists explicit using: :morph and Check 2 catches falsely listed turn_face_up",
         %{store: store, token_index: token_index} do
      {state0, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"card" => "Mountain", "count" => 4},
                %{"morpher" => "Shivan Sand-Mage"}
              ]
            },
            "bob" => %{}
          },
          store,
          token_index
        )

      morph_oid = live_oid(state0, labels, "morpher")
      morph_obj = Map.fetch!(state0.objects, morph_oid)

      # Give it a synthetic morph ability and set face_down_kind: :morph.
      morph_base = %{
        morph_obj.base
        | abilities:
            morph_obj.base.abilities ++
              [
                %{
                  id: {:line, 99},
                  kind: :morph,
                  cost: [{:mana, %{R: 1}}],
                  megamorph?: false,
                  line: 99,
                  text: "Morph {R}"
                }
              ]
      }

      state = %{
        state0
        | objects:
            Map.put(state0.objects, morph_oid, %{
              morph_obj
              | base: morph_base,
                face_down?: true,
                meta: %{morph_obj.meta | face_down_kind: :morph}
            })
      }

      actions = LegalActions.for_player(state, :alice)
      assert {:special_action, morph_oid, :turn_face_up, %{using: :morph}} in actions
      refute {:special_action, morph_oid, :turn_face_up, %{}} in actions

      # Check 2 must fail when a bare-illegal `special` with `using: morph` IS listed.
      raw_spec = %{"card" => "morpher", "action" => "turn_face_up", "using" => "morph"}

      assert {:fail, msg} =
               Checks.assert_bare_illegal_unlisted(
                 state,
                 :alice,
                 "special",
                 %{oid: morph_oid, action: :turn_face_up, using: :morph},
                 raw_spec,
                 nil
               )

      assert msg =~ "was listed by Engine.legal_actions/2"

      # Check 2 must PASS for a different `using:` method (`mana_cost`) that is NOT listed.
      raw_spec_mc = %{"card" => "morpher", "action" => "turn_face_up", "using" => "mana_cost"}

      assert :ok =
               Checks.assert_bare_illegal_unlisted(
                 state,
                 :alice,
                 "special",
                 %{oid: morph_oid, action: :turn_face_up, using: :mana_cost},
                 raw_spec_mc,
                 nil
               )
    end
  end

  describe "Review Finding #3: @pure_mana_regex accepts {S} for Ward {S}" do
    test "Descriptions formats Ward {S} without em-dash and PlainDataCheck validates it",
         %{store: store, token_index: token_index} do
      assert Descriptions.format_keywords([{:ward, "{S}"}]) == "Ward {S}"
      assert Descriptions.format_keywords([{:ward, [{:mana, %{S: 1}}]}]) == "Ward {S}"

      {state0, _} = build_state(%{"alice" => %{}, "bob" => %{}}, store, token_index)

      ward_s_def = %CardDefinition{
        oracle_id: "synth-ward-s",
        name: "Synthetic Snow Warder",
        layout: "normal",
        mana_cost: %{S: 1},
        mana_value: 1,
        supertypes: [:snow],
        types: [:creature],
        subtypes: ["Construct"],
        colors: [],
        power: 2,
        toughness: 2,
        abilities: [
          %{
            id: {:line, 1},
            kind: :keyword,
            keywords: [{:ward, [{:mana, %{S: 1}}]}],
            line: 1,
            text: "Ward {S}"
          }
        ],
        supported?: true
      }

      {_oid, state} = put_synthetic_card(state0, ward_s_def, :alice, :battlefield)
      proj = Projection.for_player(state, :alice)
      assert :ok = PlainDataCheck.check_projection(proj, :alice)
    end
  end

  describe "Review Finding #4: :suspended_card and Characteristics.suspended?/2 require kind: :card" do
    test "token or face-down object in exile with suspend and time counters is not a suspended card" do
      suspend_ab = %{
        id: {:line, 1},
        kind: :suspend,
        count: 2,
        cost: %{R: 1},
        text: "Suspend 2—{R}"
      }

      chars = %Characteristics{abilities: [suspend_ab]}

      card_obj = %GameObject{
        object_id: 1,
        entity_id: 1,
        owner_id: :alice,
        controller_id: :alice,
        zone: :exile,
        kind: :card,
        face_down?: false,
        counters: %{"time" => 2},
        timestamp: 1
      }

      token_obj = %{card_obj | object_id: 2, kind: :token}
      face_down_obj = %{card_obj | object_id: 3, face_down?: true}

      assert Characteristics.suspended?(card_obj, chars)
      refute Characteristics.suspended?(token_obj, chars)
      refute Characteristics.suspended?(face_down_obj, chars)

      assert Predicate.matches_object?(
               chars,
               :suspended_card,
               %{zone: :exile, kind: :card, face_down?: false, counters: %{"time" => 2}}
             )

      refute Predicate.matches_object?(
               chars,
               :suspended_card,
               %{zone: :exile, kind: :token, face_down?: false, counters: %{"time" => 2}}
             )

      refute Predicate.matches_object?(
               chars,
               :suspended_card,
               %{zone: :exile, kind: :card, face_down?: true, counters: %{"time" => 2}}
             )
    end
  end
end
