defmodule Preme.BatchDProjectionTest do
  @moduledoc """
  Unit tests for Batch D driver-facing projections and prompts (CORE.md §24):
    1. Stack objects (`stack_info`, ability `name`, CR 400.2 hidden-zone redaction)
       and filtered `:activate_ability` / `:trigger_stacked` `stack_object_id`.
    2. Priority (`passed_priority` in `turn_order`, both states, resets).
    3. Combat (`combat` public state: player/planeswalker targets, CR 509.1h
       blocked/unblocked, multiple blockers, first-strike & regular damage steps).
    4. Prompt cancellation (`cancellable?` derived from continuation, including
       cancellable vs. non-cancellable prompts of the same kind).
    5. Other player's view of a prompt (`%{waiting_for, kind, source}` even for
       `:acting_player_only`, never leaking options or hidden-zone sources).
    6. Target bounds (`min_targets` / `max_targets` resolved via
       `Targeting.effective_count_bounds/2` on `:choose_targets`).
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.Engine
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.ModeSpec
  alias Preme.Oracle.Checks
  alias Preme.Oracle.Setup
  alias Preme.Oracle.TokenIndex
  alias Preme.Projection
  alias Preme.Projection.Details
  alias Preme.Prompt
  alias Preme.Targeting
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

  defp find_ability_id(state, oid, line) do
    {:ok, chars} = Characteristics.get(state, oid)

    Enum.find_value(chars.abilities, fn ab ->
      if Map.get(ab, :line) == line, do: ab.id, else: nil
    end)
  end

  defp put_custom_card(store, name, %CardDefinition{} = defn) do
    %{
      store
      | by_name: Map.put(store.by_name, name, defn),
        by_oracle_id: Map.put(store.by_oracle_id, defn.oracle_id, defn)
    }
  end

  # --- 1. The Stack & Filtered Stack Events ---

  describe "1. Stack projection and filtered stack events" do
    test "spell on stack projects targets, modes, kicked, cast_method, total_cost, and divisions",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"bolt" => "Burst Lightning"}],
              "battlefield" => [
                %{"m1" => "Mountain"},
                %{"m2" => "Mountain"},
                %{"m3" => "Mountain"},
                %{"m4" => "Mountain"},
                %{"m5" => "Mountain"}
              ]
            },
            "bob" => %{
              "battlefield" => [%{"cub" => "Bear Cub"}]
            }
          },
          store
        )

      bolt_oid = obj_id(state, labels, "bolt")
      cub_oid = obj_id(state, labels, "cub")

      # Mid-cast at :choose_kicker -> total_cost is nil before CR 601.2f lock-in
      {:awaiting_input, :alice, %Prompt{kind: :choose_kicker} = k_pr, st_kick, _} =
        Engine.handle_action(state, :alice, {:cast_spell, bolt_oid})

      mid_view = Projection.for_player(st_kick, :bob)
      assert [mid_spell] = mid_view.stack
      assert mid_spell.name == "Burst Lightning"
      assert mid_spell.stack_info.kind == :spell
      assert mid_spell.stack_info.total_cost == nil
      assert mid_spell.stack_info.cast_method == :normal

      # Choose kicked = true -> :choose_targets
      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = t_pr, st_targ, _} =
        Engine.handle_action(st_kick, :alice, {:respond, k_pr.id, true})

      # Target Bob's Bear Cub -> :pay_mana (total_cost locked in)
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = p_pr, st_pay, _} =
        Engine.handle_action(st_targ, :alice, {:respond, t_pr.id, [{:object, cub_oid}]})

      {:ok, st_cast, _} = Engine.handle_action(st_pay, :alice, {:respond, p_pr.id, :auto_pay})

      for viewer <- [:alice, :bob, :spectator] do
        view = Projection.for_player(st_cast, viewer)
        assert [spell] = view.stack
        assert spell.name == "Burst Lightning"
        refute Map.has_key?(spell, :entity_id)
        refute Map.has_key?(spell, :stack_data)

        si = spell.stack_info
        assert si.kind == :spell
        assert si.copy? == false
        assert si.kicked? == true
        assert si.cast_method == :normal
        assert si.x_value == nil
        assert si.modes == []
        assert si.total_cost == %{R: 1, generic: 4}

        expected_target = %{
          kind: :object,
          object_id: cub_oid,
          name: "Bear Cub",
          zone: :battlefield,
          zone_key: :battlefield,
          owner_id: :bob,
          hidden?: false
        }

        assert si.targets == [expected_target]
        assert si.targets_by_slot == %{t1: [expected_target]}
        assert si.divisions == %{}
      end
    end

    test "modal spell (Abrade) projects chosen modes with labels and targets", %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"abrade" => "Abrade"}],
              "battlefield" => [%{"m1" => "Mountain"}, %{"m2" => "Mountain"}]
            },
            "bob" => %{
              "battlefield" => [%{"cub" => "Bear Cub"}]
            }
          },
          store
        )

      abrade_oid = obj_id(state, labels, "abrade")
      cub_oid = obj_id(state, labels, "cub")

      {:awaiting_input, :alice, %Prompt{kind: :choose_modes} = m_pr, st1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, abrade_oid})

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = t_pr, st2, _} =
        Engine.handle_action(st1, :alice, {:respond, m_pr.id, [1]})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = p_pr, st3, _} =
        Engine.handle_action(st2, :alice, {:respond, t_pr.id, [{:object, cub_oid}]})

      {:ok, st4, _} = Engine.handle_action(st3, :alice, {:respond, p_pr.id, :auto_pay})

      view = Projection.for_player(st4, :bob)
      assert [spell] = view.stack
      assert [%{id: 1, label: label}] = spell.stack_info.modes
      assert is_binary(label)
      assert String.contains?(label, "Abrade")
      refute String.contains?(label, "{SELF}")
      assert [%{kind: :object, object_id: ^cub_oid, name: "Bear Cub"}] = spell.stack_info.targets
    end

    test "divided spell (Biogenic Upgrade) projects divisions in target order", %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"upg" => "Biogenic Upgrade"}],
              "battlefield" => [
                %{"f1" => "Forest"},
                %{"f2" => "Forest"},
                %{"f3" => "Forest"},
                %{"f4" => "Forest"},
                %{"f5" => "Forest"},
                %{"f6" => "Forest"},
                %{"c1" => "Bear Cub"},
                %{"c2" => "Grizzly Bears"}
              ]
            }
          },
          store
        )

      upg_oid = obj_id(state, labels, "upg")
      c1_oid = obj_id(state, labels, "c1")
      c2_oid = obj_id(state, labels, "c2")

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = t_pr, st1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, upg_oid})

      assert t_pr.options.min_targets == 1
      # F3: clamped to the 2 legal creatures on the battlefield (not the printed cap of 3)
      assert t_pr.options.max_targets == 2

      # Choose c2 first, then c1 to verify division entry order follows chosen target order
      {:awaiting_input, :alice, %Prompt{kind: :divide_among_targets} = d_pr, st2, _} =
        Engine.handle_action(
          st1,
          :alice,
          {:respond, t_pr.id, [{:object, c2_oid}, {:object, c1_oid}]}
        )

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = p_pr, st3, _} =
        Engine.handle_action(
          st2,
          :alice,
          {:respond, d_pr.id, %{{:object, c1_oid} => 1, {:object, c2_oid} => 2}}
        )

      {:ok, st4, _} = Engine.handle_action(st3, :alice, {:respond, p_pr.id, :auto_pay})

      view = Projection.for_player(st4, :bob)
      assert [spell] = view.stack

      assert [
               %{target: %{kind: :object, object_id: ^c2_oid, name: "Grizzly Bears"}, amount: 2},
               %{target: %{kind: :object, object_id: ^c1_oid, name: "Bear Cub"}, amount: 1}
             ] = spell.stack_info.divisions[:t1]
    end

    test "activated ability on stack (live and LKI sacrificed source) + filtered :activate_ability stack_object_id",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"wilds" => "Evolving Wilds"},
                %{"chandra" => "Chandra, Flameshaper"}
              ]
            },
            "bob" => %{
              "battlefield" => [%{"cub" => "Bear Cub"}]
            }
          },
          store
        )

      # Activate Chandra, Flameshaper -4 first (sorcery speed, stack empty; source stays live)
      chandra_oid = obj_id(state, labels, "chandra")
      cub_oid = obj_id(state, labels, "cub")
      chandra_m4 = find_ability_id(state, chandra_oid, 3)

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = t_pr, st_c1, _} =
        Engine.handle_action(state, :alice, {:activate_ability, chandra_oid, chandra_m4})

      {:awaiting_input, :alice, %Prompt{kind: :divide_among_targets} = d_pr, st_c2, _} =
        Engine.handle_action(st_c1, :alice, {:respond, t_pr.id, [{:object, cub_oid}]})

      {:ok, st_c3, c_evs} =
        Engine.handle_action(st_c2, :alice, {:respond, d_pr.id, %{{:object, cub_oid} => 8}})

      view_c_bob = Projection.for_player(st_c3, :bob)
      assert [chandra_ab] = view_c_bob.stack
      assert chandra_ab.name == "Chandra, Flameshaper"
      assert chandra_ab.stack_info.kind == :activated
      assert chandra_ab.stack_info.source.object_id == chandra_oid
      assert chandra_ab.stack_info.source.name == "Chandra, Flameshaper"
      assert chandra_ab.stack_info.source.hidden? == false

      assert [%{kind: :object, object_id: ^cub_oid, name: "Bear Cub"}] =
               chandra_ab.stack_info.targets

      assert [%{target: %{object_id: ^cub_oid}, amount: 8}] = chandra_ab.stack_info.divisions[:t1]

      filtered_c = Projection.filter_events(c_evs, st_c2, st_c3, :bob)
      assert [c_act] = Enum.filter(filtered_c, &(&1.type == :activate_ability))
      assert c_act.stack_object_id == chandra_ab.object_id

      # Now activate Evolving Wilds on top: sacrifices itself as a cost -> source left battlefield (LKI only)
      wilds_oid = obj_id(st_c3, labels, "wilds")
      wilds_ab = find_ability_id(st_c3, wilds_oid, 1)

      {:ok, st_wilds, wilds_evs} =
        Engine.handle_action(st_c3, :alice, {:activate_ability, wilds_oid, wilds_ab})

      for viewer <- [:alice, :bob, :spectator] do
        view = Projection.for_player(st_wilds, viewer)
        assert [ab, _chandra_ab] = view.stack
        assert ab.kind == :ability
        assert ab.name == "Evolving Wilds"
        assert ab.stack_info.kind == :activated
        assert is_binary(ab.stack_info.rules_text)
        assert String.contains?(ab.stack_info.rules_text, "Evolving Wilds")
        refute String.contains?(ab.stack_info.rules_text, "{SELF}")

        assert ab.stack_info.source == %{
                 object_id: nil,
                 name: "Evolving Wilds",
                 zone: :battlefield,
                 zone_key: :battlefield,
                 owner_id: :alice,
                 hidden?: false
               }

        filtered = Projection.filter_events(wilds_evs, st_c3, st_wilds, viewer)
        assert [act_ev] = Enum.filter(filtered, &(&1.type == :activate_ability))
        assert act_ev.mana_ability? == false
        assert act_ev.stack_object_id == ab.object_id
      end
    end

    test "triggered ability on stack + filtered :trigger_stacked stack_object_id + mana ability has stack_object_id nil",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"hunter" => "Helpful Hunter"}],
              "battlefield" => [%{"p1" => "Plains"}, %{"p2" => "Plains"}]
            }
          },
          store
        )

      # Real mana-ability activation (once-per-turn mana ability emits ActivateAbility via Stack)
      limited_mana_def = %CardDefinition{
        oracle_id: "batch-d-limited-mana",
        name: "Test Mana Rock",
        layout: "normal",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [:tap],
            max_per_turn: 1,
            targets: [],
            text: "{T}: Add {W}. Activate only once each turn.",
            effect: {:add_mana, :W, 1}
          }
        ],
        supported?: true
      }

      store_with_rock = put_custom_card(store, "Test Mana Rock", limited_mana_def)

      {rock_state, rock_labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"battlefield" => [%{"rock" => "Test Mana Rock"}]}
          },
          store_with_rock
        )

      rock_oid = obj_id(rock_state, rock_labels, "rock")
      rock_ab = find_ability_id(rock_state, rock_oid, 1)

      {:ok, st_mana, mana_evs} =
        Engine.handle_action(rock_state, :alice, {:activate_mana_ability, rock_oid, rock_ab})

      filtered_mana = Projection.filter_events(mana_evs, rock_state, st_mana, :bob)
      assert [m_act] = Enum.filter(filtered_mana, &(&1.type == :activate_ability))
      assert m_act.mana_ability? == true
      assert m_act.stack_object_id == nil

      # Cast Helpful Hunter and resolve it so its ETB trigger stacks
      hunter_oid = obj_id(state, labels, "hunter")

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = pay_pr, st_p, _} =
        Engine.handle_action(state, :alice, {:cast_spell, hunter_oid})

      {:ok, st_cast, _} = Engine.handle_action(st_p, :alice, {:respond, pay_pr.id, :auto_pay})
      {:ok, st_pass1, _} = Engine.handle_action(st_cast, :alice, :pass_priority)
      {:ok, st_etb, etb_evs} = Engine.handle_action(st_pass1, :bob, :pass_priority)

      hunter_bf_oid = obj_id(st_etb, labels, "hunter")

      for viewer <- [:alice, :bob, :spectator] do
        view = Projection.for_player(st_etb, viewer)
        assert [trig] = view.stack
        assert trig.kind == :ability
        assert trig.name == "Helpful Hunter"
        assert trig.stack_info.kind == :triggered
        assert trig.stack_info.source.object_id == hunter_bf_oid
        assert trig.stack_info.source.name == "Helpful Hunter"
        assert trig.stack_info.source.hidden? == false
        assert String.contains?(trig.stack_info.rules_text, "Helpful Hunter")
        refute String.contains?(trig.stack_info.rules_text, "{SELF}")

        filtered = Projection.filter_events(etb_evs, st_pass1, st_etb, viewer)
        assert [ts] = Enum.filter(filtered, &(&1.type == :trigger_stacked))
        assert ts.stack_object_id == trig.object_id
      end
    end

    test "hidden-zone target and unrevealed hidden-zone triggered ability keep text/choices public while hiding source identity (CR 400.2, 405.1, 603.3)",
         %{store: store} do
      # Hand-built stack ability: no Foundations card has a triggered ability that triggers
      # from a hidden zone (hand/library) or targets a hidden-zone card.
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"bolt" => "Burst Lightning"}]
            },
            "bob" => %{
              "hand" => [%{"secret_hand" => "Burst Lightning"}],
              "library" => [%{"secret_lib" => "Grizzly Bears"}]
            }
          },
          store
        )

      secret_hand_oid = obj_id(state, labels, "secret_hand")
      secret_lib_oid = obj_id(state, labels, "secret_lib")

      modal_label = "Reveal {SELF} and draw a card"
      ab_oid = 9001

      ab_obj = %GameObject{
        object_id: ab_oid,
        entity_id: nil,
        kind: :ability,
        owner_id: :bob,
        controller_id: :bob,
        zone: :stack,
        base: nil,
        timestamp: 9001,
        stack_data: %{
          kind: :triggered_ability,
          source_object_id: secret_hand_oid,
          source_zone: {:hand, :bob},
          source_name: "Burst Lightning",
          ability_id: {:line, 1},
          line: 1,
          text: "When you draw {SELF}, target card is hidden.",
          chosen_modes: [1],
          mode_labels: %{1 => modal_label},
          x_value: 3,
          hybrid_choice: %{R: 1},
          targets: %{t1: [{:object, secret_hand_oid}], t2: [{:object, secret_lib_oid}]},
          divisions: %{t1: %{{:object, secret_hand_oid} => 2}},
          effect: nil,
          controller_id: :bob
        }
      }

      # Second stack object targeting the first stack ability
      counter_oid = 9002

      counter_obj = %GameObject{
        object_id: counter_oid,
        entity_id: nil,
        kind: :ability,
        owner_id: :alice,
        controller_id: :alice,
        zone: :stack,
        base: nil,
        timestamp: 9002,
        stack_data: %{
          kind: :ability,
          source_object_id: nil,
          source_zone: :battlefield,
          source_name: "Counter Permanent",
          ability_id: {:line, 1},
          line: 1,
          text: "Counter target ability.",
          targets: %{t1: [{:object, ab_oid}]},
          divisions: %{},
          effect: nil,
          controller_id: :alice
        }
      }

      st = %{
        state
        | objects: state.objects |> Map.put(ab_oid, ab_obj) |> Map.put(counter_oid, counter_obj),
          zones: Map.put(state.zones, :stack, [counter_oid, ab_oid])
      }

      # Bob can see his own hand, NOT his own library
      bob_view = Projection.for_player(st, :bob)
      [bob_counter, bob_ab] = bob_view.stack
      assert bob_ab.name == "Burst Lightning"
      assert bob_ab.stack_info.source.object_id == secret_hand_oid
      assert bob_ab.stack_info.source.name == "Burst Lightning"
      assert bob_ab.stack_info.source.hidden? == false

      assert bob_ab.stack_info.rules_text ==
               "When you draw Burst Lightning, target card is hidden."

      assert bob_ab.stack_info.modes == [
               %{id: 1, label: "Reveal Burst Lightning and draw a card"}
             ]

      assert bob_ab.stack_info.x_value == 3
      assert bob_ab.stack_info.hybrid_choice == %{R: 1}

      assert [%{object_id: ^secret_hand_oid, name: "Burst Lightning", hidden?: false}] =
               bob_ab.stack_info.targets_by_slot[:t1]

      assert [
               %{
                 object_id: nil,
                 name: nil,
                 zone: :library,
                 zone_key: {:library, :bob},
                 owner_id: :bob,
                 hidden?: true
               }
             ] = bob_ab.stack_info.targets_by_slot[:t2]

      assert [%{object_id: ^ab_oid, name: "Burst Lightning", zone: :stack, hidden?: false}] =
               bob_counter.stack_info.targets

      # Alice and :spectator CANNOT see Bob's hand OR Bob's library:
      # source identity stays hidden, while stack ability text, modes, X, hybrid, and targets
      # (each projected per viewer) remain public per CR 400.2, 405.1, 603.3.
      for viewer <- [:alice, :spectator] do
        view = Projection.for_player(st, viewer)
        [v_counter, v_ab] = view.stack
        assert v_ab.name == ""
        assert v_ab.stack_info.ability_id == {:line, 1}
        assert v_ab.stack_info.line == 1
        assert v_ab.stack_info.rules_text == "When you draw this card, target card is hidden."
        assert v_ab.stack_info.modes == [%{id: 1, label: "Reveal this card and draw a card"}]
        assert v_ab.stack_info.x_value == 3
        assert v_ab.stack_info.hybrid_choice == %{R: 1}

        assert v_ab.stack_info.source == %{
                 object_id: nil,
                 name: nil,
                 zone: :hand,
                 zone_key: {:hand, :bob},
                 owner_id: :bob,
                 hidden?: true
               }

        assert [
                 %{
                   kind: :object,
                   object_id: nil,
                   name: nil,
                   zone: :hand,
                   zone_key: {:hand, :bob},
                   owner_id: :bob,
                   hidden?: true
                 }
               ] = v_ab.stack_info.targets_by_slot[:t1]

        assert [
                 %{
                   target: %{object_id: nil, name: nil, zone: :hand, hidden?: true},
                   amount: 2
                 }
               ] = v_ab.stack_info.divisions[:t1]

        # Targeting the stack ability sees stack oid, NOT the hidden source card's name
        assert [
                 %{
                   kind: :object,
                   object_id: ^ab_oid,
                   name: nil,
                   zone: :stack,
                   zone_key: :stack,
                   hidden?: true
                 }
               ] = v_counter.stack_info.targets
      end

      assert :ok = Checks.check_state_invariants(st)
    end
  end

  # --- 2. Priority (`passed_priority`) ---

  describe "2. Priority (passed_priority)" do
    test "reports empty before pass, [active] after first pass, clears on action and resolution",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"opt" => "Opt"}],
              "battlefield" => [%{"island" => "Island"}]
            }
          },
          store
        )

      # Initial state: nobody has passed
      for viewer <- [:alice, :bob, :spectator] do
        view = Projection.for_player(state, viewer)
        assert view.priority_player_id == :alice
        assert view.passed_priority == []
      end

      # Alice passes -> Bob holds priority and passed_priority == [:alice]
      {:ok, st_p1, _} = Engine.handle_action(state, :alice, :pass_priority)

      for viewer <- [:alice, :bob, :spectator] do
        view = Projection.for_player(st_p1, viewer)
        assert view.priority_player_id == :bob
        assert view.passed_priority == [:alice]
      end

      # Bob passes -> step advances to beginning_of_combat, passed_priority resets to []
      {:ok, st_boc, _} = Engine.handle_action(st_p1, :bob, :pass_priority)
      assert Projection.for_player(st_boc, :alice).phase == :combat
      assert Projection.for_player(st_boc, :alice).step == :beginning_of_combat
      assert Projection.for_player(st_boc, :alice).passed_priority == []

      # Cast Opt on stack -> Alice passes -> passed_priority == [:alice] (Bob knows passing resolves Opt)
      opt_oid = obj_id(st_boc, labels, "opt")

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = pay_pr, st_pay, _} =
        Engine.handle_action(st_boc, :alice, {:cast_spell, opt_oid})

      {:ok, st_cast, _} = Engine.handle_action(st_pay, :alice, {:respond, pay_pr.id, :auto_pay})
      assert Projection.for_player(st_cast, :bob).passed_priority == []

      {:ok, st_opt_p1, _} = Engine.handle_action(st_cast, :alice, :pass_priority)
      assert Projection.for_player(st_opt_p1, :bob).priority_player_id == :bob
      assert Projection.for_player(st_opt_p1, :bob).passed_priority == [:alice]
      assert length(Projection.for_player(st_opt_p1, :bob).stack) == 1
    end
  end

  # --- 3. Combat ---

  describe "3. Combat projection" do
    test "projects nil outside combat, attackers, multiple blockers, blocked/unblocked, and first-strike vs regular damage steps",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"knight" => "Knight of Grace"},
                %{"bear" => "Grizzly Bears"}
              ]
            },
            "bob" => %{
              "battlefield" => [
                %{"b1" => "Bear Cub"},
                %{"b2" => "Bear Cub"},
                %{"pw" => "Chandra, Flameshaper"}
              ]
            }
          },
          store
        )

      # Outside combat -> combat is nil
      assert Projection.for_player(state, :alice).combat == nil
      assert Projection.for_player(state, :bob).combat == nil

      # Advance to beginning_of_combat then declare_attackers
      {:ok, st1, _} = Engine.handle_action(state, :alice, :pass_priority)
      {:ok, st2, _} = Engine.handle_action(st1, :bob, :pass_priority)
      assert Projection.for_player(st2, :alice).combat.damage_step == :none
      assert Projection.for_player(st2, :alice).combat.attackers_declared? == false
      assert Projection.for_player(st2, :alice).combat.blockers_declared? == false

      {:ok, st3, _} = Engine.handle_action(st2, :alice, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :declare_attackers} = atk_pr, st_atk_prompt, _} =
        Engine.handle_action(st3, :bob, :pass_priority)

      knight_oid = obj_id(st_atk_prompt, labels, "knight")
      bear_oid = obj_id(st_atk_prompt, labels, "bear")
      b1_oid = obj_id(st_atk_prompt, labels, "b1")
      b2_oid = obj_id(st_atk_prompt, labels, "b2")
      pw_oid = obj_id(st_atk_prompt, labels, "pw")

      # Knight attacks Bob; Bear attacks Chandra, Flameshaper
      {:ok, st_atk, _} =
        Engine.handle_action(
          st_atk_prompt,
          :alice,
          {:respond, atk_pr.id, %{knight_oid => {:player, :bob}, bear_oid => {:object, pw_oid}}}
        )

      # During declare_attackers (before blockers declared): blocked? == false AND unblocked? == false
      atk_view = Projection.for_player(st_atk, :bob)
      assert atk_view.combat.attackers_declared? == true
      assert atk_view.combat.blockers_declared? == false
      assert atk_view.combat.damage_step == :none

      k_entry = Enum.find(atk_view.combat.attackers, &(&1.attacker_id == knight_oid))
      b_entry = Enum.find(atk_view.combat.attackers, &(&1.attacker_id == bear_oid))

      assert k_entry.target == %{kind: :player, player_id: :bob}
      assert k_entry.defending_player_id == :bob
      assert k_entry.blocked? == false
      assert k_entry.unblocked? == false
      assert k_entry.blocked_by == []
      assert k_entry.damage_assignment_order == nil

      assert b_entry.target == %{
               kind: :planeswalker,
               object_id: pw_oid,
               name: "Chandra, Flameshaper"
             }

      assert b_entry.defending_player_id == :bob
      assert b_entry.blocked? == false
      assert b_entry.unblocked? == false

      # Advance to declare_blockers: Bob double-blocks Knight, leaves Bear unblocked
      {:ok, st_b0, _} = Engine.handle_action(st_atk, :alice, :pass_priority)

      {:awaiting_input, :bob, %Prompt{kind: :declare_blockers} = blk_pr, st_blk_prompt, _} =
        Engine.handle_action(st_b0, :bob, :pass_priority)

      {:ok, st_blk, _} =
        Engine.handle_action(
          st_blk_prompt,
          :bob,
          {:respond, blk_pr.id, %{b1_oid => knight_oid, b2_oid => knight_oid}}
        )

      for viewer <- [:alice, :bob, :spectator] do
        c = Projection.for_player(st_blk, viewer).combat
        assert c.blockers_declared? == true
        assert c.damage_step == :none

        k = Enum.find(c.attackers, &(&1.attacker_id == knight_oid))
        b = Enum.find(c.attackers, &(&1.attacker_id == bear_oid))

        assert k.blocked? == true
        assert k.unblocked? == false
        assert Enum.sort(k.blocked_by) == Enum.sort([b1_oid, b2_oid])
        assert k.damage_assignment_order == nil

        assert b.blocked? == false
        assert b.unblocked? == true
        assert b.blocked_by == []

        assert c.blockers == [
                 %{blocker_id: min(b1_oid, b2_oid), blocking: [knight_oid]},
                 %{blocker_id: max(b1_oid, b2_oid), blocking: [knight_oid]}
               ]
      end

      # Advance to first-strike combat damage step (Knight has first strike + 2 blockers -> prompt)
      {:ok, st_d0, _} = Engine.handle_action(st_blk, :alice, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :assign_combat_damage} = dmg_pr, st_fs_prompt, _} =
        Engine.handle_action(st_d0, :bob, :pass_priority)

      assert Projection.for_player(st_fs_prompt, :bob).combat.damage_step == :first_strike

      # Assign 2 first-strike damage to b1 (kills b1), 0 to b2
      {:ok, st_fs_done, _} =
        Engine.handle_action(
          st_fs_prompt,
          :alice,
          {:respond, dmg_pr.id, %{knight_oid => %{b1_oid => 2, b2_oid => 0}}}
        )

      fs_c = Projection.for_player(st_fs_done, :alice).combat
      assert fs_c.damage_step == :first_strike
      k_fs = Enum.find(fs_c.attackers, &(&1.attacker_id == knight_oid))
      assert k_fs.blocked? == true
      assert k_fs.blocked_by == [b2_oid]

      # Advance to regular combat damage step
      {:ok, st_r0, _} = Engine.handle_action(st_fs_done, :alice, :pass_priority)
      {:ok, st_reg, _} = Engine.handle_action(st_r0, :bob, :pass_priority)
      assert Projection.for_player(st_reg, :bob).combat.damage_step == :regular
    end

    test "0 attackers skips declare_blockers and keeps blockers_declared? false in end_of_combat",
         %{store: store} do
      {state, _labels} = build_state(%{"step" => "precombat_main"}, store)

      {:ok, st_p1, _} = Engine.handle_action(state, :alice, :pass_priority)
      {:ok, st_boc, _} = Engine.handle_action(st_p1, :bob, :pass_priority)
      {:ok, st_boc_p1, _} = Engine.handle_action(st_boc, :alice, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :declare_attackers} = atk_pr, st2, _} =
        Engine.handle_action(st_boc_p1, :bob, :pass_priority)

      {:ok, st3, _} = Engine.handle_action(st2, :alice, {:respond, atk_pr.id, %{}})
      {:ok, st4, _} = Engine.handle_action(st3, :alice, :pass_priority)
      {:ok, st_eoc, _} = Engine.handle_action(st4, :bob, :pass_priority)

      eoc_view = Projection.for_player(st_eoc, :alice)
      assert eoc_view.step == :end_of_combat
      assert eoc_view.combat.attackers_declared? == true
      assert eoc_view.combat.blockers_declared? == false
      assert eoc_view.combat.damage_step == :none
    end
  end

  # --- 4. Prompt Cancellation (`cancellable?`) ---

  describe "4. Prompt cancellability (cancellable?)" do
    test "same prompt kind (:choose_mana): cancellable at priority and inside :pay_mana, non-cancellable for resolving spell or trigger",
         %{store: store} do
      # Custom cards are used ONLY for the resolving-trigger and resolving-spell :choose_mana
      # cases because no Foundations spell or triggered ability raises :choose_mana.
      mana_trigger_def = %CardDefinition{
        oracle_id: "batch-d-mana-trigger",
        name: "Test Mana Trigger",
        layout: "normal",
        mana_cost: %{G: 1},
        mana_value: 1,
        colors: [:green],
        supertypes: [],
        types: [:creature],
        subtypes: ["Snake"],
        power: 2,
        toughness: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :triggered,
            source_zones: [:battlefield],
            event: :enters_battlefield,
            filter: {:predicate, {:and, [{:type, :land}, {:controller, :you}]}},
            targets: [],
            text: "Whenever a land you control enters, add one mana of any color.",
            effect: {:add_mana_choice, [:W, :U, :B, :R, :G], 1}
          }
        ],
        supported?: true
      }

      mana_spell_def = %CardDefinition{
        oracle_id: "batch-d-mana-spell",
        name: "Test Mana Ritual",
        layout: "normal",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:instant],
        subtypes: [],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            targets: [],
            text: "Add one mana of any color.",
            effect: {:add_mana_choice, [:W, :U, :B, :R, :G], 1}
          }
        ],
        supported?: true
      }

      store =
        store
        |> put_custom_card("Test Mana Trigger", mana_trigger_def)
        |> put_custom_card("Test Mana Ritual", mana_spell_def)

      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [
                %{"land" => "Forest"},
                %{"cub" => "Bear Cub"},
                %{"ritual" => "Test Mana Ritual"}
              ],
              "battlefield" => [
                %{"gate" => "Boros Guildgate"},
                %{"forest" => "Forest"},
                %{"cobra" => "Test Mana Trigger"}
              ]
            }
          },
          store
        )

      # 1. Reversible mana ability at priority (Boros Guildgate) -> :choose_mana with cancellable?: true
      gate_oid = obj_id(state, labels, "gate")
      gate_ab = find_ability_id(state, gate_oid, 2)

      {:awaiting_input, :alice, %Prompt{kind: :choose_mana} = gate_pr, st_gate, _} =
        Engine.handle_action(state, :alice, {:activate_mana_ability, gate_oid, gate_ab})

      gate_proj = Projection.for_player(st_gate, :alice).pending_prompt
      assert gate_proj.kind == :choose_mana
      assert gate_proj.cancellable? == true
      assert :ok = Checks.check_state_invariants(st_gate)

      assert {:ok, st_back, [%Events.ActionCancelled{}]} =
               Engine.handle_action(st_gate, :alice, {:respond, gate_pr.id, :cancel})

      # 2. Reversible mana ability raised while casting a spell (inside :pay_mana) -> cancellable?: true
      cub_oid = obj_id(st_back, labels, "cub")

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st_pay, _} =
        Engine.handle_action(st_back, :alice, {:cast_spell, cub_oid})

      {:awaiting_input, :alice, %Prompt{kind: :choose_mana} = nested_pr, st_nested, _} =
        Engine.handle_action(st_pay, :alice, {:activate_mana_ability, gate_oid, gate_ab})

      nested_proj = Projection.for_player(st_nested, :alice).pending_prompt
      assert nested_proj.kind == :choose_mana
      assert nested_proj.cancellable? == true
      assert :ok = Checks.check_state_invariants(st_nested)

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = restored_pay, st_pay_again,
              [%Events.ActionCancelled{}]} =
               Engine.handle_action(st_nested, :alice, {:respond, nested_pr.id, :cancel})

      assert {:ok, st_after_cancel, [%Events.ActionCancelled{}]} =
               Engine.handle_action(st_pay_again, :alice, {:respond, restored_pay.id, :cancel})

      # 3. Resolving spell -> :choose_mana with cancellable?: false
      ritual_oid = obj_id(st_after_cancel, labels, "ritual")

      {:ok, st_rcast, _} =
        Engine.handle_action(st_after_cancel, :alice, {:cast_spell, ritual_oid})

      {:ok, st_rp1, _} = Engine.handle_action(st_rcast, :alice, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :choose_mana} = spell_pr, st_rspell, _} =
        Engine.handle_action(st_rp1, :bob, :pass_priority)

      spell_proj = Projection.for_player(st_rspell, :alice).pending_prompt
      assert spell_proj.kind == :choose_mana
      assert spell_proj.cancellable? == false
      assert :ok = Checks.check_state_invariants(st_rspell)

      assert {:error, _} =
               Engine.handle_action(st_rspell, :alice, {:respond, spell_pr.id, :cancel})

      {:ok, st_rdone, _} = Engine.handle_action(st_rspell, :alice, {:respond, spell_pr.id, :G})

      # 4. Resolving triggered ability -> :choose_mana with cancellable?: false
      land_oid = obj_id(st_rdone, labels, "land")
      {:ok, st_land, _} = Engine.handle_action(st_rdone, :alice, {:play_land, land_oid})
      {:ok, st_p1, _} = Engine.handle_action(st_land, :alice, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :choose_mana} = trig_pr, st_trig, _} =
        Engine.handle_action(st_p1, :bob, :pass_priority)

      trig_proj = Projection.for_player(st_trig, :alice).pending_prompt
      assert trig_proj.kind == :choose_mana
      assert trig_proj.cancellable? == false
      assert :ok = Checks.check_state_invariants(st_trig)
      assert {:error, _} = Engine.handle_action(st_trig, :alice, {:respond, trig_pr.id, :cancel})
    end

    test "same prompt kind (:choose_targets): cancellable for spell, non-cancellable for triggered ability",
         %{store: store} do
      etb_target_def = %CardDefinition{
        oracle_id: "batch-d-etb-target",
        name: "Test Target Trigger",
        layout: "normal",
        mana_cost: %{generic: 0},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:creature],
        subtypes: ["Construct"],
        power: 1,
        toughness: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :triggered,
            event: :enters_battlefield,
            filter: :self,
            targets: [%TargetSpec{id: :t1, filter: {:type, :creature}, count: 1}],
            text: "When {SELF} enters, tap target creature.",
            effect: {:tap, {:slot, :t1}}
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Test Target Trigger", etb_target_def)

      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [
                %{"bolt" => "Burst Lightning"},
                %{"etb" => "Test Target Trigger"}
              ]
            },
            "bob" => %{
              "battlefield" => [%{"cub" => "Bear Cub"}]
            }
          },
          store
        )

      # Spell :choose_targets -> cancellable?: true
      bolt_oid = obj_id(state, labels, "bolt")

      {:awaiting_input, :alice, %Prompt{kind: :choose_kicker} = k_pr, st_k, _} =
        Engine.handle_action(state, :alice, {:cast_spell, bolt_oid})

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = sp_pr, st_sp_t, _} =
        Engine.handle_action(st_k, :alice, {:respond, k_pr.id, false})

      assert Projection.for_player(st_sp_t, :alice).pending_prompt.cancellable? == true

      assert {:ok, st_restored, _} =
               Engine.handle_action(st_sp_t, :alice, {:respond, sp_pr.id, :cancel})

      # Triggered ability :choose_targets -> cancellable?: false
      etb_oid = obj_id(st_restored, labels, "etb")
      {:ok, st_cast, _} = Engine.handle_action(st_restored, :alice, {:cast_spell, etb_oid})
      {:ok, st_p1, _} = Engine.handle_action(st_cast, :alice, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = tr_pr, st_tr_t, _} =
        Engine.handle_action(st_p1, :bob, :pass_priority)

      assert Projection.for_player(st_tr_t, :alice).pending_prompt.cancellable? == false
      assert {:error, _} = Engine.handle_action(st_tr_t, :alice, {:respond, tr_pr.id, :cancel})
    end
  end

  # --- 5. Other Player's View of a Prompt ---

  describe "5. Other player's view of a prompt" do
    test "scry and search_library show waiting_for, kind, and visible stack source without leaking options",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"opt" => "Opt"}],
              "library" => [%{"secret_top" => "Bear Cub"}],
              "battlefield" => [
                %{"island" => "Island"},
                %{"wilds" => "Evolving Wilds"}
              ]
            }
          },
          store
        )

      # Cast and begin resolving Opt -> :scry prompt
      opt_oid = obj_id(state, labels, "opt")

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = p_pr, st1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, opt_oid})

      {:ok, st2, _} = Engine.handle_action(st1, :alice, {:respond, p_pr.id, :auto_pay})
      opt_stack_oid = hd(Projection.for_player(st2, :alice).stack).object_id
      {:ok, st3, _} = Engine.handle_action(st2, :alice, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :scry} = scry_pr, st_scry, _} =
        Engine.handle_action(st3, :bob, :pass_priority)

      # Mark :acting_player_only explicitly as well to verify non-nil waiting stub
      st_scry_priv = %{st_scry | pending_prompt: %{scry_pr | visibility: :acting_player_only}}

      for st_check <- [st_scry, st_scry_priv], viewer <- [:bob, :spectator] do
        other_pr = Projection.for_player(st_check, viewer).pending_prompt

        assert other_pr == %{
                 waiting_for: :alice,
                 kind: :scry,
                 source: %{
                   object_id: opt_stack_oid,
                   name: "Opt",
                   zone: :stack,
                   zone_key: :stack,
                   owner_id: :alice,
                   hidden?: false
                 }
               }

        refute Map.has_key?(other_pr, :options)
        refute Map.has_key?(other_pr, :message)
        refute Map.has_key?(other_pr, :cancellable?)
      end

      # Finish Opt, then activate Evolving Wilds -> :search_library
      secret_top_oid = obj_id(st_scry, labels, "secret_top")

      {:ok, st_after_opt, _} =
        Engine.handle_action(
          st_scry,
          :alice,
          {:respond, scry_pr.id, %{top: [secret_top_oid], bottom: []}}
        )

      wilds_oid = obj_id(st_after_opt, labels, "wilds")
      wilds_ab = find_ability_id(st_after_opt, wilds_oid, 1)

      {:ok, st_w1, _} =
        Engine.handle_action(st_after_opt, :alice, {:activate_ability, wilds_oid, wilds_ab})

      wilds_stack_oid = hd(Projection.for_player(st_w1, :alice).stack).object_id
      {:ok, st_w2, _} = Engine.handle_action(st_w1, :alice, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :search_library}, st_search, _} =
        Engine.handle_action(st_w2, :bob, :pass_priority)

      for viewer <- [:bob, :spectator] do
        other_pr = Projection.for_player(st_search, viewer).pending_prompt

        assert other_pr == %{
                 waiting_for: :alice,
                 kind: :search_library,
                 source: %{
                   object_id: wilds_stack_oid,
                   name: "Evolving Wilds",
                   zone: :stack,
                   zone_key: :stack,
                   owner_id: :alice,
                   hidden?: false
                 }
               }

        refute Map.has_key?(other_pr, :options)
      end
    end

    test "prompt whose source is in opponent's hand redacts source identity for non-owner",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "bob" => %{"hand" => [%{"b_hand" => "Burst Lightning"}]}
          },
          store
        )

      hand_oid = obj_id(state, labels, "b_hand")

      hidden_prompt = %Prompt{
        id: 77,
        player_id: :bob,
        kind: :choose_mana,
        message: "Bob: Choose a color from Burst Lightning.",
        visibility: :acting_player_only,
        options: %{allowed: [:R, :G], amount: 1},
        continuation:
          {Preme.Effects.VM, :handle_choose_mana,
           %{
             allowed: [:R, :G],
             amount: 1,
             frames: [],
             ctx: %{
               controller_id: :bob,
               source_object_id: hand_oid,
               source_name: "Burst Lightning"
             },
             env: %{},
             on_complete: nil
           }}
      }

      st = %{state | pending_prompt: hidden_prompt}

      bob_pr = Projection.for_player(st, :bob).pending_prompt
      assert bob_pr.source.object_id == hand_oid
      assert bob_pr.source.name == "Burst Lightning"
      assert bob_pr.source.hidden? == false

      for viewer <- [:alice, :spectator] do
        other_pr = Projection.for_player(st, viewer).pending_prompt

        assert other_pr == %{
                 waiting_for: :bob,
                 kind: :choose_mana,
                 source: %{
                   object_id: nil,
                   name: nil,
                   zone: :hand,
                   zone_key: {:hand, :bob},
                   owner_id: :bob,
                   hidden?: true
                 }
               }

        refute Map.has_key?(other_pr, :options)
        refute Map.has_key?(other_pr, :message)
      end
    end
  end

  # --- 6. Target Bounds on `:choose_targets` ---

  describe "6. Target bounds on :choose_targets" do
    test "Chandra, Flameshaper -4 clamps max_targets to 8 when 9 legal targets exist",
         %{store: store} do
      creatures = for i <- 1..9, do: %{"c#{i}" => "Bear Cub"}

      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"battlefield" => [%{"chandra" => "Chandra, Flameshaper"}]},
            "bob" => %{"battlefield" => creatures}
          },
          store
        )

      chandra_oid = obj_id(state, labels, "chandra")
      chandra_m4 = find_ability_id(state, chandra_oid, 3)

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = t_pr, st_t, _} =
        Engine.handle_action(state, :alice, {:activate_ability, chandra_oid, chandra_m4})

      proj_opts = Projection.for_player(st_t, :alice).pending_prompt.options
      assert length(proj_opts.legal_targets) >= 9
      assert proj_opts.min_targets == 0
      assert proj_opts.max_targets == 8

      nine_targets = Enum.take(proj_opts.legal_targets, 9)
      eight_targets = Enum.take(proj_opts.legal_targets, 8)

      assert {:error, {:invalid_target_count, min: 0, max: 8, got: 9}} =
               Engine.handle_action(st_t, :alice, {:respond, t_pr.id, nine_targets})

      assert {:awaiting_input, :alice, %Prompt{kind: :divide_among_targets}, _st_d, _} =
               Engine.handle_action(st_t, :alice, {:respond, t_pr.id, eight_targets})
    end

    test "divide: :x spell resolves max_targets to announced X, and up_to resolves to {0, n}",
         %{store: store} do
      divide_x_spell = %CardDefinition{
        oracle_id: "batch-d-divide-x",
        name: "Test Divide X",
        layout: "normal",
        mana_cost: %{R: 1, X: 1},
        mana_value: 1,
        colors: [:red],
        supertypes: [],
        types: [:sorcery],
        subtypes: [],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            targets: [
              %TargetSpec{
                id: :t1,
                filter: {:type, :creature},
                count: {:range, 1, :infinity},
                divide: :x
              },
              %TargetSpec{
                id: :t2,
                filter: {:type, :creature},
                count: {:up_to, 2}
              }
            ],
            text: "Test Divide X deals X damage divided among any number of target creatures.",
            effect: {:deal_damage, {:divided, :t1}, 0}
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Test Divide X", divide_x_spell)
      creatures = for i <- 1..5, do: %{"c#{i}" => "Bear Cub"}

      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"hand" => [%{"dx" => "Test Divide X"}]},
            "bob" => %{"battlefield" => creatures}
          },
          store
        )

      dx_oid = obj_id(state, labels, "dx")

      {:awaiting_input, :alice, %Prompt{kind: :choose_x} = x_pr, st_x, _} =
        Engine.handle_action(state, :alice, {:cast_spell, dx_oid})

      # Announce X = 3 -> slot :t1 has min_targets: 1, max_targets: 3
      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = t1_pr, st_t1, _} =
        Engine.handle_action(st_x, :alice, {:respond, x_pr.id, 3})

      t1_opts = Projection.for_player(st_t1, :alice).pending_prompt.options
      assert t1_opts.slot_id == :t1
      assert t1_opts.min_targets == 1
      assert t1_opts.max_targets == 3
      assert length(t1_opts.legal_targets) == 5

      # Pick 2 targets for :t1 -> slot :t2 ("up to 2") has min_targets: 0, max_targets: 2
      two_targets = Enum.take(t1_opts.legal_targets, 2)

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st_t2, _} =
        Engine.handle_action(st_t1, :alice, {:respond, t1_pr.id, two_targets})

      t2_opts = Projection.for_player(st_t2, :alice).pending_prompt.options
      assert t2_opts.slot_id == :t2
      assert t2_opts.min_targets == 0
      assert t2_opts.max_targets == 2
    end
  end

  # --- Additional Edge Cases (Review Findings #2 & #5) ---

  describe "Additional Batch D edge cases" do
    test "modal trigger retains mode labels even if source loses abilities on the battlefield (Apothecary Stomper + Eaten by Piranhas)",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"stomper" => "Apothecary Stomper"}],
              "battlefield" => List.duplicate("Forest", 6)
            },
            "bob" => %{
              "hand" => [%{"piranhas" => "Eaten by Piranhas"}],
              "battlefield" => ["Island", "Island"]
            }
          },
          store
        )

      stomper_oid = obj_id(state, labels, "stomper")

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = sp_pay, st1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, stomper_oid})

      {:ok, st2, _} = Engine.handle_action(st1, :alice, {:respond, sp_pay.id, :auto_pay})
      {:ok, st3, _} = Engine.handle_action(st2, :alice, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :choose_modes} = m_pr, st4, _} =
        Engine.handle_action(st3, :bob, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = mt_pr, st4b, _} =
        Engine.handle_action(st4, :alice, {:respond, m_pr.id, [1]})

      stomper_bf_oid = obj_id(st4b, labels, "stomper")

      {:ok, st5, _} =
        Engine.handle_action(st4b, :alice, {:respond, mt_pr.id, [{:object, stomper_bf_oid}]})

      # Alice passes priority so Bob flashes in Eaten by Piranhas to strip Stomper's abilities in Layer 6
      {:ok, st6, _} = Engine.handle_action(st5, :alice, :pass_priority)
      piranhas_oid = obj_id(st6, labels, "piranhas")

      {:awaiting_input, :bob, %Prompt{kind: :choose_targets} = p_tgt, st7, _} =
        Engine.handle_action(st6, :bob, {:cast_spell, piranhas_oid})

      {:awaiting_input, :bob, %Prompt{kind: :pay_mana} = p_pay, st8, _} =
        Engine.handle_action(st7, :bob, {:respond, p_tgt.id, [{:object, stomper_bf_oid}]})

      {:ok, st9, _} = Engine.handle_action(st8, :bob, {:respond, p_pay.id, :auto_pay})
      {:ok, st10, _} = Engine.handle_action(st9, :bob, :pass_priority)
      {:ok, st_lost, _} = Engine.handle_action(st10, :alice, :pass_priority)

      # Verify Stomper lost all abilities in Layer 6, yet its modal trigger on :stack retains its rendered mode label
      assert Characteristics.get!(st_lost, stomper_bf_oid).abilities == []
      view = Projection.for_player(st_lost, :bob)
      assert [trig] = view.stack

      assert trig.stack_info.modes == [
               %{id: 1, label: "Put two +1/+1 counters on target creature you control."}
             ]

      assert :ok = Checks.check_state_invariants(st_lost)
    end

    test "token as-enters replacement prompt projects public token source instead of hidden map (Adaptive Automaton + Electroduplicate)",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"auto" => %{"card" => "Adaptive Automaton", "choice" => "Bear"}},
                "Mountain",
                "Mountain",
                "Mountain"
              ],
              "hand" => [%{"dup" => "Electroduplicate"}]
            }
          },
          store
        )

      auto_oid = obj_id(state, labels, "auto")
      dup_oid = obj_id(state, labels, "dup")

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = t_pr, st1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, dup_oid})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = p_pr, st2, _} =
        Engine.handle_action(st1, :alice, {:respond, t_pr.id, [{:object, auto_oid}]})

      {:ok, st3, _} = Engine.handle_action(st2, :alice, {:respond, p_pr.id, :auto_pay})
      {:ok, st4, _} = Engine.handle_action(st3, :alice, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :choose_creature_type}, st_tok, _} =
        Engine.handle_action(st4, :bob, :pass_priority)

      for viewer <- [:alice, :bob, :spectator] do
        pr = Projection.for_player(st_tok, viewer).pending_prompt

        assert pr.source == %{
                 object_id: nil,
                 name: "Adaptive Automaton",
                 zone: :battlefield,
                 zone_key: :battlefield,
                 owner_id: :alice,
                 hidden?: false
               }
      end

      assert :ok = Checks.check_state_invariants(st_tok)
    end

    test "combat projects target: nil when attacked planeswalker leaves and blocked?: true when sole blocker leaves (removal in :declare_blockers)",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"a1" => "Bear Cub"},
                %{"a2" => "Grizzly Bears"},
                "Mountain",
                "Swamp",
                "Swamp",
                "Swamp"
              ],
              "hand" => [
                %{"bolt" => "Burst Lightning"},
                %{"downfall" => "Hero's Downfall"}
              ]
            },
            "bob" => %{
              "battlefield" => [
                %{"blk" => "Bear Cub"},
                %{"pw" => "Chandra, Flameshaper"}
              ]
            }
          },
          store
        )

      {:ok, st1, _} = Engine.handle_action(state, :alice, :pass_priority)
      {:ok, st2, _} = Engine.handle_action(st1, :bob, :pass_priority)
      {:ok, st3, _} = Engine.handle_action(st2, :alice, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :declare_attackers} = atk_pr, st4, _} =
        Engine.handle_action(st3, :bob, :pass_priority)

      a1_oid = obj_id(st4, labels, "a1")
      a2_oid = obj_id(st4, labels, "a2")
      blk_oid = obj_id(st4, labels, "blk")
      pw_oid = obj_id(st4, labels, "pw")

      {:ok, st5, _} =
        Engine.handle_action(
          st4,
          :alice,
          {:respond, atk_pr.id, %{a1_oid => {:player, :bob}, a2_oid => {:object, pw_oid}}}
        )

      {:ok, st6, _} = Engine.handle_action(st5, :alice, :pass_priority)

      {:awaiting_input, :bob, %Prompt{kind: :declare_blockers} = blk_pr, st7, _} =
        Engine.handle_action(st6, :bob, :pass_priority)

      {:ok, st8, _} =
        Engine.handle_action(st7, :bob, {:respond, blk_pr.id, %{blk_oid => a1_oid}})

      # Cast Burst Lightning (unkicked) on the sole blocker during :declare_blockers
      bolt_oid = obj_id(st8, labels, "bolt")

      {:awaiting_input, :alice, %Prompt{kind: :choose_kicker} = k_pr, st9, _} =
        Engine.handle_action(st8, :alice, {:cast_spell, bolt_oid})

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = bt_pr, st10, _} =
        Engine.handle_action(st9, :alice, {:respond, k_pr.id, false})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = bp_pr, st11, _} =
        Engine.handle_action(st10, :alice, {:respond, bt_pr.id, [{:object, blk_oid}]})

      {:ok, st12, _} = Engine.handle_action(st11, :alice, {:respond, bp_pr.id, :auto_pay})
      {:ok, st13, _} = Engine.handle_action(st12, :alice, :pass_priority)
      {:ok, st14, _} = Engine.handle_action(st13, :bob, :pass_priority)

      # Cast Hero's Downfall on the attacked planeswalker during :declare_blockers
      df_oid = obj_id(st14, labels, "downfall")

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = dt_pr, st15, _} =
        Engine.handle_action(st14, :alice, {:cast_spell, df_oid})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = dp_pr, st16, _} =
        Engine.handle_action(st15, :alice, {:respond, dt_pr.id, [{:object, pw_oid}]})

      {:ok, st17, _} = Engine.handle_action(st16, :alice, {:respond, dp_pr.id, :auto_pay})
      {:ok, st18, _} = Engine.handle_action(st17, :alice, :pass_priority)
      {:ok, st_done, _} = Engine.handle_action(st18, :bob, :pass_priority)

      c = Projection.for_player(st_done, :alice).combat
      a1_entry = Enum.find(c.attackers, &(&1.attacker_id == a1_oid))
      a2_entry = Enum.find(c.attackers, &(&1.attacker_id == a2_oid))

      # CR 509.1h: a1 remains blocked with empty blocked_by
      assert a1_entry.blocked? == true
      assert a1_entry.unblocked? == false
      assert a1_entry.blocked_by == []

      # CR 506.4c: a2 stays attacking with target: nil
      assert a2_entry.target == nil
      assert a2_entry.blocked? == false
      assert a2_entry.unblocked? == true
      assert :ok = Checks.check_state_invariants(st_done)
    end

    test "Finding 1 regression: fallback mode labels use effective Characteristics, never obj.base",
         %{store: store} do
      printed_def = %CardDefinition{
        oracle_id: "batch-d-printed-modal",
        name: "Printed Host",
        layout: "normal",
        mana_cost: %{generic: 1},
        mana_value: 1,
        colors: [],
        supertypes: [],
        types: [:creature],
        subtypes: ["Shapeshifter"],
        power: 1,
        toughness: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :triggered,
            source_zones: [:battlefield],
            event: :enters_battlefield,
            filter: :self,
            modes: [
              %ModeSpec{
                id: 1,
                label: "Printed {SELF} label",
                targets: [],
                effect: {:gain_life, :controller, 1}
              }
            ],
            mode_count: 1,
            targets: [],
            text: "When {SELF} enters, choose one —",
            effect: nil
          }
        ],
        supported?: true
      }

      replaced_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        source_zones: [:battlefield],
        event: :enters_battlefield,
        filter: :self,
        modes: [
          %ModeSpec{
            id: 1,
            label: "Effective {SELF} label",
            targets: [],
            effect: {:gain_life, :controller, 2}
          }
        ],
        mode_count: 1,
        targets: [],
        text: "When {SELF} enters, choose one —",
        effect: nil
      }

      store = put_custom_card(store, "Printed Host", printed_def)

      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"battlefield" => [%{"host" => "Printed Host"}]}
          },
          store
        )

      host_oid = obj_id(state, labels, "host")

      # Replace the live permanent's effective name and abilities via Layers 3 & 6 while
      # obj.base retains Printed Host's printed modal ability under the same ability_id.
      replace_eff = %Preme.ContinuousEffect{
        id: 999,
        controller_id: :alice,
        source_object_id: host_oid,
        source_name: "Printed Host",
        timestamp: 999,
        duration: :permanent,
        affected_object_ids: MapSet.new([host_oid]),
        modifications: [
          {:layer3, {:set_name, "Effective Host"}},
          {:layer6, :lose_all_abilities},
          {:layer6, {:grant_ability, replaced_ab}}
        ]
      }

      # Stack ability referencing printed {:line, 1} with no cached :mode_labels:
      # must NOT fall back to obj.base once Layer 6 removed printed abilities.
      ab_oid = 9501

      ab_obj = %GameObject{
        object_id: ab_oid,
        entity_id: nil,
        kind: :ability,
        owner_id: :alice,
        controller_id: :alice,
        zone: :stack,
        base: nil,
        timestamp: 9501,
        stack_data: %{
          kind: :triggered_ability,
          source_object_id: host_oid,
          source_zone: :battlefield,
          source_name: "Effective Host",
          ability_id: {:line, 1},
          line: 1,
          text: "When {SELF} enters, choose one —",
          chosen_modes: [1],
          targets: %{},
          divisions: %{},
          effect: nil,
          controller_id: :alice
        }
      }

      st_base_removed = %{
        state
        | continuous_effects: [replace_eff],
          objects: Map.put(state.objects, ab_oid, ab_obj),
          zones: Map.put(state.zones, :stack, [ab_oid])
      }

      # Fails without Finding 1 fix (which read obj.base.abilities and leaked "Printed ... label").
      assert [trig_removed] = Projection.for_player(st_base_removed, :bob).stack
      assert trig_removed.stack_info.modes == [%{id: 1, label: nil}]

      # Meanwhile, a stack ability whose ability_id matches the Layer 6 granted ability
      # resolves its label from effective Characteristics (cm[src_oid].abilities).
      {:ok, host_chars} = Preme.Characteristics.get(st_base_removed, host_oid)
      [granted_ab] = host_chars.abilities

      granted_ab_obj = %{
        ab_obj
        | stack_data: Map.put(ab_obj.stack_data, :ability_id, granted_ab.id)
      }

      st_granted = %{
        st_base_removed
        | objects: Map.put(st_base_removed.objects, ab_oid, granted_ab_obj)
      }

      assert [trig_granted] = Projection.for_player(st_granted, :bob).stack
      assert trig_granted.stack_info.modes == [%{id: 1, label: "Effective Effective Host label"}]
    end

    test "Finding 2 regression: {:hand, nil} LKI source fails closed even for nil viewer",
         %{store: store} do
      # Hand-built fail-closed guard test for malformed {:hand, nil} source_zone.
      {state, _labels} = build_state(%{"step" => "precombat_main"}, store)

      ab_oid = 9502

      ab_obj = %GameObject{
        object_id: ab_oid,
        entity_id: nil,
        kind: :ability,
        owner_id: :bob,
        controller_id: :bob,
        zone: :stack,
        base: nil,
        timestamp: 9502,
        stack_data: %{
          kind: :triggered_ability,
          source_object_id: 99_999,
          source_zone: {:hand, nil},
          source_name: "Secret Card",
          ability_id: {:line, 1},
          line: 1,
          text: "Secret {SELF} text.",
          targets: %{},
          divisions: %{},
          effect: nil,
          controller_id: :bob
        }
      }

      st = %{
        state
        | objects: Map.put(state.objects, ab_oid, ab_obj),
          zones: Map.put(state.zones, :stack, [ab_oid])
      }

      assert [ab] = Projection.for_player(st, nil).stack
      assert ab.name == ""
      assert ab.stack_info.rules_text == "Secret this card text."
      assert ab.stack_info.source.hidden? == true
      assert ab.stack_info.source.name == nil
      assert ab.stack_info.source.object_id == nil
    end

    test "stack_info projects hybrid_choice, additional_cost_choices, flashback cast_method, copy?, and {GRANTOR}",
         %{store: store} do
      # 1. hybrid_choice (Dryad Militant {G/W})
      {st_hyb, l_hyb} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"dm" => "Dryad Militant"}],
              "battlefield" => [%{"f1" => "Forest"}]
            }
          },
          store
        )

      dm_oid = obj_id(st_hyb, l_hyb, "dm")

      {:awaiting_input, :alice, %Prompt{kind: :choose_hybrid} = h_pr, st_h1, _} =
        Engine.handle_action(st_hyb, :alice, {:cast_spell, dm_oid})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = hp_pr, st_h2, _} =
        Engine.handle_action(st_h1, :alice, {:respond, h_pr.id, %{G: 1}})

      {:ok, st_h3, _} = Engine.handle_action(st_h2, :alice, {:respond, hp_pr.id, :auto_pay})
      assert [dm_spell] = Projection.for_player(st_h3, :bob).stack
      assert dm_spell.stack_info.hybrid_choice == %{G: 1}

      # 2. additional_cost_choices (Eaten Alive: sacrifice a creature or pay {3}{B})
      {st_add, l_add} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"ea" => "Eaten Alive"}],
              "battlefield" => [
                %{"s1" => "Swamp"},
                %{"s2" => "Swamp"},
                %{"s3" => "Swamp"},
                %{"s4" => "Swamp"},
                %{"s5" => "Swamp"}
              ]
            },
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          store
        )

      ea_oid = obj_id(st_add, l_add, "ea")
      cub_oid = obj_id(st_add, l_add, "cub")

      {:awaiting_input, :alice, %Prompt{kind: :choose_additional_cost} = ac_pr, st_a1, _} =
        Engine.handle_action(st_add, :alice, {:cast_spell, ea_oid})

      pay_choice = Enum.find(ac_pr.options.choices, &(&1.id != :sacrifice))

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = at_pr, st_a2, _} =
        Engine.handle_action(st_a1, :alice, {:respond, ac_pr.id, pay_choice.index})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = ap_pr, st_a3, _} =
        Engine.handle_action(st_a2, :alice, {:respond, at_pr.id, [{:object, cub_oid}]})

      {:ok, st_a4, _} = Engine.handle_action(st_a3, :alice, {:respond, ap_pr.id, :auto_pay})
      assert [ea_spell] = Projection.for_player(st_a4, :bob).stack
      assert ea_spell.stack_info.additional_cost_choices == [pay_choice.id]

      # 3. cast_method: :flashback (Think Twice from graveyard) & copy?: true (Teach by Example)
      {st_fb, l_fb} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"tbe" => "Teach by Example"}],
              "graveyard" => [%{"tt" => "Think Twice"}],
              "battlefield" => [
                %{"i1" => "Island"},
                %{"i2" => "Island"},
                %{"i3" => "Island"},
                %{"i4" => "Island"},
                %{"i5" => "Island"}
              ]
            }
          },
          store
        )

      # Cast and resolve Teach by Example first
      tbe_oid = obj_id(st_fb, l_fb, "tbe")

      {:awaiting_input, :alice, %Prompt{kind: :choose_hybrid} = tbe_h, st_t1, _} =
        Engine.handle_action(st_fb, :alice, {:cast_spell, tbe_oid})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = tbe_p, st_t2, _} =
        Engine.handle_action(st_t1, :alice, {:respond, tbe_h.id, %{U: 2}})

      {:ok, st_t3, _} = Engine.handle_action(st_t2, :alice, {:respond, tbe_p.id, :auto_pay})
      {:ok, st_t4, _} = Engine.handle_action(st_t3, :alice, :pass_priority)
      {:ok, st_t5, _} = Engine.handle_action(st_t4, :bob, :pass_priority)

      # Now cast Think Twice via flashback -> Teach by Example triggers & copies it on resolution
      tt_oid = obj_id(st_t5, l_fb, "tt")

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = tt_p, st_fb1, _} =
        Engine.handle_action(st_t5, :alice, {:cast_spell, tt_oid, %{using: :flashback}})

      {:ok, st_fb2, _} = Engine.handle_action(st_fb1, :alice, {:respond, tt_p.id, :auto_pay})

      # Resolve Teach by Example's delayed trigger so the spell copy is put on top of Think Twice
      {:ok, st_fb3, _} = Engine.handle_action(st_fb2, :alice, :pass_priority)
      {:ok, st_fb4, _} = Engine.handle_action(st_fb3, :bob, :pass_priority)

      assert [copy_spell, orig_spell] = Projection.for_player(st_fb4, :bob).stack
      assert copy_spell.name == "Think Twice"
      assert copy_spell.stack_info.copy? == true
      assert orig_spell.name == "Think Twice"
      assert orig_spell.stack_info.copy? == false
      assert orig_spell.stack_info.cast_method == :flashback

      # 4. {GRANTOR} rendering on granted stack ability:
      # 4a. Real Foundations game via Engine.handle_action: Fishing Pole attached to Bear Cub
      {st_fp, l_fp} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"pole" => %{"card" => "Fishing Pole", "attached_to" => "cub"}},
                "Plains"
              ]
            }
          },
          store
        )

      cub_fp_oid = obj_id(st_fp, l_fp, "cub")
      granted_ab = hd(Characteristics.get!(st_fp, cub_fp_oid).abilities)

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = fp_pay, st_fp1, _} =
        Engine.handle_action(st_fp, :alice, {:activate_ability, cub_fp_oid, granted_ab.id})

      {:ok, st_fp2, _} = Engine.handle_action(st_fp1, :alice, {:respond, fp_pay.id, :auto_pay})
      fp_view = Projection.for_player(st_fp2, :bob)
      assert [fp_stack_ab] = fp_view.stack
      assert fp_stack_ab.stack_info.rules_text =~ "Fishing Pole"
      refute fp_stack_ab.stack_info.rules_text =~ "{GRANTOR}"
      refute fp_stack_ab.stack_info.rules_text =~ "{SELF}"
      assert :ok = Checks.check_state_invariants(st_fp2)

      # 4b. Hidden grantor (hand-built: Fishing Pole is the only Foundations {GRANTOR} card and lives on :battlefield)
      {st_g, l_g} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"bear" => "Bear Cub"}]
            },
            "bob" => %{
              "hand" => [%{"secret_grantor" => "Burst Lightning"}]
            }
          },
          store
        )

      bear_oid = obj_id(st_g, l_g, "bear")
      secret_grantor_oid = obj_id(st_g, l_g, "secret_grantor")

      ab_hid_grantor = %GameObject{
        object_id: 9602,
        entity_id: nil,
        kind: :ability,
        owner_id: :alice,
        controller_id: :alice,
        zone: :stack,
        base: nil,
        timestamp: 9602,
        stack_data: %{
          kind: :ability,
          source_object_id: bear_oid,
          source_zone: :battlefield,
          source_name: "Bear Cub",
          from_object_id: secret_grantor_oid,
          ability_id: {:line, 1},
          line: 1,
          text: "Tap {GRANTOR}: {SELF} gets +1/+1.",
          targets: %{},
          divisions: %{},
          effect: nil,
          controller_id: :alice
        }
      }

      st_g2 = %{
        st_g
        | objects: Map.put(st_g.objects, 9602, ab_hid_grantor),
          zones: Map.put(st_g.zones, :stack, [9602])
      }

      # For Alice, secret grantor in Bob's hand is rendered as what Alice may know (no raw {GRANTOR} and no card name)
      assert [h_ab] = Projection.for_player(st_g2, :alice).stack
      assert h_ab.stack_info.rules_text == "Tap a card in bob's hand: Bear Cub gets +1/+1."
      refute h_ab.stack_info.rules_text =~ "{GRANTOR}"
      refute h_ab.stack_info.rules_text =~ "Burst Lightning"

      # For Bob (who can see his own hand), the grantor's name IS rendered
      assert [bob_h_ab] = Projection.for_player(st_g2, :bob).stack
      assert bob_h_ab.stack_info.rules_text == "Tap Burst Lightning: Bear Cub gets +1/+1."
      assert :ok = Checks.check_state_invariants(st_g2)
    end

    test "cancellable? for :choose_mana after an irreversible nested payment, :choose_play_permission, and activated ability",
         %{store: store} do
      # 1. Activated ability :choose_targets (Chandra, Flameshaper) -> cancellable?: true
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [%{"chandra" => "Chandra, Flameshaper"}]
            },
            "bob" => %{
              "battlefield" => [%{"cub" => "Bear Cub"}]
            }
          },
          store
        )

      chandra_oid = obj_id(state, labels, "chandra")
      chandra_m4 = find_ability_id(state, chandra_oid, 3)

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = act_pr, st_act, _} =
        Engine.handle_action(state, :alice, {:activate_ability, chandra_oid, chandra_m4})

      assert Projection.for_player(st_act, :alice).pending_prompt.cancellable? == true
      assert :ok = Checks.check_state_invariants(st_act)

      assert {:ok, _st_c, [%Events.ActionCancelled{}]} =
               Engine.handle_action(st_act, :alice, {:respond, act_pr.id, :cancel})

      # 2. :choose_play_permission driven through Engine.handle_action(:play_land) -> cancellable?: true
      # Custom graveyard-land permission proxy is paired with Foundations' Muldrotha, the Gravetide
      # because Muldrotha is the only graveyard-land permission card in Foundations and is legendary.
      crucible_proxy = %CardDefinition{
        oracle_id: "batch-d-crucible-proxy",
        name: "Crucible Proxy",
        layout: "normal",
        mana_cost: %{generic: 3},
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

      store_perm = put_custom_card(store, "Crucible Proxy", crucible_proxy)

      {st_p0, l_p0} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"muldrotha" => "Muldrotha, the Gravetide"},
                %{"crucible" => "Crucible Proxy"}
              ],
              "graveyard" => [%{"gy_plains" => "Plains"}]
            }
          },
          store_perm
        )

      gy_plains_oid = obj_id(st_p0, l_p0, "gy_plains")

      {:awaiting_input, :alice, %Prompt{kind: :choose_play_permission} = perm_pr, st_perm, _} =
        Engine.handle_action(st_p0, :alice, {:play_land, gy_plains_oid})

      assert Projection.for_player(st_perm, :alice).pending_prompt.cancellable? == true
      assert :ok = Checks.check_state_invariants(st_perm)

      assert {:ok, _st_back, [%Events.ActionCancelled{}]} =
               Engine.handle_action(st_perm, :alice, {:respond, perm_pr.id, :cancel})

      # 3. CR 734.1 allows cancelling the outer choice while retaining the shuffle.
      # Custom non-reversible mana ability (shuffles library as part of producing mana) paired with
      # Foundations' Three Tree Mascot ({1}: Add one mana of any color), because no Foundations
      # mana ability triggers a non-reversible event (draw/shuffle/library move).
      shuffle_mana_def = %CardDefinition{
        oracle_id: "batch-d-shuffle-mana",
        name: "Shuffle Mana Artifact",
        layout: "normal",
        mana_cost: %{generic: 0},
        mana_value: 0,
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:battlefield],
            cost: [{:sacrifice, :self}],
            targets: [],
            text: "Sacrifice {SELF}: Add {C}.",
            effect: {:add_mana, :C, 1}
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :replacement,
            source_zones: [:battlefield, :hand, :graveyard, :exile, :stack, :library, :command],
            pattern: {:zone_move, %{object: :self, from: :any, to: :graveyard}},
            modification: {:redirect, :owner_library, %{reveal?: true, shuffle?: true}}
          }
        ],
        supported?: true
      }

      store_nr = put_custom_card(store, "Shuffle Mana Artifact", shuffle_mana_def)

      {st_nr0, l_nr0} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"mascot" => "Three Tree Mascot"},
                %{"shuffler" => "Shuffle Mana Artifact"}
              ],
              "library" => ["Plains", "Forest"]
            }
          },
          store_nr
        )

      mascot_oid = obj_id(st_nr0, l_nr0, "mascot")
      shuffler_oid = obj_id(st_nr0, l_nr0, "shuffler")
      mascot_ab = find_ability_id(st_nr0, mascot_oid, 2)
      shuffler_ab = find_ability_id(st_nr0, shuffler_oid, 1)

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = m_pay, st_nr1, _} =
        Engine.handle_action(st_nr0, :alice, {:activate_mana_ability, mascot_oid, mascot_ab})

      # Activate the non-reversible mana ability while paying for Three Tree Mascot
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = m_pay2, st_nr2, _} =
        Engine.handle_action(st_nr1, :alice, {:activate_mana_ability, shuffler_oid, shuffler_ab})

      assert m_pay2.id == m_pay.id

      # Pay {1} to reach the outer color choice.
      {:awaiting_input, :alice, %Prompt{kind: :choose_mana} = nr_pr, st_nr3, _} =
        Engine.handle_action(st_nr2, :alice, {:respond, m_pay2.id, %{pay: %{C: 1}}})

      assert Projection.for_player(st_nr3, :alice).pending_prompt.cancellable?
      assert :ok = Checks.check_state_invariants(st_nr3)

      assert {:ok, restored, _} =
               Engine.handle_action(st_nr3, :alice, {:respond, nr_pr.id, :cancel})

      assert restored.players.alice.mana_pool.mana[:C] == 1
      assert restored.zones[{:library, :alice}] == st_nr2.zones[{:library, :alice}]
    end

    test "3-player turn_order passed_priority and multi-defender blockers_declared?",
         %{store: store} do
      {:ok, bear_def} = Preme.CardStore.fetch_by_name(store, "Bear Cub")
      {:ok, plains_def} = Preme.CardStore.fetch_by_name(store, "Plains")

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 0,
          players: %{
            alice: %{
              name: "Alice",
              battlefield: [
                %{card_def: bear_def, label: "a1"},
                %{card_def: bear_def, label: "a2"}
              ],
              library: List.duplicate(%{card_def: plains_def}, 5)
            },
            bob: %{
              name: "Bob",
              battlefield: [%{card_def: bear_def, label: "b_blk"}],
              library: List.duplicate(%{card_def: plains_def}, 5)
            },
            carol: %{
              name: "Carol",
              battlefield: [%{card_def: bear_def, label: "c_blk"}],
              library: List.duplicate(%{card_def: plains_def}, 5)
            }
          }
        })

      # 3-player passed_priority progression in turn_order
      assert Projection.for_player(state, :carol).passed_priority == []
      {:ok, st1, _} = Engine.handle_action(state, :alice, :pass_priority)
      assert Projection.for_player(st1, :carol).passed_priority == [:alice]
      {:ok, st2, _} = Engine.handle_action(st1, :bob, :pass_priority)
      assert Projection.for_player(st2, :carol).passed_priority == [:alice, :bob]
      {:ok, st_boc, _} = Engine.handle_action(st2, :carol, :pass_priority)
      assert Projection.for_player(st_boc, :carol).step == :beginning_of_combat
      assert Projection.for_player(st_boc, :carol).passed_priority == []

      # Advance to declare_attackers
      {:ok, s1, _} = Engine.handle_action(st_boc, :alice, :pass_priority)
      {:ok, s2, _} = Engine.handle_action(s1, :bob, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :declare_attackers} = atk_pr, s_atk, _} =
        Engine.handle_action(s2, :carol, :pass_priority)

      a1 = obj_id(s_atk, labels, "a1")
      a2 = obj_id(s_atk, labels, "a2")

      # Alice attacks Bob with a1 and Carol with a2
      {:ok, s_atk_done, _} =
        Engine.handle_action(
          s_atk,
          :alice,
          {:respond, atk_pr.id, %{a1 => {:player, :bob}, a2 => {:player, :carol}}}
        )

      # Advance to declare_blockers: Bob declares first, then Carol
      {:ok, sb1, _} = Engine.handle_action(s_atk_done, :alice, :pass_priority)
      {:ok, sb2, _} = Engine.handle_action(sb1, :bob, :pass_priority)

      {:awaiting_input, :bob, %Prompt{kind: :declare_blockers} = bob_blk_pr, s_bob_blk, _} =
        Engine.handle_action(sb2, :carol, :pass_priority)

      # Bob declares no blockers -> Carol is still declaring, so blockers_declared? MUST stay false
      {:awaiting_input, :carol, %Prompt{kind: :declare_blockers} = carol_blk_pr, s_carol_blk, _} =
        Engine.handle_action(s_bob_blk, :bob, {:respond, bob_blk_pr.id, %{}})

      mid_combat = Projection.for_player(s_carol_blk, :alice).combat
      assert mid_combat.blockers_declared? == false
      assert Enum.all?(mid_combat.attackers, &(&1.unblocked? == false))

      # Carol declares no blockers -> now blockers_declared? is true and both attackers are unblocked
      {:ok, s_blk_done, _} =
        Engine.handle_action(s_carol_blk, :carol, {:respond, carol_blk_pr.id, %{}})

      done_combat = Projection.for_player(s_blk_done, :alice).combat
      assert done_combat.blockers_declared? == true
      assert Enum.all?(done_combat.attackers, &(&1.unblocked? == true and &1.blocked? == false))
    end
  end

  # --- Batch D Audit Fixes (F1, F2, F3, F4, F7 & Oracle-Wide Checks) ---

  describe "Batch D Audit Fixes (F1, F2, F3, F4, F7 & Oracle-Wide Checks)" do
    test "F1: filter_events never leaks unrevealed hidden-source triggered ability name (and agrees with for_player)",
         %{store: store} do
      # Hand-built stack ability: no Foundations card has a triggered ability from a hidden zone.
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "bob" => %{
              "hand" => [%{"secret" => "Burst Lightning"}]
            },
            "alice" => %{
              "battlefield" => [%{"cub" => "Bear Cub"}]
            }
          },
          store
        )

      secret_oid = obj_id(state, labels, "secret")
      secret_eid = state.objects[secret_oid].entity_id
      ab_oid = 9701

      ab_sd = %{
        kind: :triggered_ability,
        source_object_id: secret_oid,
        source_entity_id: secret_eid,
        source_zone: {:hand, :bob},
        source_name: "Burst Lightning",
        ability_id: {:line, 1},
        line: 1,
        text: "When you draw {SELF}, you gain 1 life.",
        targets: %{},
        divisions: %{},
        effect: nil,
        controller_id: :bob
      }

      ab_obj = %GameObject{
        object_id: ab_oid,
        entity_id: nil,
        kind: :ability,
        owner_id: :bob,
        controller_id: :bob,
        zone: :stack,
        base: nil,
        timestamp: 9701,
        stack_data: ab_sd
      }

      st_before = %{
        state
        | objects: Map.put(state.objects, ab_oid, ab_obj),
          zones: Map.put(state.zones, :stack, [ab_oid])
      }

      ab_lki = %{
        object_id: ab_oid,
        entity_id: nil,
        kind: :ability,
        zone: :stack,
        owner_id: :bob,
        controller_id: :bob,
        stack_data: ab_sd
      }

      st_after = %{
        state
        | lki: Map.put(state.lki, ab_oid, ab_lki)
      }

      raw_events = [
        %Events.ResolveAbility{
          object_id: ab_oid,
          player_id: :bob,
          ability_id: {:line, 1},
          line: 1,
          fizzled?: false,
          lki_snapshot: ab_lki
        },
        %Events.CounterStackObject{
          object_id: ab_oid,
          lki_snapshot: ab_lki
        },
        %Events.RetargetStackObject{
          object_id: ab_oid,
          new_targets: %{t1: [{:object, ab_oid}]}
        }
      ]

      # Alice and :spectator never see "Burst Lightning" in for_player OR filter_events
      for viewer <- [:alice, :spectator] do
        [stack_entry] = Projection.for_player(st_before, viewer).stack
        assert stack_entry.name == ""
        assert stack_entry.stack_info.source.hidden? == true
        assert stack_entry.stack_info.source.name == nil

        filtered = Projection.filter_events(raw_events, st_before, st_after, viewer)
        assert [f_res, f_cnt, f_ret] = filtered
        assert f_res.card == nil
        assert f_cnt.card == nil
        assert f_ret.card == nil
        assert f_ret.new_targets == [%{kind: :object, object_id: ab_oid, name: nil}]
        refute inspect(filtered) =~ "Burst Lightning"
      end

      # Bob (owner of {:hand, :bob}) sees "Burst Lightning" in both for_player and filter_events
      [bob_entry] = Projection.for_player(st_before, :bob).stack
      assert bob_entry.name == "Burst Lightning"

      bob_filtered = Projection.filter_events(raw_events, st_before, st_after, :bob)
      assert [b_res, b_cnt, b_ret] = bob_filtered
      assert b_res.card == %{object_id: ab_oid, name: "Burst Lightning"}
      assert b_cnt.card == %{object_id: ab_oid, name: "Burst Lightning"}
      assert b_ret.card == %{object_id: ab_oid, name: "Burst Lightning"}
      assert b_ret.new_targets == [%{kind: :object, object_id: ab_oid, name: "Burst Lightning"}]

      assert :ok = Checks.check_events_no_leak(st_before, st_after, raw_events)
    end

    test "F1 (CR 602.2a / 701.20a): activating an ability from a hidden zone reveals the card in events and projection until it leaves the stack",
         %{store: store} do
      # Custom card with hand-activated ability: no Foundations card has an activated ability
      # that functions in hand or library.
      hand_act_def = %CardDefinition{
        oracle_id: "batch-d-hand-activated",
        name: "Hand Channeler",
        layout: "normal",
        mana_cost: %{G: 1},
        mana_value: 1,
        colors: [:green],
        supertypes: [],
        types: [:creature],
        subtypes: ["Spirit"],
        power: 1,
        toughness: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:hand],
            cost: [],
            targets: [],
            text: "{0}: You gain 2 life.",
            effect: {:change_life, :gain, :controller, 2}
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Hand Channeler", hand_act_def)

      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{},
            "bob" => %{
              "hand" => [%{"chan" => "Hand Channeler"}]
            }
          },
          store
        )

      # Alice passes so Bob gets priority and activates Hand Channeler from Bob's hand
      {:ok, st_bob, _} = Engine.handle_action(state, :alice, :pass_priority)
      chan_oid = obj_id(st_bob, labels, "chan")
      chan_ab = find_ability_id(st_bob, chan_oid, 1)

      # Before activation, only Bob can see Hand Channeler in Bob's hand
      assert Projection.visible_to(st_bob, chan_oid) == [:bob]

      {:ok, st_act, act_events} =
        Engine.handle_action(st_bob, :bob, {:activate_ability, chan_oid, chan_ab})

      # CR 701.20a: While the hand-activated ability is on :stack, all players can see the card
      assert Projection.visible_to(st_act, chan_oid) == [:alice, :bob]

      # Raw events include CR 602.2a / 701.20a CardsShown reveal to all players
      assert Enum.any?(act_events, fn
               %Events.CardsShown{reason: :reveal, viewers: [:alice, :bob]} -> true
               _ -> false
             end)

      # While on the stack, Alice and :spectator see the revealed name (and NO hidden hand object_id!)
      for viewer <- [:alice, :spectator] do
        proj = Projection.for_player(st_act, viewer)
        assert [stack_ab] = proj.stack
        assert stack_ab.name == "Hand Channeler"
        assert stack_ab.stack_info.source.name == "Hand Channeler"
        assert stack_ab.stack_info.source.object_id == nil
        assert stack_ab.stack_info.source.hidden? == false
        assert proj.players[:bob].hand == %{count: 1}

        filtered = Projection.filter_events(act_events, st_bob, st_act, viewer)

        assert Enum.any?(
                 filtered,
                 &(&1.type == :cards_shown and
                     &1.cards == [%{object_id: nil, name: "Hand Channeler"}])
               )

        act_ev = Enum.find(filtered, &(&1.type == :activate_ability))
        assert act_ev.source == %{object_id: nil, name: "Hand Channeler"}
        assert act_ev.stack_object_id == stack_ab.object_id
      end

      assert :ok = Checks.check_transition(st_bob, st_act, act_events)

      # Resolution in a later transition: ResolveAbility still shows the revealed name to all viewers
      {:ok, st_p1, _} = Engine.handle_action(st_act, :bob, :pass_priority)
      {:ok, st_res, res_events} = Engine.handle_action(st_p1, :alice, :pass_priority)

      for viewer <- [:alice, :bob, :spectator] do
        filtered = Projection.filter_events(res_events, st_p1, st_res, viewer)
        res_ev = Enum.find(filtered, &(&1.type == :resolve_ability))
        assert res_ev.card.name == "Hand Channeler"
      end

      assert :ok = Checks.check_transition(st_p1, st_res, res_events)

      # Once the ability leaves :stack, Hand Channeler is hidden from Alice again
      assert Projection.visible_to(st_res, chan_oid) == [:bob]
    end

    test "F3: :choose_targets bounds clamp to legal targets and slot constraints (never :infinity)",
         %{store: store} do
      # 1. Kicked Divine Resilience ("any number of target creatures"): 2 legal creatures -> {0, 2}, never :infinity
      {st_dr, l_dr} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"dr" => "Divine Resilience"}],
              "battlefield" => [
                %{"c1" => "Bear Cub"},
                %{"c2" => "Grizzly Bears"},
                "Plains",
                "Plains",
                "Plains"
              ]
            }
          },
          store
        )

      dr_oid = obj_id(st_dr, l_dr, "dr")

      {:awaiting_input, :alice, %Prompt{kind: :choose_kicker} = k_pr, st_dr1, _} =
        Engine.handle_action(st_dr, :alice, {:cast_spell, dr_oid})

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = t_pr, st_dr2, _} =
        Engine.handle_action(st_dr1, :alice, {:respond, k_pr.id, true})

      assert t_pr.options.min_targets == 0
      assert t_pr.options.max_targets == 2
      assert :ok = Checks.check_state_invariants(st_dr2)

      # 2. Kicked Divine Resilience with 0 legal targets -> {0, 0}
      {st_dr0, l_dr0} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"dr" => "Divine Resilience"}],
              "battlefield" => ["Plains", "Plains", "Plains"]
            }
          },
          store
        )

      dr0_oid = obj_id(st_dr0, l_dr0, "dr")

      {:awaiting_input, :alice, %Prompt{kind: :choose_kicker} = k0_pr, st_dr01, _} =
        Engine.handle_action(st_dr0, :alice, {:cast_spell, dr0_oid})

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = t0_pr, st_dr02, _} =
        Engine.handle_action(st_dr01, :alice, {:respond, k0_pr.id, true})

      assert t0_pr.options.min_targets == 0
      assert t0_pr.options.max_targets == 0
      assert :ok = Checks.check_state_invariants(st_dr02)

      # 3. Divided slot with fewer legal targets than cap: Chandra, Flameshaper -4 (divide 8) with 2 targets -> {1, 2}
      {st_ch, l_ch} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"battlefield" => [%{"chandra" => "Chandra, Flameshaper"}]},
            "bob" => %{"battlefield" => [%{"c1" => "Bear Cub"}]}
          },
          store
        )

      ch_oid = obj_id(st_ch, l_ch, "chandra")
      ch_m4 = find_ability_id(st_ch, ch_oid, 3)

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = ch_pr, st_ch1, _} =
        Engine.handle_action(st_ch, :alice, {:activate_ability, ch_oid, ch_m4})

      assert length(ch_pr.options.legal_targets) == 2
      assert ch_pr.options.min_targets == 0
      assert ch_pr.options.max_targets == 2
      assert :ok = Checks.check_state_invariants(st_ch1)

      # 4. :different_controllers and :same_zone constraints clamp max_targets accurately
      {st_con, _} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => ["Bear Cub", "Grizzly Bears"],
              "graveyard" => ["Bear Cub", "Grizzly Bears"]
            },
            "bob" => %{
              "battlefield" => ["Bear Cub"],
              "graveyard" => ["Bear Cub"]
            }
          },
          store
        )

      diff_spec = %TargetSpec{
        id: :t1,
        filter: {:and, [:permanent, {:type, :creature}]},
        count: {:up_to, 3},
        constraint: :different_controllers
      }

      diff_legal = Targeting.legal_targets(st_con, diff_spec, %{controller_id: :alice})
      assert length(diff_legal) == 3

      assert {0, 2} ==
               Targeting.prompt_count_bounds(st_con, diff_spec, diff_legal, %{
                 controller_id: :alice
               })

      same_zone_spec = %TargetSpec{
        id: :t1,
        filter: {:and, [:card, {:in_zone, :graveyard}]},
        count: {:up_to, 3},
        constraint: :same_zone
      }

      sz_legal = Targeting.legal_targets(st_con, same_zone_spec, %{controller_id: :alice})
      assert length(sz_legal) == 3

      assert {0, 2} ==
               Targeting.prompt_count_bounds(st_con, same_zone_spec, sz_legal, %{
                 controller_id: :alice
               })
    end

    test "F4: 3-player concession preserves passed_priority (unless stack object leaves or SBA/trigger fires) and game end clears passed_priority",
         %{store: store} do
      {:ok, plains_def} = Preme.CardStore.fetch_by_name(store, "Plains")
      {:ok, island_def} = Preme.CardStore.fetch_by_name(store, "Island")
      {:ok, opt_def} = Preme.CardStore.fetch_by_name(store, "Opt")

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 0,
          players: %{
            alice: %{name: "Alice", library: List.duplicate(%{card_def: plains_def}, 5)},
            bob: %{name: "Bob", library: List.duplicate(%{card_def: plains_def}, 5)},
            carol: %{
              name: "Carol",
              battlefield: [%{card_def: island_def}],
              hand: [%{card_def: opt_def, label: "c_opt"}],
              library: List.duplicate(%{card_def: plains_def}, 5)
            }
          }
        })

      # Case A: Alice passes, Bob holds priority, Carol concedes (no stack objects / SBAs) ->
      # Alice's pass is preserved, Bob holds priority, and when Bob passes the step advances.
      {:ok, s_a1, _} = Engine.handle_action(state, :alice, :pass_priority)
      assert Projection.for_player(s_a1, :bob).passed_priority == [:alice]
      {:ok, s_a2, _} = Engine.handle_action(s_a1, :carol, :concede)
      assert s_a2.priority_player_id == :bob
      assert Projection.for_player(s_a2, :bob).passed_priority == [:alice]
      {:ok, s_a3, _} = Engine.handle_action(s_a2, :bob, :pass_priority)
      assert s_a3.step == :beginning_of_combat
      assert Projection.for_player(s_a3, :alice).passed_priority == []

      # Case B: Alice passes, Bob holds priority and concedes -> Carol gets priority with Alice still passed;
      # when Carol passes, step advances.
      {:ok, s_b2, _} = Engine.handle_action(s_a1, :bob, :concede)
      assert s_b2.priority_player_id == :carol
      assert Projection.for_player(s_b2, :carol).passed_priority == [:alice]
      {:ok, s_b3, _} = Engine.handle_action(s_b2, :carol, :pass_priority)
      assert s_b3.step == :beginning_of_combat

      # Case C: Alice passes, Bob passes, Carol holds priority and concedes -> priority passes to Alice
      # (CR 800.4a), removing Alice from passed_priority so Alice is never both holder and passed (only [:bob] remains).
      {:ok, s_c2, _} = Engine.handle_action(s_a1, :bob, :pass_priority)
      assert Projection.for_player(s_c2, :carol).passed_priority == [:alice, :bob]
      {:ok, s_c3, _} = Engine.handle_action(s_c2, :carol, :concede)
      assert s_c3.priority_player_id == :alice
      assert Projection.for_player(s_c3, :alice).passed_priority == [:bob]
      {:ok, s_c4, _} = Engine.handle_action(s_c3, :alice, :pass_priority)
      assert s_c4.step == :beginning_of_combat

      # Case D: Carol casts Opt onto :stack, then passes; Alice passes; Carol concedes ->
      # Carol's spell leaves :stack (CR 800.4a), clearing passed_priority to [].
      c_opt_oid = obj_id(s_c2, labels, "c_opt")

      {:awaiting_input, :carol, %Prompt{kind: :pay_mana} = opt_pay, s_d1, _} =
        Engine.handle_action(s_c2, :carol, {:cast_spell, c_opt_oid})

      {:ok, s_d2, _} = Engine.handle_action(s_d1, :carol, {:respond, opt_pay.id, :auto_pay})
      {:ok, s_d3, _} = Engine.handle_action(s_d2, :carol, :pass_priority)
      {:ok, s_d4, _} = Engine.handle_action(s_d3, :alice, :pass_priority)
      assert Projection.for_player(s_d4, :bob).passed_priority == [:alice, :carol]
      {:ok, s_d5, _} = Engine.handle_action(s_d4, :carol, :concede)
      assert s_d5.priority_player_id == :bob
      assert Projection.for_player(s_d5, :bob).passed_priority == []

      # Case E: Game end clears passed_priority completely (both internal state and projection).
      {:ok, s_e1, _} = Engine.handle_action(s_a2, :bob, :concede)
      assert s_e1.status == :finished
      assert MapSet.size(s_e1.passed_priority) == 0
      assert Projection.for_player(s_e1, :alice).passed_priority == []
    end

    test "Oracle-wide Checks 1–4 reject broken projections, cancellable?, target bounds, and stack_object_id",
         %{store: store} do
      # Check 1 catches raw placeholder leak and forbidden non-acting prompt keys
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"hand" => [%{"opt" => "Opt"}], "battlefield" => ["Island"]}
          },
          store
        )

      opt_oid = obj_id(state, labels, "opt")

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = pay_pr, st_pay, _} =
        Engine.handle_action(state, :alice, {:cast_spell, opt_oid})

      assert :ok = Checks.check_state_invariants(st_pay)

      # Check 3 catches non-integer (:infinity) or out-of-range max_targets
      {st_dr, l_dr} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"dr" => "Divine Resilience"}],
              "battlefield" => ["Bear Cub", "Plains", "Plains", "Plains"]
            }
          },
          store
        )

      dr_oid = obj_id(st_dr, l_dr, "dr")

      {:awaiting_input, :alice, %Prompt{kind: :choose_kicker} = dr_k, st_dr1, _} =
        Engine.handle_action(st_dr, :alice, {:cast_spell, dr_oid})

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = dr_t, st_dr2, _} =
        Engine.handle_action(st_dr1, :alice, {:respond, dr_k.id, true})

      assert :ok = Checks.check_state_invariants(st_dr2)

      bad_targets_pr = %{dr_t | options: %{dr_t.options | max_targets: :infinity}}
      st_bad_bounds = %{st_dr2 | pending_prompt: bad_targets_pr}

      assert {:fail, msg_bounds} = Checks.check_state_invariants(st_bad_bounds)
      assert msg_bounds =~ "choose_targets bounds check (3)"

      # Check 3 also catches a too-high integer max_targets (exceeding legal targets)
      bad_high_pr = %{dr_t | options: %{dr_t.options | max_targets: 2}}

      assert {:fail, msg_high} =
               Checks.check_state_invariants(%{st_dr2 | pending_prompt: bad_high_pr})

      assert msg_high =~ "choose_targets bounds check (3)"

      # Check 4 catches missing stack_object_id on filtered :activate_ability and :trigger_stacked
      {:ok, st_done, evs_done} =
        Engine.handle_action(st_pay, :alice, {:respond, pay_pr.id, :auto_pay})

      assert :ok = Checks.check_transition(st_pay, st_done, evs_done)

      {st_ch, l_ch} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"battlefield" => [%{"chandra" => "Chandra, Flameshaper"}]},
            "bob" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          store
        )

      ch_oid = obj_id(st_ch, l_ch, "chandra")
      ch_m4 = find_ability_id(st_ch, ch_oid, 3)
      cub_oid = obj_id(st_ch, l_ch, "cub")

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = t_pr, st_ch1, _} =
        Engine.handle_action(st_ch, :alice, {:activate_ability, ch_oid, ch_m4})

      {:awaiting_input, :alice, %Prompt{kind: :divide_among_targets} = d_pr, st_ch2, _} =
        Engine.handle_action(st_ch1, :alice, {:respond, t_pr.id, [{:object, cub_oid}]})

      {:ok, st_ch3, act_evs} =
        Engine.handle_action(st_ch2, :alice, {:respond, d_pr.id, %{{:object, cub_oid} => 8}})

      good_filtered = Projection.filter_events(act_evs, st_ch2, st_ch3, :bob)

      assert :ok =
               Checks.check_filtered_events_no_leak(st_ch2, st_ch3, act_evs, good_filtered, :bob)

      broken_filtered =
        Enum.map(good_filtered, fn
          %{type: :activate_ability} = fev -> %{fev | stack_object_id: nil}
          other -> other
        end)

      assert {:fail, msg_oid} =
               Checks.check_filtered_events_no_leak(
                 st_ch2,
                 st_ch3,
                 act_evs,
                 broken_filtered,
                 :bob
               )

      assert msg_oid =~ "stack_object_id check (4)"
    end
  end

  # --- 8. Review Fixes for Batch D Audit Fixes ---

  describe "8. Review fixes for Batch D audit fixes" do
    test "Finding 1 (CR 734.1): library activation reveal marks mana and non-mana activations non-reversible",
         %{store: store} do
      # A. Library mana ability with {1} cost and :choose_mana -> non-reversible at :choose_mana
      lib_lotus_def = %CardDefinition{
        oracle_id: "review-f1-lib-lotus",
        name: "Library Lotus",
        layout: "normal",
        mana_cost: %{},
        mana_value: 0,
        colors: [],
        supertypes: [],
        types: [:artifact],
        subtypes: [],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:library],
            cost: [{:mana, %{generic: 1}}],
            targets: [],
            text: "{1}: Add two mana of any one color.",
            effect: {:add_mana_choice, [:G, :U], 2}
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :activated,
            source_zones: [:library],
            cost: [],
            targets: [],
            text: "{0}: Add {G}.",
            effect: {:add_mana, :G, 1}
          },
          %{
            id: {:line, 3},
            line: 3,
            kind: :activated,
            source_zones: [:library],
            cost: [{:mana, %{generic: 1}}],
            targets: [],
            text: "{1}: You gain 2 life.",
            effect: {:change_life, :gain, :controller, 2}
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Library Lotus", lib_lotus_def)

      # Case 1: Library mana ability -> :pay_mana -> :choose_mana refuses :cancel and reports cancellable?: false
      {st1, labels1} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "library" => [%{"lotus" => "Library Lotus"}],
              "battlefield" => [%{"isle" => "Island"}]
            }
          },
          store
        )

      lotus_oid = obj_id(st1, labels1, "lotus")
      ab_choice = find_ability_id(st1, lotus_oid, 1)

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = pay_pr, st1_pay, evs1} =
        Engine.handle_action(st1, :alice, {:activate_ability, lotus_oid, ab_choice})

      assert Enum.any?(
               evs1,
               &match?(%Events.CardsShown{reason: :reveal, from_library?: true}, &1)
             )

      assert :ok = Checks.check_transition(st1, st1_pay, evs1)

      {:awaiting_input, :alice, %Prompt{kind: :choose_mana} = cm_pr, st1_cm, evs1_pay} =
        Engine.handle_action(st1_pay, :alice, {:respond, pay_pr.id, :auto_pay})

      assert Projection.for_player(st1_cm, :alice).pending_prompt.cancellable? == false

      assert {:error, :cannot_cancel_non_reversible} =
               Engine.handle_action(st1_cm, :alice, {:respond, cm_pr.id, :cancel})

      assert :ok = Checks.check_transition(st1_pay, st1_cm, evs1_pay)

      # Case 2: Library mana ability activated inside an outer spell's :pay_mana is NOT reversed on outer :cancel
      {st2, labels2} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "hand" => [%{"cub" => "Bear Cub"}],
              "library" => [%{"lotus" => "Library Lotus"}]
            }
          },
          store
        )

      cub_oid = obj_id(st2, labels2, "cub")
      lotus2_oid = obj_id(st2, labels2, "lotus")
      ab_free = find_ability_id(st2, lotus2_oid, 2)

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st2_cast, _} =
        Engine.handle_action(st2, :alice, {:cast_spell, cub_oid})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = outer_pr, st2_after_mana, evs2_mana} =
        Engine.handle_action(st2_cast, :alice, {:activate_ability, lotus2_oid, ab_free})

      assert :ok = Checks.check_transition(st2_cast, st2_after_mana, evs2_mana)

      {:ok, st2_cancelled, _} =
        Engine.handle_action(st2_after_mana, :alice, {:respond, outer_pr.id, :cancel})

      # CR 734.1: The {G} produced by the library-reveal mana ability is NOT reversed
      assert Projection.for_player(st2_cancelled, :alice).players[:alice].mana_pool == %{G: 1}

      # Case 3: Library non-mana ability pausing at :pay_mana performs CR 734.1 partial rollback
      # on :cancel (clearing passed_priority rather than reverting to pre_action_state)
      {st3, labels3} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{},
            "bob" => %{
              "library" => [%{"lotus" => "Library Lotus"}],
              "battlefield" => ["Island"]
            }
          },
          store
        )

      {:ok, st3_bob, _} = Engine.handle_action(st3, :alice, :pass_priority)
      assert Projection.for_player(st3_bob, :bob).passed_priority == [:alice]

      lotus3_oid = obj_id(st3_bob, labels3, "lotus")
      ab_life = find_ability_id(st3_bob, lotus3_oid, 3)

      {:awaiting_input, :bob, %Prompt{kind: :pay_mana} = bob_pay, st3_pay, evs3_act} =
        Engine.handle_action(st3_bob, :bob, {:activate_ability, lotus3_oid, ab_life})

      assert :ok = Checks.check_transition(st3_bob, st3_pay, evs3_act)
      assert Projection.visible_to(st3_pay, lotus3_oid) == [:alice, :bob]

      {:ok, st3_cancelled, _} =
        Engine.handle_action(st3_pay, :bob, {:respond, bob_pay.id, :cancel})

      assert st3_cancelled.zones[:stack] == []
      assert st3_cancelled.priority_player_id == :bob

      # Partial rollback clears passed_priority (blind rollback to pre_action_state would leave [:alice])
      assert Projection.for_player(st3_cancelled, :bob).passed_priority == []
      # Card is hidden again once the ability leaves :stack
      assert Projection.visible_to(st3_cancelled, lotus3_oid) == []
    end

    test "Finding 3 (CR 602.2a / 605.3b / 701.20a): hidden-zone mana ability keeps source revealed across :pay_mana, :choose_mana, and final :activate_ability event",
         %{store: store} do
      hand_mana_def = %CardDefinition{
        oracle_id: "review-f3-hand-mana",
        name: "Hand Filter Mana",
        layout: "normal",
        mana_cost: %{G: 1},
        mana_value: 1,
        colors: [:green],
        supertypes: [],
        types: [:creature],
        subtypes: ["Spirit"],
        power: 1,
        toughness: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            source_zones: [:hand],
            cost: [{:mana, %{generic: 1}}],
            targets: [],
            max_per_turn: 1,
            text: "{1}: Add two mana of any one color. Activate only once each turn.",
            effect: {:add_mana_choice, [:G, :U], 2}
          }
        ],
        supported?: true
      }

      store = put_custom_card(store, "Hand Filter Mana", hand_mana_def)

      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{},
            "bob" => %{
              "hand" => [%{"hm" => "Hand Filter Mana"}],
              "battlefield" => ["Forest"]
            }
          },
          store
        )

      {:ok, st_bob, _} = Engine.handle_action(state, :alice, :pass_priority)
      hm_oid = obj_id(st_bob, labels, "hm")
      hm_ab = find_ability_id(st_bob, hm_oid, 1)

      # Step 1: Activate from Bob's hand -> pauses at :pay_mana
      {:awaiting_input, :bob, %Prompt{kind: :pay_mana} = pay_pr, st_pay, evs_pay} =
        Engine.handle_action(st_bob, :bob, {:activate_ability, hm_oid, hm_ab})

      for viewer <- [:alice, :spectator] do
        pr = Projection.for_player(st_pay, viewer).pending_prompt
        assert pr.kind == :pay_mana
        assert pr.source.name == "Hand Filter Mana"
        assert pr.source.object_id == nil
        assert pr.source.hidden? == false
      end

      assert :ok = Checks.check_transition(st_bob, st_pay, evs_pay)

      # Step 2: Pay {1} -> pauses at :choose_mana (VM prompt)
      {:awaiting_input, :bob, %Prompt{kind: :choose_mana} = cm_pr, st_cm, evs_cm} =
        Engine.handle_action(st_pay, :bob, {:respond, pay_pr.id, :auto_pay})

      for viewer <- [:alice, :spectator] do
        pr = Projection.for_player(st_cm, viewer).pending_prompt
        assert pr.kind == :choose_mana
        assert pr.source.name == "Hand Filter Mana"
        assert pr.source.object_id == nil
        assert pr.source.hidden? == false
      end

      assert :ok = Checks.check_transition(st_pay, st_cm, evs_cm)

      # Step 3: Choose :G -> completes mana ability and emits %Events.ActivateAbility{}
      # (from max_per_turn limit) on a LATER transition after CardsShown
      {:ok, st_done, evs_done} =
        Engine.handle_action(st_cm, :bob, {:respond, cm_pr.id, :G})

      for viewer <- [:alice, :spectator] do
        filtered_done = Projection.filter_events(evs_done, st_cm, st_done, viewer)
        act_ev = Enum.find(filtered_done, &(&1.type == :activate_ability))
        assert act_ev.mana_ability? == true
        assert act_ev.stack_object_id == nil
        assert act_ev.source == %{object_id: nil, name: "Hand Filter Mana"}
      end

      bob_filtered_done = Projection.filter_events(evs_done, st_cm, st_done, :bob)
      bob_act = Enum.find(bob_filtered_done, &(&1.type == :activate_ability))
      assert bob_act.source == %{object_id: hm_oid, name: "Hand Filter Mana"}

      assert Projection.for_player(st_done, :bob).players[:bob].mana_pool == %{G: 2}
      assert :ok = Checks.check_transition(st_cm, st_done, evs_done)
    end

    test "Finding 4 (D16 / CORE.md §6): Projection.Events and Details read effective Characteristics names instead of obj.base.name",
         %{store: store} do
      # Witness Protection renames the enchanted creature to "Legitimate Businessperson" in Layer 3
      # while obj.base.name remains "Bear Cub".
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{
              "battlefield" => [
                %{"cub" => "Bear Cub"},
                %{"wp" => %{"card" => "Witness Protection", "attached_to" => "cub"}}
              ]
            }
          },
          store
        )

      cub_oid = obj_id(state, labels, "cub")
      cub_obj = Map.fetch!(state.objects, cub_oid)
      assert cub_obj.base.name == "Bear Cub"

      assert {:ok, %Characteristics{name: "Legitimate Businessperson"}} =
               Characteristics.get(state, cub_oid)

      # CardsShown + TapPermanent must report "Legitimate Businessperson", never "Bear Cub"
      raw_events = [
        %Events.CardsShown{
          entity_ids: [cub_obj.entity_id],
          viewers: [:alice, :bob],
          reason: :reveal
        },
        %Events.TapPermanent{object_id: cub_oid, player_id: :alice}
      ]

      for viewer <- [:alice, :bob, :spectator] do
        [f_shown, f_tap] = Projection.filter_events(raw_events, state, state, viewer)
        assert f_shown.cards == [%{object_id: cub_oid, name: "Legitimate Businessperson"}]
        assert f_tap.card == %{object_id: cub_oid, name: "Legitimate Businessperson"}
        refute inspect([f_shown, f_tap]) =~ "Bear Cub"
      end

      # Nameless object (Layer 3 set_name -> "") must NOT fall back to obj.base.name
      nameless_eff = %ContinuousEffect{
        id: 999,
        controller_id: :alice,
        timestamp: 9999,
        affected_object_ids: MapSet.new([cub_oid]),
        modifications: [{:layer3, {:set_name, ""}}]
      }

      st_fd = %{state | continuous_effects: state.continuous_effects ++ [nameless_eff]}
      assert {:ok, %Characteristics{name: ""}} = Characteristics.get(st_fd, cub_oid)

      [fd_shown, fd_tap] =
        Projection.filter_events(raw_events, st_fd, st_fd, :bob)

      assert fd_shown.cards == []
      assert fd_tap.card == nil
      refute inspect([fd_shown, fd_tap]) =~ "Bear Cub"

      # Also verify Details.project_ability_source_ref does NOT fall back to obj.base.name
      # when live Characteristics.name is ""
      snap_fd = Characteristics.snapshot(st_fd)

      src_ref =
        Details.project_ability_source_ref(
          st_fd,
          snap_fd.chars,
          snap_fd.rules,
          %{kind: :ability, source_object_id: cub_oid, source_revealed?: true},
          :bob,
          nil
        )

      assert src_ref.name == nil
    end

    test "Finding 5 (updated in Batch E): :choose_modes renders {SELF}/{GRANTOR} and strips %ModeSpec{}/:effect to plain data",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
          },
          store
        )

      cub_oid = obj_id(state, labels, "cub")
      cub_obj = Map.fetch!(state.objects, cub_oid)

      nested_struct = %ModeSpec{
        id: 2,
        label: "Nested {GRANTOR}",
        effect: {:noop, "{SELF} inner"}
      }

      mode = %ModeSpec{
        id: 1,
        label: "Mode for {SELF}",
        effect: {:modal_nested, "{SELF} and {GRANTOR}", nested_struct}
      }

      prompt = %Prompt{
        id: 99,
        player_id: :alice,
        kind: :choose_modes,
        message: "Choose mode",
        visibility: :acting_player_only,
        options: %{
          source_object_id: cub_oid,
          source_entity_id: cub_obj.entity_id,
          source_name: "Bear Cub",
          modes: [mode],
          min_modes: 1,
          max_modes: 1
        },
        continuation: nil
      }

      st_pr = %{state | pending_prompt: prompt, priority_player_id: nil}
      proj_alice = Projection.for_player(st_pr, :alice)
      [rendered_mode] = proj_alice.pending_prompt.options.modes

      assert rendered_mode == %{id: 1, label: "Mode for Bear Cub"}
      refute is_struct(rendered_mode)
      refute Map.has_key?(rendered_mode, :effect)

      assert :ok =
               Checks.check_viewer_projection(Projection.omniscient(st_pr), proj_alice, :alice)
    end

    test "Finding 6: Check 1 rejects hidden-source stack ability leaking source name in rules_text or modes[*].label",
         %{store: store} do
      {state, labels} =
        build_state(
          %{
            "step" => "precombat_main",
            "alice" => %{},
            "bob" => %{"hand" => [%{"bolt" => "Burst Lightning"}]}
          },
          store
        )

      bolt_oid = obj_id(state, labels, "bolt")
      bolt_obj = Map.fetch!(state.objects, bolt_oid)
      ab_oid = 9701

      ab_obj = %GameObject{
        object_id: ab_oid,
        entity_id: nil,
        definition_id: bolt_obj.definition_id,
        owner_id: :bob,
        controller_id: :bob,
        zone: :stack,
        kind: :ability,
        timestamp: 9701,
        base: nil,
        stack_data: %{
          kind: :triggered_ability,
          source_object_id: bolt_oid,
          source_entity_id: bolt_obj.entity_id,
          source_zone: {:hand, :bob},
          source_name: "Burst Lightning",
          source_revealed?: false,
          ability_id: {:line, 1},
          line: 1,
          text: "Whenever you draw a card, {SELF} deals 1 damage.",
          chosen_modes: [1],
          mode_labels: %{1 => "{SELF} deals 1 damage."},
          targets: %{},
          target_specs: [],
          divisions: %{}
        }
      }

      st_stack = %{
        state
        | objects: Map.put(state.objects, ab_oid, ab_obj),
          zones: Map.put(state.zones, :stack, [ab_oid])
      }

      omni = Projection.omniscient(st_stack)
      good_proj = Projection.for_player(st_stack, :alice)
      assert :ok = Checks.check_viewer_projection(omni, good_proj, :alice)

      # Mutate rules_text to leak "Burst Lightning" -> Check 1 must fail
      [entry] = good_proj.stack

      leaked_text_proj = %{
        good_proj
        | stack: [
            %{
              entry
              | stack_info: %{
                  entry.stack_info
                  | rules_text: "Whenever you draw a card, Burst Lightning deals 1 damage."
                }
            }
          ]
      }

      assert {:fail, msg_text} = Checks.check_viewer_projection(omni, leaked_text_proj, :alice)
      assert msg_text =~ "rules_text"
      assert msg_text =~ "Burst Lightning"

      # Mutate modes[*].label to leak "Burst Lightning" -> Check 1 must fail
      leaked_mode_proj = %{
        good_proj
        | stack: [
            %{
              entry
              | stack_info: %{
                  entry.stack_info
                  | modes: [%{id: 1, label: "Burst Lightning deals 1 damage."}]
                }
            }
          ]
      }

      assert {:fail, msg_mode} = Checks.check_viewer_projection(omni, leaked_mode_proj, :alice)
      assert msg_mode =~ "modes[*].label"
      assert msg_mode =~ "Burst Lightning"
    end
  end
end
