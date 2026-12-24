defmodule Preme.PaymentPlannerFlowTest do
  @moduledoc """
  Unit tests for the flow-based `Preme.PaymentPlanner` and `Preme.LegalActions`
  integration:

    * Audit findings P1 to P4 (D1 exact plans, interaction search)
    * Native hybrid costs, CR 106.6 restricted mana & per-outcome edge costs
    * Filter-first execution ordering & pool-pollution protection
    * Benign external `:becomes_tapped` trigger & CR 106.6a delayed triggers
    * Treasure under `:auto` (refused) vs `:all_sources` (D1)
    * Set-aside sources (non-1-for-1 filter, damage land, action-cost
      conflict with Treasure): D1 exact plan when D1 suffices; manual payments,
      refused `:auto_pay`, and `:cancel` state restore when D1 cannot pay
    * Choice-of-bundles D1 sources (Gilded Lotus, Forest enchanted by New
      Horizons, and choice groups beyond 64 combinations)
    * Monotonic `max_payable_x/4` search (D1 exact & set-aside lower bound)
    * Direct `Preme.PaymentPlanner.Flow` & `ManaPool.restriction_counts/1` tests
    * Foundations mana-source D1 classification guard
  """

  # `async: false` so the F5 wall-clock latency assertion runs uncontended,
  # matching `Preme.LegalActionsTimingTest`.
  use ExUnit.Case, async: false

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.Engine
  alias Preme.LegalActions
  alias Preme.ManaPool
  alias Preme.Oracle.Setup
  alias Preme.Oracle.TokenIndex
  alias Preme.PaymentPlanner
  alias Preme.PaymentPlanner.D1Solver
  alias Preme.PaymentPlanner.Flow
  alias Preme.TargetSpec
  alias Preme.TestCardStore

  setup_all do
    store = TestCardStore.default!()
    {:ok, tidx} = TokenIndex.load_default()
    %{store: store, tidx: tidx}
  end

  # --- Helpers ---

  defp build_state(setup_map, store, tidx \\ nil) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store, tidx)
    {state, labels}
  end

  defp obj_id(state, labels, label) do
    eid = Map.fetch!(labels, label)

    Enum.find_value(state.objects, fn {oid, obj} ->
      if obj.entity_id == eid, do: oid
    end)
  end

  defp act!(state, pid, action) do
    case Engine.handle_action(state, pid, action) do
      {:ok, next, evs} -> {next, evs}
      {:awaiting_input, _p, _pr, next, evs} -> {next, evs}
      {:error, reason} -> flunk("unexpected error #{inspect(reason)} for #{inspect(action)}")
    end
  end

  defp put_custom_card(store, name, %CardDefinition{} = defn) do
    %{
      store
      | by_name: Map.put(store.by_name, name, defn),
        by_oracle_id: Map.put(store.by_oracle_id, defn.oracle_id, defn)
    }
  end

  defp assert_plan_accepted_by_engine!(pay_state, pid, policy, extra_opts \\ []) do
    opts = Keyword.put(extra_opts, :sources, policy)
    assert {:ok, plan} = PaymentPlanner.plan(pay_state, pid, opts)
    assert {:ok, after_acts, _evs} = PaymentPlanner.execute_plan(pay_state, pid, plan, [])

    answer =
      case Keyword.fetch(extra_opts, :x_value) do
        {:ok, xv} -> {:pay_x, xv, %{pay: plan.allocation}}
        :error -> %{pay: plan.allocation}
      end

    res = Engine.handle_action(after_acts, pid, {:respond, answer})

    refute match?({:error, _}, res),
           "Engine refused returned plan #{inspect(plan)}: #{inspect(res)}"

    {plan, res}
  end

  # --- Custom Test Definitions ---

  defp generic_spell(name, mana_cost, opts \\ []) do
    types = Keyword.get(opts, :types, [:sorcery])
    subtypes = Keyword.get(opts, :subtypes, [])
    colors = Keyword.get(opts, :colors, [])

    %CardDefinition{
      oracle_id: "batch-c-#{name}",
      name: name,
      mana_cost: mana_cost,
      mana_value: Preme.ManaCost.mana_value(mana_cost),
      colors: colors,
      supertypes: [],
      types: types,
      subtypes: subtypes,
      power: if(:creature in types, do: 2, else: nil),
      toughness: if(:creature in types, do: 2, else: nil),
      layout: "normal",
      supported?: true,
      abilities:
        if :sorcery in types or :instant in types do
          [%{id: {:line, 1}, line: 1, kind: :spell, targets: [], effect: {:gain_life, :you, 1}}]
        else
          []
        end
    }
  end

  defp self_tap_and_sac_artifact do
    %CardDefinition{
      oracle_id: "batch-c-self-tap-sac",
      name: "Self Conflict Relic",
      mana_cost: %{generic: 0},
      mana_value: 0,
      colors: [],
      supertypes: [],
      types: [:artifact],
      subtypes: [],
      layout: "normal",
      supported?: true,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          source_zones: [:battlefield],
          cost: [{:mana, %{generic: 1}}, :tap],
          targets: [],
          effect: {:gain_life, :you, 2}
        },
        %{
          id: {:line, 2},
          line: 2,
          kind: :activated,
          source_zones: [:battlefield],
          cost: [{:sacrifice, :self}],
          targets: [],
          effect: {:add_mana, :R, 1}
        }
      ]
    }
  end

  defp sac_other_goblin_mana do
    %CardDefinition{
      oracle_id: "batch-c-sac-other-goblin",
      name: "Goblin Smelter",
      mana_cost: %{R: 1},
      mana_value: 1,
      colors: [:red],
      supertypes: [],
      types: [:creature],
      subtypes: ["Goblin"],
      power: 1,
      toughness: 1,
      layout: "normal",
      supported?: true,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          source_zones: [:battlefield],
          cost: [
            {:sacrifice, {:and, [:permanent, {:subtype, "Goblin"}, {:controller, :you}, :other]},
             1}
          ],
          targets: [],
          effect: {:add_mana, :R, 1}
        }
      ]
    }
  end

  defp goblin_mana_dork do
    %CardDefinition{
      oracle_id: "batch-c-goblin-dork",
      name: "Goblin Dork",
      mana_cost: %{G: 1},
      mana_value: 1,
      colors: [:green],
      supertypes: [],
      types: [:creature],
      subtypes: ["Goblin"],
      power: 1,
      toughness: 1,
      layout: "normal",
      supported?: true,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          source_zones: [:battlefield],
          cost: [:tap],
          targets: [],
          effect: {:add_mana, :G, 1}
        }
      ]
    }
  end

  defp tap_goblin_mana do
    %CardDefinition{
      oracle_id: "batch-c-tap-goblin-mana",
      name: "Goblin Drum",
      mana_cost: %{generic: 0},
      mana_value: 0,
      colors: [],
      supertypes: [],
      types: [:artifact],
      subtypes: [],
      layout: "normal",
      supported?: true,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          source_zones: [:battlefield],
          cost: [
            {:tap_objects, {:and, [:permanent, {:subtype, "Goblin"}, {:controller, :you}]}, 1}
          ],
          targets: [],
          effect: {:add_mana, :G, 1}
        }
      ]
    }
  end

  defp colored_filter_artifact do
    %CardDefinition{
      oracle_id: "batch-c-colored-filter",
      name: "Ruby Lens",
      mana_cost: %{generic: 0},
      mana_value: 0,
      colors: [],
      supertypes: [],
      types: [:artifact],
      subtypes: [],
      layout: "normal",
      supported?: true,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          source_zones: [:battlefield],
          cost: [{:mana, %{R: 1}}, :tap],
          targets: [],
          effect: {:add_mana, :W, 1}
        }
      ]
    }
  end

  defp mana_positive_filter_artifact do
    %CardDefinition{
      oracle_id: "batch-c-ritual-filter",
      name: "Ritual Lens",
      mana_cost: %{generic: 0},
      mana_value: 0,
      colors: [],
      supertypes: [],
      types: [:artifact],
      subtypes: [],
      layout: "normal",
      supported?: true,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          source_zones: [:battlefield],
          cost: [{:mana, %{generic: 1}}, :tap],
          targets: [],
          effect: {:add_mana, :R, 2}
        }
      ]
    }
  end

  defp damage_mana_land do
    %CardDefinition{
      oracle_id: "batch-c-pain-land",
      name: "Cinder Painland",
      mana_cost: %{},
      mana_value: 0,
      colors: [],
      supertypes: [],
      types: [:land],
      subtypes: [],
      layout: "normal",
      supported?: true,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :activated,
          source_zones: [:battlefield],
          cost: [:tap],
          targets: [],
          effect: {:seq, [{:add_mana, :R, 1}, {:deal_damage, :controller, 1}]}
        }
      ]
    }
  end

  defp sac_artifact_sorcery(name, mana_cost, colors) do
    %CardDefinition{
      oracle_id: "batch-c-sac-art-#{name}",
      name: name,
      mana_cost: mana_cost,
      mana_value: Preme.ManaCost.mana_value(mana_cost),
      colors: colors,
      supertypes: [],
      types: [:sorcery],
      subtypes: [],
      layout: "normal",
      supported?: true,
      abilities: [
        %{
          id: {:line, 1},
          line: 1,
          kind: :additional_cost,
          cost: [{:sacrifice, {:type, :artifact}, 1}]
        },
        %{
          id: {:line, 2},
          line: 2,
          kind: :spell,
          targets: [],
          effect: {:draw_cards, :you, 1}
        }
      ]
    }
  end

  # ============================================================================
  # 1. Audit Findings P1 to P4
  # ============================================================================

  describe "Audit findings P1 to P4" do
    test "P1: multi-color spell with filter + direct sources (Mountain + Forest + Three Tree Mascot -> {R}{W})",
         %{store: store} do
      custom =
        put_custom_card(
          store,
          "Boros Bolt",
          generic_spell("Boros Bolt", %{R: 1, W: 1}, colors: [:red, :white])
        )

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"m" => "Mountain"},
                %{"f" => "Forest"},
                %{"mascot" => "Three Tree Mascot"}
              ],
              "hand" => [%{"bolt" => "Boros Bolt"}]
            },
            "bob" => %{}
          },
          custom
        )

      bolt_oid = obj_id(state, labels, "bolt")
      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert {:cast_spell, bolt_oid, %{using: :normal}} in actions
      assert stats.unsure_count == 0

      {pay_state, _} = act!(state, :alice, {:cast_spell, bolt_oid, %{using: :normal}})
      {plan, _res} = assert_plan_accepted_by_engine!(pay_state, :alice, :all_sources)
      assert plan.allocation == %{R: 1, W: 1}
    end

    test "P2: restricted source + unrestricted source + filter ({G} Angel with Giada + Plains + Three Tree Mascot)",
         %{store: store} do
      green_angel =
        generic_spell("Emerald Angel", %{G: 1},
          types: [:creature],
          subtypes: ["Angel"],
          colors: [:green]
        )

      gw_angel =
        generic_spell("Selesnya Angel", %{G: 1, W: 1},
          types: [:creature],
          subtypes: ["Angel"],
          colors: [:white, :green]
        )

      custom =
        store
        |> put_custom_card("Emerald Angel", green_angel)
        |> put_custom_card("Selesnya Angel", gw_angel)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"giada" => "Giada, Font of Hope"},
                %{"plains" => "Plains"},
                %{"mascot" => "Three Tree Mascot"}
              ],
              "hand" => [
                %{"g_angel" => "Emerald Angel"},
                %{"gw_angel" => "Selesnya Angel"}
              ]
            },
            "bob" => %{}
          },
          custom
        )

      g_oid = obj_id(state, labels, "g_angel")
      gw_oid = obj_id(state, labels, "gw_angel")

      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert {:cast_spell, g_oid, %{using: :normal}} in actions
      assert {:cast_spell, gw_oid, %{using: :normal}} in actions
      assert stats.unsure_count == 0

      {pay_g, _} = act!(state, :alice, {:cast_spell, g_oid, %{using: :normal}})
      assert_plan_accepted_by_engine!(pay_g, :alice, :all_sources)

      {pay_gw, _} = act!(state, :alice, {:cast_spell, gw_oid, %{using: :normal}})
      {gw_plan, _} = assert_plan_accepted_by_engine!(pay_gw, :alice, :all_sources)
      assert gw_plan.allocation == %{G: 1, W: 1}
    end

    test "P3 #1: permanent with {1}, {T}: ... and Sacrifice this: Add {R} never sacrifices itself; uses Treasure if available",
         %{store: store, tidx: tidx} do
      custom = put_custom_card(store, "Self Conflict Relic", self_tap_and_sac_artifact())

      # With Treasure available -> legal, uses Treasure, keeps Relic intact.
      {st_with, lbl_with} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"relic" => "Self Conflict Relic"},
                %{"tr" => %{"token_of" => "Brass's Bounty"}}
              ]
            },
            "bob" => %{}
          },
          custom,
          tidx
        )

      relic_with = obj_id(st_with, lbl_with, "relic")
      tr_oid = obj_id(st_with, lbl_with, "tr")

      {actions_with, stats_with} = LegalActions.for_player_with_stats(st_with, :alice)
      assert {:activate_ability, relic_with, {:line, 1}} in actions_with
      assert stats_with.unsure_count == 0

      {pay_with, _} = act!(st_with, :alice, {:activate_ability, relic_with, {:line, 1}})
      {plan, _} = assert_plan_accepted_by_engine!(pay_with, :alice, :all_sources)
      assert Enum.map(plan.activations, &elem(&1, 0)) == [tr_oid]

      # Without Treasure -> exact :cannot_pay and omitted from legal_actions.
      {st_without, lbl_without} =
        build_state(
          %{
            "alice" => %{"battlefield" => [%{"relic" => "Self Conflict Relic"}]},
            "bob" => %{}
          },
          custom,
          tidx
        )

      relic_without = obj_id(st_without, lbl_without, "relic")

      refute {:activate_ability, relic_without, {:line, 1}} in Engine.legal_actions(
               st_without,
               :alice
             )

      {pay_without, _} = act!(st_without, :alice, {:activate_ability, relic_without, {:line, 1}})

      assert {:error, :cannot_pay} ==
               PaymentPlanner.plan(pay_without, :alice, sources: :all_sources)
    end

    test "P3 #2: Sacrifice another Goblin: Add {R} can follow tapping the sacrificed creature for mana",
         %{store: store} do
      custom =
        store
        |> put_custom_card("Goblin Smelter", sac_other_goblin_mana())
        |> put_custom_card("Goblin Dork", goblin_mana_dork())
        |> put_custom_card(
          "Gruul Spell",
          generic_spell("Gruul Spell", %{G: 1, R: 1}, colors: [:red, :green])
        )

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"smelter" => "Goblin Smelter"},
                %{"dork" => "Goblin Dork"}
              ],
              "hand" => [%{"gr" => "Gruul Spell"}]
            },
            "bob" => %{}
          },
          custom
        )

      gr_oid = obj_id(state, labels, "gr")
      cast_act = {:cast_spell, gr_oid, %{using: :normal}}

      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert cast_act in actions
      assert stats.unsure_count == 0
      refute cast_act in stats.unsure_actions

      {pay_st, _} = act!(state, :alice, cast_act)

      assert {:ok, _} = PaymentPlanner.plan(pay_st, :alice, sources: :all_sources)

      assert {:error, :insufficient_mana} ==
               Engine.handle_action(pay_st, :alice, {:respond, :auto_pay})
    end

    test "P3 #3 & #4: object costs require disjoint assignments",
         %{store: store} do
      custom =
        store
        |> put_custom_card("Goblin Drum", tap_goblin_mana())
        |> put_custom_card("Goblin Smelter", sac_other_goblin_mana())
        |> put_custom_card("Green One", generic_spell("Green One", %{G: 1}, colors: [:green]))
        |> put_custom_card("Red Two", generic_spell("Red Two", %{R: 2}, colors: [:red]))

      # P3 #3: One tapped Goblin + one untapped Goblin -> Goblin Drum is activatable & set aside.
      {st_tap, lbl_tap} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"drum" => "Goblin Drum"},
                %{"g_tapped" => %{"card" => "Swab Goblin", "tapped" => true}},
                %{"g_untapped" => "Swab Goblin"}
              ],
              "hand" => [%{"g1" => "Green One"}]
            },
            "bob" => %{}
          },
          custom
        )

      g1_oid = obj_id(st_tap, lbl_tap, "g1")
      g1_act = {:cast_spell, g1_oid, %{using: :normal}}
      {tap_actions, tap_stats} = LegalActions.for_player_with_stats(st_tap, :alice)
      assert g1_act in tap_actions
      assert tap_stats.unsure_count == 0

      {pay_tap, _} = act!(st_tap, :alice, g1_act)

      assert {:ok, _} = PaymentPlanner.plan(pay_tap, :alice, sources: :all_sources)

      # All Goblins tapped -> Goblin Drum is not activatable -> exact :cannot_pay!
      {st_all_tapped, lbl_at} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"drum" => "Goblin Drum"},
                %{"g_tapped" => %{"card" => "Swab Goblin", "tapped" => true}}
              ],
              "hand" => [%{"g1" => "Green One"}]
            },
            "bob" => %{}
          },
          custom
        )

      g1_at = obj_id(st_all_tapped, lbl_at, "g1")

      refute {:cast_spell, g1_at, %{using: :normal}} in Engine.legal_actions(
               st_all_tapped,
               :alice
             )

      # P3 #4: Two Goblin Smelters ("Sacrifice another Goblin: Add {R}") -> only one can activate.
      {st_shared, lbl_sh} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"s1" => "Goblin Smelter"},
                %{"s2" => "Goblin Smelter"}
              ],
              "hand" => [%{"rr" => "Red Two"}]
            },
            "bob" => %{}
          },
          custom
        )

      rr_oid = obj_id(st_shared, lbl_sh, "rr")
      {pay_rr, _} = act!(st_shared, :alice, {:cast_spell, rr_oid, %{using: :normal}})

      assert {:error, :cannot_pay} = PaymentPlanner.plan(pay_rr, :alice, sources: :all_sources)
    end

    test "P4: hybrid + filter preserves hybrid color (D1), colored-cost filter (D1), and non-1-for-1 filter is verified",
         %{store: store} do
      custom =
        store
        |> put_custom_card("Ruby Lens", colored_filter_artifact())
        |> put_custom_card("Ritual Lens", mana_positive_filter_artifact())
        |> put_custom_card("White One", generic_spell("White One", %{W: 1}, colors: [:white]))
        |> put_custom_card("Generic Two", generic_spell("Generic Two", %{generic: 2}))
        |> put_custom_card(
          "Hybrid Sigil",
          generic_spell("Hybrid Sigil", %{{:hybrid, :W, :R} => 1, G: 1},
            colors: [:white, :red, :green]
          )
        )

      # 1. Colored-cost 1-for-1 filter ({R}, {T}: Add {W}) in D1.
      {st_cf, lbl_cf} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"m" => "Mountain"}, %{"lens" => "Ruby Lens"}],
              "hand" => [%{"w1" => "White One"}]
            },
            "bob" => %{}
          },
          custom
        )

      w1_oid = obj_id(st_cf, lbl_cf, "w1")
      {cf_actions, cf_stats} = LegalActions.for_player_with_stats(st_cf, :alice)
      assert {:cast_spell, w1_oid, %{using: :normal}} in cf_actions
      assert cf_stats.unsure_count == 0
      {pay_cf, _} = act!(st_cf, :alice, {:cast_spell, w1_oid, %{using: :normal}})
      assert_plan_accepted_by_engine!(pay_cf, :alice, :all_sources)

      # 2. Mana-positive non-1-for-1 filter ({1}, {T}: Add {R}{R}) on pure generic {2} -> set aside.
      {st_mp, lbl_mp} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"p" => "Plains"}, %{"ritual" => "Ritual Lens"}],
              "hand" => [%{"g2" => "Generic Two"}]
            },
            "bob" => %{}
          },
          custom
        )

      g2_oid = obj_id(st_mp, lbl_mp, "g2")
      g2_act = {:cast_spell, g2_oid, %{using: :normal}}
      {mp_actions, mp_stats} = LegalActions.for_player_with_stats(st_mp, :alice)
      assert g2_act in mp_actions
      assert mp_stats.unsure_count == 0
      {pay_mp, _} = act!(st_mp, :alice, g2_act)

      assert {:ok, _} = PaymentPlanner.plan(pay_mp, :alice, sources: :all_sources)

      assert {:error, :insufficient_mana} ==
               Engine.handle_action(pay_mp, :alice, {:respond, :auto_pay})

      # 3. Hybrid + filter executed via `execute_plan/4`.
      {st_hyb0, lbl_hyb} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"isl" => "Island"}, %{"mascot" => "Three Tree Mascot"}],
              "hand" => [%{"hyb" => "Hybrid Sigil"}]
            },
            "bob" => %{}
          },
          custom
        )

      st_hyb = update_in(st_hyb0.players[:alice].mana_pool, &ManaPool.add(&1, :W, 1))
      hyb_oid = obj_id(st_hyb, lbl_hyb, "hyb")
      {choose_hyb, _} = act!(st_hyb, :alice, {:cast_spell, hyb_oid, %{using: :normal}})
      {pay_hyb, _} = act!(choose_hyb, :alice, {:respond, %{W: 1, G: 1}})
      assert {:ok, hyb_plan} = PaymentPlanner.plan(pay_hyb, :alice, sources: :all_sources)

      assert {:ok, after_acts, _} =
               PaymentPlanner.execute_plan(pay_hyb, :alice, hyb_plan, [])

      assert {:ok, _cast, _} =
               Engine.handle_action(after_acts, :alice, {:respond, %{pay: hyb_plan.allocation}})
    end
  end

  # ============================================================================
  # 2. Hybrid, Restricted, Filter-First, Treasure, Bundles, Budget & X
  # ============================================================================

  describe "Hybrid costs, restricted mana, filter-first ordering, and Treasure policies" do
    test "solves multi-hybrid cost natively in D1 flow without exponential expansion", %{
      store: store
    } do
      multi_hybrid =
        generic_spell(
          "Prismatic Knot",
          %{{:hybrid, :W, :U} => 1, {:hybrid, :U, :B} => 1, {:hybrid, :B, :R} => 1, generic: 1},
          colors: [:white, :blue, :black, :red]
        )

      custom = put_custom_card(store, "Prismatic Knot", multi_hybrid)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"p" => "Plains"},
                %{"cove" => "Tranquil Cove"},
                %{"m" => "Mountain"},
                %{"f" => "Forest"}
              ],
              "hand" => [%{"knot" => "Prismatic Knot"}]
            },
            "bob" => %{}
          },
          custom
        )

      knot_oid = obj_id(state, labels, "knot")
      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert {:cast_spell, knot_oid, %{using: :normal}} in actions
      assert stats.unsure_count == 0

      # Also verify native hybrid demand directly on D1Solver!
      hybrid_cost = %{
        {:hybrid, :W, :U} => 1,
        {:hybrid, :U, :B} => 1,
        {:hybrid, :B, :R} => 1,
        generic: 1
      }

      {pay_probe, _} = act!(state, :alice, {:cast_spell, knot_oid, %{using: :normal}})
      # Choose concrete {W}{U}{R}{1} to enter :pay_mana and grab probes.
      {pay_st, _} = act!(pay_probe, :alice, {:respond, %{W: 1, U: 1, R: 1, generic: 1}})
      assert_plan_accepted_by_engine!(pay_st, :alice, :lands_only)

      probes_ok = PaymentPlanner.probe_sources(pay_st, :alice)

      d1_sources_ok =
        for {oid, outs} <- Enum.sort_by(probes_ok.outcomes_by_oid, &elem(&1, 0)) do
          %{kind: :single, oid: oid, land?: true, creature?: false, outcomes: outs}
        end

      spend_ctx = %{kind: :spell, chars: nil}

      assert D1Solver.feasible?(ManaPool.new(), d1_sources_ok, hybrid_cost, spend_ctx, false)

      assert {:ok, hybrid_plan} =
               D1Solver.solve(ManaPool.new(), d1_sources_ok, hybrid_cost, spend_ctx, false)

      assert length(hybrid_plan.activations) == 4
      assert hybrid_plan.allocation |> Map.values() |> Enum.sum() == 4

      # Unpayable when we lack any {U}/{B} source for {U/B} (only Plains + Mountain + Forest).
      {st_bad, lbl_bad} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"p" => "Plains"},
                %{"m" => "Mountain"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"}
              ],
              "hand" => [%{"knot" => "Prismatic Knot"}]
            },
            "bob" => %{}
          },
          custom
        )

      knot_bad = obj_id(st_bad, lbl_bad, "knot")
      refute {:cast_spell, knot_bad, %{using: :normal}} in Engine.legal_actions(st_bad, :alice)

      {bad_hybrid_st, _} = act!(st_bad, :alice, {:cast_spell, knot_bad, %{using: :normal}})
      {bad_pay_st, _} = act!(bad_hybrid_st, :alice, {:respond, %{W: 1, U: 1, R: 1, generic: 1}})
      probes_bad = PaymentPlanner.probe_sources(bad_pay_st, :alice)

      d1_sources_bad =
        for {oid, outs} <- Enum.sort_by(probes_bad.outcomes_by_oid, &elem(&1, 0)) do
          %{kind: :single, oid: oid, land?: true, creature?: false, outcomes: outs}
        end

      refute D1Solver.feasible?(ManaPool.new(), d1_sources_bad, hybrid_cost, spend_ctx, false)

      assert :infeasible ==
               D1Solver.solve(ManaPool.new(), d1_sources_bad, hybrid_cost, spend_ctx, false)
    end

    test "per-outcome edge costs (#5.3): Secluded Courtyard spends restricted Elf mana before unrestricted Forest",
         %{store: store} do
      {state0, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"forest" => "Forest"},
                %{"court" => "Secluded Courtyard"}
              ],
              "hand" => [%{"elf" => "Llanowar Elves"}]
            },
            "bob" => %{}
          },
          store
        )

      court_oid = obj_id(state0, labels, "court")
      elf_oid = obj_id(state0, labels, "elf")
      state = put_in(state0.objects[court_oid].choices[:creature_type], "Elf")

      {pay_st, _} = act!(state, :alice, {:cast_spell, elf_oid, %{using: :normal}})
      {plan, _} = assert_plan_accepted_by_engine!(pay_st, :alice, :lands_only)
      assert [{^court_oid, _ab_id, :G}] = plan.activations
    end

    test "filter-first ordering (#8): Mountain feeds Three Tree Mascot BEFORE Pyromancer's Goggles taps for tagged {R}",
         %{store: store} do
      red_blue =
        generic_spell("Izzet Spark", %{R: 1, U: 1},
          types: [:instant],
          colors: [:red, :blue]
        )

      custom = put_custom_card(store, "Izzet Spark", red_blue)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"goggles" => "Pyromancer's Goggles"},
                %{"m" => "Mountain"},
                %{"mascot" => "Three Tree Mascot"}
              ],
              "hand" => [%{"spark" => "Izzet Spark"}]
            },
            "bob" => %{}
          },
          custom
        )

      spark_oid = obj_id(state, labels, "spark")
      goggles_oid = obj_id(state, labels, "goggles")
      m_oid = obj_id(state, labels, "m")
      mascot_oid = obj_id(state, labels, "mascot")

      {pay_st, _} = act!(state, :alice, {:cast_spell, spark_oid, %{using: :normal}})
      {plan, {:ok, cast_st, _}} = assert_plan_accepted_by_engine!(pay_st, :alice, :all_sources)

      # Mountain -> Three Tree Mascot executes BEFORE Pyromancer's Goggles so
      # Goggles' tagged {R} pays the red instant spell (creating the copy trigger)!
      assert Enum.map(plan.activations, &elem(&1, 0)) == [m_oid, mascot_oid, goggles_oid]
      assert length(cast_st.zones[:stack]) == 2
    end

    test "Treasure refused under :auto (exact :cannot_pay) and accepted under :all_sources (D1)",
         %{store: store, tidx: tidx} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"tr" => %{"token_of" => "Brass's Bounty"}}],
              "hand" => [%{"elf" => "Llanowar Elves"}]
            },
            "bob" => %{}
          },
          store,
          tidx
        )

      elf_oid = obj_id(state, labels, "elf")
      {pay_st, _} = act!(state, :alice, {:cast_spell, elf_oid, %{using: :normal}})

      assert {:error, :cannot_pay} == PaymentPlanner.plan(pay_st, :alice, sources: :auto)

      assert {:error, :insufficient_mana} ==
               Engine.handle_action(pay_st, :alice, {:respond, :auto_pay})

      assert_plan_accepted_by_engine!(pay_st, :alice, :all_sources)

      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert {:cast_spell, elf_oid, %{using: :normal}} in actions
      assert stats.unsure_count == 0
    end

    test "external :becomes_tapped trigger (#4) does not disqualify lands from :lands_only or :auto",
         %{store: store} do
      tap_watcher = %CardDefinition{
        oracle_id: "batch-c-tap-watcher",
        name: "Tap Watcher",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:enchantment],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :triggered,
            source_zones: [:battlefield],
            event: :becomes_tapped,
            filter: :permanent,
            targets: [],
            effect: {:gain_life, :you, 1}
          }
        ]
      }

      custom = put_custom_card(store, "Tap Watcher", tap_watcher)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"watcher" => "Tap Watcher"},
                %{"f" => "Forest"}
              ],
              "hand" => [%{"elf" => "Llanowar Elves"}]
            },
            "bob" => %{}
          },
          custom
        )

      elf_oid = obj_id(state, labels, "elf")
      {pay_st, _} = act!(state, :alice, {:cast_spell, elf_oid, %{using: :normal}})
      assert_plan_accepted_by_engine!(pay_st, :alice, :lands_only)
      assert_plan_accepted_by_engine!(pay_st, :alice, :auto)
    end

    test "Ramos, Dragon Engine (D1 fixed bundle) and New Horizons (D1 choice-of-bundles)",
         %{store: store} do
      # Ramos with 5 +1/+1 counters -> D1 fixed bundle under :all_sources, refused under :auto.
      {st_ramos, lbl_r} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{
                  "ramos" => %{
                    "card" => "Ramos, Dragon Engine",
                    "counters" => %{"+1/+1" => 5}
                  }
                }
              ],
              "hand" => [%{"angel" => "Serra Angel"}]
            },
            "bob" => %{}
          },
          store
        )

      angel_oid = obj_id(st_ramos, lbl_r, "angel")
      {pay_r, _} = act!(st_ramos, :alice, {:cast_spell, angel_oid, %{using: :normal}})
      assert {:error, :cannot_pay} == PaymentPlanner.plan(pay_r, :alice, sources: :auto)
      assert_plan_accepted_by_engine!(pay_r, :alice, :all_sources)

      {r_actions, r_stats} = LegalActions.for_player_with_stats(st_ramos, :alice)
      assert {:cast_spell, angel_oid, %{using: :normal}} in r_actions
      assert r_stats.unsure_count == 0

      # New Horizons enchanting Forest -> D1 choice-of-bundles under :lands_only and :auto.
      {st_nh, lbl_nh} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"forest" => "Forest"},
                %{"nh" => %{"card" => "New Horizons", "attached_to" => "forest"}}
              ],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      cub_oid = obj_id(st_nh, lbl_nh, "cub")
      cub_act = {:cast_spell, cub_oid, %{using: :normal}}
      {nh_actions, nh_stats} = LegalActions.for_player_with_stats(st_nh, :alice)
      assert cub_act in nh_actions
      assert nh_stats.unsure_count == 0

      {pay_nh, _} = act!(st_nh, :alice, cub_act)
      assert_plan_accepted_by_engine!(pay_nh, :alice, :lands_only)
      assert {:ok, _st, _evs} = Engine.handle_action(pay_nh, :alice, {:respond, :auto_pay})
    end
  end

  # ============================================================================
  # 2a. Choice-of-Bundles D1 Sources (Gilded Lotus, New Horizons, Cap > 64)
  # ============================================================================

  describe "Choice-of-bundles D1 sources" do
    test "Gilded Lotus pays {U}{U}{U} alone, {W}{U} with a Plains, rejects {W}{U}{B} as exact :cannot_pay, pairs for {W}{W}{U}{U}, and is admitted by :auto",
         %{store: store} do
      custom =
        store
        |> put_custom_card("Triple Blue", generic_spell("Triple Blue", %{U: 3}, colors: [:blue]))
        |> put_custom_card(
          "Azorius Charm Spell",
          generic_spell("Azorius Charm Spell", %{W: 1, U: 1}, colors: [:white, :blue])
        )
        |> put_custom_card(
          "Esper Charm Spell",
          generic_spell("Esper Charm Spell", %{W: 1, U: 1, B: 1}, colors: [:white, :blue, :black])
        )
        |> put_custom_card(
          "Double Azorius",
          generic_spell("Double Azorius", %{W: 2, U: 2}, colors: [:white, :blue])
        )

      # 1. Gilded Lotus alone pays {U}{U}{U} under :auto and :all_sources, and :auto_pay succeeds.
      {st_uuu, lbl_uuu} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"lotus" => "Gilded Lotus"}],
              "hand" => [%{"uuu" => "Triple Blue"}]
            },
            "bob" => %{}
          },
          custom
        )

      uuu_oid = obj_id(st_uuu, lbl_uuu, "uuu")
      lotus_uuu = obj_id(st_uuu, lbl_uuu, "lotus")
      {uuu_actions, uuu_stats} = LegalActions.for_player_with_stats(st_uuu, :alice)
      assert {:cast_spell, uuu_oid, %{using: :normal}} in uuu_actions
      assert uuu_stats.unsure_count == 0

      {pay_uuu, _} = act!(st_uuu, :alice, {:cast_spell, uuu_oid, %{using: :normal}})
      {plan_uuu, _} = assert_plan_accepted_by_engine!(pay_uuu, :alice, :auto)
      assert [{^lotus_uuu, _ab_id, :U}] = plan_uuu.activations
      assert plan_uuu.allocation == %{U: 3}
      assert {:ok, _st, _evs} = Engine.handle_action(pay_uuu, :alice, {:respond, :auto_pay})

      # 2. Gilded Lotus + Plains pays {W}{U} under :auto (Plains pays {W}, Lotus picks :U).
      {st_wu, lbl_wu} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"p" => "Plains"}, %{"lotus" => "Gilded Lotus"}],
              "hand" => [%{"wu" => "Azorius Charm Spell"}]
            },
            "bob" => %{}
          },
          custom
        )

      wu_oid = obj_id(st_wu, lbl_wu, "wu")
      p_oid = obj_id(st_wu, lbl_wu, "p")
      lotus_wu = obj_id(st_wu, lbl_wu, "lotus")
      {wu_actions, wu_stats} = LegalActions.for_player_with_stats(st_wu, :alice)
      assert {:cast_spell, wu_oid, %{using: :normal}} in wu_actions
      assert wu_stats.unsure_count == 0

      {pay_wu, _} = act!(st_wu, :alice, {:cast_spell, wu_oid, %{using: :normal}})
      {plan_wu, _} = assert_plan_accepted_by_engine!(pay_wu, :alice, :auto)

      assert Enum.sort(Enum.map(plan_wu.activations, &elem(&1, 0))) ==
               Enum.sort([p_oid, lotus_wu])

      assert Enum.find(plan_wu.activations, &(elem(&1, 0) == lotus_wu)) |> elem(2) == :U
      assert plan_wu.allocation == %{W: 1, U: 1}
      assert {:ok, _st, _evs} = Engine.handle_action(pay_wu, :alice, {:respond, :auto_pay})

      # 3. {W}{U}{B} with only Gilded Lotus is exact :cannot_pay, not unsure.
      {st_wub, lbl_wub} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"lotus" => "Gilded Lotus"}],
              "hand" => [%{"wub" => "Esper Charm Spell"}]
            },
            "bob" => %{}
          },
          custom
        )

      wub_oid = obj_id(st_wub, lbl_wub, "wub")
      {wub_actions, wub_stats} = LegalActions.for_player_with_stats(st_wub, :alice)
      refute {:cast_spell, wub_oid, %{using: :normal}} in wub_actions
      assert wub_stats.unsure_count == 0

      {pay_wub, _} = act!(st_wub, :alice, {:cast_spell, wub_oid, %{using: :normal}})
      assert {:error, :cannot_pay} == PaymentPlanner.plan(pay_wub, :alice, sources: :all_sources)
      assert {:error, :cannot_pay} == PaymentPlanner.plan(pay_wub, :alice, sources: :auto)
      refute PaymentPlanner.can_pay?(pay_wub, :alice, sources: :all_sources)

      # 4. Two Gilded Lotuses pay {W}{W}{U}{U} under :auto and :all_sources.
      {st_wwuu, lbl_wwuu} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"l1" => "Gilded Lotus"}, %{"l2" => "Gilded Lotus"}],
              "hand" => [%{"wwuu" => "Double Azorius"}]
            },
            "bob" => %{}
          },
          custom
        )

      wwuu_oid = obj_id(st_wwuu, lbl_wwuu, "wwuu")
      {wwuu_actions, wwuu_stats} = LegalActions.for_player_with_stats(st_wwuu, :alice)
      assert {:cast_spell, wwuu_oid, %{using: :normal}} in wwuu_actions
      assert wwuu_stats.unsure_count == 0

      {pay_wwuu, _} = act!(st_wwuu, :alice, {:cast_spell, wwuu_oid, %{using: :normal}})
      {plan_wwuu, _} = assert_plan_accepted_by_engine!(pay_wwuu, :alice, :auto)
      assert Enum.sort(Enum.map(plan_wwuu.activations, &elem(&1, 2))) == [:U, :W]
      assert plan_wwuu.allocation == %{W: 2, U: 2}
      assert {:ok, _st, _evs} = Engine.handle_action(pay_wwuu, :alice, {:respond, :auto_pay})
    end

    test "Forest enchanted by New Horizons pays {U}{U} and {G}{G}, rejects {G}{G}{G} as :cannot_pay, and is admitted by :lands_only",
         %{store: store} do
      custom =
        store
        |> put_custom_card("Double Blue", generic_spell("Double Blue", %{U: 2}, colors: [:blue]))
        |> put_custom_card(
          "Double Green",
          generic_spell("Double Green", %{G: 2}, colors: [:green])
        )
        |> put_custom_card(
          "Triple Green",
          generic_spell("Triple Green", %{G: 3}, colors: [:green])
        )

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"forest" => "Forest"},
                %{"nh" => %{"card" => "New Horizons", "attached_to" => "forest"}}
              ],
              "hand" => [
                %{"uu" => "Double Blue"},
                %{"gg" => "Double Green"},
                %{"ggg" => "Triple Green"}
              ]
            },
            "bob" => %{}
          },
          custom
        )

      forest_oid = obj_id(state, labels, "forest")
      uu_oid = obj_id(state, labels, "uu")
      gg_oid = obj_id(state, labels, "gg")
      ggg_oid = obj_id(state, labels, "ggg")

      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert {:cast_spell, uu_oid, %{using: :normal}} in actions
      assert {:cast_spell, gg_oid, %{using: :normal}} in actions
      refute {:cast_spell, ggg_oid, %{using: :normal}} in actions
      assert stats.unsure_count == 0

      # {U}{U} paid via :lands_only and carried out through the engine.
      {pay_uu, _} = act!(state, :alice, {:cast_spell, uu_oid, %{using: :normal}})
      {plan_uu, _} = assert_plan_accepted_by_engine!(pay_uu, :alice, :lands_only)
      assert [{^forest_oid, _ab_id, :U}] = plan_uu.activations
      assert plan_uu.allocation == %{U: 2}

      # {G}{G} paid via :lands_only and carried out through the engine.
      {pay_gg, _} = act!(state, :alice, {:cast_spell, gg_oid, %{using: :normal}})
      {plan_gg, _} = assert_plan_accepted_by_engine!(pay_gg, :alice, :lands_only)
      assert [{^forest_oid, _ab_id, :G}] = plan_gg.activations
      assert plan_gg.allocation == %{G: 2}

      # {G}{G}{G} is exact :cannot_pay (not unsure) under both :lands_only and :all_sources.
      {pay_ggg, _} = act!(state, :alice, {:cast_spell, ggg_oid, %{using: :normal}})
      assert {:error, :cannot_pay} == PaymentPlanner.plan(pay_ggg, :alice, sources: :lands_only)
      assert {:error, :cannot_pay} == PaymentPlanner.plan(pay_ggg, :alice, sources: :all_sources)
      refute PaymentPlanner.can_pay?(pay_ggg, :alice, sources: :all_sources)
    end

    test "choice-of-bundles feasibility survives the fixed-charge optimization cap",
         %{store: store} do
      custom =
        put_custom_card(
          store,
          "Double Azorius",
          generic_spell("Double Azorius", %{W: 2, U: 2}, colors: [:white, :blue])
        )

      # 4 Gilded Lotuses on {W}{W}{U}{U}: 2 named colors -> 3 classes each -> 3^4 = 81 > 64.
      {st_cap, lbl_cap} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"card" => "Gilded Lotus", "count" => 4}],
              "hand" => [%{"wwuu" => "Double Azorius"}]
            },
            "bob" => %{}
          },
          custom
        )

      wwuu_cap = obj_id(st_cap, lbl_cap, "wwuu")
      {pay, _} = act!(st_cap, :alice, {:cast_spell, wwuu_cap, %{using: :normal}})
      assert_plan_accepted_by_engine!(pay, :alice, :auto)

      # Same 4 Gilded Lotuses plus 2 Plains and 2 Islands -> fixed D1 pays cleanly, unsure_count == 0.
      {st_fixed, lbl_fixed} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"card" => "Plains", "count" => 2},
                %{"card" => "Island", "count" => 2},
                %{"card" => "Gilded Lotus", "count" => 4}
              ],
              "hand" => [%{"wwuu" => "Double Azorius"}]
            },
            "bob" => %{}
          },
          custom
        )

      wwuu_fixed = obj_id(st_fixed, lbl_fixed, "wwuu")
      {fixed_actions, fixed_stats} = LegalActions.for_player_with_stats(st_fixed, :alice)
      assert {:cast_spell, wwuu_fixed, %{using: :normal}} in fixed_actions
      assert fixed_stats.unsure_count == 0

      {pay_fixed, _} = act!(st_fixed, :alice, {:cast_spell, wwuu_fixed, %{using: :normal}})
      assert_plan_accepted_by_engine!(pay_fixed, :alice, :all_sources)

      # max_payable_x/4: exact within cap (2 Gilded Lotuses) and beyond the fixed-charge cap (7 Gilded Lotuses).
      {st_x_ok, lbl_x_ok} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"p" => "Plains"},
                %{"l1" => "Gilded Lotus"},
                %{"l2" => "Gilded Lotus"}
              ],
              "hand" => [%{"wwuu" => "Double Azorius"}]
            },
            "bob" => %{}
          },
          custom
        )

      {pay_x_ok, _} =
        act!(st_x_ok, :alice, {:cast_spell, obj_id(st_x_ok, lbl_x_ok, "wwuu"), %{using: :normal}})

      probes_ok = PaymentPlanner.probe_sources(pay_x_ok, :alice)

      assert {:ok, 5, %{exact?: true}} ==
               PaymentPlanner.max_payable_x(pay_x_ok, :alice, %{X: 1, W: 1, U: 1},
                 probes: probes_ok
               )

      {st_x_cap, lbl_x_cap} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"f" => "Forest"},
                %{"card" => "Gilded Lotus", "count" => 7}
              ],
              "hand" => [%{"elf" => "Llanowar Elves"}]
            },
            "bob" => %{}
          },
          custom
        )

      {pay_x_cap, _} =
        act!(
          st_x_cap,
          :alice,
          {:cast_spell, obj_id(st_x_cap, lbl_x_cap, "elf"), %{using: :normal}}
        )

      probes_cap = PaymentPlanner.probe_sources(pay_x_cap, :alice)

      for cost <- [%{X: 1, G: 1}, %{X: 1, U: 1}] do
        assert {:ok, 21, %{exact?: true}} ==
                 PaymentPlanner.max_payable_x(pay_x_cap, :alice, cost, probes: probes_cap)
      end
    end

    test "max_payable_x/4 re-expands :bundle_choice sources when a cost_fn introduces a color absent from cost_fn.(0)",
         %{store: store} do
      dynamic_u_cost = fn
        0 -> %{}
        x -> %{U: 1, generic: x - 1}
      end

      # 1 Gilded Lotus: cost_fn.(0) names no colors (pruned to {W}{W}{W}),
      # while x > 0 introduces :U; re-expansion finds X = 3 without assuming monotonicity.
      {st_one, lbl_one} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"lotus" => "Gilded Lotus"}],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      {pay_one, _} =
        act!(st_one, :alice, {:cast_spell, obj_id(st_one, lbl_one, "cub"), %{using: :normal}})

      probes_one = PaymentPlanner.probe_sources(pay_one, :alice)

      assert {:ok, 3, %{exact?: false}} ==
               PaymentPlanner.max_payable_x(pay_one, :alice, dynamic_u_cost, probes: probes_one)

      # 7 Gilded Lotuses + Forest: cost_fn.(0) is within cap (1^7 = 1), but introducing :U
      # at x > 0 exceeds 64 combinations. The callback remains unbounded.
      {st_seven, lbl_seven} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"f" => "Forest"},
                %{"card" => "Gilded Lotus", "count" => 7}
              ],
              "hand" => [%{"elf" => "Llanowar Elves"}]
            },
            "bob" => %{}
          },
          store
        )

      {pay_seven, _} =
        act!(
          st_seven,
          :alice,
          {:cast_spell, obj_id(st_seven, lbl_seven, "elf"), %{using: :normal}}
        )

      probes_seven = PaymentPlanner.probe_sources(pay_seven, :alice)

      assert {:ok, 22, %{exact?: false}} ==
               PaymentPlanner.max_payable_x(pay_seven, :alice, dynamic_u_cost,
                 probes: probes_seven
               )
    end
  end

  # ============================================================================
  # 2b. Set-Aside Sources: D1 Exact Plan vs Unsure + Cancel Rollback
  # ============================================================================

  describe "Set-aside sources (non-1-for-1 filter, damage land, action-cost conflict)" do
    defp assert_manual_payment_and_cancel!(state, action) do
      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert action in actions
      assert stats.unsure_count == 0
      refute action in stats.unsure_actions

      {pay_st, _} = act!(state, :alice, action)

      assert {:ok, _} = PaymentPlanner.plan(pay_st, :alice, sources: :all_sources)

      assert PaymentPlanner.can_pay?(pay_st, :alice, sources: :all_sources)

      assert {:error, :insufficient_mana} ==
               Engine.handle_action(pay_st, :alice, {:respond, :auto_pay})

      assert {:ok, cancelled_state, _evs} =
               Engine.handle_action(pay_st, :alice, {:respond, :cancel})

      assert cancelled_state.pending_prompt == nil
      assert cancelled_state.zones == state.zones
      assert cancelled_state.players[:alice].life == state.players[:alice].life
      assert cancelled_state.players[:alice].mana_pool == state.players[:alice].mana_pool
      assert cancelled_state.priority_player_id == state.priority_player_id
    end

    test "non-1-for-1 filter (Ritual Lens): exact plan when D1 suffices, verified manual payment + cancel when D1 cannot",
         %{store: store} do
      custom =
        store
        |> put_custom_card("Ritual Lens", mana_positive_filter_artifact())
        |> put_custom_card("Double Red", generic_spell("Double Red", %{R: 2}, colors: [:red]))

      # D1 suffices (Forest pays Llanowar Elves) even with Ritual Lens on board.
      {st_d1, lbl_d1} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"f" => "Forest"}, %{"lens" => "Ritual Lens"}],
              "hand" => [%{"elf" => "Llanowar Elves"}]
            },
            "bob" => %{}
          },
          custom
        )

      elf_oid = obj_id(st_d1, lbl_d1, "elf")
      f_oid = obj_id(st_d1, lbl_d1, "f")
      {d1_actions, d1_stats} = LegalActions.for_player_with_stats(st_d1, :alice)
      assert {:cast_spell, elf_oid, %{using: :normal}} in d1_actions
      assert d1_stats.unsure_count == 0

      {pay_d1, _} = act!(st_d1, :alice, {:cast_spell, elf_oid, %{using: :normal}})
      {plan_d1, _} = assert_plan_accepted_by_engine!(pay_d1, :alice, :all_sources)
      assert Enum.map(plan_d1.activations, &elem(&1, 0)) == [f_oid]

      # D1 cannot pay {R}{R} without Ritual Lens -> verified and listed, :auto_pay refuses, cancel restores.
      {st_unsure, lbl_u} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"f" => "Forest"}, %{"lens" => "Ritual Lens"}],
              "hand" => [%{"rr" => "Double Red"}]
            },
            "bob" => %{}
          },
          custom
        )

      rr_oid = obj_id(st_unsure, lbl_u, "rr")
      assert_manual_payment_and_cancel!(st_unsure, {:cast_spell, rr_oid, %{using: :normal}})
    end

    test "land that deals damage to you: exact plan when D1 suffices, verified manual payment + cancel when D1 cannot",
         %{store: store} do
      custom =
        store
        |> put_custom_card("Cinder Painland", damage_mana_land())
        |> put_custom_card("Red One", generic_spell("Red One", %{R: 1}, colors: [:red]))

      # D1 suffices (Mountain pays Red One) even with Cinder Painland on board.
      {st_d1, lbl_d1} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"m" => "Mountain"}, %{"pain" => "Cinder Painland"}],
              "hand" => [%{"r1" => "Red One"}]
            },
            "bob" => %{}
          },
          custom
        )

      r1_d1 = obj_id(st_d1, lbl_d1, "r1")
      m_oid = obj_id(st_d1, lbl_d1, "m")
      {d1_actions, d1_stats} = LegalActions.for_player_with_stats(st_d1, :alice)
      assert {:cast_spell, r1_d1, %{using: :normal}} in d1_actions
      assert d1_stats.unsure_count == 0

      {pay_d1, _} = act!(st_d1, :alice, {:cast_spell, r1_d1, %{using: :normal}})
      {plan_d1, _} = assert_plan_accepted_by_engine!(pay_d1, :alice, :all_sources)
      assert Enum.map(plan_d1.activations, &elem(&1, 0)) == [m_oid]

      # D1 cannot pay without Cinder Painland -> verified and listed, :auto_pay refuses, cancel restores.
      {st_unsure, lbl_u} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"pain" => "Cinder Painland"}],
              "hand" => [%{"r1" => "Red One"}]
            },
            "bob" => %{}
          },
          custom
        )

      r1_u = obj_id(st_unsure, lbl_u, "r1")
      assert_manual_payment_and_cancel!(st_unsure, {:cast_spell, r1_u, %{using: :normal}})
    end

    test "Treasure when action also sacrifices an artifact: exact plan when D1 suffices, verified manual payment + cancel when D1 cannot",
         %{store: store, tidx: tidx} do
      custom =
        put_custom_card(
          store,
          "Scrap Bargain",
          sac_artifact_sorcery("Scrap Bargain", %{R: 1}, [:red])
        )

      # D1 suffices (Mountain pays {R} while Treasure remains for the sacrifice cost).
      {st_d1, lbl_d1} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"m" => "Mountain"},
                %{"tr" => %{"token_of" => "Brass's Bounty"}}
              ],
              "hand" => [%{"bargain" => "Scrap Bargain"}]
            },
            "bob" => %{}
          },
          custom,
          tidx
        )

      bargain_d1 = obj_id(st_d1, lbl_d1, "bargain")
      m_oid = obj_id(st_d1, lbl_d1, "m")
      {d1_actions, d1_stats} = LegalActions.for_player_with_stats(st_d1, :alice)
      assert {:cast_spell, bargain_d1, %{using: :normal}} in d1_actions
      assert d1_stats.unsure_count == 0

      {pay_d1, _} = act!(st_d1, :alice, {:cast_spell, bargain_d1, %{using: :normal}})
      {plan_d1, _} = assert_plan_accepted_by_engine!(pay_d1, :alice, :all_sources)
      assert Enum.map(plan_d1.activations, &elem(&1, 0)) == [m_oid]

      # Only Treasures on board (conflicting with sacrifice-an-artifact cost) -> use one for each cost and allow cancel.
      {st_unsure, lbl_u} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"tr1" => %{"token_of" => "Brass's Bounty"}},
                %{"tr2" => %{"token_of" => "Brass's Bounty"}}
              ],
              "hand" => [%{"bargain" => "Scrap Bargain"}]
            },
            "bob" => %{}
          },
          custom,
          tidx
        )

      bargain_u = obj_id(st_unsure, lbl_u, "bargain")
      assert_manual_payment_and_cancel!(st_unsure, {:cast_spell, bargain_u, %{using: :normal}})
    end
  end

  # ============================================================================
  # 3. Monotonic X Search (`max_payable_x/4`)
  # ============================================================================

  describe "PaymentPlanner.max_payable_x/4" do
    test "finds exact max X across {X}{R}, {X}{X}{G}, restricted mana, any_type?, k==0, max: 0, and reductions",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"m1" => "Mountain"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"},
                %{"giada" => "Giada, Font of Hope"}
              ],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      cub_oid = obj_id(state, labels, "cub")
      {pay_st, _} = act!(state, :alice, {:cast_spell, cub_oid, %{using: :normal}})
      probes = PaymentPlanner.probe_sources(pay_st, :alice)

      # Non-Angel spend context: 3 unrestricted mana (1 R, 2 G), Giada unusable.
      non_angel_ctx = %{kind: :optional_cost, chars: nil}

      assert {:ok, 2, %{exact?: true}} ==
               PaymentPlanner.max_payable_x(pay_st, :alice, %{X: 1, R: 1},
                 probes: probes,
                 spend_context: non_angel_ctx
               )

      assert {:ok, 1, %{exact?: true}} ==
               PaymentPlanner.max_payable_x(pay_st, :alice, %{X: 2, G: 1},
                 probes: probes,
                 spend_context: non_angel_ctx
               )

      assert {:error, :cannot_pay} ==
               PaymentPlanner.max_payable_x(pay_st, :alice, %{X: 1, U: 1},
                 probes: probes,
                 spend_context: non_angel_ctx
               )

      # With any_type?: true, {X}{U} CAN be paid up to X = 2!
      assert {:ok, 2, %{exact?: true}} ==
               PaymentPlanner.max_payable_x(pay_st, :alice, %{X: 1, U: 1},
                 probes: probes,
                 spend_context: non_angel_ctx,
                 any_type?: true
               )

      # With CR 107.3b max: 0 -> clamped at 0.
      assert {:ok, 0, %{exact?: true}} ==
               PaymentPlanner.max_payable_x(pay_st, :alice, %{X: 1, R: 1},
                 probes: probes,
                 spend_context: non_angel_ctx,
                 max: 0
               )

      # k == 0 guard (cost with no :X).
      assert {:ok, 0, %{exact?: true}} ==
               PaymentPlanner.max_payable_x(pay_st, :alice, %{G: 1},
                 probes: probes,
                 spend_context: non_angel_ctx
               )

      # Cost function with a {2} generic cost reduction: 3 mana pays {X}{R} - {2} up to X = 4!
      reduced_fn = fn x ->
        gen = max(x - 2, 0)
        if gen > 0, do: %{R: 1, generic: gen}, else: %{R: 1}
      end

      assert {:ok, 4, %{exact?: false}} ==
               PaymentPlanner.max_payable_x(pay_st, :alice, reduced_fn,
                 probes: probes,
                 spend_context: non_angel_ctx
               )
    end

    test "returns D1 exact lower bound (exact?: false) or unsure with set-aside sources, and LegalActions checks actual announcements",
         %{store: store} do
      x_target_sorcery = %CardDefinition{
        oracle_id: "batch-c-x-green-target",
        name: "Primal Cull",
        mana_cost: %{X: 1, G: 1},
        mana_value: 1,
        colors: [:green],
        supertypes: [],
        types: [:sorcery],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            targets: [
              %TargetSpec{
                id: :t1,
                filter: {:and, [:creature, {:mana_value_eq, :x}]}
              }
            ],
            effect: {:destroy, {:target, :t1}}
          }
        ]
      }

      custom =
        store
        |> put_custom_card("Primal Cull", x_target_sorcery)
        |> put_custom_card("Cinder Painland", damage_mana_land())

      # Forest (D1) + Cinder Painland (set aside): D1 pays X=0 for {X}{G}, cannot pay X=0 for {X}{U}.
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"f" => "Forest"},
                %{"pain" => "Cinder Painland"}
              ],
              "hand" => [
                %{"elf" => "Llanowar Elves"},
                %{"cull" => "Primal Cull"}
              ]
            },
            "bob" => %{
              "battlefield" => [%{"b_cub" => "Bear Cub"}]
            }
          },
          custom
        )

      elf_oid = obj_id(state, labels, "elf")
      cull_oid = obj_id(state, labels, "cull")
      {pay_st, _} = act!(state, :alice, {:cast_spell, elf_oid, %{using: :normal}})
      probes = PaymentPlanner.probe_sources(pay_st, :alice)

      assert {:ok, 0, %{exact?: false}} ==
               PaymentPlanner.max_payable_x(pay_st, :alice, %{X: 1, G: 1}, probes: probes)

      assert {:error, {:unsure, :set_aside_sources}} ==
               PaymentPlanner.max_payable_x(pay_st, :alice, %{X: 1, U: 1}, probes: probes)

      # Bob controls Bear Cub (MV 2) > D1 lower bound 0: LegalActions verifies an affordable target.
      cull_act = {:cast_spell, cull_oid, %{using: :normal}}
      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert cull_act in actions
      assert stats.unsure_count == 0
      refute cull_act in stats.unsure_actions
    end
  end

  # ============================================================================
  # 4. Direct Flow & ManaPool.restriction_counts Unit Tests
  # ============================================================================

  describe "Flow & ManaPool.restriction_counts/1" do
    test "ManaPool.restriction_counts/1 partitions restricted and plain units deterministically" do
      angel_pred = {:and, [:spell, {:subtype, "Angel"}]}

      pool =
        ManaPool.new()
        |> ManaPool.add(:W, 2)
        |> ManaPool.add_restricted(:W, angel_pred, 1)
        |> ManaPool.add_tagged(:R, {:trigger, 1})
        |> ManaPool.add(:G, 1)

      counts = ManaPool.restriction_counts(pool)
      assert {{:W, angel_pred}, 1} in counts
      assert {{:W, nil}, 2} in counts
      assert {{:R, nil}, 1} in counts
      assert {{:G, nil}, 1} in counts
    end

    test "Flow max_flow and min_cost_max_flow find globally optimal integral flows" do
      g =
        Flow.new()
        |> Flow.add_edge(:s, :a, 1, 100)
        |> Flow.add_edge(:s, :b, 1, 10)
        |> Flow.add_edge(:a, :t, 1, 0)
        |> Flow.add_edge(:b, :t, 1, 0)

      assert {2, _} = Flow.max_flow(g, :s, :t)
      assert {:ok, 1, final} = Flow.min_cost_max_flow(g, :s, :t, 1)
      pos = Flow.positive_forward_edges(final)
      assert Enum.any?(pos, &(&1.from == :s and &1.to == :b and &1.flow == 1))
      refute Enum.any?(pos, &(&1.from == :s and &1.to == :a))
    end
  end

  # ============================================================================
  # 5. Post-Review Regression Tests (Findings #1 to #6)
  # ============================================================================

  describe "Post-review regression tests" do
    test "Finding #1: X-activated ability with X-dependent target remains legal when probes are cached",
         %{store: store} do
      x_relic = %CardDefinition{
        oracle_id: "batch-c-x-destroy-relic",
        name: "Nullifying Engine",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [{:mana, %{X: 1}}, :tap],
            targets: [
              %TargetSpec{
                id: :t1,
                filter: {:and, [:creature, {:mana_value_eq, :x}]}
              }
            ],
            effect: {:destroy, {:target, :t1}}
          }
        ]
      }

      custom = put_custom_card(store, "Nullifying Engine", x_relic)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"relic" => "Nullifying Engine"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"}
              ],
              # Hand spell populates `acc.probes` before battlefield activations run.
              "hand" => [%{"elf" => "Llanowar Elves"}]
            },
            "bob" => %{
              "battlefield" => [%{"cub" => "Bear Cub"}]
            }
          },
          custom
        )

      relic_oid = obj_id(state, labels, "relic")
      cub_oid = obj_id(state, labels, "cub")

      actions = Engine.legal_actions(state, :alice)
      assert {:activate_ability, relic_oid, {:line, 1}} in actions

      # Confirm activating with X = 2 targeting Bear Cub succeeds end-to-end.
      {s1, _} = act!(state, :alice, {:activate_ability, relic_oid, {:line, 1}})
      {s2, _} = act!(s1, :alice, {:respond, 2})
      {s3, _} = act!(s2, :alice, {:respond, [{:object, cub_oid}]})
      assert_plan_accepted_by_engine!(s3, :alice, :all_sources)
    end

    test "Finding #2: exiled {X}{R} spell with mana_of_any_type? permission and kicker X spell remain accurate with cached probes",
         %{store: store} do
      x_red_spell =
        generic_spell("Blaze Spark", %{X: 1, R: 1}, types: [:sorcery], colors: [:red])

      kicked_x_spell = %CardDefinition{
        oracle_id: "batch-c-kicked-x-spell",
        name: "Kicked Flare",
        mana_cost: %{X: 1, R: 1},
        mana_value: 1,
        colors: [:red],
        supertypes: [],
        types: [:sorcery],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :kicker, cost: %{W: 1}},
          %{
            id: {:line, 2},
            line: 2,
            kind: :spell,
            # Unkicked requires a creature target; kicked needs 0 targets, forcing
            # LegalActions to prove the kicked payment when no creature is on board.
            targets: [
              %TargetSpec{
                id: :t1,
                filter: {:and, [:permanent, {:type, :creature}]},
                count: {:if_kicked, 0, 1}
              }
            ],
            effect: {:gain_life, :you, 1}
          }
        ]
      }

      custom =
        store
        |> put_custom_card("Blaze Spark", x_red_spell)
        |> put_custom_card("Kicked Flare", kicked_x_spell)

      {state0, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"i1" => "Island"},
                %{"i2" => "Island"}
              ],
              # Hand spell populates `acc.probes` before exile casts run.
              "hand" => [%{"opt" => "Opt"}],
              "exile" => [%{"blaze" => "Blaze Spark"}]
            },
            "bob" => %{}
          },
          custom
        )

      blaze_oid = obj_id(state0, labels, "blaze")

      perm_effect = %ContinuousEffect{
        id: 1,
        source_object_id: blaze_oid,
        controller_id: :alice,
        duration: :until_end_of_turn,
        filter: {:player, :you},
        affected_object_ids: MapSet.new([blaze_oid]),
        modifications: [
          {:rule,
           {:play_permission,
            %{
              from: :exile,
              filter: :affected,
              allow_lands?: false,
              mana_of_any_type?: true
            }}}
        ],
        timestamp: 1
      }

      state = %{state0 | continuous_effects: [perm_effect | state0.continuous_effects]}

      actions = Engine.legal_actions(state, :alice)

      assert Enum.any?(actions, fn
               {:cast_spell, ^blaze_oid, _plan} -> true
               _ -> false
             end)

      # Verify kicked X spell with map `kicker_cost` and cached probes actually exercises
      # the kicked branch (unkicked requires a creature target and fails on empty creatures).
      {k_short, k_short_labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"m" => "Mountain"}],
              "hand" => [
                %{"elf" => "Llanowar Elves"},
                %{"flare" => "Kicked Flare"}
              ]
            },
            "bob" => %{}
          },
          custom
        )

      flare_short = obj_id(k_short, k_short_labels, "flare")
      {short_acts, short_stats} = LegalActions.for_player_with_stats(k_short, :alice)
      refute {:cast_spell, flare_short, %{using: :normal}} in short_acts
      assert short_stats.unsure_count == 0

      {k_state, k_labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"m" => "Mountain"}, %{"p" => "Plains"}, %{"f" => "Forest"}],
              "hand" => [
                %{"elf" => "Llanowar Elves"},
                %{"flare" => "Kicked Flare"}
              ]
            },
            "bob" => %{}
          },
          custom
        )

      flare_oid = obj_id(k_state, k_labels, "flare")
      {k_acts, k_stats} = LegalActions.for_player_with_stats(k_state, :alice)
      assert {:cast_spell, flare_oid, %{using: :normal}} in k_acts
      assert k_stats.unsure_count == 0

      # Explicitly cast Kicked Flare kicked with X=1 and auto-pay {1}{R}{W}.
      {kicker_pr, _} = act!(k_state, :alice, {:cast_spell, flare_oid, %{using: :normal}})
      assert kicker_pr.pending_prompt.kind == :choose_kicker
      {x_pr, _} = act!(kicker_pr, :alice, {:respond, true})
      assert x_pr.pending_prompt.kind == :choose_x
      {pay_pr, _} = act!(x_pr, :alice, {:respond, 1})
      assert pay_pr.pending_prompt.kind == :pay_mana
      assert {:ok, cast_st, _evs} = Engine.handle_action(pay_pr, :alice, {:respond, :auto_pay})
      [stack_oid] = cast_st.zones[:stack]
      assert cast_st.objects[stack_oid].stack_data.kicked? == true
      assert cast_st.objects[stack_oid].stack_data.x_value == 1
      assert cast_st.objects[obj_id(k_state, k_labels, "m")].tapped?
      assert cast_st.objects[obj_id(k_state, k_labels, "p")].tapped?
      assert cast_st.objects[obj_id(k_state, k_labels, "f")].tapped?
    end

    test "Cut review #1: colored self-reduction on hybrid + {X} spell does not crash LegalActions with cached probes",
         %{store: store} do
      hybrid_x_reduced = %CardDefinition{
        oracle_id: "cut-review-1-hybrid-x",
        name: "Radiant Surge",
        mana_cost: %{:X => 1, {:hybrid, :W, :R} => 1},
        mana_value: 1,
        colors: [:white, :red],
        supertypes: [],
        types: [:sorcery],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :cost_reduction, mana: %{W: 1}},
          %{id: {:line, 2}, line: 2, kind: :spell, targets: [], effect: {:gain_life, :you, 1}}
        ]
      }

      custom = put_custom_card(store, "Radiant Surge", hybrid_x_reduced)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"f" => "Forest"}],
              # Llanowar Elves populates `acc.probes` before Radiant Surge is evaluated.
              "hand" => [
                %{"elf" => "Llanowar Elves"},
                %{"surge" => "Radiant Surge"}
              ]
            },
            "bob" => %{}
          },
          custom
        )

      surge_oid = obj_id(state, labels, "surge")
      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert {:cast_spell, surge_oid, %{using: :normal}} in actions
      assert stats.unsure_count == 0
    end

    test "Cut review #2: post-mana non-mana cost failures propagate verbatim instead of collapsing into :unsure or :insufficient_mana",
         %{store: store} do
      custom = put_custom_card(store, "Cinder Painland", damage_mana_land())

      # Seize the Spoils ({2}{R}, discard a card) with 3 Mountains, Cinder Painland (set aside), and empty other hand.
      {st_with_pain, lbl_l} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"card" => "Mountain", "count" => 3},
                %{"pain" => "Cinder Painland"}
              ],
              "hand" => [%{"spoils" => "Seize the Spoils"}]
            },
            "bob" => %{}
          },
          custom
        )

      spoils_l = obj_id(st_with_pain, lbl_l, "spoils")
      {actions_l, stats_l} = LegalActions.for_player_with_stats(st_with_pain, :alice)
      refute {:cast_spell, spoils_l, %{using: :normal}} in actions_l
      assert stats_l.unsure_count == 0

      {pay_l, _} = act!(st_with_pain, :alice, {:cast_spell, spoils_l, %{using: :normal}})

      assert {:error, :unpayable_cost} ==
               PaymentPlanner.plan(pay_l, :alice, sources: :all_sources)

      assert {:error, :unpayable_cost} ==
               Engine.handle_action(pay_l, :alice, {:respond, :auto_pay})

      # Without any set-aside source, :auto_pay still propagates :unpayable_cost (not :insufficient_mana).
      {st_plain, lbl_p} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"card" => "Mountain", "count" => 3}],
              "hand" => [%{"spoils" => "Seize the Spoils"}]
            },
            "bob" => %{}
          },
          store
        )

      spoils_p = obj_id(st_plain, lbl_p, "spoils")
      {pay_p, _} = act!(st_plain, :alice, {:cast_spell, spoils_p, %{using: :normal}})

      assert {:error, :unpayable_cost} ==
               Engine.handle_action(pay_p, :alice, {:respond, :auto_pay})
    end

    test "Cut review #3: unbounded X target search finds legal high-MV targets when probes are not yet cached",
         %{store: store} do
      x_destroy = %CardDefinition{
        oracle_id: "cut-review-3-x-destroy",
        name: "Titan Banish",
        mana_cost: %{X: 1},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:sorcery],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            targets: [
              %TargetSpec{
                id: :t1,
                filter: {:and, [:creature, {:controller, :opponent}, {:mana_value_eq, :x}]}
              }
            ],
            effect: {:destroy, {:target, :t1}}
          }
        ]
      }

      custom = put_custom_card(store, "Titan Banish", x_destroy)

      # Ramos (10 mana) + Hedron Archive (2 mana) = 12 mana, bf_count = 3 (old ceiling 10 < 12).
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{
                  "ramos" => %{
                    "card" => "Ramos, Dragon Engine",
                    "counters" => %{"+1/+1" => 5}
                  }
                },
                %{"archive" => "Hedron Archive"}
              ],
              "hand" => [%{"banish" => "Titan Banish"}]
            },
            "bob" => %{
              "battlefield" => [%{"ghalta" => "Ghalta, Primal Hunger"}]
            }
          },
          custom
        )

      banish_oid = obj_id(state, labels, "banish")
      ghalta_oid = obj_id(state, labels, "ghalta")

      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert {:cast_spell, banish_oid, %{using: :normal}} in actions
      assert stats.unsure_count == 0

      {s1, _} = act!(state, :alice, {:cast_spell, banish_oid, %{using: :normal}})
      {s2, _} = act!(s1, :alice, {:respond, 12})
      {s3, _} = act!(s2, :alice, {:respond, [{:object, ghalta_oid}]})
      assert_plan_accepted_by_engine!(s3, :alice, :all_sources)
    end

    test "Cut review #4: max_payable_x/4 is exact above 64 for static costs and marks clamped cost functions exact?: false",
         %{store: store} do
      {st0, labels} =
        build_state(
          %{
            "alice" => %{"hand" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{}
          },
          store
        )

      st70 = update_in(st0.players[:alice].mana_pool, &ManaPool.add(&1, :G, 70))
      cub_oid = obj_id(st70, labels, "cub")
      {pay_st, _} = act!(st70, :alice, {:cast_spell, cub_oid, %{using: :normal}})
      probes = PaymentPlanner.probe_sources(pay_st, :alice)

      assert {:ok, 70, %{exact?: true}} ==
               PaymentPlanner.max_payable_x(pay_st, :alice, %{X: 1}, probes: probes)

      # Cost function that stays {0} for all X is clamped at the cap and must report exact?: false.
      assert {:ok, max_x, %{exact?: false}} =
               PaymentPlanner.max_payable_x(pay_st, :alice, fn _x -> %{} end, probes: probes)

      assert max_x >= 64
    end

    test "Cut review #5: build_self_leave_exclusions excludes grantor self-leave and graveyard self-exile mana abilities",
         %{store: store, tidx: tidx} do
      grantor_relic = %CardDefinition{
        oracle_id: "cut-review-5-grantor",
        name: "Grantor Engine",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [{:sacrifice, :self}],
            targets: [],
            effect: {:add_mana, :R, 1}
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :static,
            source_zones: [:battlefield],
            filter: {:and, [:permanent, {:type, :creature}, {:controller, :you}]},
            modifications: [
              layer6:
                {:grant_ability,
                 %{
                   id: {:line, 1},
                   line: 1,
                   kind: :activated,
                   source_zones: [:battlefield],
                   cost: [{:mana, %{generic: 1}}, {:tap_object, :grantor}],
                   targets: [],
                   effect: {:gain_life, :you, 2}
                 }}
            ]
          }
        ]
      }

      gy_relic = %CardDefinition{
        oracle_id: "cut-review-5-gy-relic",
        name: "Graveyard Relic",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:graveyard],
            cost: [{:exile_from_graveyard, :self}],
            targets: [],
            effect: {:add_mana, :R, 1}
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :activated,
            source_zones: [:graveyard],
            cost: [{:mana, %{generic: 1}}, {:exile_from_graveyard, :self}],
            targets: [],
            effect: {:gain_life, :you, 2}
          }
        ]
      }

      custom =
        store
        |> put_custom_card("Grantor Engine", grantor_relic)
        |> put_custom_card("Graveyard Relic", gy_relic)

      # Case A: Grantor has lower OID than Treasure; planner must skip Grantor's self-sac and use Treasure.
      {st_g, lbl_g} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"grantor" => "Grantor Engine"},
                %{"cub" => "Bear Cub"},
                %{"tr" => %{"token_of" => "Brass's Bounty"}}
              ]
            },
            "bob" => %{}
          },
          custom,
          tidx
        )

      cub_oid = obj_id(st_g, lbl_g, "cub")
      tr_g_oid = obj_id(st_g, lbl_g, "tr")

      granted_ab =
        st_g
        |> Characteristics.get!(cub_oid)
        |> Map.fetch!(:abilities)
        |> Enum.find(&(&1.kind == :activated))

      assert {:activate_ability, cub_oid, granted_ab.id} in Engine.legal_actions(st_g, :alice)
      {pay_g, _} = act!(st_g, :alice, {:activate_ability, cub_oid, granted_ab.id})
      {plan_g, _} = assert_plan_accepted_by_engine!(pay_g, :alice, :all_sources)
      assert Enum.map(plan_g.activations, &elem(&1, 0)) == [tr_g_oid]

      # Case B: Graveyard Relic has lower OID than Treasure; planner must skip self-exile and use Treasure.
      {st_gy, lbl_gy} =
        build_state(
          %{
            "alice" => %{
              "graveyard" => [%{"gy" => "Graveyard Relic"}],
              "battlefield" => [%{"tr" => %{"token_of" => "Brass's Bounty"}}]
            },
            "bob" => %{}
          },
          custom,
          tidx
        )

      gy_oid = obj_id(st_gy, lbl_gy, "gy")
      tr_gy_oid = obj_id(st_gy, lbl_gy, "tr")
      assert {:activate_ability, gy_oid, {:line, 2}} in Engine.legal_actions(st_gy, :alice)
      {pay_gy, _} = act!(st_gy, :alice, {:activate_ability, gy_oid, {:line, 2}})
      {plan_gy, _} = assert_plan_accepted_by_engine!(pay_gy, :alice, :all_sources)
      assert Enum.map(plan_gy.activations, &elem(&1, 0)) == [tr_gy_oid]

      # Without Treasure, Graveyard Relic cannot exile itself to pay its own graveyard ability.
      {st_gy_alone, lbl_ga} =
        build_state(
          %{
            "alice" => %{"graveyard" => [%{"gy" => "Graveyard Relic"}]},
            "bob" => %{}
          },
          custom,
          tidx
        )

      gy_alone = obj_id(st_gy_alone, lbl_ga, "gy")

      refute {:activate_ability, gy_alone, {:line, 2}} in Engine.legal_actions(
               st_gy_alone,
               :alice
             )

      {pay_ga, _} = act!(st_gy_alone, :alice, {:activate_ability, gy_alone, {:line, 2}})
      assert {:error, :cannot_pay} == PaymentPlanner.plan(pay_ga, :alice, sources: :all_sources)
    end
  end

  # ============================================================================
  # 6. Guard Test: Foundations Mana Sources Classified as D1
  # ============================================================================

  describe "Foundations mana sources D1 guard" do
    @basic_land_subtypes ["Plains", "Island", "Swamp", "Mountain", "Forest"]

    test "every Foundations card and token with a mana ability (plus a land enchanted by New Horizons) is classified as D1",
         %{store: store, tidx: tidx} do
      unpayable_spell = generic_spell("Impossibly Expensive", %{generic: 99})
      custom = put_custom_card(store, "Impossibly Expensive", unpayable_spell)

      fdn_cards =
        Enum.map(tidx.card_oracle_ids, fn oid ->
          {:ok, defn} = CardStore.fetch_by_oracle_id(store, oid)
          {:card, defn}
        end)

      fdn_tokens =
        tidx.token_meta
        |> Map.keys()
        |> Enum.uniq()
        |> Enum.flat_map(fn oid ->
          case CardStore.fetch_by_oracle_id(store, oid) do
            {:ok, defn} -> [{:token, defn}]
            _ -> []
          end
        end)

      mana_sources =
        (fdn_cards ++ fdn_tokens)
        |> Enum.filter(fn {_kind, defn} -> has_mana_ability?(defn) end)

      assert length(mana_sources) > 50

      set_aside_names =
        Enum.flat_map(mana_sources, fn {kind, defn} ->
          classify_foundations_source(kind, defn, custom, tidx)
        end) ++ classify_new_horizons_land(custom, tidx)

      assert set_aside_names == []
    end

    defp classify_new_horizons_land(store, tidx) do
      {st, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"src" => "Forest"},
                %{"nh" => %{"card" => "New Horizons", "attached_to" => "src"}}
              ],
              "hand" => [%{"big" => "Impossibly Expensive"}]
            },
            "bob" => %{}
          },
          store,
          tidx
        )

      src_oid = obj_id(st, labels, "src")
      big_oid = obj_id(st, labels, "big")
      {pay_st, _} = act!(st, :alice, {:cast_spell, big_oid, %{using: :normal}})
      probes = PaymentPlanner.probe_sources(pay_st, :alice)

      assert length(Map.fetch!(probes.outcomes_by_oid, src_oid)) == 6

      case PaymentPlanner.plan(pay_st, :alice, sources: :all_sources, probes: probes) do
        {:error, :cannot_pay} -> []
        {:error, {:unsure, :set_aside_sources}} -> ["Forest + New Horizons"]
        other -> flunk("unexpected plan result for Forest + New Horizons: #{inspect(other)}")
      end
    end

    defp has_mana_ability?(%CardDefinition{
           abilities: abilities,
           types: types,
           subtypes: subtypes
         }) do
      Enum.any?(abilities, &Characteristics.mana_ability?/1) or
        (:land in types and Enum.any?(subtypes, &(&1 in @basic_land_subtypes)))
    end

    defp classify_foundations_source(kind, defn, store, tidx) do
      mana_abs = Enum.filter(defn.abilities, &Characteristics.mana_ability?/1)
      needs_filter_land? = Enum.any?(mana_abs, &has_mana_cost?/1)
      counters = required_self_counters(mana_abs)

      entry = build_guard_bf_entry(kind, defn, counters, tidx)
      bf = if needs_filter_land?, do: [entry, %{"feeder" => "Forest"}], else: [entry]

      {st0, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => bf,
              "hand" => [%{"big" => "Impossibly Expensive"}]
            },
            "bob" => %{}
          },
          store,
          tidx
        )

      src_oid = obj_id(st0, labels, "src")
      big_oid = obj_id(st0, labels, "big")
      st1 = apply_etb_choices(st0, src_oid, defn)

      {pay_st, _} = act!(st1, :alice, {:cast_spell, big_oid, %{using: :normal}})
      probes = PaymentPlanner.probe_sources(pay_st, :alice)

      assert Map.has_key?(probes.outcomes_by_oid, src_oid),
             "expected #{defn.name} to be activatable and probed in payment window"

      case PaymentPlanner.plan(pay_st, :alice, sources: :all_sources, probes: probes) do
        {:error, :cannot_pay} ->
          []

        {:error, {:unsure, :set_aside_sources}} ->
          [defn.name]

        other ->
          flunk("unexpected plan result for #{defn.name}: #{inspect(other)}")
      end
    end

    defp build_guard_bf_entry(:card, defn, counters, _tidx) do
      if map_size(counters) > 0 do
        %{"src" => %{"card" => defn.name, "counters" => counters}}
      else
        %{"src" => defn.name}
      end
    end

    defp build_guard_bf_entry(:token, defn, counters, tidx) do
      maker =
        Enum.find_value(tidx.by_maker, fn {maker_name, oids} ->
          if defn.oracle_id in oids, do: maker_name
        end)

      base = %{"token_of" => maker, "token_name" => defn.name}
      spec = if map_size(counters) > 0, do: Map.put(base, "counters", counters), else: base
      %{"src" => spec}
    end

    defp has_mana_cost?(%{cost: cost}) when is_list(cost) do
      Enum.any?(cost, &match?({:mana, _}, &1))
    end

    defp has_mana_cost?(_), do: false

    defp required_self_counters(mana_abs) do
      Enum.reduce(mana_abs, %{}, fn ab, acc ->
        Enum.reduce(Map.get(ab, :cost, []), acc, fn
          {:remove_counters, :self, kind, n}, m -> Map.update(m, kind, n, &max(&1, n))
          _, m -> m
        end)
      end)
    end

    defp apply_etb_choices(state, oid, defn) do
      text = inspect(defn.abilities)

      choices =
        %{}
        |> then(fn c ->
          if String.contains?(text, "{:chosen, :color}"), do: Map.put(c, :color, :green), else: c
        end)
        |> then(fn c ->
          if String.contains?(text, "{:chosen, :creature_type}"),
            do: Map.put(c, :creature_type, "Elf"),
            else: c
        end)

      if map_size(choices) > 0 do
        update_in(state.objects[oid].choices, &Map.merge(&1 || %{}, choices))
      else
        state
      end
    end
  end

  # ============================================================================
  # 7. Audit Findings Regression Tests (F1 to F8)
  # ============================================================================

  describe "Audit findings regression tests (F1 to F8)" do
    test "F1(a): ManaPool & PaymentPlanner address restricted pool mana by {type, restriction} (Secluded Courtyard x2 + Three Tree Mascot + Giada)",
         %{store: store} do
      angel_restr = %{
        spell: {:and, [:spell, {:type, :creature}, {:subtype, "Angel"}]},
        ability_source: {:and, [type: :creature, subtype: "Angel"]}
      }

      elf_restr = %{
        spell: {:and, [:spell, {:type, :creature}, {:subtype, "Elf"}]},
        ability_source: {:and, [type: :creature, subtype: "Elf"]}
      }

      # 1. Direct ManaPool validation & spending by {type, restriction}.
      pool =
        ManaPool.new()
        |> ManaPool.add_restricted(:W, angel_restr, 1)
        |> ManaPool.add_restricted(:W, elf_restr, 1)
        |> ManaPool.add(:W, 1)

      changeling_ability_ctx = %{
        kind: :ability,
        chars: %Characteristics{types: [:artifact, :creature], subtypes: ["Angel", "Elf"]},
        pred_ctx: %{}
      }

      angel_spell_ctx = %{
        kind: :spell,
        chars: %Characteristics{types: [:creature], subtypes: ["Angel"]},
        pred_ctx: %{zone: :stack}
      }

      # Selecting Elf-only {W} spends it and preserves Angel-only {W} and plain {W}.
      assert {:ok, %{W: 1}, %{{:W, ^elf_restr} => 1}} =
               ManaPool.validate_payment_with_units(
                 pool,
                 %{generic: 1},
                 %{{:W, elf_restr} => 1},
                 spend_context: changeling_ability_ctx
               )

      assert {:ok, after_elf, [], []} =
               ManaPool.spend_tracked_with_effects(
                 pool,
                 %{{:W, elf_restr} => 1},
                 [],
                 changeling_ability_ctx
               )

      rem_counts = ManaPool.restriction_counts(after_elf)
      assert {{:W, angel_restr}, 1} in rem_counts
      assert {{:W, nil}, 1} in rem_counts
      refute Enum.any?(rem_counts, &match?({{:W, ^elf_restr}, _}, &1))

      # Selecting unrestricted {:W, nil} leaves both restricted units intact.
      assert {:ok, after_plain, [], []} =
               ManaPool.spend_tracked_with_effects(
                 pool,
                 %{{:W, nil} => 1},
                 [],
                 changeling_ability_ctx
               )

      plain_rem = ManaPool.restriction_counts(after_plain)
      assert {{:W, angel_restr}, 1} in plain_rem
      assert {{:W, elf_restr}, 1} in plain_rem
      refute Enum.any?(plain_rem, &match?({{:W, nil}, _}, &1))

      # Requesting Elf-only {W} for an Angel spell is rejected.
      assert {:error, :insufficient_mana} ==
               ManaPool.validate_payment_with_units(
                 pool,
                 %{W: 1},
                 %{{:W, elf_restr} => 1},
                 spend_context: angel_spell_ctx
               )

      # Requesting more restricted units than present is rejected.
      assert {:error, :insufficient_mana} ==
               ManaPool.validate_payment_with_units(
                 pool,
                 %{generic: 2},
                 %{{:W, elf_restr} => 2},
                 spend_context: changeling_ability_ctx
               )

      # 2. Live Foundations scenario: Angel-only Secluded Courtyard tapped FIRST,
      #    Elf-only Secluded Courtyard tapped SECOND, Three Tree Mascot on board,
      #    casting Giada, Font of Hope ({1}{W}).
      {state0, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cy_angel" => "Secluded Courtyard"},
                %{"cy_elf" => "Secluded Courtyard"},
                %{"mascot" => "Three Tree Mascot"}
              ],
              "hand" => [%{"giada" => "Giada, Font of Hope"}]
            },
            "bob" => %{}
          },
          store
        )

      cy_angel = obj_id(state0, labels, "cy_angel")
      cy_elf = obj_id(state0, labels, "cy_elf")
      giada = obj_id(state0, labels, "giada")

      state1 =
        state0
        |> put_in([Access.key(:objects), cy_angel, Access.key(:choices)], %{
          creature_type: "Angel"
        })
        |> put_in([Access.key(:objects), cy_elf, Access.key(:choices)], %{creature_type: "Elf"})

      # Tap Angel Courtyard FIRST (so Angel-only {W} precedes Elf-only {W} in pool.units).
      {s_choose1, _} = act!(state1, :alice, {:activate_mana_ability, cy_angel, {:line, 3}})
      {s_after1, _} = act!(s_choose1, :alice, {:respond, :W})
      {s_choose2, _} = act!(s_after1, :alice, {:activate_mana_ability, cy_elf, {:line, 3}})
      {state, _} = act!(s_choose2, :alice, {:respond, :W})

      giada_act = {:cast_spell, giada, %{using: :normal}}
      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert giada_act in actions
      assert stats.unsure_count == 0

      {pay_st, _} = act!(state, :alice, giada_act)
      assert {:ok, plan} = PaymentPlanner.plan(pay_st, :alice, sources: :all_sources)
      assert [%{inner_pay: inner_pay}] = plan.step_details
      assert [{:W, chosen_restr, false}] = Map.keys(inner_pay)
      assert inspect(chosen_restr) =~ "Elf"

      assert {:ok, after_acts, _} = PaymentPlanner.execute_plan(pay_st, :alice, plan, [])

      assert {:ok, cast_state, _} =
               Engine.handle_action(after_acts, :alice, {:respond, %{pay: plan.unit_allocation}})

      assert Enum.any?(cast_state.zones[:stack], fn oid ->
               cast_state.objects[oid].entity_id == Map.fetch!(labels, "giada")
             end)
    end

    test "F1(b): stale probes cannot make a tapped land available",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"plains" => "Plains"}],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      plains = obj_id(state, labels, "plains")
      cub = obj_id(state, labels, "cub")

      # Probe while Plains is untapped, then tap Plains before calling plan_and_verify
      # with `probes_ready?: true` to ensure the caller cannot bypass validation.
      {pay_untapped, _} = act!(state, :alice, {:cast_spell, cub, %{using: :normal}})
      probes = PaymentPlanner.probe_sources(pay_untapped, :alice)

      pay_tapped =
        pay_untapped
        |> put_in([Access.key(:objects), plains, Access.key(:tapped?)], true)
        |> update_in(
          [Access.key(:players), :alice, Access.key(:mana_pool)],
          &ManaPool.add(&1, :G, 1)
        )

      assert {:error, :cannot_pay} ==
               PaymentPlanner.plan(pay_tapped, :alice,
                 sources: :auto,
                 probes: probes,
                 probes_ready?: true
               )

      refute PaymentPlanner.can_pay?(pay_tapped, :alice,
               sources: :auto,
               probes: probes,
               probes_ready?: true
             )
    end

    test "F2: stale/incomplete cached probes do not hide graveyard mana source or zone-sensitive object-cost mana source",
         %{store: store} do
      # 1. Muldrotha + graveyard artifact with {:exile_from_graveyard, :self}: Add {G}
      #    + Wildwood Scourge ({X}{G}) in graveyard.
      gy_mana_artifact = %CardDefinition{
        oracle_id: "f2-gy-mana-artifact",
        name: "Moss Bauble",
        mana_cost: %{generic: 1},
        mana_value: 1,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:graveyard],
            cost: [{:exile_from_graveyard, :self}],
            targets: [],
            effect: {:add_mana, %{G: 1}, 1}
          }
        ]
      }

      # 2. Zone-sensitive activation_condition mana source (requires >= 1 card in graveyard).
      cond_mana_relic = %CardDefinition{
        oracle_id: "f2-cond-mana-relic",
        name: "Grave Conduit",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [:tap],
            activation_condition: {:cmp, :gte, {:count, {:objects_in, :your_graveyard, :any}}, 1},
            targets: [],
            effect: {:add_mana, %{G: 1}, 1}
          }
        ]
      }

      custom =
        store
        |> put_custom_card("Moss Bauble", gy_mana_artifact)
        |> put_custom_card("Grave Conduit", cond_mana_relic)

      {st1, lbl1} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"muldrotha" => "Muldrotha, the Gravetide"}],
              "graveyard" => [%{"bauble" => "Moss Bauble"}, %{"scourge" => "Wildwood Scourge"}]
            },
            "bob" => %{}
          },
          custom
        )

      scourge_oid = obj_id(st1, lbl1, "scourge")
      muldrotha_oid = obj_id(st1, lbl1, "muldrotha")

      {actions1, stats1} = LegalActions.for_player_with_stats(st1, :alice)

      scourge_act =
        Enum.find(actions1, fn
          {:cast_spell, ^scourge_oid, %{using: :normal, as: :creature}} -> true
          _ -> false
        end)

      assert scourge_act ==
               {:cast_spell, scourge_oid, %{using: :normal, with: muldrotha_oid, as: :creature}}

      assert stats1.unsure_count == 0

      # Verify Engine.handle_action actually completes casting it for X = 0.
      {choose_x, _} = act!(st1, :alice, scourge_act)
      {pay_st, _} = act!(choose_x, :alice, {:respond, 0})
      bauble_oid = obj_id(st1, lbl1, "bauble")
      {after_exile, _} = act!(pay_st, :alice, {:activate_mana_ability, bauble_oid, {:line, 1}})
      assert {:ok, _, _} = Engine.handle_action(after_exile, :alice, {:respond, %{pay: %{G: 1}}})

      # 2. Zone-sensitive activation_condition mana source: Candidate 1 is in hand (so
      #    graveyard still has 1 card when Grave Conduit is probed during Candidate 1's
      #    :pay_mana), while Candidate 2 (Wildwood Scourge) leaves graveyard empty so
      #    Grave Conduit's activation_condition fails on re-probe!
      {st2, lbl2} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => ["Muldrotha, the Gravetide", %{"conduit" => "Grave Conduit"}],
              "hand" => [%{"div" => "Divination"}],
              "graveyard" => [%{"scourge2" => "Wildwood Scourge"}]
            },
            "bob" => %{}
          },
          custom
        )

      scourge2_oid = obj_id(st2, lbl2, "scourge2")
      {actions2, stats2} = LegalActions.for_player_with_stats(st2, :alice)

      refute Enum.any?(actions2, fn
               {:cast_spell, ^scourge2_oid, _} -> true
               _ -> false
             end)

      assert stats2.unsure_count == 0
    end

    test "F3: animated land creature (Crawling Barrens) takes creature tier below non-creature lands",
         %{store: store} do
      {state0, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"barrens" => "Crawling Barrens"},
                %{"cove" => "Tranquil Cove"},
                %{"forest" => "Forest"}
              ],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      barrens = obj_id(state0, labels, "barrens")
      cove = obj_id(state0, labels, "cove")
      forest = obj_id(state0, labels, "forest")
      cub = obj_id(state0, labels, "cub")

      # Animate Crawling Barrens via its real {4} ability into a 2/2 Elemental land creature.
      animate_barrens = fn st, b_oid ->
        st_mana = update_in(st.players[:alice].mana_pool, &ManaPool.add(&1, :C, 4))
        {st_pay, _} = act!(st_mana, :alice, {:activate_ability, b_oid, {:line, 2}})
        {st_stack, _} = act!(st_pay, :alice, {:respond, %{pay: %{C: 4}}})
        {st_pass1, _} = act!(st_stack, :alice, :pass_priority)
        {st_may, _} = act!(st_pass1, :bob, :pass_priority)
        {st_anim, _} = act!(st_may, :alice, {:respond, true})
        st_anim
      end

      state = animate_barrens.(state0, barrens)
      {:ok, barrens_chars} = Characteristics.get(state, barrens)
      assert :land in barrens_chars.types
      assert :creature in barrens_chars.types

      {pay_st, _} = act!(state, :alice, {:cast_spell, cub, %{using: :normal}})

      for policy <- [:auto, :lands_only] do
        assert {:ok, plan} = PaymentPlanner.plan(pay_st, :alice, sources: policy)
        tapped_oids = Enum.map(plan.activations, &elem(&1, 0)) |> Enum.sort()
        assert tapped_oids == Enum.sort([cove, forest])
        refute barrens in tapped_oids
      end

      # When non-creature lands alone are insufficient, :lands_only still taps animated Barrens.
      {state_min0, lbl_min} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"barrens" => "Crawling Barrens"}, %{"forest" => "Forest"}],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      b_min = obj_id(state_min0, lbl_min, "barrens")
      f_min = obj_id(state_min0, lbl_min, "forest")
      c_min = obj_id(state_min0, lbl_min, "cub")
      state_min = animate_barrens.(state_min0, b_min)
      {pay_min, _} = act!(state_min, :alice, {:cast_spell, c_min, %{using: :normal}})

      assert {:ok, plan_min} = PaymentPlanner.plan(pay_min, :alice, sources: :lands_only)

      assert Enum.map(plan_min.activations, &elem(&1, 0)) |> Enum.sort() ==
               Enum.sort([b_min, f_min])
    end

    test "F4: untargetable X-dependent spell is excluded even with set-aside mana; an unaffordable high-X spell is excluded",
         %{store: store} do
      x_mv_spell = %CardDefinition{
        oracle_id: "f4-x-mv-destroy",
        name: "X-Shatter",
        mana_cost: %{X: 1, G: 1},
        mana_value: 1,
        colors: [:green],
        supertypes: [],
        types: [:sorcery],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            targets: [
              %TargetSpec{
                id: :target,
                filter: {:and, [:permanent, :creature, {:mana_value_eq, :x}]}
              }
            ],
            effect: {:destroy, {:target, :target}}
          }
        ]
      }

      life_land = %CardDefinition{
        oracle_id: "f4-life-land",
        name: "Pain Meadow",
        mana_cost: %{},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:land],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [:tap, {:pay_life, 1}],
            targets: [],
            effect: {:add_mana, %{G: 1}, 1}
          }
        ]
      }

      custom =
        store
        |> put_custom_card("X-Shatter", x_mv_spell)
        |> put_custom_card("Pain Meadow", life_land)

      # 1. Empty battlefield (0 creatures) + Pain Meadow (set-aside) + Bear Cub (D1-payable
      #    with 2 Forests to populate acc.probes first) -> X-Shatter MUST NOT be listed and
      #    unsure_count == 0.
      {st_empty, lbl_empty} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => ["Forest", "Forest", "Pain Meadow"],
              "hand" => ["Bear Cub", %{"xs" => "X-Shatter"}]
            },
            "bob" => %{}
          },
          custom
        )

      xs_empty = obj_id(st_empty, lbl_empty, "xs")
      {acts_empty, stats_empty} = LegalActions.for_player_with_stats(st_empty, :alice)
      refute {:cast_spell, xs_empty, %{using: :normal}} in acts_empty
      assert stats_empty.unsure_count == 0

      # 2. Battlefield has Serra Angel (MV 5); Alice has 1 Forest + Pain Meadow (D1 max X=0,
      #    exact?: false). X=5 passes targeting and reaches :pay_mana -> exhausts both mana sources.
      {st_angel, lbl_angel} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => ["Forest", "Pain Meadow"],
              "hand" => [%{"xs" => "X-Shatter"}]
            },
            "bob" => %{"battlefield" => ["Serra Angel"]}
          },
          custom
        )

      xs_angel = obj_id(st_angel, lbl_angel, "xs")
      {acts_angel, stats_angel} = LegalActions.for_player_with_stats(st_angel, :alice)
      refute {:cast_spell, xs_angel, %{using: :normal}} in acts_angel
      assert stats_angel.unsure_count == 0
    end

    test "F5: audit 3x Gilded Lotus + Muldrotha board completes well under 250ms and :auto_pay reuses verified result",
         %{store: store} do
      {f5_state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"card" => "Gilded Lotus", "count" => 3},
                "Muldrotha, the Gravetide",
                %{"card" => "Plains", "count" => 3},
                %{"card" => "Island", "count" => 3},
                %{"card" => "Swamp", "count" => 2},
                %{"card" => "Mountain", "count" => 2},
                %{"card" => "Forest", "count" => 3},
                "Llanowar Elves",
                "Three Tree Mascot"
              ],
              "hand" => [
                "Plains",
                "Burst Lightning",
                "Stab",
                "Luminous Rebuke",
                "Banishing Light",
                %{"div" => "Divination"},
                "Day of Judgment"
              ],
              "graveyard" => [
                "Think Twice",
                "Bear Cub",
                "Expedition Map",
                "Banishing Light"
              ]
            },
            "bob" => %{
              "battlefield" => [
                %{"card" => "Forest", "count" => 4},
                %{"card" => "Bear Cub", "count" => 2}
              ],
              "hand" => []
            }
          },
          store
        )

      # Warm up once, then average 3 calls.
      actions = Engine.legal_actions(f5_state, :alice)
      assert length(actions) > 15

      {elapsed_us, _} =
        :timer.tc(fn ->
          for _ <- 1..3, do: Engine.legal_actions(f5_state, :alice)
        end)

      avg_ms = elapsed_us / 3_000
      assert avg_ms < 250.0, "expected F5 board legal_actions < 250ms, got #{avg_ms}ms"

      # Verify :auto_pay reuses the verified plan_and_verify result directly and emits
      # exact ordered activation + SpendMana + CastSpell events with zero duplication.
      div_oid = obj_id(f5_state, labels, "div")
      {pay_st, _} = act!(f5_state, :alice, {:cast_spell, div_oid, %{using: :normal}})

      assert {:ok, plan, verified_result} =
               PaymentPlanner.plan_and_verify(pay_st, :alice, sources: :auto)

      auto_result = Engine.handle_action(pay_st, :alice, {:respond, :auto_pay})
      assert auto_result == verified_result

      assert {:ok, ready_st, act_evs} = PaymentPlanner.execute_plan(pay_st, :alice, plan)

      manual_result =
        PaymentPlanner.prepend_events(
          act_evs,
          Engine.handle_action(ready_st, :alice, {:respond, %{pay: plan.unit_allocation}})
        )

      assert auto_result == manual_result
      assert {:ok, _cast_st, evs} = auto_result
      assert length(plan.activations) == 3

      assert Enum.map(evs, & &1.__struct__) == [
               Preme.Events.TapPermanent,
               Preme.Events.AddMana,
               Preme.Events.TapPermanent,
               Preme.Events.AddMana,
               Preme.Events.TapPermanent,
               Preme.Events.AddMana,
               Preme.Events.SpendMana,
               Preme.Events.CastSpell
             ]

      tapped_oids = for %Preme.Events.TapPermanent{object_id: oid} <- evs, do: oid
      assert tapped_oids == Enum.map(plan.activations, &elem(&1, 0))
    end

    test "F6: Stack.spell_spend_context includes source_object_id and matches PaymentPlanner",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => ["Forest"],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      cub = obj_id(state, labels, "cub")
      {pay_st, _} = act!(state, :alice, {:cast_spell, cub, %{using: :normal}})
      [stack_oid] = pay_st.zones[:stack]
      snap = Preme.Layers.evaluate_snapshot(pay_st)

      ctx_direct = Preme.Stack.spell_spend_context(pay_st, :alice, stack_oid)
      ctx_snap = Preme.Stack.spell_spend_context(pay_st, :alice, stack_oid, nil, snap)

      assert ctx_direct == ctx_snap
      assert ctx_snap.pred_ctx.source_object_id == stack_oid

      # Mana restricted to {:same_object, stack_oid} / :self matches via source_object_id.
      self_restricted_pool = ManaPool.add_restricted(ManaPool.new(), :G, :self, 2)
      pay_self = put_in(pay_st.players[:alice].mana_pool, self_restricted_pool)

      assert {:ok, %{activations: [], allocation: %{G: 2}}} =
               PaymentPlanner.plan(pay_self, :alice, sources: :auto)
    end

    test "F7: mana ability with two sequential :choose_mana prompts is set aside instead of misclassified as D1",
         %{store: store} do
      double_choice_rock = %CardDefinition{
        oracle_id: "f7-double-choice-rock",
        name: "Prism Chalice",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [:tap],
            targets: [],
            effect:
              {:seq,
               [
                 {:add_mana_choice, [:W, :U], 1},
                 {:add_mana_choice, [:B, :R], 1}
               ]}
          }
        ]
      }

      custom = put_custom_card(store, "Prism Chalice", double_choice_rock)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"chalice" => "Prism Chalice"}],
              "hand" => [%{"spell" => "Divination"}]
            },
            "bob" => %{}
          },
          custom
        )

      chalice = obj_id(state, labels, "chalice")
      spell = obj_id(state, labels, "spell")
      {pay_st, _} = act!(state, :alice, {:cast_spell, spell, %{using: :normal}})
      probes = PaymentPlanner.probe_sources(pay_st, :alice)

      outcomes = Map.fetch!(probes.outcomes_by_oid, chalice)
      assert outcomes != []
      assert Enum.all?(outcomes, &(not &1.d1_self_only?))

      assert {:error, :cannot_pay} = PaymentPlanner.plan(pay_st, :alice, sources: :all_sources)
    end

    test "F8: SSAP reverse-edge flow cancellation, Johnson potentials, repeatable mana, hybrid filter, :choose_x, and :choose_replacement_order probes",
         %{store: store} do
      # 1. Direct Flow.min_cost_max_flow requiring reverse-edge augmentation & potential update.
      #    Path 1 picks s->a->b->t (cost 1+1+1 = 3). Flow 2 MUST cancel a->b via reverse edge
      #    b->a (cost -1) to route s->a->t and s->b->t (total cost 1+5+5+1 = 12).
      g =
        Flow.new()
        |> Flow.add_edge(:s, :a, 1, 1)
        |> Flow.add_edge(:a, :b, 1, 1)
        |> Flow.add_edge(:b, :t, 1, 1)
        |> Flow.add_edge(:s, :b, 1, 5)
        |> Flow.add_edge(:a, :t, 1, 5)

      assert {:ok, 2, final} = Flow.min_cost_max_flow(g, :s, :t, 2)
      pos = Flow.positive_forward_edges(final)
      edge_pairs = Enum.map(pos, &{&1.from, &1.to}) |> Enum.sort()
      assert edge_pairs == [{:a, :t}, {:b, :t}, {:s, :a}, {:s, :b}]
      assert Enum.reduce(pos, 0, fn e, acc -> acc + e.flow * e.cost end) == 12

      # 2. End-to-end SSAP reverse-edge redirection: Tranquil Cove ({W}/{U}) + Giada
      #    (Angel-only {W}) casting a {W}{U} Angel redirects Cove from {W} to {U}.
      wu_angel =
        generic_spell("Azorius Seraph", %{W: 1, U: 1},
          types: [:creature],
          subtypes: ["Angel"],
          colors: [:white, :blue]
        )

      repeatable_rock = %CardDefinition{
        oracle_id: "f8-repeatable-rock",
        name: "Endless Dynamo",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [],
            targets: [],
            effect: {:add_mana, %{C: 1}, 1}
          }
        ]
      }

      hybrid_filter = %CardDefinition{
        oracle_id: "f8-hybrid-filter",
        name: "Azorius Prism",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [{:mana, %{{:hybrid, :W, :U} => 1}}, :tap],
            targets: [],
            effect: {:add_mana, %{G: 1}, 1}
          }
        ]
      }

      x_mana_relic = %CardDefinition{
        oracle_id: "f8-x-mana-relic",
        name: "Chalice of X",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [{:mana, %{X: 1}}, :tap],
            targets: [],
            effect: {:add_mana, %{C: 1}, :x}
          }
        ]
      }

      sac_mana_relic = %CardDefinition{
        oracle_id: "f8-sac-mana-relic",
        name: "Petal Relic",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [{:sacrifice, :self}],
            targets: [],
            effect: {:add_mana, %{G: 1}, 1}
          }
        ]
      }

      exile_instead_ench = %CardDefinition{
        oracle_id: "f8-exile-instead",
        name: "Rest Ward",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:enchantment],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :replacement,
            source_zones: [:battlefield],
            pattern: {:zone_move, %{from: :battlefield, to: :graveyard, object: :any}},
            modification: {:redirect, :exile}
          }
        ]
      }

      custom =
        store
        |> put_custom_card("Azorius Seraph", wu_angel)
        |> put_custom_card("Endless Dynamo", repeatable_rock)
        |> put_custom_card("Azorius Prism", hybrid_filter)
        |> put_custom_card("Chalice of X", x_mana_relic)
        |> put_custom_card("Petal Relic", sac_mana_relic)
        |> put_custom_card("Rest Ward", exile_instead_ench)

      # 2. Tranquil Cove + Giada casting Azorius Seraph ({W}{U}).
      {st_wu, lbl_wu} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"cove" => "Tranquil Cove"}, %{"giada" => "Giada, Font of Hope"}],
              "hand" => [%{"seraph" => "Azorius Seraph"}]
            },
            "bob" => %{}
          },
          custom
        )

      {pay_wu, _} =
        act!(st_wu, :alice, {:cast_spell, obj_id(st_wu, lbl_wu, "seraph"), %{using: :normal}})

      {plan_wu, _} = assert_plan_accepted_by_engine!(pay_wu, :alice, :auto)
      assert plan_wu.allocation == %{W: 1, U: 1}
      cove_oid = obj_id(st_wu, lbl_wu, "cove")
      assert {cove_oid, {:line, 3}, :U} in plan_wu.activations

      # 3. Repeatable mana source (`detect_repeatable?/5` -> true -> set aside).
      {st_rep, lbl_rep} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"dynamo" => "Endless Dynamo"}],
              "hand" => [%{"div" => "Divination"}]
            },
            "bob" => %{}
          },
          custom
        )

      {pay_rep, _} =
        act!(st_rep, :alice, {:cast_spell, obj_id(st_rep, lbl_rep, "div"), %{using: :normal}})

      probes_rep = PaymentPlanner.probe_sources(pay_rep, :alice)
      dynamo_oid = obj_id(st_rep, lbl_rep, "dynamo")
      assert [%{d1_self_only?: false}] = Map.fetch!(probes_rep.outcomes_by_oid, dynamo_oid)

      assert {:error, {:unsure, :set_aside_sources}} ==
               PaymentPlanner.plan(pay_rep, :alice, sources: :all_sources, probes: probes_rep)

      # 4. Hybrid-cost filter mana ability (`:choose_hybrid` in Prober & execute_plan).
      g_spell = generic_spell("Green Spark", %{G: 1}, colors: [:green])
      custom2 = put_custom_card(custom, "Green Spark", g_spell)

      {st_hf, lbl_hf} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"isl" => "Island"}, %{"prism" => "Azorius Prism"}],
              "hand" => [%{"spark" => "Green Spark"}]
            },
            "bob" => %{}
          },
          custom2
        )

      {pay_hf, _} =
        act!(st_hf, :alice, {:cast_spell, obj_id(st_hf, lbl_hf, "spark"), %{using: :normal}})

      {plan_hf, _} = assert_plan_accepted_by_engine!(pay_hf, :alice, :all_sources)
      assert Enum.any?(plan_hf.step_details, &(&1[:hybrid_choice] == %{U: 1}))

      # 5. `:choose_x` mana ability -> probed with extra_choice?: true -> set aside.
      {st_xm, lbl_xm} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"chalice" => "Chalice of X"}],
              "hand" => [%{"div" => "Divination"}]
            },
            "bob" => %{}
          },
          custom2
        )

      {pay_xm, _} =
        act!(st_xm, :alice, {:cast_spell, obj_id(st_xm, lbl_xm, "div"), %{using: :normal}})

      probes_xm = PaymentPlanner.probe_sources(pay_xm, :alice)
      chalice_oid = obj_id(st_xm, lbl_xm, "chalice")
      assert [%{d1_self_only?: false}] = Map.fetch!(probes_xm.outcomes_by_oid, chalice_oid)

      # 6. `:choose_replacement_order` during mana-ability probe -> set aside.
      {st_ro, lbl_ro} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"petal" => "Petal Relic"},
                %{"card" => "Rest Ward", "count" => 2}
              ],
              "hand" => [%{"div" => "Divination"}]
            },
            "bob" => %{}
          },
          custom2
        )

      {pay_ro, _} =
        act!(st_ro, :alice, {:cast_spell, obj_id(st_ro, lbl_ro, "div"), %{using: :normal}})

      probes_ro = PaymentPlanner.probe_sources(pay_ro, :alice)
      petal_oid = obj_id(st_ro, lbl_ro, "petal")
      assert [%{d1_self_only?: false}] = Map.fetch!(probes_ro.outcomes_by_oid, petal_oid)
    end

    test "Review Finding 1: opponent-owned :choose_replacement (CR 616.1) and unhandled mana-ability prompts set aside instead of returning :cannot_pay",
         %{store: store} do
      # 1a. Mana ability dealing damage to an opponent with two competing damage replacements
      #     emits :choose_replacement owned by :bob (prompt.player_id != :alice).
      opp_dmg_mana = %CardDefinition{
        oracle_id: "rev-f1-opp-dmg-mana",
        name: "Brimstone Well",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [:tap],
            targets: [],
            effect: {:seq, [{:deal_damage, :each_opponent, 1}, {:add_mana, %{G: 1}, 1}]}
          }
        ]
      }

      dmg_doubler = %CardDefinition{
        oracle_id: "rev-f1-dmg-doubler",
        name: "Furnace Ward",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:enchantment],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :replacement,
            source_zones: [:battlefield],
            pattern: {:damage, %{target: :you}},
            modification: {:multiply_amount, 2}
          }
        ]
      }

      # 1b. Mana ability asking an unhandled prompt (:choose_may via {:may, ...}) aborts
      #     probing and must still be recorded as set-aside under :all_sources.
      may_mana_rock = %CardDefinition{
        oracle_id: "rev-f1-may-mana-rock",
        name: "Oracle Chalice",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [:tap],
            targets: [],
            effect:
              {:seq,
               [
                 {:may, :controller, {:change_life, :gain, :controller, 1}},
                 {:add_mana, %{G: 1}, 1}
               ]}
          }
        ]
      }

      g_spell = generic_spell("Verdant Spark", %{G: 1}, colors: [:green])

      custom =
        store
        |> put_custom_card("Brimstone Well", opp_dmg_mana)
        |> put_custom_card("Furnace Ward", dmg_doubler)
        |> put_custom_card("Oracle Chalice", may_mana_rock)
        |> put_custom_card("Verdant Spark", g_spell)

      # 1a: Opponent-owned :choose_replacement -> probed as non-D1 set-aside, never :cannot_pay.
      {st_opp, lbl_opp} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"well" => "Brimstone Well"}],
              "hand" => [%{"spark" => "Verdant Spark"}]
            },
            "bob" => %{
              "battlefield" => [%{"card" => "Furnace Ward", "count" => 2}]
            }
          },
          custom
        )

      well_oid = obj_id(st_opp, lbl_opp, "well")
      spark_oid = obj_id(st_opp, lbl_opp, "spark")
      {pay_opp, _} = act!(st_opp, :alice, {:cast_spell, spark_oid, %{using: :normal}})

      # Confirm the ability genuinely emits a :bob-owned :choose_replacement prompt (CR 616.1).
      assert {:awaiting_input, :bob, %Preme.Prompt{kind: :choose_replacement}, _, _} =
               Preme.Stack.activate_mana_ability(pay_opp, :alice, well_oid, {:line, 1})

      probes_opp = PaymentPlanner.probe_sources(pay_opp, :alice)

      assert [%{d1_self_only?: false}] = Map.fetch!(probes_opp.outcomes_by_oid, well_oid)

      assert {:error, {:unsure, :set_aside_sources}} ==
               PaymentPlanner.plan(pay_opp, :alice, sources: :all_sources, probes: probes_opp)

      {acts_opp, stats_opp} = LegalActions.for_player_with_stats(st_opp, :alice)
      assert {:cast_spell, spark_oid, %{using: :normal}} in acts_opp
      assert stats_opp.unsure_count == 1

      # 1b: Unhandled prompt kind -> recorded in set_aside_abilities -> :unsure under :all_sources,
      #     and exact :cannot_pay under :auto.
      {st_may, lbl_may} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"chalice" => "Oracle Chalice"}],
              "hand" => [%{"spark" => "Verdant Spark"}]
            },
            "bob" => %{}
          },
          custom
        )

      chalice_oid = obj_id(st_may, lbl_may, "chalice")
      spark_may = obj_id(st_may, lbl_may, "spark")
      {pay_may, _} = act!(st_may, :alice, {:cast_spell, spark_may, %{using: :normal}})
      probes_may = PaymentPlanner.probe_sources(pay_may, :alice)

      assert MapSet.member?(probes_may.set_aside_abilities, {chalice_oid, {:line, 1}})

      assert {:error, {:unsure, :set_aside_sources}} ==
               PaymentPlanner.plan(pay_may, :alice, sources: :all_sources, probes: probes_may)

      # An unhandled prompt leaves the tap unmeasured (§23.3). Refusing
      # automatic execution does not establish that no safe outcome exists.
      assert {:error, {:unsure, :set_aside_sources}} ==
               PaymentPlanner.plan(pay_may, :alice, sources: :auto, probes: probes_may)

      {acts_may, stats_may} = LegalActions.for_player_with_stats(st_may, :alice)
      assert {:cast_spell, spark_may, %{using: :normal}} in acts_may
      assert stats_may.unsure_count == 1
    end

    test "Review Finding 2: probes_complete_for_state?/4 and probe_missing/4 detect mutable object state, life, turn-history, and library/opponent-graveyard changes",
         %{store: store} do
      life_land = %CardDefinition{
        oracle_id: "rev-f2-life-land",
        name: "Blood Basin",
        mana_cost: %{},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:land],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [:tap, {:pay_life, 2}],
            targets: [],
            effect: {:add_mana, %{G: 1}, 1}
          }
        ]
      }

      counter_rock = %CardDefinition{
        oracle_id: "rev-f2-counter-rock",
        name: "Charge Vessel",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [{:remove_counters, :self, "charge", 1}],
            targets: [],
            effect: {:add_mana, %{C: 1}, 1}
          }
        ]
      }

      custom =
        store
        |> put_custom_card("Blood Basin", life_land)
        |> put_custom_card("Charge Vessel", counter_rock)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"plains" => "Plains"},
                %{"mascot" => "Three Tree Mascot"},
                %{"basin" => "Blood Basin"},
                %{"vessel" => %{"card" => "Charge Vessel", "counters" => %{"charge" => 1}}}
              ],
              "hand" => [%{"div" => "Divination"}]
            },
            "bob" => %{}
          },
          custom
        )

      plains = obj_id(state, labels, "plains")
      mascot = obj_id(state, labels, "mascot")
      basin = obj_id(state, labels, "basin")
      vessel = obj_id(state, labels, "vessel")
      div_oid = obj_id(state, labels, "div")

      {pay_st, _} = act!(state, :alice, {:cast_spell, div_oid, %{using: :normal}})
      probes = PaymentPlanner.probe_sources(pay_st, :alice)

      assert PaymentPlanner.probes_complete_for_state?(probes, pay_st, :alice)

      # 1. Tapping a permanent invalidates completeness & probe_missing drops its outcomes.
      tapped_st = put_in(pay_st.objects[plains].tapped?, true)
      refute PaymentPlanner.probes_complete_for_state?(probes, tapped_st, :alice)
      refreshed_tapped = PaymentPlanner.probe_missing(probes, tapped_st, :alice)
      refute Map.has_key?(refreshed_tapped.outcomes_by_oid, plains)
      assert PaymentPlanner.probes_complete_for_state?(refreshed_tapped, tapped_st, :alice)

      # 2. Removing counters invalidates completeness & probe_missing drops outcomes.
      no_counter_st = put_in(pay_st.objects[vessel].counters, %{})
      refute PaymentPlanner.probes_complete_for_state?(probes, no_counter_st, :alice)
      refreshed_cnt = PaymentPlanner.probe_missing(probes, no_counter_st, :alice)
      refute Map.has_key?(refreshed_cnt.outcomes_by_oid, vessel)

      # 3. Recording a once-per-turn activation invalidates completeness & drops outcomes.
      used_mascot_st =
        update_in(pay_st.turn_history.ability_activations, &Map.put(&1, {mascot, {:line, 2}}, 1))

      refute PaymentPlanner.probes_complete_for_state?(probes, used_mascot_st, :alice)
      refreshed_mascot = PaymentPlanner.probe_missing(probes, used_mascot_st, :alice)
      refute Map.has_key?(refreshed_mascot.outcomes_by_oid, mascot)

      # 4. Dropping player.life below life cost invalidates life-paying source & drops it.
      low_life_st = put_in(pay_st.players[:alice].life, 1)
      refute PaymentPlanner.probes_complete_for_state?(probes, low_life_st, :alice)
      refreshed_life = PaymentPlanner.probe_missing(probes, low_life_st, :alice)
      refute Map.has_key?(refreshed_life.outcomes_by_oid, basin)

      # 5. Moving a library card (zones change outside battlefield/hand/gy/exile) invalidates reprobe_oids.
      [top_lib | rest_lib] = pay_st.zones[{:library, :alice}]
      lib_changed_st = put_in(pay_st.zones[{:library, :alice}], rest_lib)
      assert is_integer(top_lib)
      refute PaymentPlanner.probes_complete_for_state?(probes, lib_changed_st, :alice)
    end

    test "Review Finding 3: CR 202.3e mana_value cost reduction at X > 0 is respected by LegalActions when probes are cached",
         %{store: store} do
      # Spell costs {X}{1}{G}: base MV = 2 (at X = 0, unreduced cost is {1}{G}).
      # With "Spells you cast with mana value 4 or greater cost {3} less", choosing X = 2
      # gives stack mana value 4 (CR 202.3e), reducing {3}{G} to {G} — castable with 1 Forest!
      threshold_x_spell =
        generic_spell("Threshold Surge", %{X: 1, generic: 1, G: 1}, colors: [:green])

      mv_reducer = %CardDefinition{
        oracle_id: "rev-f3-mv-reducer",
        name: "Big Spell Conduit",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:enchantment],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            source_zones: [:battlefield],
            filter: {:player, :you},
            modifications: [
              {:rule, {:cost_reduction, %{filter: {:mana_value_cmp, :gte, 4}, amount: 3}}}
            ]
          }
        ]
      }

      custom =
        store
        |> put_custom_card("Threshold Surge", threshold_x_spell)
        |> put_custom_card("Big Spell Conduit", mv_reducer)

      # Llanowar Elves ({G}) is in hand BEFORE Threshold Surge so acc.probes is already cached
      # when Threshold Surge reaches :choose_x.
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => ["Forest", "Big Spell Conduit"],
              "hand" => ["Llanowar Elves", %{"surge" => "Threshold Surge"}]
            },
            "bob" => %{}
          },
          custom
        )

      surge_oid = obj_id(state, labels, "surge")
      surge_act = {:cast_spell, surge_oid, %{using: :normal}}

      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert surge_act in actions
      assert stats.unsure_count == 0

      # Confirm Engine.handle_action completes casting Threshold Surge for X = 2 with 1 Forest.
      {choose_x, _} = act!(state, :alice, surge_act)
      {pay_st, _} = act!(choose_x, :alice, {:respond, 2})
      assert {:ok, _cast_st, _evs} = Engine.handle_action(pay_st, :alice, {:respond, :auto_pay})
    end
  end

  # ============================================================================
  # 8. D54 & D65 Regression Tests (Snow Spec Alignment & Activation Typespecs)
  # ============================================================================

  describe "D54: snow mana unit classes, D(:S), snow filters, and §23.3 spec alignment" do
    test "ManaPool.unit_class_counts/1 returns 3-tuples while restriction_counts/1 returns 2-tuples, and §23.3 matches" do
      snow_g = ManaPool.add_special(ManaPool.new(), :G, 1, snow_source?: true)
      assert ManaPool.unit_class_counts(snow_g) == [{{:G, nil, true}, 1}]
      assert ManaPool.restriction_counts(snow_g) == [{{:G, nil}, 1}]

      doc = File.read!("docs/core/23-batch-b-for-drivers-legal-actions-automatic-payment.md")
      assert doc =~ "ManaPool.unit_class_counts/1"
      assert doc =~ "P_{t,r,s}"
      assert doc =~ "M_outer(t, snow?)"
      assert doc =~ "D(:S)"
      assert doc =~ "requires_snow_input?"
      assert doc =~ "10, 11, 12, 13"
      assert doc =~ "100, 101, 102, 103"
      assert doc =~ "13 < 20"
      assert doc =~ "103 < 200"
    end

    test "D1Solver preserves D(:S) under any_type?: true and enforces snow-only filter inputs with 3-tuple unit keys" do
      spend_ctx = %{kind: :spell, chars: %{types: [:creature], subtypes: ["Elf"]}}
      filter_ctx = %{kind: :ability, chars: %{types: [:artifact], subtypes: []}}

      # Other case 1: {S}{1} with any_type?: true still requires snow mana for {S}.
      nonsnow_pool = ManaPool.add(ManaPool.new(), :G, 2)
      assert :infeasible == D1Solver.solve(nonsnow_pool, [], %{S: 1, generic: 1}, spend_ctx, true)

      mixed_pool =
        ManaPool.new()
        |> ManaPool.add(:G, 1)
        |> ManaPool.add_special(:R, 1, snow_source?: true)

      assert {:ok, plan_any} =
               D1Solver.solve(mixed_pool, [], %{S: 1, W: 1}, spend_ctx, true)

      assert plan_any.unit_allocation == %{{:G, nil, false} => 1, {:R, nil, true} => 1}

      # Other case 2: 1-for-1 snow-input filter rejects non-snow mana and accepts snow mana.
      snow_filter = %{
        kind: :filter,
        oid: 10,
        land?: false,
        creature?: false,
        filter_spend_context: filter_ctx,
        outcomes: [
          %{
            oid: 10,
            ab_id: {:line, 1},
            land?: false,
            creature?: false,
            chosen_mana: :U,
            hybrid_choice: nil,
            mana_cost: %{S: 1},
            filter_spend_context: filter_ctx,
            mana_added: ManaPool.add(ManaPool.new(), :U, 1),
            total_yield: 1,
            object_costs: [],
            taps_self?: true,
            leaves_self?: false,
            removes_self_counters?: false,
            alters_battlefield?: false,
            d1_self_only?: true,
            auto_eligible?: false,
            lands_only_eligible?: false
          }
        ]
      }

      assert :infeasible ==
               D1Solver.solve(
                 ManaPool.add(ManaPool.new(), :C, 1),
                 [snow_filter],
                 %{U: 1},
                 spend_ctx,
                 false
               )

      assert {:ok, filter_plan} =
               D1Solver.solve(
                 ManaPool.add_special(ManaPool.new(), :C, 1, snow_source?: true),
                 [snow_filter],
                 %{U: 1},
                 spend_ctx,
                 false
               )

      assert filter_plan.activations == [{10, {:line, 1}, :U}]
      assert [%{inner_pay: %{{:C, nil, true} => 1}}] = filter_plan.step_details
      assert filter_plan.unit_allocation == %{{:U, nil, false} => 1}
    end

    test "D1Solver prefers non-snow over snow across restricted/unrestricted and colorless/colored units, and ManaPool accepts plain, 2-tuple, and 3-tuple keys" do
      elf_restr = %{spell: {:subtype, "Elf"}}
      spend_ctx = %{kind: :spell, chars: %{types: [:creature], subtypes: ["Elf"]}}

      # All 8 unit classes present; spending {1} must pick restricted colorless non-snow (10),
      # and each next pair prefers non-snow over snow.
      full_pool =
        ManaPool.new()
        |> ManaPool.add_special(:C, 1, restriction: elf_restr, snow_source?: true)
        |> ManaPool.add_special(:C, 1, restriction: elf_restr, snow_source?: false)
        |> ManaPool.add_special(:G, 1, restriction: elf_restr, snow_source?: true)
        |> ManaPool.add_special(:G, 1, restriction: elf_restr, snow_source?: false)
        |> ManaPool.add_special(:C, 1, snow_source?: true)
        |> ManaPool.add(:C, 1)
        |> ManaPool.add_special(:G, 1, snow_source?: true)
        |> ManaPool.add(:G, 1)

      assert {:ok, p1} = D1Solver.solve(full_pool, [], %{generic: 1}, spend_ctx, false)
      assert p1.unit_allocation == %{{:C, elf_restr, false} => 1}

      assert {:ok, p2} = D1Solver.solve(full_pool, [], %{generic: 2}, spend_ctx, false)
      assert p2.unit_allocation == %{{:C, elf_restr, false} => 1, {:C, elf_restr, true} => 1}

      assert {:ok, p3} = D1Solver.solve(full_pool, [], %{generic: 3}, spend_ctx, false)

      assert p3.unit_allocation == %{
               {:C, elf_restr, false} => 1,
               {:C, elf_restr, true} => 1,
               {:G, elf_restr, false} => 1
             }

      # Close case: ManaPool.validate_payment_with_units/4 accepts plain, 2-tuple, and 3-tuple keys.
      assert {:ok, %{G: 1}, nil} =
               ManaPool.validate_payment_with_units(full_pool, %{G: 1}, %{G: 1},
                 spend_context: spend_ctx
               )

      assert {:ok, %{G: 1}, %{{:G, ^elf_restr} => 1}} =
               ManaPool.validate_payment_with_units(
                 full_pool,
                 %{G: 1},
                 %{{:G, elf_restr} => 1},
                 spend_context: spend_ctx
               )

      assert {:ok, %{G: 1}, %{{:G, nil, true} => 1}} =
               ManaPool.validate_payment_with_units(
                 full_pool,
                 %{S: 1},
                 %{{:G, nil, true} => 1},
                 spend_context: spend_ctx
               )
    end
  end

  describe "D65: activation typespecs and any_combination?: true mana abilities" do
    test "D1Solver.extracted_plan, PaymentPlanner.activation, Prober.outcome, and ManaPool.type_combinations/2 specs align" do
      {:ok, d1_types} = Code.Typespec.fetch_types(D1Solver)

      {:type, {:extracted_plan, extracted_ast, []}} =
        Enum.find(d1_types, &match?({:type, {:extracted_plan, _, _}}, &1))

      formatted_extracted =
        Macro.to_string(Code.Typespec.type_to_quoted({:extracted_plan, extracted_ast, []}))

      assert formatted_extracted =~ "activation()" or
               formatted_extracted =~ "[ManaCost.mana_type()]"

      {:ok, mp_specs} = Code.Typespec.fetch_specs(ManaPool)
      assert Enum.any?(mp_specs, &match?({{:type_combinations, 2}, _}, &1))

      {:ok, d1_specs} = Code.Typespec.fetch_specs(D1Solver)
      assert Enum.any?(d1_specs, &match?({{:expand_bundle_choices, 5}, _}, &1))

      {:ok, prober_types} = Code.Typespec.fetch_types(Preme.PaymentPlanner.Prober)

      {:type, {:outcome, outcome_ast, []}} =
        Enum.find(prober_types, &match?({:type, {:outcome, _, _}}, &1))

      formatted_outcome =
        Macro.to_string(Code.Typespec.type_to_quoted({:outcome, outcome_ast, []}))

      assert formatted_outcome =~ "[Preme.ManaCost.mana_type()]"
      assert formatted_outcome =~ "independent_colors"
    end

    test "any_combination?: true produces a list of mana types across compact D1, non-compact D1, and Search, while single-choice and fixed mana stay atom/nil",
         %{store: store} do
      wu_spell = generic_spell("Azorius Test", %{W: 1, U: 1}, colors: [:white, :blue])

      compact_combo_land = %CardDefinition{
        oracle_id: "d65-compact-combo-land",
        name: "Prism Oasis",
        mana_cost: nil,
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:land],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            targets: [],
            cost: [:tap],
            effect: {:add_mana_choice, [:W, :U, :B, :R, :G], 2, %{any_combination?: true}}
          }
        ]
      }

      non_compact_combo_land = %CardDefinition{
        oracle_id: "d65-non-compact-combo-land",
        name: "Spell Prism Oasis",
        mana_cost: nil,
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:land],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            targets: [],
            cost: [:tap],
            effect:
              {:add_mana_choice, [:W, :U, :B, :R, :G], 2,
               %{
                 any_combination?: true,
                 on_spend_effect: %{
                   filter: {:type, :sorcery},
                   modifications: [],
                   duration: :until_end_of_turn
                 }
               }}
          }
        ]
      }

      search_combo_artifact = %CardDefinition{
        oracle_id: "d65-search-combo-artifact",
        name: "Prism Lotus",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            targets: [],
            cost: [:tap, {:sacrifice, :self}],
            effect:
              {:seq,
               [
                 {:add_mana_choice, [:W, :U, :B, :R, :G], 2, %{any_combination?: true}},
                 {:deal_damage, :controller, 1}
               ]}
          }
        ]
      }

      single_choice_land = %CardDefinition{
        oracle_id: "d65-single-choice-land",
        name: "Single Prism",
        mana_cost: nil,
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:land],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            targets: [],
            cost: [:tap],
            effect: {:add_mana_choice, [:W, :U, :B, :R, :G], 1}
          }
        ]
      }

      custom =
        store
        |> put_custom_card("Azorius Test", wu_spell)
        |> put_custom_card("Prism Oasis", compact_combo_land)
        |> put_custom_card("Spell Prism Oasis", non_compact_combo_land)
        |> put_custom_card("Prism Lotus", search_combo_artifact)
        |> put_custom_card("Single Prism", single_choice_land)

      # Reported case: compact D1 any_combination?: true land paying {W}{U}.
      {st1, l1} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"oasis" => "Prism Oasis"}],
              "hand" => [%{"spell" => "Azorius Test"}]
            },
            "bob" => %{}
          },
          custom
        )

      oasis_oid = obj_id(st1, l1, "oasis")
      {pay1, _} = act!(st1, :alice, {:cast_spell, obj_id(st1, l1, "spell"), %{using: :normal}})
      {plan1, _} = assert_plan_accepted_by_engine!(pay1, :alice, :auto)
      assert [{^oasis_oid, {:line, 1}, chosen1}] = plan1.activations
      assert is_list(chosen1) and Enum.sort(chosen1) == [:U, :W]

      # Other case 1: non-compact any_combination?: true (on_spend_effect forces Prober enumeration).
      {st2, l2} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"oasis" => "Spell Prism Oasis"}],
              "hand" => [%{"spell" => "Azorius Test"}]
            },
            "bob" => %{}
          },
          custom
        )

      oasis2_oid = obj_id(st2, l2, "oasis")
      {pay2, _} = act!(st2, :alice, {:cast_spell, obj_id(st2, l2, "spell"), %{using: :normal}})
      {plan2, _} = assert_plan_accepted_by_engine!(pay2, :alice, :auto)
      assert [{^oasis2_oid, {:line, 1}, chosen2}] = plan2.activations
      assert is_list(chosen2) and Enum.sort(chosen2) == [:U, :W]

      # Other case 2: Search-driven any_combination?: true (life-gain side effect sets it aside).
      {st3, l3} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"lotus" => "Prism Lotus"}],
              "hand" => [%{"spell" => "Azorius Test"}]
            },
            "bob" => %{}
          },
          custom
        )

      lotus_oid = obj_id(st3, l3, "lotus")
      {pay3, _} = act!(st3, :alice, {:cast_spell, obj_id(st3, l3, "spell"), %{using: :normal}})
      {plan3, _} = assert_plan_accepted_by_engine!(pay3, :alice, :all_sources)
      assert [{^lotus_oid, {:line, 1}, chosen3}] = plan3.activations
      assert is_list(chosen3) and Enum.sort(chosen3) == [:U, :W]

      # Close cases: single-color choice stays atom; fixed mana stays nil.
      {st4, l4} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"prism" => "Single Prism"}, %{"island" => "Island"}],
              "hand" => [%{"spell" => "Azorius Test"}]
            },
            "bob" => %{}
          },
          custom
        )

      prism_oid = obj_id(st4, l4, "prism")
      island_oid = obj_id(st4, l4, "island")
      {pay4, _} = act!(st4, :alice, {:cast_spell, obj_id(st4, l4, "spell"), %{using: :normal}})
      {plan4, _} = assert_plan_accepted_by_engine!(pay4, :alice, :auto)
      assert {prism_oid, {:line, 1}, :W} in plan4.activations
      assert Enum.any?(plan4.activations, &match?({^island_oid, _, nil}, &1))
    end
  end

  # ============================================================================
  # 9. D66 & D67 Regression Tests (Ordered Auto-Pay Events & Kicked-X Payments)
  # ============================================================================

  describe "D66: ordered automatic-payment events and verified-result reuse" do
    test "limit-tracked mana source emits TapPermanent, AddMana, ActivateAbility, SpendMana, and CastSpell in exact order",
         %{store: store} do
      limited_land = %CardDefinition{
        oracle_id: "d66-limited-land",
        name: "Once-Per-Turn Spring",
        mana_cost: nil,
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:land],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            targets: [],
            cost: [:tap],
            max_per_turn: 1,
            effect: {:add_mana, :U, 1}
          }
        ]
      }

      custom = put_custom_card(store, "Once-Per-Turn Spring", limited_land)

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"spring" => "Once-Per-Turn Spring"}],
              "hand" => [%{"opt" => "Opt"}]
            },
            "bob" => %{}
          },
          custom
        )

      spring_oid = obj_id(state, labels, "spring")
      opt_oid = obj_id(state, labels, "opt")
      {pay_st, _} = act!(state, :alice, {:cast_spell, opt_oid, %{using: :normal}})

      assert {:ok, plan, verified_result} =
               PaymentPlanner.plan_and_verify(pay_st, :alice, sources: :auto)

      auto_result = Engine.handle_action(pay_st, :alice, {:respond, :auto_pay})
      assert auto_result == verified_result

      assert {:ok, ready_st, act_evs} = PaymentPlanner.execute_plan(pay_st, :alice, plan)

      manual_result =
        PaymentPlanner.prepend_events(
          act_evs,
          Engine.handle_action(ready_st, :alice, {:respond, %{pay: plan.unit_allocation}})
        )

      assert auto_result == manual_result
      assert {:ok, _cast_st, evs} = auto_result

      assert Enum.map(evs, & &1.__struct__) == [
               Preme.Events.TapPermanent,
               Preme.Events.AddMana,
               Preme.Events.ActivateAbility,
               Preme.Events.SpendMana,
               Preme.Events.CastSpell
             ]

      assert [
               %Preme.Events.TapPermanent{object_id: ^spring_oid},
               %Preme.Events.AddMana{mana_type: :U, amount: 1},
               %Preme.Events.ActivateAbility{source_object_id: ^spring_oid, stack_object_id: nil},
               %Preme.Events.SpendMana{allocation: %{U: 1}},
               %Preme.Events.CastSpell{}
             ] = evs
    end

    test "non-mana activated ability and optional-cost :auto_pay emit exact ordered events and reuse plan_and_verify; pool-only taps nothing",
         %{store: store} do
      relic = %CardDefinition{
        oracle_id: "d66-activated-relic",
        name: "Healing Relic",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            targets: [],
            cost: [{:mana, %{generic: 1, G: 1}}],
            effect: {:gain_life, :you, 2}
          }
        ]
      }

      custom = put_custom_card(store, "Healing Relic", relic)

      # Non-mana activated ability: TapPermanent, AddMana, TapPermanent, AddMana, SpendMana, ActivateAbility.
      {st_ab, lbl_ab} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"relic" => "Healing Relic"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"}
              ]
            },
            "bob" => %{}
          },
          custom
        )

      relic_oid = obj_id(st_ab, lbl_ab, "relic")
      {pay_ab, _} = act!(st_ab, :alice, {:activate_ability, relic_oid, {:line, 1}})

      assert {:ok, plan_ab, verified_ab} =
               PaymentPlanner.plan_and_verify(pay_ab, :alice, sources: :auto)

      auto_ab = Engine.handle_action(pay_ab, :alice, {:respond, :auto_pay})
      assert auto_ab == verified_ab
      assert {:ok, _after_ab, evs_ab} = auto_ab

      assert Enum.map(evs_ab, & &1.__struct__) == [
               Preme.Events.TapPermanent,
               Preme.Events.AddMana,
               Preme.Events.TapPermanent,
               Preme.Events.AddMana,
               Preme.Events.SpendMana,
               Preme.Events.ActivateAbility
             ]

      assert for(%Preme.Events.TapPermanent{object_id: oid} <- evs_ab, do: oid) ==
               Enum.map(plan_ab.activations, &elem(&1, 0))

      assert %Preme.Events.ActivateAbility{source_object_id: ^relic_oid, stack_object_id: s_oid} =
               List.last(evs_ab)

      assert is_integer(s_oid)

      # Optional payment prompt (:pay_optional_cost via Ward {2} on Tolarian Terror).
      {st_w, lbl_w} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"s" => "Swamp"}, %{"f1" => "Forest"}, %{"f2" => "Forest"}],
              "hand" => [%{"stab" => "Stab"}]
            },
            "bob" => %{"battlefield" => [%{"terror" => "Tolarian Terror"}]}
          },
          store
        )

      {tgt_pr, _} =
        act!(st_w, :alice, {:cast_spell, obj_id(st_w, lbl_w, "stab"), %{using: :normal}})

      {pay_stab, _} = act!(tgt_pr, :alice, {:respond, [{:object, obj_id(st_w, lbl_w, "terror")}]})
      {on_stack, _} = act!(pay_stab, :alice, {:respond, :auto_pay})
      {passed, _} = act!(on_stack, :alice, :pass_priority)
      {ward_pr, _} = act!(passed, :bob, :pass_priority)
      assert ward_pr.pending_prompt.kind == :pay_optional_cost

      assert {:ok, plan_w, verified_w} =
               PaymentPlanner.plan_and_verify(ward_pr, :alice, sources: :auto)

      auto_w = Engine.handle_action(ward_pr, :alice, {:respond, :auto_pay})
      assert auto_w == verified_w
      assert {:ok, _after_w, evs_w} = auto_w

      assert Enum.take(Enum.map(evs_w, & &1.__struct__), 5) == [
               Preme.Events.TapPermanent,
               Preme.Events.AddMana,
               Preme.Events.TapPermanent,
               Preme.Events.AddMana,
               Preme.Events.SpendMana
             ]

      assert for(%Preme.Events.TapPermanent{object_id: oid} <- evs_w, do: oid) ==
               Enum.map(plan_w.activations, &elem(&1, 0))

      # Close case: pool-only :auto_pay emits SpendMana + CastSpell with zero taps.
      {st_pool, lbl_pool} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"i1" => "Island"}],
              "hand" => [%{"opt" => "Opt"}]
            },
            "bob" => %{}
          },
          store
        )

      st_pool = update_in(st_pool.players[:alice].mana_pool, &ManaPool.add(&1, :U, 1))

      {pay_pool, _} =
        act!(st_pool, :alice, {:cast_spell, obj_id(st_pool, lbl_pool, "opt"), %{using: :normal}})

      assert {:ok, %{activations: []}, verified_pool} =
               PaymentPlanner.plan_and_verify(pay_pool, :alice, sources: :auto)

      auto_pool = Engine.handle_action(pay_pool, :alice, {:respond, :auto_pay})
      assert auto_pool == verified_pool
      assert {:ok, after_pool, evs_pool} = auto_pool

      assert Enum.map(evs_pool, & &1.__struct__) == [
               Preme.Events.SpendMana,
               Preme.Events.CastSpell
             ]

      refute after_pool.objects[obj_id(st_pool, lbl_pool, "i1")].tapped?
    end
  end

  describe "D67: kicked-X payments across LegalActions and PaymentPlanner" do
    test "kicked-only X spell with X-dependent target forces kicked=true and X>0 with cached probes, while unkicked close cases remain accurate",
         %{store: store} do
      kicked_x_target_spell = %CardDefinition{
        oracle_id: "d67-kicked-x-mv-spell",
        name: "Kicked Meltdown",
        mana_cost: %{X: 1, R: 1},
        mana_value: 1,
        colors: [:red],
        supertypes: [],
        types: [:sorcery],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :kicker, cost: %{W: 1}},
          %{
            id: {:line, 2},
            line: 2,
            kind: :spell,
            targets: [
              # Unkicked requires a creature (absent); kicked targets an artifact with MV == X.
              %TargetSpec{
                id: :t1,
                filter: {:and, [:permanent, {:type, :creature}]},
                count: {:if_kicked, 0, 1}
              },
              %TargetSpec{
                id: :t2,
                filter: {:and, [:permanent, {:type, :artifact}, {:mana_value_eq, :x}]},
                count: {:if_kicked, 1, 0}
              }
            ],
            effect: {:gain_life, :you, 1}
          }
        ]
      }

      unkicked_ok_spell = %CardDefinition{
        oracle_id: "d67-unkicked-ok",
        name: "Optional Kick Bolt",
        mana_cost: %{X: 1, R: 1},
        mana_value: 1,
        colors: [:red],
        supertypes: [],
        types: [:sorcery],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :kicker, cost: %{W: 1}},
          %{
            id: {:line, 2},
            line: 2,
            kind: :spell,
            targets: [
              %TargetSpec{
                id: :t1,
                filter: {:and, [:permanent, {:type, :creature}]},
                count: {:if_kicked, 1, 0}
              }
            ],
            effect: {:gain_life, :you, 1}
          }
        ]
      }

      custom =
        store
        |> put_custom_card("Kicked Meltdown", kicked_x_target_spell)
        |> put_custom_card("Optional Kick Bolt", unkicked_ok_spell)

      # Other case 1a: Mind Stone (MV 2) requires kicked=true AND X=2 -> total {2}{R}{W}.
      # With only 3 lands (Mountain + Plains + Forest), cannot pay {2}{R}{W}.
      {st_short, lbl_short} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => ["Mountain", "Plains", "Forest"],
              "hand" => ["Llanowar Elves", %{"melt" => "Kicked Meltdown"}]
            },
            "bob" => %{"battlefield" => [%{"stone" => "Mind Stone"}]}
          },
          custom
        )

      melt_short = obj_id(st_short, lbl_short, "melt")
      {acts_short, stats_short} = LegalActions.for_player_with_stats(st_short, :alice)
      refute {:cast_spell, melt_short, %{using: :normal}} in acts_short
      assert stats_short.unsure_count == 0

      # Other case 1b: Adding a 4th land (Island) makes kicked X=2 ({2}{R}{W}) legal with cached probes.
      {st_ok, lbl_ok} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => ["Mountain", "Plains", "Forest", "Island"],
              "hand" => ["Llanowar Elves", %{"melt" => "Kicked Meltdown"}]
            },
            "bob" => %{"battlefield" => [%{"stone" => "Mind Stone"}]}
          },
          custom
        )

      melt_ok = obj_id(st_ok, lbl_ok, "melt")
      stone_oid = obj_id(st_ok, lbl_ok, "stone")
      {acts_ok, stats_ok} = LegalActions.for_player_with_stats(st_ok, :alice)
      assert {:cast_spell, melt_ok, %{using: :normal}} in acts_ok
      assert stats_ok.unsure_count == 0

      # Other case 2: Direct PaymentPlanner check on kicked X=2 (succeeds) vs kicked X=3 (:cannot_pay).
      {kicker_p, _} = act!(st_ok, :alice, {:cast_spell, melt_ok, %{using: :normal}})
      {x_p, _} = act!(kicker_p, :alice, {:respond, true})
      {tgt_p, _} = act!(x_p, :alice, {:respond, 2})
      {pay_p, _} = act!(tgt_p, :alice, {:respond, [{:object, stone_oid}]})

      assert {:ok, plan_k2, {:ok, cast_st, _}} =
               PaymentPlanner.plan_and_verify(pay_p, :alice, sources: :auto)

      assert length(plan_k2.activations) == 4
      [stack_oid] = cast_st.zones[:stack]
      assert cast_st.objects[stack_oid].stack_data.kicked? == true
      assert cast_st.objects[stack_oid].stack_data.x_value == 2

      # Same kicked branch without Plains cannot pay {W} kicker.
      {st_no_w, lbl_no_w} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => ["Mountain", "Forest", "Forest", "Island"],
              "hand" => [%{"melt" => "Kicked Meltdown"}]
            },
            "bob" => %{"battlefield" => [%{"stone" => "Mind Stone"}]}
          },
          custom
        )

      {kp2, _} =
        act!(st_no_w, :alice, {:cast_spell, obj_id(st_no_w, lbl_no_w, "melt"), %{using: :normal}})

      {xp2, _} = act!(kp2, :alice, {:respond, true})
      {tp2, _} = act!(xp2, :alice, {:respond, 2})
      {pp2, _} = act!(tp2, :alice, {:respond, [{:object, obj_id(st_no_w, lbl_no_w, "stone")}]})
      assert {:error, :cannot_pay} == PaymentPlanner.plan(pp2, :alice, sources: :all_sources)

      # Close case 1: With a creature on board, Kicked Meltdown IS legal unkicked with just 1 Mountain.
      {st_close1, lbl_close1} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => ["Mountain"],
              "hand" => [%{"melt" => "Kicked Meltdown"}]
            },
            "bob" => %{"battlefield" => ["Bear Cub"]}
          },
          custom
        )

      {acts_c1, stats_c1} = LegalActions.for_player_with_stats(st_close1, :alice)
      assert {:cast_spell, obj_id(st_close1, lbl_close1, "melt"), %{using: :normal}} in acts_c1
      assert stats_c1.unsure_count == 0

      # Close case 2: Optional Kick Bolt ({:if_kicked, 1, 0}) on empty-creature board is legal unkicked with 1 Mountain.
      {st_close2, lbl_close2} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => ["Mountain"],
              "hand" => [%{"bolt" => "Optional Kick Bolt"}]
            },
            "bob" => %{}
          },
          custom
        )

      {acts_c2, stats_c2} = LegalActions.for_player_with_stats(st_close2, :alice)
      assert {:cast_spell, obj_id(st_close2, lbl_close2, "bolt"), %{using: :normal}} in acts_c2
      assert stats_c2.unsure_count == 0
    end
  end

  # ============================================================================
  # 10. D68 Engine-Level Interacting-Sources & Post-Mana Cost Agreement Tests
  # ============================================================================

  describe "D68: interacting sources and post-mana costs" do
    test "return-to-hand mana source enables post-mana discard even when D1 lands suffice",
         %{store: store} do
      bounce_mountain = %CardDefinition{
        oracle_id: "d68-bounce-mountain",
        name: "Bounce Mountain",
        mana_cost: nil,
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:land],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            targets: [],
            cost: [
              :tap,
              {:return_to_hand, {:and, [:permanent, {:type, :land}, {:controller, :you}]}, 1}
            ],
            effect: {:add_mana, :R, 1}
          }
        ]
      }

      custom = put_custom_card(store, "Bounce Mountain", bounce_mountain)

      # Board with 3 Mountains + Bounce Mountain + Seize the Spoils ({2}{R}, discard a card) and empty other hand.
      # D1 pays {2}{R} from 3 Mountains and fails post-mana discard; activating Bounce Mountain returns a Mountain
      # to hand so post-mana discard succeeds.
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"bm" => "Bounce Mountain"},
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"}
              ],
              "hand" => [%{"spoils" => "Seize the Spoils"}]
            },
            "bob" => %{}
          },
          custom
        )

      spoils_oid = obj_id(state, labels, "spoils")
      bm_oid = obj_id(state, labels, "bm")
      m1_oid = obj_id(state, labels, "m1")
      m2_oid = obj_id(state, labels, "m2")
      m3_oid = obj_id(state, labels, "m3")

      # 1. Manual payment succeeds.
      {pay0, _} = act!(state, :alice, {:cast_spell, spoils_oid, %{using: :normal}})
      {ret_pr, _} = act!(pay0, :alice, {:activate_mana_ability, bm_oid, {:line, 1}})
      {pay1, _} = act!(ret_pr, :alice, {:respond, [m1_oid]})

      {pay2, _} =
        act!(pay1, :alice, {:activate_mana_ability, m2_oid, {:intrinsic_mana, "Mountain"}})

      {pay3, _} =
        act!(pay2, :alice, {:activate_mana_ability, m3_oid, {:intrinsic_mana, "Mountain"}})

      {disc_pr, _} = act!(pay3, :alice, {:respond, %{pay: %{R: 3}}})
      assert disc_pr.pending_prompt.kind == :pay_cost_objects
      [returned_oid] = disc_pr.pending_prompt.options.candidates

      assert {:ok, _committed, _} =
               Engine.handle_action(disc_pr, :alice, {:respond, [returned_oid]})

      # 2. PaymentPlanner.plan/3 and execute_plan replay agree with manual play.
      assert {:ok, plan, {:awaiting_input, :alice, %{kind: :pay_cost_objects}, after_pay, _}} =
               PaymentPlanner.plan_and_verify(pay0, :alice, sources: :all_sources)

      assert Enum.any?(plan.activations, &(elem(&1, 0) == bm_oid))
      assert {:ok, ready, _} = PaymentPlanner.execute_plan(pay0, :alice, plan)

      assert {:awaiting_input, :alice, %{kind: :pay_cost_objects}, ^after_pay, _} =
               Engine.handle_action(ready, :alice, {:respond, %{pay: plan.unit_allocation}})

      # 3. LegalActions agrees with zero uncertainty.
      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      assert {:cast_spell, spoils_oid, %{using: :normal}} in actions
      assert stats.unsure_count == 0
    end

    test "graveyard-supplying mana sources enable post-mana exile-from-graveyard",
         %{store: store} do
      # Case A: Cobbled Lancer ({U}, exile a creature card from graveyard) with Island + Wild Cantor.
      {st_wc, lbl_wc} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"island" => "Island"}, %{"cantor" => "Wild Cantor"}],
              "hand" => [%{"lancer" => "Cobbled Lancer"}]
            },
            "bob" => %{}
          },
          store
        )

      lancer_wc = obj_id(st_wc, lbl_wc, "lancer")
      cantor_oid = obj_id(st_wc, lbl_wc, "cantor")

      # Manual: sacrifice Wild Cantor for {U}, pay {U}, exile Wild Cantor from graveyard.
      {pay_wc, _} = act!(st_wc, :alice, {:cast_spell, lancer_wc, %{using: :normal}})

      cantor_ab =
        pay_wc
        |> Characteristics.get!(cantor_oid)
        |> Map.fetch!(:abilities)
        |> Enum.find(&Characteristics.mana_ability?/1)
        |> Map.fetch!(:id)

      {choose_wc, _} = act!(pay_wc, :alice, {:activate_mana_ability, cantor_oid, cantor_ab})
      {after_wc, _} = act!(choose_wc, :alice, {:respond, :U})
      {exile_pr, _} = act!(after_wc, :alice, {:respond, %{pay: %{U: 1}}})
      assert exile_pr.pending_prompt.kind == :pay_cost_objects
      [gy_cantor] = exile_pr.pending_prompt.options.candidates
      assert {:ok, _, _} = Engine.handle_action(exile_pr, :alice, {:respond, [gy_cantor]})

      # Planner & LegalActions agree.
      assert {:ok, plan_wc} = PaymentPlanner.plan(pay_wc, :alice, sources: :all_sources)
      assert Enum.any?(plan_wc.activations, &(elem(&1, 0) == cantor_oid))
      {acts_wc, stats_wc} = LegalActions.for_player_with_stats(st_wc, :alice)
      assert {:cast_spell, lancer_wc, %{using: :normal}} in acts_wc
      assert stats_wc.unsure_count == 0

      # Case B: Cobbled Lancer with Bog Witch + Island + Swamp + Bear Cub in hand.
      {st_bw, lbl_bw} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"witch" => "Bog Witch"},
                %{"island" => "Island"},
                %{"swamp" => "Swamp"}
              ],
              "hand" => [%{"lancer" => "Cobbled Lancer"}, %{"bear" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      lancer_bw = obj_id(st_bw, lbl_bw, "lancer")
      witch_oid = obj_id(st_bw, lbl_bw, "witch")
      swamp_oid = obj_id(st_bw, lbl_bw, "swamp")
      island_oid = obj_id(st_bw, lbl_bw, "island")
      bear_oid = obj_id(st_bw, lbl_bw, "bear")

      # Manual: tap Swamp, activate Bog Witch (pay {B}, discard Bear Cub), tap Island, pay {U}, exile Bear Cub.
      {pay_bw, _} = act!(st_bw, :alice, {:cast_spell, lancer_bw, %{using: :normal}})

      {pay_bw1, _} =
        act!(pay_bw, :alice, {:activate_mana_ability, swamp_oid, {:intrinsic_mana, "Swamp"}})

      {bw_mana, _} = act!(pay_bw1, :alice, {:activate_mana_ability, witch_oid, {:line, 1}})
      {bw_disc, _} = act!(bw_mana, :alice, {:respond, %{pay: %{B: 1}}})
      {pay_bw2, _} = act!(bw_disc, :alice, {:respond, [bear_oid]})

      {pay_bw3, _} =
        act!(pay_bw2, :alice, {:activate_mana_ability, island_oid, {:intrinsic_mana, "Island"}})

      {exile_bw, _} = act!(pay_bw3, :alice, {:respond, %{pay: %{U: 1}}})
      [gy_bear] = exile_bw.pending_prompt.options.candidates
      assert {:ok, _, _} = Engine.handle_action(exile_bw, :alice, {:respond, [gy_bear]})

      # Planner & LegalActions agree.
      assert {:ok, plan_bw} = PaymentPlanner.plan(pay_bw, :alice, sources: :all_sources)
      assert Enum.any?(plan_bw.activations, &(elem(&1, 0) == witch_oid))
      {acts_bw, stats_bw} = LegalActions.for_player_with_stats(st_bw, :alice)
      assert {:cast_spell, lancer_bw, %{using: :normal}} in acts_bw
      assert stats_bw.unsure_count == 0
    end

    test "mana-source ordering and enabling interactions agree across manual, plan, and legal_actions",
         %{store: store} do
      sac_elf = %CardDefinition{
        oracle_id: "d68-sac-elf",
        name: "Sacrifice Elf",
        mana_cost: %{G: 1},
        mana_value: 1,
        colors: [:green],
        supertypes: [],
        types: [:creature],
        subtypes: ["Elf"],
        power: 1,
        toughness: 1,
        layout: "normal",
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            targets: [],
            cost: [{:sacrifice, :self}],
            effect: {:add_mana, :G, 1}
          }
        ]
      }

      custom = put_custom_card(store, "Sacrifice Elf", sac_elf)

      # Interaction 1: Elvish Archdruid + Sacrifice Elf paying Darksteel Ingot ({3}).
      # Archdruid MUST tap while Sacrifice Elf is on battlefield ({G}{G}), then Sacrifice Elf adds {G}.
      {st_elf, lbl_elf} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"sac" => "Sacrifice Elf"}, %{"arch" => "Elvish Archdruid"}],
              "hand" => [%{"ingot" => "Darksteel Ingot"}]
            },
            "bob" => %{}
          },
          custom
        )

      ingot_elf = obj_id(st_elf, lbl_elf, "ingot")
      arch_oid = obj_id(st_elf, lbl_elf, "arch")
      sac_oid = obj_id(st_elf, lbl_elf, "sac")

      {pay_elf, _} = act!(st_elf, :alice, {:cast_spell, ingot_elf, %{using: :normal}})
      {p_elf1, _} = act!(pay_elf, :alice, {:activate_mana_ability, arch_oid, {:line, 2}})
      {p_elf2, _} = act!(p_elf1, :alice, {:activate_mana_ability, sac_oid, {:line, 1}})
      assert {:ok, _, _} = Engine.handle_action(p_elf2, :alice, {:respond, %{pay: %{G: 3}}})

      assert {:ok, plan_elf} = PaymentPlanner.plan(pay_elf, :alice, sources: :all_sources)
      assert Enum.map(plan_elf.activations, &elem(&1, 0)) == [arch_oid, sac_oid]
      {acts_elf, stats_elf} = LegalActions.for_player_with_stats(st_elf, :alice)
      assert {:cast_spell, ingot_elf, %{using: :normal}} in acts_elf
      assert stats_elf.unsure_count == 0

      # Interaction 2: Mox Opal + 2x Lotus Petal paying Darksteel Ingot ({3}).
      {st_mox, lbl_mox} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"p1" => "Lotus Petal"},
                %{"p2" => "Lotus Petal"},
                %{"opal" => "Mox Opal"}
              ],
              "hand" => [%{"ingot" => "Darksteel Ingot"}]
            },
            "bob" => %{}
          },
          store
        )

      ingot_mox = obj_id(st_mox, lbl_mox, "ingot")
      opal_oid = obj_id(st_mox, lbl_mox, "opal")
      p1_oid = obj_id(st_mox, lbl_mox, "p1")
      p2_oid = obj_id(st_mox, lbl_mox, "p2")

      {pay_mox, _} = act!(st_mox, :alice, {:cast_spell, ingot_mox, %{using: :normal}})
      {c_opal, _} = act!(pay_mox, :alice, {:activate_mana_ability, opal_oid, {:line, 1}})
      {mox1, _} = act!(c_opal, :alice, {:respond, :G})
      {c_p1, _} = act!(mox1, :alice, {:activate_mana_ability, p1_oid, {:line, 1}})
      {mox2, _} = act!(c_p1, :alice, {:respond, :G})
      {c_p2, _} = act!(mox2, :alice, {:activate_mana_ability, p2_oid, {:line, 1}})
      {mox3, _} = act!(c_p2, :alice, {:respond, :G})
      assert {:ok, _, _} = Engine.handle_action(mox3, :alice, {:respond, %{pay: %{G: 3}}})

      assert {:ok, plan_mox} = PaymentPlanner.plan(pay_mox, :alice, sources: :all_sources)
      assert elem(hd(plan_mox.activations), 0) == opal_oid
      {acts_mox, stats_mox} = LegalActions.for_player_with_stats(st_mox, :alice)
      assert {:cast_spell, ingot_mox, %{using: :normal}} in acts_mox
      assert stats_mox.unsure_count == 0

      # Interaction 3: Morselhoarder (-1/-1 counter) enables Circle of Elders (ferocious).
      {st_ce, lbl_ce} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"circle" => "Circle of Elders"},
                %{"card" => "Morselhoarder", "counters" => %{"-1/-1" => 1}, "label" => "morsel"}
              ],
              "hand" => [%{"ingot" => "Darksteel Ingot"}]
            },
            "bob" => %{}
          },
          store
        )

      ingot_ce = obj_id(st_ce, lbl_ce, "ingot")
      circle_oid = obj_id(st_ce, lbl_ce, "circle")

      morsel_oid =
        Enum.find_value(st_ce.objects, fn {id, o} -> o.base.name == "Morselhoarder" && id end)

      {pay_ce, _} = act!(st_ce, :alice, {:cast_spell, ingot_ce, %{using: :normal}})
      {c_mor, _} = act!(pay_ce, :alice, {:activate_mana_ability, morsel_oid, {:line, 2}})
      {ce1, _} = act!(c_mor, :alice, {:respond, :G})
      {ce2, _} = act!(ce1, :alice, {:activate_mana_ability, circle_oid, {:line, 2}})
      assert {:ok, _, _} = Engine.handle_action(ce2, :alice, {:respond, %{pay: %{G: 1, C: 2}}})

      assert {:ok, _plan_ce} = PaymentPlanner.plan(pay_ce, :alice, sources: :all_sources)
      {acts_ce, stats_ce} = LegalActions.for_player_with_stats(st_ce, :alice)
      assert {:cast_spell, ingot_ce, %{using: :normal}} in acts_ce
      assert stats_ce.unsure_count == 0
    end

    test "close cases: post-mana sacrifice conflicts agree across manual, plan, and legal_actions",
         %{store: store} do
      sac_creature_green = %CardDefinition{
        oracle_id: "d68-sac-creature-green",
        name: "Green Offering",
        mana_cost: %{G: 1},
        mana_value: 1,
        colors: [:green],
        supertypes: [],
        types: [:sorcery],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :additional_cost, cost: [{:sacrifice, :creature, 1}]},
          %{id: {:line, 2}, line: 2, kind: :spell, targets: [], effect: {:gain_life, :you, 1}}
        ]
      }

      custom = put_custom_card(store, "Green Offering", sac_creature_green)

      # Negative close case: Bone Splinters ({B}, sacrifice a creature) with ONLY Blood Pet.
      {st_neg, lbl_neg} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"pet" => "Blood Pet"}],
              "hand" => [%{"bs" => "Bone Splinters"}]
            },
            "bob" => %{"battlefield" => [%{"tgt" => "Bear Cub"}]}
          },
          store
        )

      bs_neg = obj_id(st_neg, lbl_neg, "bs")
      tgt_neg = obj_id(st_neg, lbl_neg, "tgt")
      pet_neg = obj_id(st_neg, lbl_neg, "pet")

      # Manual: sacrificing Blood Pet for {B} leaves no creature to sacrifice.
      {t_pr, _} = act!(st_neg, :alice, {:cast_spell, bs_neg, %{using: :normal}})
      {p_neg, _} = act!(t_pr, :alice, {:respond, [{:object, tgt_neg}]})
      {p_neg1, _} = act!(p_neg, :alice, {:activate_mana_ability, pet_neg, {:line, 1}})

      assert {:error, :unpayable_cost} =
               Engine.handle_action(p_neg1, :alice, {:respond, %{pay: %{B: 1}}})

      assert {:error, _} = PaymentPlanner.plan(p_neg, :alice, sources: :all_sources)
      {acts_neg, stats_neg} = LegalActions.for_player_with_stats(st_neg, :alice)
      refute {:cast_spell, bs_neg, %{using: :normal}} in acts_neg
      assert stats_neg.unsure_count == 0

      # Positive close case 1: Swamp + Blood Pet pays Bone Splinters (tap Swamp, sac Blood Pet).
      {st_pos, lbl_pos} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => ["Swamp", "Blood Pet"],
              "hand" => [%{"bs" => "Bone Splinters"}]
            },
            "bob" => %{"battlefield" => [%{"tgt" => "Bear Cub"}]}
          },
          store
        )

      bs_pos = obj_id(st_pos, lbl_pos, "bs")
      {tp_pos, _} = act!(st_pos, :alice, {:cast_spell, bs_pos, %{using: :normal}})
      {pay_pos, _} = act!(tp_pos, :alice, {:respond, [{:object, obj_id(st_pos, lbl_pos, "tgt")}]})
      assert {:ok, _} = PaymentPlanner.plan(pay_pos, :alice, sources: :all_sources)
      {acts_pos, stats_pos} = LegalActions.for_player_with_stats(st_pos, :alice)
      assert {:cast_spell, bs_pos, %{using: :normal}} in acts_pos
      assert stats_pos.unsure_count == 0

      # Positive close case 2: Llanowar Elves alone taps for {G}, then sacrifices itself for Green Offering.
      {st_tap_sac, lbl_ts} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"elf" => "Llanowar Elves"}],
              "hand" => [%{"off" => "Green Offering"}]
            },
            "bob" => %{}
          },
          custom
        )

      off_oid = obj_id(st_tap_sac, lbl_ts, "off")
      elf_oid = obj_id(st_tap_sac, lbl_ts, "elf")
      {pay_ts, _} = act!(st_tap_sac, :alice, {:cast_spell, off_oid, %{using: :normal}})
      {pay_ts1, _} = act!(pay_ts, :alice, {:activate_mana_ability, elf_oid, {:line, 1}})
      {sac_pr, _} = act!(pay_ts1, :alice, {:respond, %{pay: %{G: 1}}})
      assert {:ok, _, _} = Engine.handle_action(sac_pr, :alice, {:respond, [elf_oid]})

      assert {:ok, _} = PaymentPlanner.plan(pay_ts, :alice, sources: :all_sources)
      {acts_ts, stats_ts} = LegalActions.for_player_with_stats(st_tap_sac, :alice)
      assert {:cast_spell, off_oid, %{using: :normal}} in acts_ts
      assert stats_ts.unsure_count == 0
    end
  end
end
