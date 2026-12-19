defmodule Preme.BatchBDriversTest do
  @moduledoc """
  Unit tests for Batch B driver-facing APIs:
    1. Legal actions (`Engine.legal_actions/2` / `Preme.LegalActions`)
    2. Automatic payment (`Preme.PaymentPlanner` and `:auto_pay` prompt answers)
    3. Per-viewer event filtering (`Projection.filter_events/4`)
    4. Oracle-wide invariant checks (`Preme.Oracle.Checks`)
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.ManaPool
  alias Preme.Oracle.Checks
  alias Preme.Oracle.Setup
  alias Preme.Oracle.TokenIndex
  alias Preme.PaymentPlanner
  alias Preme.Projection
  alias Preme.TargetSpec
  alias Preme.TestCardStore

  setup_all do
    store = TestCardStore.default!()
    {:ok, tidx} = TokenIndex.load_default()
    %{store: store, tidx: tidx}
  end

  defp build_state(setup_map, store, tidx \\ nil) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store, tidx)
    {state, labels}
  end

  defp obj_id(state, labels, label) do
    eid = Map.fetch!(labels, label)
    Projection.omniscient(state).entity_to_object |> Map.fetch!(eid)
  end

  defp act!(state, pid, action) do
    case Engine.handle_action(state, pid, action) do
      {:ok, next, evs} ->
        {next, evs}

      {:awaiting_input, _pid, _prompt, next, evs} ->
        {next, evs}

      other ->
        flunk("expected ok or awaiting_input for #{inspect(action)}, got #{inspect(other)}")
    end
  end

  defp assert_all_viewers_no_leak(before_state, after_state, raw_events) do
    assert :ok == Checks.check_events_no_leak(before_state, after_state, raw_events)
  end

  defp put_custom_card(store, name, %CardDefinition{} = defn) do
    %{
      store
      | by_name: Map.put(store.by_name, name, defn),
        by_oracle_id: Map.put(store.by_oracle_id, defn.oracle_id, defn)
    }
  end

  defp life_mana_artifact_defn do
    %CardDefinition{
      oracle_id: "batch-b-test-life-mana-artifact",
      name: "Blood Prism",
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
          cost: [:tap, {:pay_life, 1}],
          effect: {:add_mana, :B, 1},
          targets: []
        }
      ]
    }
  end

  defp tricolor_spell_defn do
    %CardDefinition{
      oracle_id: "batch-b-test-tricolor-spell",
      name: "Jeskai Beacon",
      mana_cost: %{W: 1, U: 1, R: 1},
      mana_value: 3,
      colors: [:white, :blue, :red],
      supertypes: [],
      types: [:artifact],
      subtypes: [],
      layout: "normal",
      supported?: true,
      abilities: []
    }
  end

  defp wg_spell_defn do
    %CardDefinition{
      oracle_id: "batch-b-test-wg-spell",
      name: "Selesnya Sigil",
      mana_cost: %{W: 1, G: 1},
      mana_value: 2,
      colors: [:white, :green],
      supertypes: [],
      types: [:artifact],
      subtypes: [],
      layout: "normal",
      supported?: true,
      abilities: []
    }
  end

  defp bbb_spell_defn do
    %CardDefinition{
      oracle_id: "batch-b-test-bbb-spell",
      name: "Triple Shade",
      mana_cost: %{B: 3},
      mana_value: 3,
      colors: [:black],
      supertypes: [],
      types: [:artifact],
      subtypes: [],
      layout: "normal",
      supported?: true,
      abilities: []
    }
  end

  defp bb_spell_defn do
    %CardDefinition{
      oracle_id: "batch-b-test-bb-spell",
      name: "Double Shade",
      mana_cost: %{B: 2},
      mana_value: 2,
      colors: [:black],
      supertypes: [],
      types: [:artifact],
      subtypes: [],
      layout: "normal",
      supported?: true,
      abilities: []
    }
  end

  defp tap_and_sac_artifact_defn do
    %CardDefinition{
      oracle_id: "batch-b-test-tap-and-sac",
      name: "Dual Prism",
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
          effect: {:add_mana, :G, 1},
          targets: []
        },
        %{
          id: {:line, 2},
          line: 2,
          kind: :activated,
          source_zones: [:battlefield],
          cost: [{:sacrifice, :self}],
          effect: {:add_mana, :R, 1},
          targets: []
        }
      ]
    }
  end

  defp gr_spell_defn do
    %CardDefinition{
      oracle_id: "batch-b-test-gr-spell",
      name: "Gruul Charm Test",
      mana_cost: %{G: 1, R: 1},
      mana_value: 2,
      colors: [:green, :red],
      supertypes: [],
      types: [:artifact],
      subtypes: [],
      layout: "normal",
      supported?: true,
      abilities: []
    }
  end

  # ============================================================================
  # 1. Legal Actions
  # ============================================================================

  describe "Engine.legal_actions/2 — prompts, priority, and game state" do
    test "during a non-mana prompt, prompt owner gets respond_prompt + concede; opponent gets only concede",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"m1" => "Mountain"}],
              "hand" => [%{"bolt" => "Burst Lightning"}]
            },
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          store
        )

      bolt_oid = obj_id(state, labels, "bolt")

      {:awaiting_input, :alice, prompt, state_prompted, _evs} =
        Engine.handle_action(state, :alice, {:cast_spell, bolt_oid, %{using: :normal}})

      assert prompt.player_id == :alice
      assert prompt.allow_mana_abilities? == false

      assert Engine.legal_actions(state_prompted, :alice) == [
               {:respond_prompt, prompt.id, prompt.kind},
               :concede
             ]

      assert Engine.legal_actions(state_prompted, :bob) == [:concede]
      assert Engine.legal_actions(state_prompted, :spectator) == []
    end

    test "during a :pay_mana prompt, lists respond_prompt, activatable mana abilities, and concede (excluding tapped/sick)",
         %{store: store, tidx: tidx} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"f1" => "Forest"},
                %{"f2" => %{"card" => "Forest", "tapped" => true}},
                %{"elf_ok" => "Llanowar Elves"},
                %{"elf_sick" => %{"card" => "Llanowar Elves", "sick" => true}},
                %{"tr" => %{"token_of" => "Brass's Bounty"}}
              ],
              "hand" => [%{"bear" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store,
          tidx
        )

      bear_oid = obj_id(state, labels, "bear")
      f1_oid = obj_id(state, labels, "f1")
      f2_oid = obj_id(state, labels, "f2")
      elf_ok_oid = obj_id(state, labels, "elf_ok")
      elf_sick_oid = obj_id(state, labels, "elf_sick")
      tr_oid = obj_id(state, labels, "tr")

      {:awaiting_input, :alice, prompt, state_pay, _evs} =
        Engine.handle_action(state, :alice, {:cast_spell, bear_oid, %{using: :normal}})

      assert prompt.kind == :pay_mana
      assert prompt.allow_mana_abilities? == true

      actions = Engine.legal_actions(state_pay, :alice)

      assert {:respond_prompt, prompt.id, :pay_mana} in actions
      assert :concede in actions
      refute :pass_priority in actions

      # Untapped Forest, non-sick Llanowar Elves, and Treasure are listed.
      assert Enum.any?(actions, &match?({:activate_mana_ability, ^f1_oid, _}, &1))
      assert Enum.any?(actions, &match?({:activate_mana_ability, ^elf_ok_oid, _}, &1))
      assert Enum.any?(actions, &match?({:activate_mana_ability, ^tr_oid, _}, &1))

      # Tapped Forest and summoning-sick Llanowar Elves are NOT listed.
      refute Enum.any?(actions, &match?({:activate_mana_ability, ^f2_oid, _}, &1))
      refute Enum.any?(actions, &match?({:activate_mana_ability, ^elf_sick_oid, _}, &1))

      # Opponent without prompt still gets only :concede.
      assert Engine.legal_actions(state_pay, :bob) == [:concede]
    end

    test "without priority, with nothing to do, during pregame, and after game end", %{
      store: store
    } do
      {state, _labels} =
        build_state(
          %{
            "alice" => %{"hand" => [%{"cub" => "Bear Cub"}]},
            "bob" => %{"hand" => [%{"stab" => "Stab"}]}
          },
          store
        )

      # Alice has priority but no lands to cast Bear Cub: only pass_priority + concede.
      assert Engine.legal_actions(state, :alice) == [:pass_priority, :concede]
      # Bob does not have priority: only concede.
      assert Engine.legal_actions(state, :bob) == [:concede]
      assert Engine.legal_actions(state, :spectator) == []

      # After Alice concedes, nobody has any legal actions.
      {ended, _evs} = act!(state, :alice, :concede)
      assert ended.status == :finished
      assert Engine.legal_actions(ended, :alice) == []
      assert Engine.legal_actions(ended, :bob) == []
      assert Engine.legal_actions(ended, :spectator) == []

      # Pregame prompt (choose first player / keep or mulligan).
      {:ok, plains} = CardStore.fetch_by_name(store, "Plains")
      deck = List.duplicate(plains, 40)

      {:awaiting_input, _chooser, p, pregame, _evs} =
        Engine.new_game(%{
          turn_order: [:alice, :bob],
          decks: %{alice: deck, bob: deck},
          seed: 7
        })

      assert Engine.legal_actions(pregame, p.player_id) == [
               {:respond_prompt, p.id, p.kind},
               :concede
             ]

      other = if p.player_id == :alice, do: :bob, else: :alice
      assert Engine.legal_actions(pregame, other) == [:concede]
    end
  end

  describe "Engine.legal_actions/2 — multiple ways to cast, cost reductions, and agreement" do
    test "lists both :normal and :without_paying with Omniscience", %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"omni" => "Omniscience"},
                %{"f1" => "Forest"},
                %{"f2" => "Forest"}
              ],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      cub_oid = obj_id(state, labels, "cub")
      actions = Engine.legal_actions(state, :alice)

      assert {:cast_spell, cub_oid, %{using: :normal}} in actions
      assert {:cast_spell, cub_oid, %{using: :without_paying}} in actions

      # With no Forests, only :without_paying is listed.
      {state_no_mana, labels2} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"omni" => "Omniscience"}],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      cub_oid2 = obj_id(state_no_mana, labels2, "cub")
      actions2 = Engine.legal_actions(state_no_mana, :alice)
      refute {:cast_spell, cub_oid2, %{using: :normal}} in actions2
      assert {:cast_spell, cub_oid2, %{using: :without_paying}} in actions2
    end

    test "lists both :normal and :alternative for Blasphemous Edict with 13+ creatures", %{
      store: store
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"card" => "Swamp", "count" => 5},
                %{"card" => "Bear Cub", "count" => 7}
              ],
              "hand" => [%{"edict" => "Blasphemous Edict"}]
            },
            "bob" => %{
              "battlefield" => [%{"card" => "Bear Cub", "count" => 6}]
            }
          },
          store
        )

      edict_oid = obj_id(state, labels, "edict")
      actions = Engine.legal_actions(state, :alice)

      assert {:cast_spell, edict_oid, %{using: :normal}} in actions
      assert {:cast_spell, edict_oid, %{using: :alternative}} in actions

      # With only 1 Swamp and 13 creatures, only :alternative is completable.
      {state_one, labels_one} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"s1" => "Swamp"},
                %{"card" => "Bear Cub", "count" => 7}
              ],
              "hand" => [%{"edict" => "Blasphemous Edict"}]
            },
            "bob" => %{
              "battlefield" => [%{"card" => "Bear Cub", "count" => 6}]
            }
          },
          store
        )

      edict_oid_one = obj_id(state_one, labels_one, "edict")
      actions_one = Engine.legal_actions(state_one, :alice)
      refute {:cast_spell, edict_oid_one, %{using: :normal}} in actions_one
      assert {:cast_spell, edict_oid_one, %{using: :alternative}} in actions_one
    end

    test "lists distinct with: and as: cast actions for Muldrotha + Zul Ashur and artifact creature, and every listed action is accepted",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"muldrotha" => "Muldrotha, the Gravetide"},
                %{"zul" => "Zul Ashur, Lich Lord"},
                %{"card" => "Swamp", "count" => 4},
                %{"card" => "Island", "count" => 3}
              ],
              "graveyard" => [
                %{"solemn" => "Solemn Simulacrum"},
                %{"ghoul" => "Diregraf Ghoul"},
                %{"tt" => "Think Twice"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      muldrotha_oid = obj_id(state, labels, "muldrotha")
      zul_oid = obj_id(state, labels, "zul")
      solemn_oid = obj_id(state, labels, "solemn")
      ghoul_oid = obj_id(state, labels, "ghoul")
      tt_oid = obj_id(state, labels, "tt")

      # Activate Zul Ashur's ability targeting Diregraf Ghoul and resolve it so Alice has
      # BOTH Muldrotha's static graveyard permission AND Zul Ashur's one-shot permission.
      {s1, _} = act!(state, :alice, {:activate_ability, zul_oid, {:line, 2}})
      {s2, _} = act!(s1, :alice, {:respond, [{:object, ghoul_oid}]})
      {s3, _} = act!(s2, :alice, :pass_priority)
      {s4, _} = act!(s3, :bob, :pass_priority)

      actions = Engine.legal_actions(s4, :alice)

      # Solemn Simulacrum (Artifact Creature) via Muldrotha: both as: :artifact and as: :creature.
      assert {:cast_spell, solemn_oid, %{using: :normal, with: muldrotha_oid, as: :artifact}} in actions

      assert {:cast_spell, solemn_oid, %{using: :normal, with: muldrotha_oid, as: :creature}} in actions

      # Diregraf Ghoul (Zombie Creature): distinct with: Muldrotha vs with: Zul Ashur.
      assert {:cast_spell, ghoul_oid, %{using: :normal, with: muldrotha_oid, as: :creature}} in actions
      assert {:cast_spell, ghoul_oid, %{using: :normal, with: zul_oid}} in actions

      # Think Twice in graveyard: flashback only.
      assert {:cast_spell, tt_oid, %{using: :flashback}} in actions
      refute {:cast_spell, tt_oid, %{using: :normal}} in actions

      # Agreement invariant: every listed action is accepted by Engine.handle_action/3.
      for action <- actions do
        result = Engine.handle_action(s4, :alice, action)
        assert match?({:ok, _, _}, result) or match?({:awaiting_input, _, _, _, _}, result)
      end
    end

    test "handles target-conditioned cost reduction (Luminous Rebuke) and Treasure mana sources",
         %{store: store, tidx: tidx} do
      # Only an untapped creature on board + 2 Plains -> Luminous Rebuke costs {4}{W}, NOT legal.
      {state_untapped, labels_u} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"card" => "Plains", "count" => 2}],
              "hand" => [%{"rebuke" => "Luminous Rebuke"}]
            },
            "bob" => %{
              "battlefield" => [%{"cub" => "Bear Cub"}]
            }
          },
          store
        )

      rebuke_u = obj_id(state_untapped, labels_u, "rebuke")

      refute Enum.any?(
               Engine.legal_actions(state_untapped, :alice),
               &match?({:cast_spell, ^rebuke_u, _}, &1)
             )

      # Adding a tapped creature reduces cost to {1}{W} -> legal with 2 Plains!
      {state_tapped, labels_t} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"card" => "Plains", "count" => 2}],
              "hand" => [%{"rebuke" => "Luminous Rebuke"}]
            },
            "bob" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"tapped_cub" => %{"card" => "Bear Cub", "tapped" => true}}
              ]
            }
          },
          store
        )

      rebuke_t = obj_id(state_tapped, labels_t, "rebuke")

      assert {:cast_spell, rebuke_t, %{using: :normal}} in Engine.legal_actions(
               state_tapped,
               :alice
             )

      # Casting a spell using only Treasure tokens is listed in legal_actions.
      {state_tr, labels_tr} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"t1" => %{"token_of" => "Brass's Bounty"}},
                %{"t2" => %{"token_of" => "Brass's Bounty"}}
              ],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store,
          tidx
        )

      cub_tr = obj_id(state_tr, labels_tr, "cub")
      assert {:cast_spell, cub_tr, %{using: :normal}} in Engine.legal_actions(state_tr, :alice)
    end
  end

  # ============================================================================
  # 2. Automatic Payment (`Preme.PaymentPlanner` and `:auto_pay`)
  # ============================================================================

  describe "PaymentPlanner & :auto_pay — dual lands, restricted mana, policies, and failure" do
    test "solves overlapping dual-land color constraints deterministically", %{store: store} do
      # Alice casts Jeskai Beacon ({W}{U}{R}) with Tranquil Cove ({W}/{U}),
      # Wind-Scarred Crag ({R}/{W}), and Plains ({W}). Any naive greedy assignment that
      # takes {W} from Tranquil Cove would fail; backtracking finds Plains->{W}, Cove->{U}, Crag->{R}.
      custom_store = put_custom_card(store, "Jeskai Beacon", tricolor_spell_defn())

      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"cove" => "Tranquil Cove"},
                %{"crag" => "Wind-Scarred Crag"},
                %{"plains" => "Plains"}
              ],
              "hand" => [%{"beacon" => "Jeskai Beacon"}]
            },
            "bob" => %{}
          },
          custom_store
        )

      beacon_oid = obj_id(state, labels, "beacon")
      cove_oid = obj_id(state, labels, "cove")
      crag_oid = obj_id(state, labels, "crag")
      plains_oid = obj_id(state, labels, "plains")

      {:awaiting_input, :alice, prompt, state_pay, _evs} =
        Engine.handle_action(state, :alice, {:cast_spell, beacon_oid, %{using: :normal}})

      assert prompt.kind == :pay_mana

      assert {:ok, plan1} = PaymentPlanner.plan(state_pay, :alice, sources: :lands_only)
      assert {:ok, plan2} = PaymentPlanner.plan(state_pay, :alice, sources: :lands_only)
      # Deterministic.
      assert plan1 == plan2

      # Activates all three lands with the unique valid color assignment.
      by_source = Map.new(plan1.activations, fn {oid, _ab_id, color} -> {oid, color} end)
      assert by_source[plains_oid] in [nil, :W]
      assert by_source[cove_oid] == :U
      assert by_source[crag_oid] == :R

      # Paying via {:respond, :auto_pay} completes the cast cleanly.
      {:ok, paid_state, _evs2} = Engine.handle_action(state_pay, :alice, {:respond, :auto_pay})
      assert paid_state.pending_prompt == nil
      assert length(paid_state.zones[:stack]) == 1
    end

    test "honours restricted mana (Giada & pool restrictions) for matching vs non-matching spells and Ward",
         %{store: store} do
      # Giada produces white mana restricted to Angel spells.
      #    Serra Angel ({3}{W}{W}) can be paid with 4 Plains + Giada using :auto!
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"giada" => "Giada, Font of Hope"},
                %{"card" => "Plains", "count" => 4}
              ],
              "hand" => [%{"angel" => "Serra Angel"}]
            },
            "bob" => %{}
          },
          store
        )

      angel_oid = obj_id(state, labels, "angel")

      {:awaiting_input, :alice, prompt, state_pay, _evs} =
        Engine.handle_action(state, :alice, {:cast_spell, angel_oid, %{using: :normal}})

      assert prompt.kind == :pay_mana
      assert {:ok, _plan} = PaymentPlanner.plan(state_pay, :alice, sources: :auto)

      assert {:ok, state_cast, _evs2} =
               Engine.handle_action(state_pay, :alice, {:respond, :auto_pay})

      assert state_cast.pending_prompt == nil

      # 2. Giada + 1 Forest CANNOT pay Bear Cub ({1}{G}) because Bear Cub is not an Angel.
      {state_non_angel, labels2} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"giada" => "Giada, Font of Hope"},
                %{"f1" => "Forest"}
              ],
              "hand" => [%{"bear" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      bear_oid = obj_id(state_non_angel, labels2, "bear")

      {:awaiting_input, :alice, _p2, state_pay_bear, _} =
        Engine.handle_action(state_non_angel, :alice, {:cast_spell, bear_oid, %{using: :normal}})

      assert {:error, :cannot_pay} ==
               PaymentPlanner.plan(state_pay_bear, :alice, sources: :all_sources)

      assert {:error, :insufficient_mana} ==
               Engine.handle_action(state_pay_bear, :alice, {:respond, :auto_pay})

      # 3. Secluded Courtyard (chosen type: Elf) — both untapped source and pre-existing
      #    pooled restricted mana pay Llanowar Elves ({G}) but CANNOT pay Bear Cub or Ward {2}
      #    on Tolarian Terror (Audit F11).
      {sc_state0, sc_labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"s1" => "Swamp"},
                %{"s2" => "Swamp"},
                %{"f1" => "Forest"}
              ],
              "hand" => [
                %{"courtyard" => "Secluded Courtyard"},
                %{"elves" => "Llanowar Elves"},
                %{"bear" => "Bear Cub"},
                %{"stab" => "Stab"}
              ]
            },
            "bob" => %{
              "battlefield" => [%{"terror" => "Tolarian Terror"}]
            }
          },
          store
        )

      courtyard_oid = obj_id(sc_state0, sc_labels, "courtyard")
      {sc1, _} = act!(sc_state0, :alice, {:play_land, courtyard_oid})
      {sc2, _} = act!(sc1, :alice, {:respond, "Elf"})

      # 3a. Untapped Secluded Courtyard (chosen type Elf) pays Llanowar Elves via :lands_only.
      elves_oid = obj_id(sc2, sc_labels, "elves")
      {sc_pay_elves, _} = act!(sc2, :alice, {:cast_spell, elves_oid, %{using: :normal}})
      assert {:ok, _} = PaymentPlanner.plan(sc_pay_elves, :alice, sources: :lands_only)

      # 3b. Tap Secluded Courtyard line 3 for Elf-restricted {G} in pool.
      courtyard_bf_oid = obj_id(sc2, sc_labels, "courtyard")
      {sc3, _} = act!(sc2, :alice, {:activate_mana_ability, courtyard_bf_oid, {:line, 3}})
      {sc_pooled, _} = act!(sc3, :alice, {:respond, :G})

      # Pooled Elf-restricted {G} pays Llanowar Elves with zero extra land taps!
      {sc_pay_elves_pool, _} =
        act!(sc_pooled, :alice, {:cast_spell, elves_oid, %{using: :normal}})

      assert {:ok, %{activations: [], allocation: %{G: 1}}} =
               PaymentPlanner.plan(sc_pay_elves_pool, :alice, sources: :lands_only)

      assert {:ok, _, _} =
               Engine.handle_action(
                 sc_pay_elves_pool,
                 :alice,
                 {:respond, {:auto_pay, :lands_only}}
               )

      # Pooled Elf-restricted {G} + 1 Forest CANNOT cast Bear Cub ({1}{G}) because Bear Cub is not an Elf!
      bear_sc_oid = obj_id(sc_pooled, sc_labels, "bear")
      {sc_pay_bear, _} = act!(sc_pooled, :alice, {:cast_spell, bear_sc_oid, %{using: :normal}})

      # Tap the two Swamps away first on a fresh board? Better: check directly with only Forest + pooled Elf {G}.
      {sc_non_elf0, sc_ne_labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"f1" => "Forest"}],
              "hand" => [
                %{"courtyard" => "Secluded Courtyard"},
                %{"bear" => "Bear Cub"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      cy_ne_oid = obj_id(sc_non_elf0, sc_ne_labels, "courtyard")
      {ne1, _} = act!(sc_non_elf0, :alice, {:play_land, cy_ne_oid})
      {ne2, _} = act!(ne1, :alice, {:respond, "Elf"})
      cy_ne_bf = obj_id(ne2, sc_ne_labels, "courtyard")
      {ne3, _} = act!(ne2, :alice, {:activate_mana_ability, cy_ne_bf, {:line, 3}})
      {ne4, _} = act!(ne3, :alice, {:respond, :G})
      bear_ne_oid = obj_id(ne4, sc_ne_labels, "bear")
      {ne_pay, _} = act!(ne4, :alice, {:cast_spell, bear_ne_oid, %{using: :normal}})

      assert {:error, :cannot_pay} ==
               PaymentPlanner.plan(ne_pay, :alice, sources: :all_sources)

      assert {:error, :insufficient_mana} ==
               Engine.handle_action(ne_pay, :alice, {:respond, :auto_pay})

      assert sc_pay_bear.pending_prompt.kind == :pay_mana

      # Pooled Elf-restricted {G} CANNOT help pay Ward {2} on Tolarian Terror!
      # Build a board with Swamp 1 + Swamp 2 + Secluded Courtyard (Elf) so after casting Stab ({B}),
      # Alice has 1 untapped Swamp + pooled Elf-restricted {G}.
      {sc_ward0, sc_w_labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"s1" => "Swamp"},
                %{"s2" => "Swamp"}
              ],
              "hand" => [
                %{"courtyard" => "Secluded Courtyard"},
                %{"stab" => "Stab"}
              ]
            },
            "bob" => %{
              "battlefield" => [%{"terror" => "Tolarian Terror"}]
            }
          },
          store
        )

      cy_w_oid = obj_id(sc_ward0, sc_w_labels, "courtyard")
      {sw1, _} = act!(sc_ward0, :alice, {:play_land, cy_w_oid})
      {sw2, _} = act!(sw1, :alice, {:respond, "Elf"})
      cy_w_bf = obj_id(sw2, sc_w_labels, "courtyard")
      {sw3, _} = act!(sw2, :alice, {:activate_mana_ability, cy_w_bf, {:line, 3}})
      {sw4, _} = act!(sw3, :alice, {:respond, :G})

      stab_w_oid = obj_id(sw4, sc_w_labels, "stab")
      terror_w_oid = obj_id(sw4, sc_w_labels, "terror")
      {sw5, _} = act!(sw4, :alice, {:cast_spell, stab_w_oid, %{using: :normal}})
      {sw6, _} = act!(sw5, :alice, {:respond, [{:object, terror_w_oid}]})
      {sw7, _} = act!(sw6, :alice, {:respond, {:auto_pay, :lands_only}})
      {sw8, _} = act!(sw7, :alice, :pass_priority)
      {sw9, _} = act!(sw8, :bob, :pass_priority)
      assert sw9.pending_prompt.kind == :pay_optional_cost
      # Pooled Elf-restricted {G} is still in pool, plus 1 untapped Swamp: cannot pay Ward {2}!
      assert ManaPool.total(sw9.players[:alice].mana_pool) == 1
      assert {:error, :cannot_pay} == PaymentPlanner.plan(sw9, :alice, sources: :all_sources)

      assert {:error, :insufficient_mana} ==
               Engine.handle_action(sw9, :alice, {:respond, :auto_pay})

      # 4. Giada (Angel-only mana) + 1 Swamp also CANNOT pay Ward {2} on Tolarian Terror.
      {state_ward, labels_w} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"s1" => "Swamp"},
                %{"s2" => "Swamp"},
                %{"giada" => "Giada, Font of Hope"}
              ],
              "hand" => [%{"stab" => "Stab"}]
            },
            "bob" => %{
              "battlefield" => [%{"terror" => "Tolarian Terror"}]
            }
          },
          store
        )

      stab_oid = obj_id(state_ward, labels_w, "stab")
      terror_oid = obj_id(state_ward, labels_w, "terror")

      {w1, _} = act!(state_ward, :alice, {:cast_spell, stab_oid, %{using: :normal}})
      {w2, _} = act!(w1, :alice, {:respond, [{:object, terror_oid}]})
      {w3, _} = act!(w2, :alice, {:respond, :auto_pay})
      {w4, _} = act!(w3, :alice, :pass_priority)
      {w5, _} = act!(w4, :bob, :pass_priority)
      assert w5.pending_prompt.kind == :pay_optional_cost

      # Alice has only 1 Swamp + Giada (Angel-only mana) left: cannot pay Ward {2}!
      assert {:error, :cannot_pay} == PaymentPlanner.plan(w5, :alice, sources: :all_sources)

      assert {:error, :insufficient_mana} ==
               Engine.handle_action(w5, :alice, {:respond, :auto_pay})
    end

    test "policy limits: :auto uses lands + safe mana dorks, never sacrifices Treasure or pays life",
         %{store: store, tidx: tidx} do
      custom_store = put_custom_card(store, "Blood Prism", life_mana_artifact_defn())

      # Case A: Bear Cub ({1}{G}) with 1 Forest + Llanowar Elves.
      # :lands_only fails; :auto succeeds using Forest + Llanowar Elves.
      {state_gg, labels_gg} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"f1" => "Forest"},
                %{"elf" => "Llanowar Elves"}
              ],
              "hand" => [%{"bear" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          custom_store,
          tidx
        )

      f1_oid = obj_id(state_gg, labels_gg, "f1")
      elf_oid = obj_id(state_gg, labels_gg, "elf")
      bear_oid = obj_id(state_gg, labels_gg, "bear")

      {pay_gg, _} = act!(state_gg, :alice, {:cast_spell, bear_oid, %{using: :normal}})

      assert {:error, :cannot_pay} ==
               PaymentPlanner.plan(pay_gg, :alice, sources: :lands_only)

      assert {:ok, auto_plan} = PaymentPlanner.plan(pay_gg, :alice, sources: :auto)

      assert Enum.sort(Enum.map(auto_plan.activations, fn {oid, _, _} -> oid end)) ==
               Enum.sort([f1_oid, elf_oid])

      # Case B1: Stab ({B}) with ONLY a Treasure token (sacrifice cost).
      # :auto MUST refuse; :all_sources succeeds!
      {state_tr, labels_tr} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"tr" => %{"token_of" => "Brass's Bounty"}}],
              "hand" => [%{"stab" => "Stab"}]
            },
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          custom_store,
          tidx
        )

      stab_tr = obj_id(state_tr, labels_tr, "stab")
      cub_tr = obj_id(state_tr, labels_tr, "cub")

      {t1, _} = act!(state_tr, :alice, {:cast_spell, stab_tr, %{using: :normal}})
      {pay_tr, _} = act!(t1, :alice, {:respond, [{:object, cub_tr}]})
      assert pay_tr.pending_prompt.kind == :pay_mana

      assert {:error, :cannot_pay} == PaymentPlanner.plan(pay_tr, :alice, sources: :auto)

      assert {:error, :insufficient_mana} ==
               Engine.handle_action(pay_tr, :alice, {:respond, :auto_pay})

      assert {:ok, tr_plan} = PaymentPlanner.plan(pay_tr, :alice, sources: :all_sources)
      assert length(tr_plan.activations) == 1

      # Case B2: Stab ({B}) with ONLY Blood Prism ({T}, Pay 1 life: Add {B}) — NO Treasure!
      # Verify Blood Prism's ability is structurally a mana ability, :auto refuses with
      # exact :cannot_pay, and :all_sources verifies the life payment (CR 119.4).
      assert Characteristics.mana_ability?(hd(life_mana_artifact_defn().abilities))

      {state_bp, labels_bp} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"prism" => "Blood Prism"}],
              "hand" => [%{"stab" => "Stab"}]
            },
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          custom_store,
          tidx
        )

      stab_bp = obj_id(state_bp, labels_bp, "stab")
      cub_bp = obj_id(state_bp, labels_bp, "cub")

      {bp1, _} = act!(state_bp, :alice, {:cast_spell, stab_bp, %{using: :normal}})
      {pay_bp, _} = act!(bp1, :alice, {:respond, [{:object, cub_bp}]})
      assert pay_bp.pending_prompt.kind == :pay_mana

      assert {:error, :cannot_pay} == PaymentPlanner.plan(pay_bp, :alice, sources: :auto)

      assert {:error, :insufficient_mana} ==
               Engine.handle_action(pay_bp, :alice, {:respond, :auto_pay})

      assert {:ok, %{activations: [_]}} =
               PaymentPlanner.plan(pay_bp, :alice, sources: :all_sources)
    end

    test "filter mana ability (Three Tree Mascot) deducts filter cost before computing allocation and preserves needed colors",
         %{store: store} do
      # Reviewer Finding #2: {W} in pool + Island + Three Tree Mascot ({1}: Add any color)
      # casting Bear Cub ({1}{G}) MUST be listed in legal_actions/2 and plan allocation %{U: 1, G: 1}.
      {state0, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"isl" => "Island"},
                %{"mascot" => "Three Tree Mascot"}
              ],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      state = update_in(state0.players[:alice].mana_pool, &ManaPool.add(&1, :W, 1))
      cub_oid = obj_id(state, labels, "cub")

      assert {:cast_spell, cub_oid, %{using: :normal}} in Engine.legal_actions(state, :alice)

      {pay_state, _} = act!(state, :alice, {:cast_spell, cub_oid, %{using: :normal}})

      assert {:ok, %{allocation: alloc} = plan} =
               PaymentPlanner.plan(pay_state, :alice, sources: :all_sources)

      # Both %{U: 1, G: 1} (pool {W} feeds Mascot) and %{W: 1, G: 1} (Island {U} feeds Mascot)
      # activate Island + Mascot, spend {W, U, G}, leave an empty pool, and have identical policy cost.
      assert alloc in [%{U: 1, G: 1}, %{W: 1, G: 1}]

      assert {:ok, after_acts, _} =
               PaymentPlanner.execute_plan(pay_state, :alice, plan, [])

      assert {:ok, _cast, _} = Engine.handle_action(after_acts, :alice, {:respond, %{pay: alloc}})

      # Harder case: casting {W}{G} with {W} in pool + Island + Three Tree Mascot
      # must spend {U} on the filter to preserve {W} for the spell!
      wg_store = put_custom_card(store, "Selesnya Sigil", wg_spell_defn())

      {wg0, wg_labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"isl" => "Island"},
                %{"mascot" => "Three Tree Mascot"}
              ],
              "hand" => [%{"sigil" => "Selesnya Sigil"}]
            },
            "bob" => %{}
          },
          wg_store
        )

      wg_state = update_in(wg0.players[:alice].mana_pool, &ManaPool.add(&1, :W, 1))
      sigil_oid = obj_id(wg_state, wg_labels, "sigil")

      assert {:cast_spell, sigil_oid, %{using: :normal}} in Engine.legal_actions(wg_state, :alice)
    end

    test "sacrifice order, tap then sacrifice, mutually exclusive costs, and life-paying mana sources",
         %{store: store} do
      # D30 / Reviewer Finding #3(a): With one Skirk Prospector and one ordinary Goblin
      # (Raging Goblin, which has no sacrifice mana ability) plus a surviving creature target
      # for Abrade ({1}{R}):
      #   * CR 601.2g, 605.3a and 701.21a allow two successive sacrifices. The
      #     all-sources search verifies their order. Automatic payment still refuses.
      #   * Manually through the engine, sacrificing the ordinary Goblin FIRST and Prospector SECOND
      #     produces `{R}{R}` and completes the cast.
      #   * Sacrificing Prospector FIRST leaves only the ordinary Goblin with no mana ability to
      #     obtain the second mana, forcing cancellation (CR 734.1 rollback).
      {g_state, g_labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"prospector" => "Skirk Prospector"},
                %{"raging" => "Raging Goblin"}
              ],
              "hand" => [%{"abrade" => "Abrade"}]
            },
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          store
        )

      abrade_oid = obj_id(g_state, g_labels, "abrade")
      prospector_oid = obj_id(g_state, g_labels, "prospector")
      raging_oid = obj_id(g_state, g_labels, "raging")
      cub_oid = obj_id(g_state, g_labels, "cub")

      {g_actions, g_stats} = Preme.LegalActions.for_player_with_stats(g_state, :alice)
      assert {:cast_spell, abrade_oid, %{using: :normal}} in g_actions
      assert g_stats.unsure_count == 0

      # Advance Abrade through mode 1 ("Deal 3 damage to target creature") -> target cub -> :pay_mana.
      {g_modes, _} = act!(g_state, :alice, {:cast_spell, abrade_oid, %{using: :normal}})
      assert g_modes.pending_prompt.kind == :choose_modes
      {g_targets, _} = act!(g_modes, :alice, {:respond, [1]})
      assert g_targets.pending_prompt.kind == :choose_targets
      {abrade_pay, _} = act!(g_targets, :alice, {:respond, [{:object, cub_oid}]})
      assert abrade_pay.pending_prompt.kind == :pay_mana

      assert {:ok, plan} = PaymentPlanner.plan(abrade_pay, :alice, sources: :all_sources)

      assert {:error, :insufficient_mana} ==
               Engine.handle_action(abrade_pay, :alice, {:respond, :auto_pay})

      # Required order: sacrifice Raging Goblin first, then Skirk Prospector, then spend {R}{R}.
      {sac1_prompt, _} =
        act!(abrade_pay, :alice, {:activate_mana_ability, prospector_oid, {:line, 1}})

      assert sac1_prompt.pending_prompt.kind == :pay_cost_objects
      {after_sac1, _} = act!(sac1_prompt, :alice, {:respond, [raging_oid]})
      assert after_sac1.pending_prompt.kind == :pay_mana
      assert Map.fetch!(after_sac1.objects, prospector_oid).zone == :battlefield
      assert ManaPool.count(after_sac1.players[:alice].mana_pool, :R) == 1

      {sac2_prompt, _} =
        act!(after_sac1, :alice, {:activate_mana_ability, prospector_oid, {:line, 1}})

      assert sac2_prompt.pending_prompt.kind == :pay_cost_objects
      {after_sac2, _} = act!(sac2_prompt, :alice, {:respond, [prospector_oid]})
      assert after_sac2.pending_prompt.kind == :pay_mana
      assert ManaPool.count(after_sac2.players[:alice].mana_pool, :R) == 2
      assert {:ok, ^after_sac2, _} = PaymentPlanner.execute_plan(abrade_pay, :alice, plan)

      {:ok, after_cast, _} =
        Engine.handle_action(after_sac2, :alice, {:respond, %{pay: %{R: 2}}})

      assert Map.fetch!(after_cast.objects, obj_id(after_cast, g_labels, "abrade")).zone == :stack

      assert Map.fetch!(after_cast.objects, obj_id(after_cast, g_labels, "prospector")).zone ==
               {:graveyard, :alice}

      assert Map.fetch!(after_cast.objects, obj_id(after_cast, g_labels, "raging")).zone ==
               {:graveyard, :alice}

      # Wrong order: sacrificing Skirk Prospector first leaves only Raging Goblin with no way
      # to generate the second mana, forcing cancellation (CR 734.1 rollback).
      {wrong_prompt, _} =
        act!(abrade_pay, :alice, {:activate_mana_ability, prospector_oid, {:line, 1}})

      {after_wrong, _} = act!(wrong_prompt, :alice, {:respond, [prospector_oid]})
      assert after_wrong.pending_prompt.kind == :pay_mana
      assert ManaPool.count(after_wrong.players[:alice].mana_pool, :R) == 1
      assert Map.fetch!(after_wrong.objects, raging_oid).zone == :battlefield

      refute Enum.any?(
               Engine.legal_actions(after_wrong, :alice),
               &match?({:activate_mana_ability, _, _}, &1)
             )

      assert {:error, :insufficient_mana} ==
               Engine.handle_action(after_wrong, :alice, {:respond, %{pay: %{R: 2}}})

      assert {:error, :mana_allocation_wrong_total} ==
               Engine.handle_action(after_wrong, :alice, {:respond, %{pay: %{R: 1}}})

      {:ok, rolled_back, _} = Engine.handle_action(after_wrong, :alice, {:respond, :cancel})
      assert rolled_back.pending_prompt == nil

      assert Map.fetch!(rolled_back.objects, obj_id(rolled_back, g_labels, "abrade")).zone ==
               {:hand, :alice}

      assert Map.fetch!(rolled_back.objects, obj_id(rolled_back, g_labels, "prospector")).zone ==
               :battlefield

      assert Map.fetch!(rolled_back.objects, obj_id(rolled_back, g_labels, "raging")).zone ==
               :battlefield

      # Reviewer Finding #2: a single permanent with {T}: Add {G} and Sacrifice this: Add {R}
      # CAN tap for {G} and then sacrifice for {R} to cast a {G}{R} spell (CR 601.2g, 605.3a, 701.21a).
      # By contrast, {T}, Sacrifice this: Add {G} and Sacrifice this: Add {R} ARE mutually exclusive.
      exclusive_sac_prism = %CardDefinition{
        oracle_id: "batch-b-test-exclusive-sac-prism",
        name: "Exclusive Sac Prism",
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
            cost: [:tap, {:sacrifice, :self}],
            effect: {:add_mana, :G, 1},
            targets: []
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [{:sacrifice, :self}],
            effect: {:add_mana, :R, 1},
            targets: []
          }
        ]
      }

      s_excl =
        store
        |> put_custom_card("Dual Prism", tap_and_sac_artifact_defn())
        |> put_custom_card("Exclusive Sac Prism", exclusive_sac_prism)
        |> put_custom_card("Gruul Charm Test", gr_spell_defn())

      {tap_sac_state, tap_sac_labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"dp" => "Dual Prism"}],
              "hand" => [%{"gr" => "Gruul Charm Test"}]
            },
            "bob" => %{}
          },
          s_excl
        )

      gr_ok_oid = obj_id(tap_sac_state, tap_sac_labels, "gr")
      dp_oid = obj_id(tap_sac_state, tap_sac_labels, "dp")

      {tap_sac_actions, tap_sac_stats} =
        Preme.LegalActions.for_player_with_stats(tap_sac_state, :alice)

      assert {:cast_spell, gr_ok_oid, %{using: :normal}} in tap_sac_actions
      assert tap_sac_stats.unsure_count == 0

      {tap_sac_pay, _} = act!(tap_sac_state, :alice, {:cast_spell, gr_ok_oid, %{using: :normal}})

      assert {:ok, %{activations: [{^dp_oid, {:line, 1}, _}, {^dp_oid, {:line, 2}, _}]}} =
               PaymentPlanner.plan(tap_sac_pay, :alice, sources: :all_sources)

      # Manual tap-then-sacrifice succeeds; sacrifice-first leaves no way to get {G}.
      {dp_tapped, _} = act!(tap_sac_pay, :alice, {:activate_mana_ability, dp_oid, {:line, 1}})
      {dp_sacked, _} = act!(dp_tapped, :alice, {:activate_mana_ability, dp_oid, {:line, 2}})

      assert {:ok, dp_cast, _} =
               Engine.handle_action(dp_sacked, :alice, {:respond, %{pay: %{G: 1, R: 1}}})

      assert Map.fetch!(dp_cast.objects, obj_id(dp_cast, tap_sac_labels, "gr")).zone == :stack

      {dp_wrong, _} = act!(tap_sac_pay, :alice, {:activate_mana_ability, dp_oid, {:line, 2}})

      refute Enum.any?(
               Engine.legal_actions(dp_wrong, :alice),
               &match?({:activate_mana_ability, _, _}, &1)
             )

      {ex_state, ex_labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"esp" => "Exclusive Sac Prism"}],
              "hand" => [%{"gr" => "Gruul Charm Test"}]
            },
            "bob" => %{}
          },
          s_excl
        )

      gr_oid = obj_id(ex_state, ex_labels, "gr")
      {ex_pay, _} = act!(ex_state, :alice, {:cast_spell, gr_oid, %{using: :normal}})
      assert {:error, :cannot_pay} == PaymentPlanner.plan(ex_pay, :alice, sources: :all_sources)
      refute {:cast_spell, gr_oid, %{using: :normal}} in Engine.legal_actions(ex_state, :alice)

      # CR 119.4 permits paying exactly the remaining life. CR 704.3
      # defers the state-based loss until after the spell is cast.
      s_life =
        store
        |> put_custom_card("Blood Prism", life_mana_artifact_defn())
        |> put_custom_card("Double Shade", bb_spell_defn())
        |> put_custom_card("Triple Shade", bbb_spell_defn())

      {life_state, life_labels} =
        build_state(
          %{
            "alice" => %{
              "life" => 2,
              "battlefield" => [
                %{"p1" => "Blood Prism"},
                %{"p2" => "Blood Prism"},
                %{"p3" => "Blood Prism"}
              ],
              "hand" => [
                %{"bb" => "Double Shade"},
                %{"bbb" => "Triple Shade"}
              ]
            },
            "bob" => %{}
          },
          s_life
        )

      bb_oid = obj_id(life_state, life_labels, "bb")
      bbb_oid = obj_id(life_state, life_labels, "bbb")

      {bb_pay, _} = act!(life_state, :alice, {:cast_spell, bb_oid, %{using: :normal}})

      assert {:ok, %{activations: [_, _]}} =
               PaymentPlanner.plan(bb_pay, :alice, sources: :all_sources)

      {bbb_pay, _} = act!(life_state, :alice, {:cast_spell, bbb_oid, %{using: :normal}})

      assert {:error, :cannot_pay} ==
               PaymentPlanner.plan(bbb_pay, :alice, sources: :all_sources)

      assert {:error, :insufficient_mana} ==
               Engine.handle_action(bbb_pay, :alice, {:respond, :auto_pay})

      {life_actions, life_stats} = Preme.LegalActions.for_player_with_stats(life_state, :alice)
      assert {:cast_spell, bb_oid, %{using: :normal}} in life_actions
      refute {:cast_spell, bbb_oid, %{using: :normal}} in life_actions
      assert life_stats.unsure_count == 0
    end

    test "filter planning honours filter CR 106.6 spend_context and hybrid concrete colors (Finding #5)",
         %{store: store} do
      # (a) Angel-only {W} in pool + Three Tree Mascot CANNOT pay {G} Angel spell because
      # Three Tree Mascot's filter ability cannot spend Angel-only mana under CR 106.6!
      green_angel = %CardDefinition{
        oracle_id: "batch-b-test-green-angel",
        name: "Emerald Angel",
        mana_cost: %{G: 1},
        mana_value: 1,
        colors: [:green],
        supertypes: [],
        types: [:creature],
        subtypes: ["Angel"],
        power: 2,
        toughness: 2,
        layout: "normal",
        supported?: true,
        abilities: []
      }

      hybrid_wg = %CardDefinition{
        oracle_id: "batch-b-test-hybrid-wg",
        name: "Hybrid Sigil",
        mana_cost: %{{:hybrid, :W, :R} => 1, G: 1},
        mana_value: 2,
        colors: [:white, :red, :green],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        layout: "normal",
        supported?: true,
        abilities: []
      }

      s_f5 =
        store
        |> put_custom_card("Emerald Angel", green_angel)
        |> put_custom_card("Hybrid Sigil", hybrid_wg)

      {st_res0, lbl_res} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"mascot" => "Three Tree Mascot"}],
              "hand" => [%{"angel" => "Emerald Angel"}]
            },
            "bob" => %{}
          },
          s_f5
        )

      angel_only = {:and, [:spell, {:subtype, "Angel"}]}

      st_res =
        update_in(
          st_res0.players[:alice].mana_pool,
          &ManaPool.add_restricted(&1, :W, angel_only, 1)
        )

      angel_oid = obj_id(st_res, lbl_res, "angel")
      {pay_res, _} = act!(st_res, :alice, {:cast_spell, angel_oid, %{using: :normal}})
      assert {:error, :cannot_pay} == PaymentPlanner.plan(pay_res, :alice, sources: :all_sources)
      refute {:cast_spell, angel_oid, %{using: :normal}} in Engine.legal_actions(st_res, :alice)

      # (b) Hybrid {W/R}{G} spell with {W} in pool + Island + Three Tree Mascot:
      # must preserve {W} for the hybrid concrete choice %{W: 1, G: 1} by spending {U} on the filter!
      {st_hyb0, lbl_hyb} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"isl" => "Island"},
                %{"mascot" => "Three Tree Mascot"}
              ],
              "hand" => [%{"hyb" => "Hybrid Sigil"}]
            },
            "bob" => %{}
          },
          s_f5
        )

      st_hyb = update_in(st_hyb0.players[:alice].mana_pool, &ManaPool.add(&1, :W, 1))
      hyb_oid = obj_id(st_hyb, lbl_hyb, "hyb")

      assert {:cast_spell, hyb_oid, %{using: :normal}} in Engine.legal_actions(st_hyb, :alice)
    end

    test "legal_actions handles X-dependent cast targets, divide: :x, and CR 107.3b max: 0 (Finding #3)",
         %{store: store} do
      x_divide_spell = %CardDefinition{
        oracle_id: "batch-b-test-x-divide",
        name: "Arc X Bolt",
        mana_cost: %{X: 1, R: 1},
        mana_value: 1,
        colors: [:red],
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
                filter: {:and, [:permanent, {:type, :creature}]},
                count: {:range, 1, :infinity},
                divide: :x
              }
            ],
            effect: {:deal_divided_damage, {:target, :t1}}
          }
        ]
      }

      x_mv_spell = %CardDefinition{
        oracle_id: "batch-b-test-x-mv",
        name: "Exact MV Snare",
        mana_cost: %{X: 1, B: 1},
        mana_value: 1,
        colors: [:black],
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
                filter: {:and, [:permanent, {:type, :creature}, {:mana_value_eq, :x}]},
                count: 1
              }
            ],
            effect: {:destroy, {:target, :t1}}
          }
        ]
      }

      s_x =
        store
        |> put_custom_card("Arc X Bolt", x_divide_spell)
        |> put_custom_card("Exact MV Snare", x_mv_spell)

      # With 2 Mountains and a target creature: X=0 fails divide, X=1 succeeds -> MUST be listed!
      {st_div, lbl_div} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"card" => "Mountain", "count" => 2}],
              "hand" => [%{"arc" => "Arc X Bolt"}]
            },
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          s_x
        )

      arc_oid = obj_id(st_div, lbl_div, "arc")
      assert {:cast_spell, arc_oid, %{using: :normal}} in Engine.legal_actions(st_div, :alice)

      {:awaiting_input, :alice, _, choosing, _} =
        Engine.handle_action(st_div, :alice, {:cast_spell, arc_oid})

      assert {:awaiting_input, :alice, %{kind: :choose_targets}, _, _} =
               Engine.handle_action(choosing, :alice, {:respond, 1})

      assert {:error, :no_legal_targets} = Engine.handle_action(choosing, :alice, {:respond, 0})

      [mountain | _] = st_div.zones.battlefield
      only_zero = put_in(st_div.objects[mountain].tapped?, true)
      refute {:cast_spell, arc_oid, %{using: :normal}} in Engine.legal_actions(only_zero, :alice)

      # With 3 Swamps and only Bear Cub (MV 2): X=0 has no target, X=2 succeeds -> MUST be listed!
      # Also with Omniscience (CR 107.3b max: 0), using: :without_paying MUST NOT be listed!
      {st_mv, lbl_mv} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"omni" => "Omniscience"},
                %{"card" => "Swamp", "count" => 3}
              ],
              "hand" => [%{"snare" => "Exact MV Snare"}]
            },
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          s_x
        )

      snare_oid = obj_id(st_mv, lbl_mv, "snare")
      mv_actions = Engine.legal_actions(st_mv, :alice)
      assert {:cast_spell, snare_oid, %{using: :normal}} in mv_actions
      refute {:cast_spell, snare_oid, %{using: :without_paying}} in mv_actions
    end

    test "legal_actions reserves permanents needed for post-mana tap_objects and sacrifice costs (Finding #6)",
         %{store: store, tidx: tidx} do
      tap_elf_artifact = %CardDefinition{
        oracle_id: "batch-b-test-tap-elf-artifact",
        name: "Elvish Horn",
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
              {:mana, %{generic: 1, G: 1}},
              {:tap_objects, {:and, [:permanent, {:subtype, "Elf"}, {:controller, :you}]}, 1}
            ],
            targets: [],
            effect: {:gain_life, :you, 2}
          }
        ]
      }

      sac_goblin_spell = %CardDefinition{
        oracle_id: "batch-b-test-sac-goblin-spell",
        name: "Goblin Offering",
        mana_cost: %{B: 1},
        mana_value: 1,
        colors: [:black],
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
            cost: [
              {:sacrifice, {:and, [:permanent, {:subtype, "Goblin"}, {:controller, :you}]}, 1}
            ]
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :spell,
            targets: [],
            effect: {:gain_life, :you, 2}
          }
        ]
      }

      sac_goblin_mana = %CardDefinition{
        oracle_id: "batch-b-test-sac-goblin-mana",
        name: "Self-Sac Goblin",
        mana_cost: %{B: 1},
        mana_value: 1,
        colors: [:black],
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
            cost: [{:sacrifice, :self}],
            effect: {:add_mana, :B, 1},
            targets: []
          }
        ]
      }

      s_f6 =
        store
        |> put_custom_card("Elvish Horn", tap_elf_artifact)
        |> put_custom_card("Goblin Offering", sac_goblin_spell)
        |> put_custom_card("Self-Sac Goblin", sac_goblin_mana)

      # Case 1: Llanowar Elves (flex=1) + Plains + Thornwood Falls (flex=2) activating
      # "{1}{G}, Tap an untapped Elf you control: Gain 2 life".
      # Planner must reserve Llanowar Elves and tap Thornwood Falls + Plains instead!
      {st_elf, lbl_elf} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"elf" => "Llanowar Elves"},
                %{"plains" => "Plains"},
                %{"falls" => "Thornwood Falls"},
                %{"horn" => "Elvish Horn"}
              ]
            },
            "bob" => %{}
          },
          s_f6,
          tidx
        )

      horn_oid = obj_id(st_elf, lbl_elf, "horn")

      assert {:activate_ability, horn_oid, {:line, 1}} in Engine.legal_actions(st_elf, :alice)

      # Case 2: Self-Sac Goblin (flex=1) + Treasure (flex=5) casting {B} + sacrifice a Goblin.
      # Planner must reserve Self-Sac Goblin and sacrifice Treasure instead!
      {st_gob, lbl_gob} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"gob" => "Self-Sac Goblin"},
                %{"tr" => %{"token_of" => "Brass's Bounty"}}
              ],
              "hand" => [%{"off" => "Goblin Offering"}]
            },
            "bob" => %{}
          },
          s_f6,
          tidx
        )

      off_oid = obj_id(st_gob, lbl_gob, "off")
      assert {:cast_spell, off_oid, %{using: :normal}} in Engine.legal_actions(st_gob, :alice)
    end

    test "unpayable cost returns {:error, :insufficient_mana} with state untouched; pool-first and manual pay preserved",
         %{store: store} do
      {state0, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"f1" => "Forest"}],
              "hand" => [%{"elf" => "Llanowar Elves"}]
            },
            "bob" => %{}
          },
          store
        )

      state =
        update_in(state0.players[:alice].mana_pool, &ManaPool.add(&1, :G, 1))

      f1_oid = obj_id(state, labels, "f1")
      elf_oid = obj_id(state, labels, "elf")

      # 1. Pool-first: casting Llanowar Elves ({G}) with {G} already in pool taps zero lands.
      {pay_elf, _} = act!(state, :alice, {:cast_spell, elf_oid, %{using: :normal}})
      {:ok, cast_elf, _} = Engine.handle_action(pay_elf, :alice, {:respond, :auto_pay})
      assert cast_elf.objects[f1_oid].tapped? == false

      # 2. Existing manual allocation %{pay: %{G: 1}} still spends only the pool.
      {:ok, cast_elf_manual, _} =
        Engine.handle_action(pay_elf, :alice, {:respond, %{pay: %{G: 1}}})

      assert cast_elf_manual.objects[f1_oid].tapped? == false

      # 3. Unpayable cost during :pay_mana leaves state completely unchanged!
      {state_short, labels_s} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"f1" => "Forest"}],
              "hand" => [%{"bear" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      bear_oid = obj_id(state_short, labels_s, "bear")
      f1_s = obj_id(state_short, labels_s, "f1")

      {pay_short, _} = act!(state_short, :alice, {:cast_spell, bear_oid, %{using: :normal}})
      assert pay_short.pending_prompt.kind == :pay_mana

      assert {:error, :insufficient_mana} ==
               Engine.handle_action(pay_short, :alice, {:respond, :auto_pay})

      assert pay_short.objects[f1_s].tapped? == false
    end

    test "pays Ward optional cost automatically in a single {:respond, :auto_pay} call", %{
      store: store
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"card" => "Swamp", "count" => 3}],
              "hand" => [%{"stab" => "Stab"}]
            },
            "bob" => %{
              "battlefield" => [%{"terror" => "Tolarian Terror"}]
            }
          },
          store
        )

      stab_oid = obj_id(state, labels, "stab")
      terror_oid = obj_id(state, labels, "terror")

      {s1, _} = act!(state, :alice, {:cast_spell, stab_oid, %{using: :normal}})
      {s2, _} = act!(s1, :alice, {:respond, [{:object, terror_oid}]})
      {s3, _} = act!(s2, :alice, {:respond, :auto_pay})
      {s4, _} = act!(s3, :alice, :pass_priority)
      {s5, _} = act!(s4, :bob, :pass_priority)

      assert s5.pending_prompt.kind == :pay_optional_cost
      assert s5.pending_prompt.player_id == :alice

      # Alice answers :auto_pay -> taps her remaining 2 Swamps and pays Ward {2}!
      {:ok, s6, _} = Engine.handle_action(s5, :alice, {:respond, :auto_pay})
      assert s6.pending_prompt == nil
      assert length(s6.zones[:stack]) == 1
    end
  end

  # ============================================================================
  # 3. Per-Viewer Event Filtering (`Projection.filter_events/4`)
  # ============================================================================

  describe "Projection.filter_events/4 — draws, searches, reveals, face-down piles, and combat" do
    test "draws: owner sees drawn card; opponent and spectator see card: nil", %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"card" => "Island", "count" => 3}],
              "hand" => [%{"div" => "Divination"}],
              "library" => [%{"top1" => "Serra Angel"}, %{"top2" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      div_oid = obj_id(state, labels, "div")
      {s1, _} = act!(state, :alice, {:cast_spell, div_oid, %{using: :normal}})
      {s2, _} = act!(s1, :alice, {:respond, :auto_pay})
      {s3, _} = act!(s2, :alice, :pass_priority)
      {s4, raw_evs} = act!(s3, :bob, :pass_priority)

      assert_all_viewers_no_leak(s3, s4, raw_evs)

      alice_draws =
        Projection.filter_events(raw_evs, s3, s4, :alice)
        |> Enum.filter(&(&1.type == :draw_card))

      bob_draws =
        Projection.filter_events(raw_evs, s3, s4, :bob)
        |> Enum.filter(&(&1.type == :draw_card))

      spec_draws =
        Projection.filter_events(raw_evs, s3, s4, :spectator)
        |> Enum.filter(&(&1.type == :draw_card))

      assert length(alice_draws) == 2
      assert Enum.map(alice_draws, & &1.card.name) == ["Serra Angel", "Bear Cub"]
      assert Enum.all?(alice_draws, &is_integer(&1.card.object_id))

      assert length(bob_draws) == 2
      assert Enum.all?(bob_draws, &is_nil(&1.card))

      assert length(spec_draws) == 2
      assert Enum.all?(spec_draws, &is_nil(&1.card))
    end

    test "unrevealed library search (Rune-Scarred Demon) hides card from opponent and spectator",
         %{
           store: store
         } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"card" => "Swamp", "count" => 7}],
              "hand" => [%{"demon" => "Rune-Scarred Demon"}],
              "library" => [
                %{"secret_angel" => "Serra Angel"},
                %{"other" => "Plains"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      demon_oid = obj_id(state, labels, "demon")
      secret_oid = obj_id(state, labels, "secret_angel")

      {s1, _} = act!(state, :alice, {:cast_spell, demon_oid, %{using: :normal}})
      {s2, _} = act!(s1, :alice, {:respond, :auto_pay})
      {s3, _} = act!(s2, :alice, :pass_priority)
      {s4, _} = act!(s3, :bob, :pass_priority)
      {s5, _} = act!(s4, :alice, :pass_priority)
      {s6, _} = act!(s5, :bob, :pass_priority)
      assert s6.pending_prompt.kind == :search_library

      {s7, raw_evs} = act!(s6, :alice, {:respond, [secret_oid]})
      assert_all_viewers_no_leak(s6, s7, raw_evs)

      alice_evs = Projection.filter_events(raw_evs, s6, s7, :alice)
      bob_evs = Projection.filter_events(raw_evs, s6, s7, :bob)
      spec_evs = Projection.filter_events(raw_evs, s6, s7, :spectator)

      # Alice sees Serra Angel moved to her hand.
      assert Enum.any?(alice_evs, fn
               %{type: :move_zone, card: %{name: "Serra Angel"}, to: {:hand, :alice}} -> true
               _ -> false
             end)

      # Neither Bob nor Spectator sees "Serra Angel" anywhere in filtered events.
      refute inspect(bob_evs) =~ "Serra Angel"
      refute inspect(spec_evs) =~ "Serra Angel"

      assert Enum.any?(bob_evs, fn
               %{type: :move_zone, card: nil, to: {:hand, :alice}} -> true
               _ -> false
             end)
    end

    test "revealed library search (Expedition Map) shows revealed card to all viewers", %{
      store: store
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"map" => "Expedition Map"},
                %{"card" => "Plains", "count" => 2}
              ],
              "library" => [%{"forest" => "Forest"}, %{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      map_oid = obj_id(state, labels, "map")
      forest_oid = obj_id(state, labels, "forest")

      {s1, _} = act!(state, :alice, {:activate_ability, map_oid, {:line, 1}})
      {s2, _} = act!(s1, :alice, {:respond, :auto_pay})
      {s3, _} = act!(s2, :alice, :pass_priority)
      {s4, _} = act!(s3, :bob, :pass_priority)
      assert s4.pending_prompt.kind == :search_library

      {s5, raw_evs} = act!(s4, :alice, {:respond, [forest_oid]})
      assert_all_viewers_no_leak(s4, s5, raw_evs)

      for viewer <- [:alice, :bob, :spectator] do
        filtered = Projection.filter_events(raw_evs, s4, s5, viewer)

        assert Enum.any?(filtered, fn
                 %{type: :cards_shown, cards: [%{name: "Forest"}]} -> true
                 _ -> false
               end),
               "expected #{viewer} to see revealed Forest"

        if viewer != :alice do
          refute inspect(filtered) =~ "Bear Cub"
        end
      end
    end

    test "face-down vs face-up piles (Curator of Destinies) hides face-down pile from opponent and spectator",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"card" => "Island", "count" => 6}],
              "hand" => [%{"curator" => "Curator of Destinies"}],
              "library" => [
                %{"c1" => "Serra Angel"},
                %{"c2" => "Llanowar Elves"},
                %{"c3" => "Bear Cub"},
                %{"c4" => "Plains"},
                %{"c5" => "Forest"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      curator_oid = obj_id(state, labels, "curator")
      c1_oid = obj_id(state, labels, "c1")
      c2_oid = obj_id(state, labels, "c2")
      c3_oid = obj_id(state, labels, "c3")
      c4_oid = obj_id(state, labels, "c4")
      c5_oid = obj_id(state, labels, "c5")

      {s1, _} = act!(state, :alice, {:cast_spell, curator_oid, %{using: :normal}})
      {s2, _} = act!(s1, :alice, {:respond, :auto_pay})
      {s3, _} = act!(s2, :alice, :pass_priority)
      {s4, _} = act!(s3, :bob, :pass_priority)
      {s5, _} = act!(s4, :alice, :pass_priority)
      {s6, look_evs} = act!(s5, :bob, :pass_priority)
      assert_all_viewers_no_leak(s5, s6, look_evs)
      assert s6.pending_prompt.kind == :separate_piles

      # Alice puts c1 (Serra Angel) & c2 (Llanowar Elves) in the face-down pile,
      # and c3/c4/c5 in the face-up pile.
      {s7, sep_evs} =
        act!(
          s6,
          :alice,
          {:respond, %{face_down: [c1_oid, c2_oid], face_up: [c3_oid, c4_oid, c5_oid]}}
        )

      assert_all_viewers_no_leak(s6, s7, sep_evs)

      bob_sep = Projection.filter_events(sep_evs, s6, s7, :bob)
      spec_sep = Projection.filter_events(sep_evs, s6, s7, :spectator)
      assert inspect(bob_sep) =~ "Bear Cub"
      refute inspect(bob_sep) =~ "Serra Angel"
      refute inspect(bob_sep) =~ "Llanowar Elves"
      refute inspect(spec_sep) =~ "Serra Angel"
      refute inspect(spec_sep) =~ "Llanowar Elves"

      # Bob chooses the face-down pile -> goes to Alice's hand, other goes to graveyard.
      assert s7.pending_prompt.kind == :choose_pile
      assert s7.pending_prompt.player_id == :bob

      # CR 404.3: the face-up pile entered Alice's graveyard three cards at once. D16 puts the
      # batch's events on the pause that raises the question, so each transition is projected
      # against its own before-state.
      {s8, choose_evs} = act!(s7, :bob, {:respond, :face_down})
      assert_all_viewers_no_leak(s7, s8, choose_evs)

      alice_choose = Projection.filter_events(choose_evs, s7, s8, :alice)
      bob_choose = Projection.filter_events(choose_evs, s7, s8, :bob)
      spec_choose = Projection.filter_events(choose_evs, s7, s8, :spectator)

      assert inspect(alice_choose) =~ "Serra Angel"
      assert inspect(alice_choose) =~ "Llanowar Elves"
      refute inspect(bob_choose) =~ "Serra Angel"
      refute inspect(bob_choose) =~ "Llanowar Elves"
      refute inspect(spec_choose) =~ "Serra Angel"
      refute inspect(spec_choose) =~ "Llanowar Elves"
    end

    test "scry (Opt) hides scried library cards from opponent and spectator", %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"i1" => "Island"}],
              "hand" => [%{"opt" => "Opt"}],
              "library" => [%{"top" => "Serra Angel"}, %{"next" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      opt_oid = obj_id(state, labels, "opt")
      top_oid = obj_id(state, labels, "top")

      {s1, _} = act!(state, :alice, {:cast_spell, opt_oid, %{using: :normal}})
      {s2, _} = act!(s1, :alice, {:respond, :auto_pay})
      {s3, _} = act!(s2, :alice, :pass_priority)
      {s4, _} = act!(s3, :bob, :pass_priority)
      assert s4.pending_prompt.kind == :scry

      {s5, raw_evs} = act!(s4, :alice, {:respond, %{top: [], bottom: [top_oid]}})
      assert_all_viewers_no_leak(s4, s5, raw_evs)

      bob_evs = Projection.filter_events(raw_evs, s4, s5, :bob)
      spec_evs = Projection.filter_events(raw_evs, s4, s5, :spectator)

      refute inspect(bob_evs) =~ "Serra Angel"
      refute inspect(bob_evs) =~ "Bear Cub"
      refute inspect(spec_evs) =~ "Serra Angel"
      refute inspect(spec_evs) =~ "Bear Cub"

      assert Enum.any?(
               bob_evs,
               &match?(%{type: :scry_completed, top_count: 0, bottom_count: 1}, &1)
             )
    end

    test "combat, stack targets, life changes, and game end carry structured log fields without internal IDs",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "turn" => %{"step" => "beginning_of_combat"},
            "alice" => %{
              "battlefield" => [%{"angel" => "Serra Angel"}, %{"cub" => "Bear Cub"}]
            },
            "bob" => %{
              "battlefield" => [%{"blocker" => "Bear Cub"}]
            }
          },
          store
        )

      angel_oid = obj_id(state, labels, "angel")
      cub_oid = obj_id(state, labels, "cub")
      blocker_oid = obj_id(state, labels, "blocker")

      # Advance to declare_attackers.
      {s1, _} = act!(state, :alice, :pass_priority)
      {s2, _} = act!(s1, :bob, :pass_priority)
      assert s2.pending_prompt.kind == :declare_attackers

      {s3, atk_evs} =
        act!(s2, :alice, {:respond, %{angel_oid => {:player, :bob}, cub_oid => {:player, :bob}}})

      assert_all_viewers_no_leak(s2, s3, atk_evs)

      spec_atk = Projection.filter_events(atk_evs, s2, s3, :spectator)

      assert Enum.any?(spec_atk, fn
               %{type: :declare_attackers, player_id: :alice, attackers: [_, _]} -> true
               _ -> false
             end)

      # Advance to declare_blockers.
      {s4, _} = act!(s3, :alice, :pass_priority)
      {s5, _} = act!(s4, :bob, :pass_priority)
      assert s5.pending_prompt.kind == :declare_blockers

      {s6, blk_evs} = act!(s5, :bob, {:respond, %{blocker_oid => [cub_oid]}})
      assert_all_viewers_no_leak(s5, s6, blk_evs)

      spec_blk = Projection.filter_events(blk_evs, s5, s6, :spectator)

      assert Enum.any?(spec_blk, fn
               %{
                 type: :declare_blockers,
                 player_id: :bob,
                 blockers: [%{blocker: %{name: "Bear Cub"}, attacker: %{name: "Bear Cub"}}]
               } ->
                 true

               _ ->
                 false
             end)

      # Advance to combat damage (Serra Angel deals 4 to Bob, Bear Cubs trade).
      {s7, _} = act!(s6, :alice, :pass_priority)
      {s8, dmg_evs} = act!(s7, :bob, :pass_priority)
      assert_all_viewers_no_leak(s7, s8, dmg_evs)

      spec_dmg = Projection.filter_events(dmg_evs, s7, s8, :spectator)

      assert Enum.any?(spec_dmg, fn
               %{
                 type: :deal_damage,
                 target: %{kind: :player, player_id: :bob},
                 amount: 4,
                 combat?: true
               } ->
                 true

               _ ->
                 false
             end)

      assert Enum.any?(spec_dmg, fn
               %{type: :life_change, player_id: :bob, delta: -4, new_life: 16} -> true
               _ -> false
             end)

      # Concession emits player_conceded and game_ended.
      {s9, end_evs} = act!(s8, :bob, :concede)
      assert_all_viewers_no_leak(s8, s9, end_evs)
      spec_end = Projection.filter_events(end_evs, s8, s9, :spectator)
      assert Enum.any?(spec_end, &match?(%{type: :player_conceded, player_id: :bob}, &1))
      assert Enum.any?(spec_end, &match?(%{type: :game_ended, outcome: {:win, :alice}}, &1))
    end
  end

  # ============================================================================
  # 4. Oracle-Wide Checks (`Preme.Oracle.Checks`)
  # ============================================================================

  describe "Preme.Oracle.Checks — mechanical leak detection & legal action checks" do
    test "detects legal and bare illegal action mismatches", %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "hand" => [%{"plains" => "Plains"}, %{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      plains_oid = obj_id(state, labels, "plains")
      cub_oid = obj_id(state, labels, "cub")

      assert :ok == Checks.assert_legal_listed(state, :alice, "play_land", %{oid: plains_oid})

      assert {:fail, msg} =
               Checks.assert_legal_listed(state, :alice, "cast", %{
                 oid: cub_oid,
                 using: :normal,
                 with: nil,
                 as: nil
               })

      assert msg =~ "was not listed by Engine.legal_actions/2"

      assert :ok ==
               Checks.assert_bare_illegal_unlisted(
                 state,
                 :alice,
                 "cast",
                 %{oid: cub_oid, using: :normal, with: nil, as: nil},
                 %{"card" => "cub"},
                 nil
               )

      assert {:fail, msg2} =
               Checks.assert_bare_illegal_unlisted(
                 state,
                 :alice,
                 "play_land",
                 %{oid: plains_oid},
                 "plains",
                 nil
               )

      assert msg2 =~ "was listed by Engine.legal_actions/2"
    end

    test "verifies filtered events contain targets and zero structs or internal keys", %{
      store: store
    } do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"m1" => "Mountain"}],
              "hand" => [%{"bolt" => "Burst Lightning"}],
              "library" => [%{"hidden" => "Serra Angel"}]
            },
            "bob" => %{}
          },
          store
        )

      bolt_oid = obj_id(state, labels, "bolt")

      {s1, e1} = act!(state, :alice, {:cast_spell, bolt_oid, %{using: :normal}})
      {s1b, e1b} = act!(s1, :alice, {:respond, false})
      {s2, e2} = act!(s1b, :alice, {:respond, [{:player, :bob}]})
      {s3, e3} = act!(s2, :alice, {:respond, :auto_pay})

      assert :ok == Checks.check_events_no_leak(state, s1, e1)
      assert :ok == Checks.check_events_no_leak(s1, s1b, e1b)
      assert :ok == Checks.check_events_no_leak(s1b, s2, e2)
      assert :ok == Checks.check_events_no_leak(s2, s3, e3)

      # CastSpell event includes target %{kind: :player, player_id: :bob} for all viewers.
      spec_cast = Projection.filter_events(e3, s2, s3, :spectator)

      assert Enum.any?(spec_cast, fn
               %{
                 type: :cast_spell,
                 player_id: :alice,
                 card: %{name: "Burst Lightning"},
                 targets: [%{kind: :player, player_id: :bob}]
               } ->
                 true

               _ ->
                 false
             end)

      assert %Events.CastSpell{} = Enum.find(e3, &match?(%Events.CastSpell{}, &1))
    end

    test "chronological ShuffleLibrary invalidates prior CardsShown and revealed-top visibility in same transition",
         %{store: store} do
      # Reviewer Finding #1: revealing a card, shuffling it into library, and drawing it
      # in the SAME transition must NOT leak the drawn card to opponent or spectator!
      {before_state, labels} =
        build_state(
          %{
            "alice" => %{
              "library" => [%{"secret" => "Serra Angel"}],
              "filler" => 0
            },
            "bob" => %{}
          },
          store
        )

      secret_oid = obj_id(before_state, labels, "secret")
      secret_eid = before_state.objects[secret_oid].entity_id

      {after_state, raw_evs} =
        EventPipeline.apply_all(before_state, [
          %Events.CardsShown{
            entity_ids: [secret_eid],
            viewers: [:alice, :bob],
            reason: :reveal,
            from_library?: true
          },
          %Events.ShuffleLibrary{player_id: :alice},
          %Events.DrawCard{player_id: :alice}
        ])

      assert_all_viewers_no_leak(before_state, after_state, raw_evs)

      alice_draw =
        raw_evs
        |> Projection.filter_events(before_state, after_state, :alice)
        |> Enum.find(&(&1.type == :draw_card))

      bob_draw =
        raw_evs
        |> Projection.filter_events(before_state, after_state, :bob)
        |> Enum.find(&(&1.type == :draw_card))

      spec_draw =
        raw_evs
        |> Projection.filter_events(before_state, after_state, :spectator)
        |> Enum.find(&(&1.type == :draw_card))

      assert %{card: %{name: "Serra Angel", object_id: new_oid}} = alice_draw
      assert is_integer(new_oid)
      assert %{card: nil, failed?: false} = bob_draw
      assert %{card: nil, failed?: false} = spec_draw

      # Negative test (Reviewer Finding #1): verify L3 actively catches a post-shuffle draw
      # leaking a card that started in Alice's library and was shown before ShuffleLibrary!
      bob_filtered = Projection.filter_events(raw_evs, before_state, after_state, :bob)

      tampered_bob =
        Enum.map(bob_filtered, fn
          %{type: :draw_card} = ev -> %{ev | card: %{name: "Serra Angel", object_id: nil}}
          ev -> ev
        end)

      assert {:fail, leak_msg} =
               Checks.check_filtered_events_no_leak(
                 before_state,
                 after_state,
                 raw_evs,
                 tampered_bob,
                 :bob
               )

      assert leak_msg =~ "event leak (L3)"

      # Reviewer Finding #7(b): when a card IS revealed right before draw WITHOUT shuffle,
      # non-owners see the card name with object_id: nil (matching docs/CORE.md §23.4).
      {after_no_shuf, raw_no_shuf} =
        EventPipeline.apply_all(before_state, [
          %Events.CardsShown{
            entity_ids: [secret_eid],
            viewers: [:alice, :bob],
            reason: :reveal,
            from_library?: true
          },
          %Events.DrawCard{player_id: :alice}
        ])

      assert_all_viewers_no_leak(before_state, after_no_shuf, raw_no_shuf)

      bob_rev_draw =
        raw_no_shuf
        |> Projection.filter_events(before_state, after_no_shuf, :bob)
        |> Enum.find(&(&1.type == :draw_card))

      assert %{card: %{name: "Serra Angel", object_id: nil}} = bob_rev_draw
    end

    test "Audit F2: LibraryBottomPut(random?: true), ScryCompleted, SurveilCompleted, and post-shuffle authorized_eids invalidate visibility",
         %{store: store} do
      # 1. Reveal two library cards, put them on the bottom in random order, then draw in the
      #    same transition: Bob and Spectator must see `card: nil`, and tampering must fail L3/L4.
      {before_state, labels} =
        build_state(
          %{
            "alice" => %{
              "library" => [
                %{"c1" => "Bear Cub"},
                %{"c2" => "Serra Angel"}
              ],
              "filler" => 0
            },
            "bob" => %{}
          },
          store
        )

      c1_oid = obj_id(before_state, labels, "c1")
      c2_oid = obj_id(before_state, labels, "c2")
      c1_eid = before_state.objects[c1_oid].entity_id
      c2_eid = before_state.objects[c2_oid].entity_id

      {after_rand, raw_rand} =
        EventPipeline.apply_all(before_state, [
          %Events.CardsShown{
            entity_ids: [c1_eid, c2_eid],
            viewers: [:alice, :bob],
            reason: :reveal,
            from_library?: true
          },
          %Events.LibraryBottomPut{
            player_id: :alice,
            object_ids: [c1_oid, c2_oid],
            random?: true
          },
          %Events.DrawCard{player_id: :alice}
        ])

      assert_all_viewers_no_leak(before_state, after_rand, raw_rand)

      for viewer <- [:bob, :spectator] do
        filtered = Projection.filter_events(raw_rand, before_state, after_rand, viewer)
        draw_ev = Enum.find(filtered, &(&1.type == :draw_card))
        assert %{card: nil, failed?: false} = draw_ev

        tampered =
          Enum.map(filtered, fn
            %{type: :draw_card} = ev -> %{ev | card: %{name: "Bear Cub", object_id: nil}}
            ev -> ev
          end)

        assert {:fail, msg} =
                 Checks.check_filtered_events_no_leak(
                   before_state,
                   after_rand,
                   raw_rand,
                   tampered,
                   viewer
                 )

        assert msg =~ "event leak (L3)"
      end

      # 2. ScryCompleted invalidates revealed library cards before a subsequent draw in the same transition.
      {after_scry, raw_scry} =
        EventPipeline.apply_all(before_state, [
          %Events.CardsShown{
            entity_ids: [c1_eid, c2_eid],
            viewers: [:alice, :bob],
            reason: :reveal,
            from_library?: true
          },
          %Events.ScryCompleted{
            player_id: :alice,
            top: [c2_oid],
            bottom: [c1_oid],
            looked_count: 2
          },
          %Events.DrawCard{player_id: :alice}
        ])

      assert_all_viewers_no_leak(before_state, after_scry, raw_scry)

      bob_scry_draw =
        raw_scry
        |> Projection.filter_events(before_state, after_scry, :bob)
        |> Enum.find(&(&1.type == :draw_card))

      assert %{card: nil, failed?: false} = bob_scry_draw

      # 3. SurveilCompleted invalidates remaining library cards before a subsequent draw.
      {after_surv, raw_surv} =
        EventPipeline.apply_all(before_state, [
          %Events.CardsShown{
            entity_ids: [c1_eid, c2_eid],
            viewers: [:alice, :bob],
            reason: :reveal,
            from_library?: true
          },
          %Events.SurveilCompleted{
            player_id: :alice,
            top: [c2_oid],
            graveyard: [c1_oid],
            looked_count: 2
          },
          %Events.DrawCard{player_id: :alice}
        ])

      assert_all_viewers_no_leak(before_state, after_surv, raw_surv)

      bob_surv_draw =
        raw_surv
        |> Projection.filter_events(before_state, after_surv, :bob)
        |> Enum.find(&(&1.type == :draw_card))

      assert %{card: nil, failed?: false} = bob_surv_draw

      # 4. ShuffleLibrary prunes authorized_eids so post-shuffle ActivateAbility / TriggerQueued
      #    referencing a previously public card now in a hidden library does NOT leak its identity.
      {gy_before, gy_labels} =
        build_state(
          %{
            "alice" => %{
              "graveyard" => [%{"gy_card" => "Serra Angel"}],
              "library" => [%{"other" => "Bear Cub"}],
              "filler" => 0
            },
            "bob" => %{}
          },
          store
        )

      gy_oid = obj_id(gy_before, gy_labels, "gy_card")
      gy_eid = gy_before.objects[gy_oid].entity_id

      {after_shuf_move, raw_move_shuf} =
        EventPipeline.apply_all(gy_before, [
          %Events.MoveZone{
            object_id: gy_oid,
            to: {:library, :alice},
            controller_id: :alice,
            reason: :effect
          },
          %Events.ShuffleLibrary{player_id: :alice}
        ])

      lib_angel_oid = obj_id(after_shuf_move, gy_labels, "gy_card")

      synthetic_raw =
        raw_move_shuf ++
          [
            %Events.TriggerQueued{
              trigger_id: 999,
              controller_id: :alice,
              source_object_id: lib_angel_oid,
              source_entity_id: gy_eid,
              source_zone: {:library, :alice},
              source_name: "Serra Angel",
              ability_id: {:line, 1},
              line: 1
            },
            %Events.ActivateAbility{
              player_id: :alice,
              source_object_id: lib_angel_oid,
              source_entity_id: gy_eid,
              ability_id: {:line, 1},
              line: 1,
              stack_object_id: nil
            }
          ]

      assert_all_viewers_no_leak(gy_before, after_shuf_move, synthetic_raw)

      bob_post = Projection.filter_events(synthetic_raw, gy_before, after_shuf_move, :bob)
      assert %{source: nil} = Enum.find(bob_post, &(&1.type == :trigger_queued))
      assert %{source: nil} = Enum.find(bob_post, &(&1.type == :activate_ability))

      tampered_trig =
        Enum.map(bob_post, fn
          %{type: :trigger_queued} = ev ->
            %{ev | source: %{object_id: nil, name: "Serra Angel"}}

          ev ->
            ev
        end)

      assert {:fail, trig_msg} =
               Checks.check_filtered_events_no_leak(
                 gy_before,
                 after_shuf_move,
                 synthetic_raw,
                 tampered_trig,
                 :bob
               )

      assert trig_msg =~ "event leak (L3)"
    end

    test "Audit F3: Checks catches tuple L2/L4 leaks, duplicate-name L4 leaks, count mismatches, and extended L3 event kinds",
         %{store: store} do
      {before_state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"vis_plains" => "Plains"}],
              "library" => [%{"hid_plains" => "Plains"}, %{"secret" => "Serra Angel"}],
              "filler" => 0
            },
            "bob" => %{}
          },
          store
        )

      hid_plains_oid = obj_id(before_state, labels, "hid_plains")
      secret_oid = obj_id(before_state, labels, "secret")
      secret_eid = before_state.objects[secret_oid].entity_id

      {after_draw, raw_draw} =
        EventPipeline.apply_all(before_state, [%Events.DrawCard{player_id: :alice}])

      bob_draw_filtered = Projection.filter_events(raw_draw, before_state, after_draw, :bob)

      # 1. Tuple L2 leak: {:object, hidden_oid} inside a tuple.
      tuple_oid_leak =
        Enum.map(bob_draw_filtered, &Map.put(&1, :extra, {:leaked, {:object, hid_plains_oid}}))

      assert {:fail, msg_l2_tuple} =
               Checks.check_filtered_events_no_leak(
                 before_state,
                 after_draw,
                 raw_draw,
                 tuple_oid_leak,
                 :bob
               )

      assert msg_l2_tuple =~ "event leak (L2)"

      # 2. Non-:object_id key L2 leak: %{source_object_id: hidden_oid}.
      alt_key_oid_leak =
        Enum.map(bob_draw_filtered, &Map.put(&1, :source_object_id, hid_plains_oid))

      assert {:fail, msg_l2_key} =
               Checks.check_filtered_events_no_leak(
                 before_state,
                 after_draw,
                 raw_draw,
                 alt_key_oid_leak,
                 :bob
               )

      assert msg_l2_key =~ "event leak (L2)"

      # 3. Tuple L4 leak: hidden card name inside a tuple.
      tuple_name_leak =
        Enum.map(bob_draw_filtered, &Map.put(&1, :extra, {:leaked, "Serra Angel"}))

      assert {:fail, msg_l4_tuple} =
               Checks.check_filtered_events_no_leak(
                 before_state,
                 after_draw,
                 raw_draw,
                 tuple_name_leak,
                 :bob
               )

      assert msg_l4_tuple =~ "event leak (L4)"

      # 4. Duplicate-name L4 leak: "Plains" IS visible on battlefield, yet leaking "Plains"
      #    in an extra field on Alice's hidden draw MUST still fail per-event L4!
      dup_name_leak =
        Enum.map(bob_draw_filtered, &Map.put(&1, :leaked_hint, {:card, "Plains"}))

      assert {:fail, msg_l4_dup} =
               Checks.check_filtered_events_no_leak(
                 before_state,
                 after_draw,
                 raw_draw,
                 dup_name_leak,
                 :bob
               )

      assert msg_l4_dup =~ "event leak (L4)"

      # 5. Count mismatch in L3 (dropped or duplicated filtered event) MUST fail.
      assert {:fail, msg_count_drop} =
               Checks.check_filtered_events_no_leak(before_state, after_draw, raw_draw, [], :bob)

      assert msg_count_drop =~ "count mismatch"

      assert {:fail, msg_count_dup} =
               Checks.check_filtered_events_no_leak(
                 before_state,
                 after_draw,
                 raw_draw,
                 bob_draw_filtered ++ bob_draw_filtered,
                 :bob
               )

      assert msg_count_dup =~ "count mismatch"

      # 6. Extended L3: hidden :add_counter, :remove_counter, :discard_card (hidden dest, no reveal),
      #    and :activate_ability must all fail when they expose card/source!
      hidden_counter_raw = [
        %Events.AddCounter{object_id: secret_oid, kind: "+1/+1", amount: 1},
        %Events.RemoveCounter{object_id: secret_oid, kind: "+1/+1", amount: 1},
        %Events.DiscardCard{
          player_id: :alice,
          object_id: secret_oid,
          entity_id: secret_eid,
          reason: :effect,
          move: %Events.MoveZone{
            object_id: secret_oid,
            to: {:library, :alice},
            reveal?: false
          }
        },
        %Events.ActivateAbility{
          player_id: :alice,
          source_object_id: secret_oid,
          source_entity_id: secret_eid,
          ability_id: {:line, 1},
          line: 1,
          stack_object_id: nil
        }
      ]

      clean_filtered =
        Projection.filter_events(hidden_counter_raw, before_state, before_state, :bob)

      assert :ok ==
               Checks.check_filtered_events_no_leak(
                 before_state,
                 before_state,
                 hidden_counter_raw,
                 clean_filtered,
                 :bob
               )

      for {bad_type, field} <- [
            {:add_counter, :card},
            {:remove_counter, :card},
            {:discard_card, :card},
            {:activate_ability, :source}
          ] do
        tampered =
          Enum.map(clean_filtered, fn
            %{type: ^bad_type} = ev -> Map.put(ev, field, %{object_id: nil, name: "Serra Angel"})
            ev -> ev
          end)

        assert {:fail, msg} =
                 Checks.check_filtered_events_no_leak(
                   before_state,
                   before_state,
                   hidden_counter_raw,
                   tampered,
                   :bob
                 )

        assert msg =~ "event leak (L3)"
      end
    end

    test "Audit F4: verify_lands_only_payment_events rejects non-land taps, sacrifices, and side-effect mana sources",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"forest" => "Forest"},
                %{"elf" => "Llanowar Elves"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      forest_oid = obj_id(state, labels, "forest")
      elf_oid = obj_id(state, labels, "elf")

      ok_res =
        {:ok, state,
         [
           %Events.TapPermanent{object_id: forest_oid, player_id: :alice},
           %Events.AddMana{player_id: :alice, mana_type: :G, amount: 1},
           %Events.ActivateAbility{
             player_id: :alice,
             source_object_id: forest_oid,
             ability_id: {:intrinsic_mana, "Forest"},
             stack_object_id: nil
           },
           %Events.SpendMana{player_id: :alice, allocation: %{G: 1}}
         ]}

      assert :ok == Checks.verify_lands_only_payment_events(state, :alice, ok_res)

      # Non-land creature tapped/activated for mana MUST fail!
      bad_creature_res =
        {:ok, state,
         [
           %Events.TapPermanent{object_id: elf_oid, player_id: :alice},
           %Events.AddMana{player_id: :alice, mana_type: :G, amount: 1},
           %Events.ActivateAbility{
             player_id: :alice,
             source_object_id: elf_oid,
             ability_id: {:line, 1},
             stack_object_id: nil
           },
           %Events.SpendMana{player_id: :alice, allocation: %{G: 1}}
         ]}

      assert {:fail, msg_elf} =
               Checks.verify_lands_only_payment_events(state, :alice, bad_creature_res)

      assert msg_elf =~ "lands_only payment violation"

      # Sacrificing a permanent during lands-only payment MUST fail!
      bad_sac_res =
        {:ok, state,
         [
           %Events.MoveZone{object_id: elf_oid, to: {:graveyard, :alice}, reason: :sacrifice},
           %Events.AddMana{player_id: :alice, mana_type: :G, amount: 1},
           %Events.ActivateAbility{
             player_id: :alice,
             source_object_id: elf_oid,
             ability_id: {:line, 1},
             stack_object_id: nil
           },
           %Events.SpendMana{player_id: :alice, allocation: %{G: 1}}
         ]}

      assert {:fail, msg_sac} =
               Checks.verify_lands_only_payment_events(state, :alice, bad_sac_res)

      assert msg_sac =~ "lands_only payment violation"

      # Review Finding #1: deferred SpendMana on :pay_cost_objects / :remove_counters (and
      # non-SpendMana mana activations) must also reject sacrificing a land or paying life!
      bad_deferred_sac_land =
        {:awaiting_input, :alice, %{kind: :pay_cost_objects}, state,
         [
           %Events.MoveZone{object_id: forest_oid, to: {:graveyard, :alice}, reason: :sacrifice},
           %Events.AddMana{player_id: :alice, mana_type: :G, amount: 1},
           %Events.ActivateAbility{
             player_id: :alice,
             source_object_id: forest_oid,
             ability_id: {:line, 1},
             stack_object_id: nil
           }
         ]}

      assert {:fail, msg_def_sac} =
               Checks.verify_lands_only_payment_events(state, :alice, bad_deferred_sac_land)

      assert msg_def_sac =~ "lands_only payment violation"

      bad_deferred_life =
        {:awaiting_input, :alice, %{kind: :remove_counters}, state,
         [
           %Events.LifeChange{player_id: :alice, delta: -1, new_life: 19, reason: :cost},
           %Events.AddMana{player_id: :alice, mana_type: :G, amount: 1},
           %Events.ActivateAbility{
             player_id: :alice,
             source_object_id: forest_oid,
             ability_id: {:line, 1},
             stack_object_id: nil
           }
         ]}

      assert {:fail, msg_def_life} =
               Checks.verify_lands_only_payment_events(state, :alice, bad_deferred_life)

      assert msg_def_life =~ "lands_only payment violation"

      bad_no_spend_life =
        {:ok, state,
         [
           %Events.LifeChange{player_id: :alice, delta: -1, new_life: 19, reason: :cost},
           %Events.AddMana{player_id: :alice, mana_type: :G, amount: 1},
           %Events.ActivateAbility{
             player_id: :alice,
             source_object_id: forest_oid,
             ability_id: {:line, 1},
             stack_object_id: nil
           }
         ]}

      assert {:fail, msg_no_spend} =
               Checks.verify_lands_only_payment_events(state, :alice, bad_no_spend_life)

      assert msg_no_spend =~ "lands_only payment violation"
    end

    test "Audit F7: continuous-effect ability resolution/fizzle emits :resolve_ability and revealed Progenitus discard stays visible",
         %{store: store} do
      # 1. Resolving Ajani, Caller of the Pride's -3 (which only registers a continuous effect)
      #    emits :resolve_ability with fizzled?: false instead of an empty filtered log!
      {aj_state, aj_labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"ajani" => "Ajani, Caller of the Pride"},
                %{"cub" => "Bear Cub"}
              ]
            },
            "bob" => %{}
          },
          store
        )

      ajani_oid = obj_id(aj_state, aj_labels, "ajani")
      cub_oid = obj_id(aj_state, aj_labels, "cub")

      {a1, _} = act!(aj_state, :alice, {:activate_ability, ajani_oid, {:line, 2}})
      {a2, _} = act!(a1, :alice, {:respond, [{:object, cub_oid}]})
      {a3, _} = act!(a2, :alice, :pass_priority)
      {a4, res_evs} = act!(a3, :bob, :pass_priority)

      assert_all_viewers_no_leak(a3, a4, res_evs)

      for viewer <- [:alice, :bob, :spectator] do
        filtered = Projection.filter_events(res_evs, a3, a4, viewer)
        assert filtered != []

        assert Enum.any?(filtered, fn
                 %{
                   type: :resolve_ability,
                   player_id: :alice,
                   card: %{name: "Ajani, Caller of the Pride"},
                   fizzled?: false
                 } ->
                   true

                 _ ->
                   false
               end)
      end

      # 2. Fizzling a targeted ability (target removed before resolution) emits :resolve_ability
      #    with fizzled?: true!
      {fz_state, fz_labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"ajani" => "Ajani, Caller of the Pride"},
                %{"cub" => "Bear Cub"},
                %{"u1" => "Island"}
              ],
              "hand" => [%{"unsummon" => "Unsummon"}]
            },
            "bob" => %{}
          },
          store
        )

      fz_ajani = obj_id(fz_state, fz_labels, "ajani")
      fz_cub = obj_id(fz_state, fz_labels, "cub")
      fz_uns = obj_id(fz_state, fz_labels, "unsummon")

      {f1, _} = act!(fz_state, :alice, {:activate_ability, fz_ajani, {:line, 2}})
      {f2, _} = act!(f1, :alice, {:respond, [{:object, fz_cub}]})
      # Bounce Bear Cub in response so Ajani's -3 fizzles.
      {f3, _} = act!(f2, :alice, {:cast_spell, fz_uns, %{using: :normal}})
      {f4, _} = act!(f3, :alice, {:respond, [{:object, fz_cub}]})
      {f5, _} = act!(f4, :alice, {:respond, :auto_pay})
      {f6, _} = act!(f5, :alice, :pass_priority)
      {f7, _} = act!(f6, :bob, :pass_priority)
      # Now Ajani's -3 is top of stack with illegal target -> resolve -> fizzles!
      {f8, _} = act!(f7, :alice, :pass_priority)
      {f9, fizz_evs} = act!(f8, :bob, :pass_priority)

      assert_all_viewers_no_leak(f8, f9, fizz_evs)

      spec_fizz = Projection.filter_events(fizz_evs, f8, f9, :spectator)

      assert Enum.any?(spec_fizz, fn
               %{
                 type: :resolve_ability,
                 player_id: :alice,
                 card: %{name: "Ajani, Caller of the Pride"},
                 fizzled?: true
               } ->
                 true

               _ ->
                 false
             end)

      # 3. Discarding Progenitus (replaced by reveal + shuffle into library) keeps card visible
      #    on the trailing :discard_card event for Bob and Spectator!
      {prog_state, prog_labels} =
        build_state(
          %{
            "alice" => %{
              "hand" => [%{"prog" => "Progenitus"}]
            },
            "bob" => %{}
          },
          store
        )

      prog_oid = obj_id(prog_state, prog_labels, "prog")

      {prog_after, prog_evs} =
        EventPipeline.apply_event(prog_state, %Events.DiscardCard{
          player_id: :alice,
          object_id: prog_oid,
          reason: :effect
        })

      assert_all_viewers_no_leak(prog_state, prog_after, prog_evs)

      for viewer <- [:bob, :spectator] do
        filtered = Projection.filter_events(prog_evs, prog_state, prog_after, viewer)
        discard_ev = Enum.find(filtered, &(&1.type == :discard_card))
        assert %{card: %{name: "Progenitus", object_id: nil}} = discard_ev
      end

      # Review Finding #2: trailing DiscardCard after ShuffleLibrary must NOT re-authorize
      # Progenitus's entity_id even for the discarding player (:alice)!
      prog_eid = prog_state.objects[prog_oid].entity_id
      prog_lib_oid = obj_id(prog_after, prog_labels, "prog")

      post_discard_shuf_raw =
        prog_evs ++
          [
            %Events.TriggerQueued{
              trigger_id: 777,
              controller_id: :alice,
              source_object_id: prog_lib_oid,
              source_entity_id: prog_eid,
              source_zone: {:library, :alice},
              source_name: "Progenitus",
              ability_id: {:line, 1},
              line: 1
            }
          ]

      assert_all_viewers_no_leak(prog_state, prog_after, post_discard_shuf_raw)

      alice_post_prog =
        Projection.filter_events(post_discard_shuf_raw, prog_state, prog_after, :alice)

      assert %{source: nil} = Enum.find(alice_post_prog, &(&1.type == :trigger_queued))

      tampered_alice_prog =
        Enum.map(alice_post_prog, fn
          %{type: :trigger_queued} = ev ->
            %{ev | source: %{object_id: nil, name: "Progenitus"}}

          ev ->
            ev
        end)

      assert {:fail, msg_prog_auth} =
               Checks.check_filtered_events_no_leak(
                 prog_state,
                 prog_after,
                 post_discard_shuf_raw,
                 tampered_alice_prog,
                 :alice
               )

      assert msg_prog_auth =~ "event leak (L3)"
    end

    test "Review Finding #3: hidden library object_ids visible only in after_state are not authorized before exposure",
         %{store: store} do
      # Case A: Hidden library card becomes visible in after_state ONLY via a trailing :scry
      # prompt (after CardsShown). An AddCounter before CardsShown must NOT expose it!
      {scry_before, scry_labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"u1" => "Island"}],
              "hand" => [%{"opt" => "Opt"}],
              "library" => [%{"secret" => "Serra Angel"}],
              "filler" => 0
            },
            "bob" => %{}
          },
          store
        )

      opt_oid = obj_id(scry_before, scry_labels, "opt")
      secret_oid = obj_id(scry_before, scry_labels, "secret")
      {s1, _} = act!(scry_before, :alice, {:cast_spell, opt_oid, %{using: :normal}})
      {s2, _} = act!(s1, :alice, {:respond, :auto_pay})
      {s3, _} = act!(s2, :alice, :pass_priority)
      {scry_after, scry_evs} = act!(s3, :bob, :pass_priority)
      assert scry_after.pending_prompt.kind == :scry

      # Prepend a synthetic AddCounter on secret_oid BEFORE Opt's CardsShown event.
      raw_with_early_counter = [
        %Events.AddCounter{object_id: secret_oid, kind: "+1/+1", amount: 1} | scry_evs
      ]

      assert_all_viewers_no_leak(s3, scry_after, raw_with_early_counter)

      alice_scry_filtered =
        Projection.filter_events(raw_with_early_counter, s3, scry_after, :alice)

      assert [%{type: :add_counter, card: nil} | _] = alice_scry_filtered

      # Tampering the pre-CardsShown :add_counter to expose secret_oid / "Serra Angel" MUST fail!
      [first_ev | rest_evs] = alice_scry_filtered

      tampered_early = [
        %{first_ev | card: %{object_id: secret_oid, name: "Serra Angel"}} | rest_evs
      ]

      assert {:fail, early_msg} =
               Checks.check_filtered_events_no_leak(
                 s3,
                 scry_after,
                 raw_with_early_counter,
                 tampered_early,
                 :alice
               )

      assert early_msg =~ "event leak (L2)"

      # Case B: Vizier of the Menagerie lets Alice see the top card of her library. A second
      # card buried in the library (NOT visible in before_state) moves to top ONLY in after_state.
      # An AddCounter on that buried card before the top card moves must NOT expose it!
      {viz_before, viz_labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [%{"viz" => "Vizier of the Menagerie"}],
              "library" => [
                %{"top_card" => "Bear Cub"},
                %{"buried" => "Serra Angel"}
              ],
              "filler" => 0
            },
            "bob" => %{}
          },
          store
        )

      buried_oid = obj_id(viz_before, viz_labels, "buried")

      {viz_after, draw_evs} =
        EventPipeline.apply_all(viz_before, [%Events.DrawCard{player_id: :alice}])

      # Now buried_oid is on top of Alice's library in viz_after (visible via Vizier in after_state!).
      raw_before_reveal = [
        %Events.AddCounter{object_id: buried_oid, kind: "+1/+1", amount: 1} | draw_evs
      ]

      assert_all_viewers_no_leak(viz_before, viz_after, raw_before_reveal)

      alice_viz_filtered =
        Projection.filter_events(raw_before_reveal, viz_before, viz_after, :alice)

      assert [%{type: :add_counter, card: nil} | _] = alice_viz_filtered

      [viz_first | viz_rest] = alice_viz_filtered

      tampered_viz = [
        %{viz_first | card: %{object_id: buried_oid, name: "Serra Angel"}} | viz_rest
      ]

      assert {:fail, viz_msg} =
               Checks.check_filtered_events_no_leak(
                 viz_before,
                 viz_after,
                 raw_before_reveal,
                 tampered_viz,
                 :alice
               )

      assert viz_msg =~ "event leak (L2)"
    end

    test "Audit F8: Checks.assert_legal_listed_in enforces exact play_land opts and exact mana vs non-mana tags",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"ajani" => "Ajani, Caller of the Pride"},
                %{"forest" => "Forest"},
                %{"cub" => "Bear Cub"}
              ],
              "hand" => [%{"plains" => "Plains"}]
            },
            "bob" => %{}
          },
          store
        )

      plains_oid = obj_id(state, labels, "plains")
      ajani_oid = obj_id(state, labels, "ajani")
      forest_oid = obj_id(state, labels, "forest")

      # 1. Land in hand MUST match exact {:play_land, oid}, NOT {:play_land, oid, %{with: 99999}}.
      assert :ok ==
               Checks.assert_legal_listed_in(
                 [{:play_land, plains_oid}],
                 state,
                 :alice,
                 "play_land",
                 %{oid: plains_oid}
               )

      assert {:fail, _} =
               Checks.assert_legal_listed_in(
                 [{:play_land, plains_oid, %{with: 99_999}}],
                 state,
                 :alice,
                 "play_land",
                 %{oid: plains_oid}
               )

      # 2. Non-mana ability (Ajani +1) MUST match {:activate_ability, ...}, NOT {:activate_mana_ability, ...}.
      assert :ok ==
               Checks.assert_legal_listed_in(
                 [{:activate_ability, ajani_oid, {:line, 1}}],
                 state,
                 :alice,
                 "activate",
                 %{oid: ajani_oid, ab_id: {:line, 1}}
               )

      assert {:fail, _} =
               Checks.assert_legal_listed_in(
                 [{:activate_mana_ability, ajani_oid, {:line, 1}}],
                 state,
                 :alice,
                 "activate",
                 %{oid: ajani_oid, ab_id: {:line, 1}}
               )

      # 3. Mana ability (Forest) MUST match {:activate_mana_ability, ...}, NOT {:activate_ability, ...}.
      assert :ok ==
               Checks.assert_legal_listed_in(
                 [{:activate_mana_ability, forest_oid, {:intrinsic_mana, "Forest"}}],
                 state,
                 :alice,
                 "activate",
                 %{oid: forest_oid, ab_id: {:intrinsic_mana, "Forest"}}
               )

      assert {:fail, _} =
               Checks.assert_legal_listed_in(
                 [{:activate_ability, forest_oid, {:intrinsic_mana, "Forest"}}],
                 state,
                 :alice,
                 "activate",
                 %{oid: forest_oid, ab_id: {:intrinsic_mana, "Forest"}}
               )

      # 4. Review Finding #4: cast strict check rejects unknown keys, bogus :as, and unaccepted :with.
      {cast_st, cast_lbl} =
        build_state(
          %{
            "alice" => %{
              "battlefield" => [
                %{"plains" => "Plains"},
                %{"forest" => "Forest"}
              ],
              "hand" => [%{"cub" => "Bear Cub"}]
            },
            "bob" => %{}
          },
          store
        )

      cub_cast_oid = obj_id(cast_st, cast_lbl, "cub")
      plains_cast_oid = obj_id(cast_st, cast_lbl, "plains")
      cast_match = %{oid: cub_cast_oid, using: :normal, with: nil, as: nil}

      assert :ok ==
               Checks.assert_legal_listed_in(
                 [{:cast_spell, cub_cast_oid, %{using: :normal}}],
                 cast_st,
                 :alice,
                 "cast",
                 cast_match
               )

      assert {:fail, _} =
               Checks.assert_legal_listed_in(
                 [{:cast_spell, cub_cast_oid, %{using: :normal, bogus: 1}}],
                 cast_st,
                 :alice,
                 "cast",
                 cast_match
               )

      assert {:fail, _} =
               Checks.assert_legal_listed_in(
                 [{:cast_spell, cub_cast_oid, %{using: :normal, as: :instant}}],
                 cast_st,
                 :alice,
                 "cast",
                 cast_match
               )

      assert {:fail, _} =
               Checks.assert_legal_listed_in(
                 [{:cast_spell, cub_cast_oid, %{using: :normal, with: plains_cast_oid}}],
                 cast_st,
                 :alice,
                 "cast",
                 cast_match
               )

      # 5. Review Finding #5: Setup.build/3 on :start enforces empty new_game/1 events, and
      #    Check 3 actively verifies the starting-player choice transition (StartingPlayerChosen,
      #    2x ShuffleLibrary, and 14x DrawCard) across all three viewers!
      assert {:ok, start_state, _labels} =
               Setup.build(
                 %{
                   "setup" => %{
                     "turn" => %{"step" => "start", "chooser" => "alice"},
                     "alice" => %{
                       "library" => [%{"card" => "Plains", "count" => 7}],
                       "filler" => 0
                     },
                     "bob" => %{
                       "library" => [%{"card" => "Forest", "count" => 7}],
                       "filler" => 0
                     }
                   }
                 },
                 store
               )

      assert start_state.status == :pregame
      {after_start, start_evs} = act!(start_state, :alice, {:respond, :alice})
      assert length(Enum.filter(start_evs, &match?(%Events.DrawCard{}, &1))) == 14
      assert_all_viewers_no_leak(start_state, after_start, start_evs)

      alice_start = Projection.filter_events(start_evs, start_state, after_start, :alice)
      bob_start = Projection.filter_events(start_evs, start_state, after_start, :bob)
      spec_start = Projection.filter_events(start_evs, start_state, after_start, :spectator)

      assert Enum.count(alice_start, &(&1.type == :draw_card and &1.card != nil)) == 7
      assert Enum.count(alice_start, &(&1.type == :draw_card and &1.card == nil)) == 7
      assert Enum.count(bob_start, &(&1.type == :draw_card and &1.card != nil)) == 7
      assert Enum.count(bob_start, &(&1.type == :draw_card and &1.card == nil)) == 7
      assert Enum.count(spec_start, &(&1.type == :draw_card and &1.card == nil)) == 14

      tampered_start =
        Enum.map(alice_start, fn
          %{type: :draw_card, player_id: :bob} = ev ->
            %{ev | card: %{object_id: nil, name: "Forest"}}

          ev ->
            ev
        end)

      assert {:fail, start_leak_msg} =
               Checks.check_filtered_events_no_leak(
                 start_state,
                 after_start,
                 start_evs,
                 tampered_start,
                 :alice
               )

      assert start_leak_msg =~ "event leak (L3)"
    end
  end
end
