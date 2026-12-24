defmodule Preme.QualityGateReviewPass2Test do
  @moduledoc """
  Unit tests for every fixed finding (#1–#4, #6–#13, #14 item 1, #15–#24) from the
  review of the quality-gate audit fix batch. Each test exercises the fixed root cause
  and fails if the fix is reverted.
  """

  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardLoader
  alias Preme.Characteristics
  alias Preme.Combat
  alias Preme.CombatState
  alias Preme.DelayedTrigger
  alias Preme.Effects.LibraryActions
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.IR.Validator
  alias Preme.LKI
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.ModeSpec
  alias Preme.Oracle.Expectations
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.PendingTrigger
  alias Preme.Predicate
  alias Preme.Prompt
  alias Preme.Replacements
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.Templates.CreatureTypes
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Normalizer.NormalizedAbility
  alias Preme.Templates.Slots
  alias Preme.TestCardStore
  alias Preme.Triggers

  setup_all do
    {:ok, store: TestCardStore.default!(), lib: Templates.load!()}
  end

  defp vanilla_creature(id, name, opts \\ []) do
    %CardDefinition{
      oracle_id: id,
      name: name,
      layout: "normal",
      mana_cost: Keyword.get(opts, :mana_cost, %{generic: 1, G: 1}),
      mana_value: Keyword.get(opts, :mana_value, 2),
      supertypes: Keyword.get(opts, :supertypes, []),
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, ["Bear"]),
      colors: Keyword.get(opts, :colors, [:green]),
      power: Keyword.get(opts, :power, 2),
      toughness: Keyword.get(opts, :toughness, 2),
      abilities: Keyword.get(opts, :abilities, []),
      supported?: true
    }
  end

  defp build_state(players_map, opts \\ []) do
    turn_order = Keyword.get(opts, :turn_order, [:alice, :bob])

    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: turn_order,
        active_player_id: Keyword.get(opts, :active_player_id, hd(turn_order)),
        step: Keyword.get(opts, :step, :precombat_main),
        players: players_map
      })

    {state, labels}
  end

  defp oid_for(state, labels, label) do
    eid = Map.fetch!(labels, label)
    Enum.find_value(state.objects, fn {oid, obj} -> if obj.entity_id == eid, do: oid end)
  end

  defp three_players(overrides) do
    base = %{
      alice: %{name: "Alice", life: 20},
      bob: %{name: "Bob", life: 20},
      carol: %{name: "Carol", life: 20}
    }

    Map.merge(base, overrides, fn _k, v1, v2 -> Map.merge(v1, v2) end)
  end

  @doc false
  def on_test_done(state, _ctx, events), do: {:ok, state, events}

  # --- Finding #1: EventPipeline / Replacements departure on multi-item Stage 1 plan ---

  describe "Finding #1: Stage 1 replacement departure preserves surviving items and targets plan.pending" do
    test "3-player batch (size 2) where player 2 concedes during ETB choice preserves player 1's finished choice without KeyError" do
      chooser_a =
        vanilla_creature("f1-choose-a", "Choice A",
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :replacement,
              event: :enters_battlefield,
              applies_to: :self,
              replace_with: [{:choose, :creature_type}]
            }
          ]
        )

      chooser_b =
        vanilla_creature("f1-choose-b", "Choice B",
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :replacement,
              event: :enters_battlefield,
              applies_to: :self,
              replace_with: [{:choose, :creature_type}]
            }
          ]
        )

      {state, labels} =
        build_state(
          three_players(%{
            alice: %{hand: [%{card_def: chooser_a, label: "ca"}]},
            bob: %{hand: [%{card_def: chooser_b, label: "cb"}]}
          }),
          turn_order: [:alice, :bob, :carol]
        )

      ca_oid = oid_for(state, labels, "ca")
      cb_oid = oid_for(state, labels, "cb")

      batch = [
        %Events.MoveZone{
          object_id: ca_oid,
          from: {:hand, :alice},
          to: :battlefield,
          controller_id: :alice
        },
        %Events.MoveZone{
          object_id: cb_oid,
          from: {:hand, :bob},
          to: :battlefield,
          controller_id: :bob
        }
      ]

      # Stage 1 pauses for Alice's choice first (APNAP).
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_creature_type} = pr_a, st1, _} =
               EventPipeline.apply_all_and_continue(
                 state,
                 batch,
                 {__MODULE__, :on_test_done, %{}},
                 []
               )

      # Alice chooses "Elf"; Stage 1 now pauses on item 1 (Bob's choice).
      assert {:awaiting_input, :bob, %Prompt{kind: :choose_creature_type}, st2, _} =
               Engine.handle_action(st1, :alice, {:respond, pr_a.id, "Elf"})

      # Bob concedes while holding item 1's prompt. No KeyError; Alice's creature enters with "Elf"!
      assert {:ok, st3, _} = Engine.handle_action(st2, :bob, :concede)
      assert st3.status == :in_progress
      assert st3.pending_prompt == nil

      alice_perms =
        st3.zones[:battlefield]
        |> Enum.map(&Map.fetch!(st3.objects, &1))
        |> Enum.filter(&(&1.controller_id == :alice))

      assert [entered_a] = alice_perms
      assert entered_a.choices[:creature_type] == "Elf"
    end
  end

  # --- Finding #2: Conceding during :choose_mana inside payment prompt ---

  describe "Finding #2: conceding during :choose_mana inside payment does not wedge game" do
    test "3-player concede during :choose_mana activated from :pay_mana restores frozen tops and advances priority" do
      any_color_land = %CardDefinition{
        oracle_id: "f2-land",
        name: "Rainbow Land",
        layout: "normal",
        types: [:land],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [:tap],
            effect: {:add_mana_choice, [:W, :U, :B, :R, :G], 1}
          }
        ],
        supported?: true
      }

      spell = vanilla_creature("f2-spell", "Test Bear", mana_cost: %{G: 1}, mana_value: 1)

      {state, labels} =
        build_state(
          three_players(%{
            alice: %{
              battlefield: [%{card_def: any_color_land, label: "land"}],
              hand: [%{card_def: spell, label: "spell"}]
            }
          }),
          turn_order: [:alice, :bob, :carol]
        )

      land_oid = oid_for(state, labels, "land")
      spell_oid = oid_for(state, labels, "spell")

      # Alice begins casting spell -> pauses at :pay_mana.
      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st1, _} =
               Engine.handle_action(state, :alice, {:cast_spell, spell_oid})

      # Alice activates rainbow land during payment -> pauses at :choose_mana.
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_mana}, st2, _} =
               Engine.handle_action(st1, :alice, {:activate_ability, land_oid, {:line, 1}})

      # Alice concedes while :choose_mana is pending.
      assert {:ok, st3, _} = Engine.handle_action(st2, :alice, :concede)
      assert st3.status == :in_progress
      assert st3.pending_prompt == nil
      assert st3.priority_player_id in [:bob, :carol]
      assert st3.frozen_library_tops == %{}
    end
  end

  # --- Finding #3: Triggers.handle_player_departed preserves surviving triggers & clears in_flight_state_triggers ---

  describe "Finding #3: Triggers.handle_player_departed preserves surviving players' triggers" do
    test "conceding during :order_triggers keeps surviving player's queued triggers and clears in_flight_state_triggers" do
      src_a = vanilla_creature("f3-a", "A")
      src_b = vanilla_creature("f3-b", "B")

      {state, labels} =
        build_state(
          three_players(%{
            alice: %{battlefield: [%{card_def: src_a, label: "a"}]},
            bob: %{battlefield: [%{card_def: src_b, label: "b"}]}
          }),
          turn_order: [:alice, :bob, :carol]
        )

      a_oid = oid_for(state, labels, "a")
      b_oid = oid_for(state, labels, "b")

      pt_a1 = %PendingTrigger{
        id: 1,
        source_object_id: a_oid,
        controller_id: :alice,
        ability_id: {:line, 1},
        line: 1,
        event: :enters_battlefield,
        effect: {:change_life, :gain, :controller, 1},
        triggering_event: nil
      }

      pt_a2 = %PendingTrigger{
        id: 2,
        source_object_id: a_oid,
        controller_id: :alice,
        ability_id: {:line, 2},
        line: 2,
        event: :enters_battlefield,
        effect: {:change_life, :gain, :controller, 2},
        triggering_event: nil
      }

      pt_b = %PendingTrigger{
        id: 3,
        source_object_id: b_oid,
        controller_id: :bob,
        ability_id: {:line, 1},
        line: 1,
        event: :state_trigger,
        effect: {:change_life, :gain, :controller, 3},
        triggering_event: nil
      }

      state = %{state | pending_triggers: [pt_a1, pt_a2, pt_b]}

      # flush_pending prompts Alice to order her 2 triggers while holding Bob's state trigger in continuation.
      assert {:awaiting_input, :alice, %Prompt{kind: :order_triggers}, st1, _} =
               Triggers.flush_pending(state, [], {__MODULE__, :on_test_done, %{}})

      assert MapSet.member?(st1.in_flight_state_triggers, {b_oid, {:line, 1}})

      # Alice concedes during :order_triggers -> Bob's state trigger must still hit the stack
      # and in_flight_state_triggers must be cleared!
      assert {:ok, st2, _} = Engine.handle_action(st1, :alice, :concede)
      assert st2.status == :in_progress
      assert length(st2.zones[:stack]) == 1
      [stack_oid] = st2.zones[:stack]
      assert st2.objects[stack_oid].controller_id == :bob
      assert MapSet.size(st2.in_flight_state_triggers) == 0
    end
  end

  # --- Finding #4: Stack.handle_player_departed restores frozen_library_tops ---

  describe "Finding #4: Stack.handle_player_departed restores frozen_library_tops" do
    test "conceding during :pay_mana with nested pre_action_state restores frozen_library_tops" do
      spell =
        vanilla_creature("f4-spell", "Expensive Bear", mana_cost: %{generic: 5}, mana_value: 5)

      {state, labels} =
        build_state(
          three_players(%{
            alice: %{
              hand: [%{card_def: spell, label: "sp"}],
              library: [%{card_def: spell, label: "top"}]
            }
          }),
          turn_order: [:alice, :bob, :carol]
        )

      sp_oid = oid_for(state, labels, "sp")

      # Freeze top card during cast payment prompt.
      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st1, _} =
               Engine.handle_action(state, :alice, {:cast_spell, sp_oid})

      st1 = %{st1 | frozen_library_tops: %{alice: oid_for(state, labels, "top")}}

      assert {:ok, st2, _} = Engine.handle_action(st1, :alice, :concede)
      assert st2.status == :in_progress
      assert st2.frozen_library_tops == %{}
    end
  end

  # --- Finding #6: VM and LibraryActions handle_player_departed clauses ---

  describe "Finding #6: VM and LibraryActions handle_player_departed handlers" do
    test "LibraryActions :handle_choose_pile re-dispatches to surviving opponent when pile-chooser concedes (CR 800.4g)" do
      c1 = vanilla_creature("f6-1", "Card 1")
      c2 = vanilla_creature("f6-2", "Card 2")

      {state, labels} =
        build_state(
          three_players(%{
            alice: %{library: [%{card_def: c1, label: "c1"}, %{card_def: c2, label: "c2"}]}
          }),
          turn_order: [:alice, :bob, :carol]
        )

      o1 = oid_for(state, labels, "c1")
      o2 = oid_for(state, labels, "c2")

      {pid_prompt, state} = GameState.allocate_prompt_id(state)

      pile_acc = %{
        opp_subj: :each_opponent,
        face_down_to: :hand,
        face_up_to: :graveyard,
        moves: []
      }

      prompt = %Prompt{
        id: pid_prompt,
        player_id: :bob,
        kind: :choose_pile,
        message: "Choose a pile.",
        options: %{piles: [[o1], [o2]]},
        continuation:
          {LibraryActions, :handle_choose_pile,
           %{
             chooser_id: :alice,
             rest_choosers: [],
             pile_acc: pile_acc,
             face_down: [o1],
             face_up: [o2],
             frames: [],
             ctx: %{controller_id: :alice},
             env: %{},
             on_complete: {__MODULE__, :on_test_done, %{}}
           }}
      }

      st1 = %{state | pending_prompt: prompt, priority_player_id: nil}

      # Bob concedes -> CR 800.4g: Alice is still live and Carol is a surviving opponent,
      # so Carol gets the :choose_pile prompt instead of falling back!
      assert {:awaiting_input, :carol, %Prompt{kind: :choose_pile}, st2, _} =
               Engine.handle_action(st1, :bob, :concede)

      assert st2.pending_prompt.player_id == :carol
    end

    test "VM :handle_choose_and_untap continues frames when chooser concedes" do
      bear = vanilla_creature("f6-bear", "Tapped Bear")

      {state, labels} =
        build_state(
          three_players(%{
            alice: %{battlefield: [%{card_def: bear, label: "b", tapped?: true}]}
          }),
          turn_order: [:alice, :bob, :carol]
        )

      b_oid = oid_for(state, labels, "b")
      {pr_id, state} = GameState.allocate_prompt_id(state)

      prompt = %Prompt{
        id: pr_id,
        player_id: :alice,
        kind: :choose_objects,
        message: "Choose up to 1 tapped creature to untap.",
        options: %{candidates: [b_oid], min: 0, max: 1},
        continuation:
          {VM, :handle_choose_and_untap,
           %{
             rest_pids: [],
             pred: :any,
             orig_max: 1,
             chosen_pairs: [],
             candidates: [b_oid],
             min: 0,
             max: 1,
             frames: [{:change_life, :gain, :each_opponent, 3}],
             ctx: %{controller_id: :alice},
             env: %{},
             on_complete: {__MODULE__, :on_test_done, %{}}
           }}
      }

      st1 = %{state | pending_prompt: prompt, priority_player_id: nil}

      # Alice concedes -> remaining VM frame runs and gains surviving opponents 3 life without crashing.
      assert {:ok, st2, _} = Engine.handle_action(st1, :alice, :concede)
      assert st2.players[:bob].life == 23
      assert st2.players[:carol].life == 23
    end
  end

  # --- Finding #7: Illegal step rollback checks full opaque engine state and returns baseline ctx ---

  describe "Finding #7: illegal step rejects unprojected state mutations and does not leak adapter metadata" do
    test "clean rejected illegal cast preserves exact engine state and succeeds", %{
      store: store
    } do
      scenario = %{
        "setup" => %{
          "alice" => %{
            "hand" => [%{"bolt" => "Burst Lightning"}]
          }
        },
        "steps" => [
          %{"illegal" => %{"cast" => %{"card" => "bolt", "targets" => ["bob"]}}}
        ]
      }

      assert {:ok, state, labels} = Setup.build(scenario, store)
      # Even with a populated unprojected `mandatory_loop_tracker`, a rolled-back illegal cast
      # must leave the full opaque GameState unchanged (CR 734.1 / CR 104.4b).
      state_with_tracker = %{state | mandatory_loop_tracker: %{:probe => %{count: 1}}}

      assert :ok =
               StepExecutor.run_steps(
                 state_with_tracker,
                 scenario["steps"],
                 labels,
                 card_store: store
               )
    end
  end

  # --- Finding #8: Auto-pay probes restricted mana lands instead of committing to wrong one ---

  describe "Finding #8: auto-pay probes restricted mana lands and skips unusable ones" do
    test "illegal cast with omitted pay finds usable restricted land even when an unusable restricted land appears first",
         %{store: store} do
      bad_land = %CardDefinition{
        oracle_id: "f8-bad-land",
        name: "Sorcery-Only Land",
        layout: "normal",
        types: [:land],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [:tap],
            effect: {:add_mana, :G, 1, %{only_for: {:type, :sorcery}}}
          }
        ],
        supported?: true
      }

      good_land = %CardDefinition{
        oracle_id: "f8-good-land",
        name: "Creature-Only Land",
        layout: "normal",
        types: [:land],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [:tap],
            effect: {:add_mana, :G, 1, %{only_for: :creature_spell}}
          }
        ],
        supported?: true
      }

      elf = vanilla_creature("f8-elf", "One-Drop Elf", mana_cost: %{G: 1}, mana_value: 1)

      {state, labels} =
        build_state(%{
          alice: %{
            battlefield: [
              %{card_def: bad_land, label: "bad"},
              %{card_def: good_land, label: "good"}
            ],
            hand: [%{card_def: elf, label: "elf"}]
          },
          bob: %{life: 20}
        })

      # Omitted `pay:` under `illegal:` MUST discover `good` can pay for `elf` and FAIL the illegal step!
      assert {:fail, msg} =
               StepExecutor.run_steps(
                 state,
                 [%{"illegal" => %{"cast" => %{"card" => "elf"}}}],
                 labels,
                 card_store: store
               )

      assert msg =~ "illegal step was accepted by engine"
    end
  end

  # --- Finding #9: Interchangeability includes reverse exile links, sourced delayed triggers, pending triggers ---

  describe "Finding #9: Projection and interchangeability include pending triggers, reverse exile links, and sourced delayed triggers" do
    test "two identical unlabeled legendary permanents where one has a pending trigger are NOT interchangeable",
         %{store: store} do
      leg =
        vanilla_creature("f9-leg", "Twin Legend",
          supertypes: [:legendary],
          power: 2,
          toughness: 2
        )

      {state, _labels} =
        build_state(%{
          alice: %{
            battlefield: [
              %{card_def: leg, label: nil},
              %{card_def: leg, label: nil}
            ]
          },
          bob: %{life: 20}
        })

      [oid1, oid2] = state.zones[:battlefield]

      pt = %PendingTrigger{
        id: 1,
        source_object_id: oid1,
        controller_id: :alice,
        ability_id: {:line, 1},
        line: 1,
        event: :enters_battlefield,
        effect: {:change_life, :gain, :controller, 1},
        triggering_event: nil
      }

      dt = %DelayedTrigger{
        id: 1,
        source_object_id: oid1,
        controller_id: :alice,
        event: {:step_begins, :end_step},
        effect: {:change_life, :gain, :controller, 1}
      }

      st_with_pt = %{state | pending_triggers: [pt], delayed_triggers: [dt]}
      view = Preme.Projection.omniscient(st_with_pt)

      assert view.objects[oid1].pending_trigger_refs != []
      assert view.objects[oid2].pending_trigger_refs == []
      assert view.objects[oid1].sourced_delayed_triggers != []
      assert view.objects[oid2].sourced_delayed_triggers == []

      # Passing without an explicit legend_rule choice MUST fail
      # (not silently pick between non-interchangeable objects).
      assert {:fail, msg} =
               StepExecutor.run_steps(st_with_pt, [%{"pass" => "alice"}], %{}, card_store: store)

      assert msg =~ "unanswered" or msg =~ "legend" or msg =~ "keep"
    end
  end

  # --- Finding #10: CR 702.5c multiple enchant abilities ---

  describe "Finding #10: CR 702.5c enforces all enchant abilities on an Aura" do
    test "Aura with two enchant abilities (creature AND artifact) rejects a plain non-artifact creature across cast, ETB, and move" do
      multi_aura = %CardDefinition{
        oracle_id: "f10-aura",
        name: "Dual Enchant Aura",
        layout: "normal",
        mana_cost: %{W: 1},
        mana_value: 1,
        types: [:enchantment],
        subtypes: ["Aura"],
        colors: [:white],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :enchant, filter: {:type, :creature}},
          %{id: {:line, 2}, line: 2, kind: :enchant, filter: {:type, :artifact}}
        ],
        supported?: true
      }

      plain_bear = vanilla_creature("f10-bear", "Plain Bear", types: [:creature])

      artifact_bear =
        vanilla_creature("f10-art-bear", "Artifact Bear", types: [:artifact, :creature])

      {state, labels} =
        build_state(%{
          alice: %{
            battlefield: [
              %{card_def: plain_bear, label: "plain"},
              %{card_def: artifact_bear, label: "art"}
            ],
            hand: [%{card_def: multi_aura, label: "aura"}]
          },
          bob: %{life: 20}
        })

      plain_oid = oid_for(state, labels, "plain")
      art_oid = oid_for(state, labels, "art")
      aura_oid = oid_for(state, labels, "aura")

      # 1. Casting: only artifact_bear is a legal target.
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_targets, options: opts}, _st1, _} =
               Engine.handle_action(state, :alice, {:cast_spell, aura_oid})

      assert opts.legal_targets == [{:object, art_oid}]

      # 2. Non-spell ETB (CR 303.4f): Stage 1 offers ONLY artifact_bear (not plain_bear).
      ev_etb = %Events.MoveZone{
        object_id: aura_oid,
        from: {:hand, :alice},
        to: :battlefield,
        controller_id: :alice
      }

      assert {:choose, :alice, :choose_attach, %{legal_targets: [{:object, ^art_oid}]}, _plan} =
               Replacements.plan_batch(state, [ev_etb])

      # 3. EventPipeline AttachPermanent: moving attachment onto plain_bear is illegal and ignored.
      st_attached = put_in(state.objects[aura_oid].zone, :battlefield)

      st_attached = %{
        st_attached
        | zones: Map.update!(st_attached.zones, :battlefield, &(&1 ++ [aura_oid]))
      }

      st_attached = put_in(st_attached.objects[aura_oid].attached_to, art_oid)

      {:ok, st_after_move, _} =
        EventPipeline.apply_all_and_continue(
          st_attached,
          [%Events.AttachPermanent{object_id: aura_oid, target_id: plain_oid}],
          {__MODULE__, :on_test_done, %{}},
          []
        )

      assert st_after_move.objects[aura_oid].attached_to == art_oid
    end
  end

  # --- Finding #11: Predicate.context_for_object & Triggers predicate context ---

  describe "Finding #11: Predicate context exposes attached_to and combat flags" do
    test "Predicate.context_for_object includes attached_to and LKI attacking?/in_combat?, and Triggers sees :attacking" do
      bear = vanilla_creature("f11-bear", "Bear")
      aura = vanilla_creature("f11-aura", "Aura", types: [:enchantment], subtypes: ["Aura"])

      {state, labels} =
        build_state(%{
          alice: %{
            battlefield: [
              %{card_def: bear, label: "bear"},
              %{card_def: aura, label: "aura"}
            ]
          },
          bob: %{life: 20}
        })

      bear_oid = oid_for(state, labels, "bear")
      aura_oid = oid_for(state, labels, "aura")

      state = put_in(state.objects[aura_oid].attached_to, bear_oid)
      pctx = Predicate.context_for_object(state, state.objects[aura_oid], %{})
      assert pctx.attached_to == bear_oid

      # LKI fallback preserves attacking? and in_combat?
      lki_entry = %LKI{
        object_id: bear_oid,
        zone: :battlefield,
        owner_id: :alice,
        controller_id: :alice,
        timestamp: 1,
        characteristics: Characteristics.get!(state, bear_oid),
        attacking?: true,
        blocking?: false
      }

      lki_pctx = Predicate.context_for_object(state, lki_entry, %{})
      assert lki_pctx.attacking? == true
      assert lki_pctx.in_combat? == true

      # Live trigger scan sees :attacking on an attacking creature.
      watcher =
        vanilla_creature("f11-watcher", "Attack Watcher",
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :triggered,
              event: :becomes_tapped,
              filter: {:predicate, {:and, [:creature, :attacking]}},
              effect: {:change_life, :gain, :controller, 1},
              source_zones: [:battlefield]
            }
          ]
        )

      {tstate, tlabels} =
        build_state(%{
          alice: %{
            battlefield: [
              %{card_def: bear, label: "bear"},
              %{card_def: watcher, label: "watcher"}
            ]
          },
          bob: %{life: 20}
        })

      t_bear = oid_for(tstate, tlabels, "bear")

      combat_state = %{
        tstate
        | combat: %{CombatState.new() | attackers: %{t_bear => {:player, :bob}}}
      }

      ev = %Events.TapPermanent{object_id: t_bear, player_id: :alice, changed?: true}
      {after_collect, _} = Triggers.collect(combat_state, [ev], combat_state)
      assert length(after_collect.pending_triggers) == 1
    end
  end

  # --- Finding #12: VM bind_may_players preserves :may_pay_cost :seq controller & rebinds explicit payer ---

  describe "Finding #12: VM bind_may_players scoping for :may_pay_cost, :sacrifice_by, and :let/:if" do
    test "{:may, :each_player, {:let, ...}} rebinds controller for each player without losing :seq scoping" do
      bear = vanilla_creature("f12-bear", "Bear")

      {state, _labels} =
        build_state(%{
          alice: %{battlefield: [%{card_def: bear, label: "a"}]},
          bob: %{battlefield: [%{card_def: bear, label: "b"}]}
        })

      eff =
        {:may, :each_player,
         {:let_int, :n, 2, {:change_life, :gain, :controller, {:var_int, :n}}}}

      # Alice says yes -> gains 2 life.
      assert {:awaiting_input, :alice, %Prompt{kind: :confirm_may} = pr1, st1, _} =
               VM.run(state, eff, %{controller_id: :alice}, {__MODULE__, :on_test_done, %{}})

      assert {:awaiting_input, :bob, %Prompt{kind: :confirm_may} = pr2, st2, _} =
               Engine.handle_action(st1, :alice, {:respond, pr1.id, true})

      # Bob says yes -> BOB (not Alice!) gains 2 life!
      assert {:ok, st3, _} = Engine.handle_action(st2, :bob, {:respond, pr2.id, true})
      assert st3.players[:alice].life == 22
      assert st3.players[:bob].life == 22
    end

    test "{:may_pay_cost, :controller, ..., {:sacrifice_by, :may_player, ...}} rebinds :may_player even when players == [ctrl]" do
      bear = vanilla_creature("f12-b2", "Bear")

      {state, labels} =
        build_state(%{
          alice: %{battlefield: [%{card_def: bear, label: "a"}]},
          bob: %{life: 20}
        })

      a_oid = oid_for(state, labels, "a")

      eff =
        {:may_pay_cost, :controller, [{:pay_life, 1}],
         %{
           if_paid: {:sacrifice_by, :may_player, {:objects_in, :battlefield, :creature}},
           if_not_paid: :noop
         }}

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_optional_cost} = pr1, st1, _} =
               VM.run(state, eff, %{controller_id: :alice}, {__MODULE__, :on_test_done, %{}})

      assert {:ok, st2, _} =
               Engine.handle_action(st1, :alice, {:respond, pr1.id, %{pay: %{}}})

      assert st2.players[:alice].life == 19
      refute a_oid in st2.zones[:battlefield]
    end
  end

  # --- Finding #13: CR 608.2b short-circuiting, :let_objects illegal var tracking, predicate slots ---

  describe "Finding #13: Eval.eval_bool_checked short-circuiting and illegal-target propagation" do
    test "{:and, [false, <no_info>]} returns {:ok, false} and {:or, [true, <no_info>]} returns {:ok, true}" do
      {state, _} = build_state(%{alice: %{life: 20}, bob: %{life: 20}})
      ctx = %{controller_id: :alice, targets: %{t1: []}, illegal_targets: %{t1: [{:object, 999}]}}
      no_info_cond = {:cmp, :gt, {:object_stat, :power, {:slot, :t1}}, 0}

      assert {:ok, false} = Eval.eval_bool_checked(state, {:and, [false, no_info_cond]}, ctx, %{})
      assert {:ok, true} = Eval.eval_bool_checked(state, {:or, [true, no_info_cond]}, ctx, %{})

      assert :no_information =
               Eval.eval_bool_checked(state, {:and, [true, no_info_cond]}, ctx, %{})
    end

    test ":let_objects from an illegal target slot marks the var illegal so {:count, {:var, k}} returns :no_information" do
      {state, _} = build_state(%{alice: %{life: 20}, bob: %{life: 20}})
      ctx = %{controller_id: :alice, targets: %{t1: []}, illegal_targets: %{t1: [{:object, 999}]}}

      eff =
        {:let_objects, :dead, {:slot, :t1},
         {:if, {:cmp, :eq, {:count, {:var, :dead}}, 0}, {:change_life, :gain, :controller, 5},
          :noop}}

      # Because :dead came from an illegal target slot, {:count, {:var, :dead}} is :no_information
      # and the {:if, ...} branch MUST NOT run!
      assert {:ok, st2, _} = VM.run(state, eff, ctx, {__MODULE__, :on_test_done, %{}})
      assert st2.players[:alice].life == 20
    end

    test "predicate_has_illegal_target_slot? recognizes {:attached_to_slot, id} and {:not_in_slot, id}" do
      ctx = %{controller_id: :alice, targets: %{t1: []}, illegal_targets: %{t1: [{:object, 999}]}}

      assert Eval.illegal_target_subject?(
               {:objects_in, :battlefield, {:attached_to_slot, :t1}},
               ctx
             )

      assert Eval.illegal_target_subject?({:objects_in, :battlefield, {:not_in_slot, :t1}}, ctx)
    end
  end

  # --- Finding #14 item 1: CR 115.7d–e undivided multi-target retarget order ---

  describe "Finding #14 item 1: CR 115.7d-e undivided multi-target retarget ignores list order" do
    test "validate_changed_targets accepts reordered unchanged target on undivided 2-target slot" do
      hexproof_bear =
        vanilla_creature("f14-hex", "Hexproof Bear",
          abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keyword: :hexproof}]
        )

      bear = vanilla_creature("f14-bear", "Bear")

      {state, labels} =
        build_state(%{
          alice: %{life: 20},
          bob: %{
            battlefield: [
              %{card_def: hexproof_bear, label: "a"},
              %{card_def: bear, label: "b"},
              %{card_def: bear, label: "c"}
            ]
          }
        })

      a = {:object, oid_for(state, labels, "a")}
      b = {:object, oid_for(state, labels, "b")}
      c = {:object, oid_for(state, labels, "c")}

      spec = %TargetSpec{id: :t1, filter: :creature, count: 2}
      ctx = %{controller_id: :alice, source_object_id: nil}

      # Original targets [a, b]; a now has hexproof (illegal), while b and c are legal.
      # Keeping a unchanged and changing b -> c in order [c, a] is legal under CR 115.7d-e!
      assert :ok = Targeting.validate_changed_targets(state, spec, [c, a], [a, b], ctx)
    end
  end

  # --- Finding #15: Surviving prompt refresh on other player's concession ---

  describe "Finding #15: surviving prompt refreshes when another player concedes" do
    test "CR 800.4e: conceding blocker owner refreshes :assign_combat_damage and auto-resolves when blockers leave" do
      atk = vanilla_creature("f15-atk", "Big Attacker", power: 4, toughness: 4)
      blk = vanilla_creature("f15-blk", "Blocker", power: 1, toughness: 2)

      {state, labels} =
        build_state(
          three_players(%{
            alice: %{battlefield: [%{card_def: atk, label: "atk"}]},
            bob: %{
              battlefield: [
                %{card_def: blk, label: "b1"},
                %{card_def: blk, label: "b2"}
              ]
            }
          }),
          turn_order: [:alice, :bob, :carol],
          step: :combat_damage
        )

      atk_oid = oid_for(state, labels, "atk")
      b1_oid = oid_for(state, labels, "b1")
      b2_oid = oid_for(state, labels, "b2")

      combat = %CombatState{
        attackers: %{atk_oid => {:player, :bob}},
        attacker_defenders: %{atk_oid => :bob},
        blocked_attackers: MapSet.new([atk_oid]),
        blockers: %{b1_oid => [atk_oid], b2_oid => [atk_oid]},
        blocked_by: %{atk_oid => [b1_oid, b2_oid]}
      }

      st0 = %{state | combat: combat, phase: :combat, step: :combat_damage}

      # Combat damage step prompts Alice to assign 4 damage among Bob's two blockers.
      assert {:awaiting_input, :alice, %Prompt{kind: :assign_combat_damage}, st1, _} =
               Combat.enter_combat_damage(st0, [])

      # Bob concedes while Alice holds :assign_combat_damage -> blockers leave the game,
      # prompt MUST NOT stay wedged referencing ceased blockers!
      assert {:ok, st2, _} = Engine.handle_action(st1, :bob, :concede)
      assert st2.status == :in_progress
      assert st2.pending_prompt == nil
    end
  end

  # --- Finding #16: Matcher anaphora ambiguity and antecedent restrictions ---

  describe "Finding #16: Matcher anaphora guards" do
    test "rejects :that_card on :enters_battlefield, :it after object-introducing cost without prior :self, and :that_player on bare :attacks",
         %{lib: lib} do
      etb_card = %NormalizedAbility{
        line: 1,
        raw: "Whenever a creature enters, exile that card.",
        text: "Whenever a creature enters, exile that card."
      }

      assert :nomatch = Matcher.match(lib, etb_card)

      cost_it = %NormalizedAbility{
        line: 1,
        raw: "{T}, Sacrifice another creature: Tap it.",
        text: "{T}, Sacrifice another creature: Tap it."
      }

      assert :nomatch = Matcher.match(lib, cost_it)

      bare_attack_that_player = %NormalizedAbility{
        line: 1,
        raw: "Whenever ~ attacks, that player loses 1 life.",
        text: "Whenever {SELF} attacks, that player loses 1 life."
      }

      assert :nomatch = Matcher.match(lib, bare_attack_that_player)

      any_target_it = %NormalizedAbility{
        line: 1,
        raw: "~ deals 1 damage to any target. Tap it.",
        text: "{SELF} deals 1 damage to any target. Tap it."
      }

      assert :nomatch = Matcher.match(lib, any_target_it)
    end
  end

  # --- Finding #17: Whole-ability static_group stamping & delayed/reflexive ambiguity ---

  describe "Finding #17: Matcher stamps whole-ability static_group children with :id and :line" do
    test "every static inside a compiled :static_group has :id and :line", %{store: store} do
      groups =
        store.by_oracle_id
        |> Map.values()
        |> Enum.flat_map(& &1.abilities)
        |> Enum.filter(&(&1.kind == :static_group))

      assert groups != []

      for grp <- groups, s <- grp.statics do
        assert Map.has_key?(s, :id)
        assert Map.has_key?(s, :line)
        assert s.line == grp.line
      end
    end
  end

  # --- Finding #18: IR.Validator catches invalid nested scopes and malformed shapes cleanly ---

  describe "Finding #18: IR.Validator catches nested scope violations and malformed shapes" do
    test "rejects dynamic P/T and :chosen_opponent in on_spend_effect, and :chosen_opponent in move_zone.effects" do
      bad_on_spend = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [:tap],
        effect:
          {:add_mana_tracked, :G, 1,
           %{
             on_spend_effect: %{
               duration: :permanent,
               modifications: [{:layer2, {:set_controller, :chosen_opponent}}]
             }
           }}
      }

      assert {:error, _} = Validator.validate_ability(bad_on_spend)

      bad_on_spend_pt = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [:tap],
        effect:
          {:add_mana_tracked, :G, 1,
           %{
             on_spend_effect: %{
               duration: :permanent,
               modifications: [
                 {:layer7c, {:add_pt_dynamic, {:count, {:objects_in, :battlefield, :land}}, 0}}
               ]
             }
           }}
      }

      assert {:error, _} = Validator.validate_ability(bad_on_spend_pt)

      bad_move_zone = %{
        id: {:line, 1},
        line: 1,
        kind: :spell_effect,
        effect:
          {:move_zone, :self, :battlefield,
           %{
             effects: [
               %{
                 duration: :permanent,
                 modifications: [{:layer2, {:set_controller, :chosen_opponent}}]
               }
             ]
           }}
      }

      assert {:error, _} = Validator.validate_ability(bad_move_zone)
    end

    test "rejects :triggering_player inside deferred rule/keyword predicates and returns {:error, _} on malformed shapes" do
      bad_hexproof = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: {:damage, {:combat, :player}},
        filter: :self,
        effect:
          {:register_effect, :continuous,
           %{
             duration: :until_end_of_turn,
             target: :self,
             modifications: [
               {:layer6, {:grant_keyword, {:hexproof_from, {:controller, :triggering_player}}}}
             ]
           }}
      }

      assert {:error, _} = Validator.validate_ability(bad_hexproof)

      bad_trigger_event = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :not_a_real_event,
        filter: :self,
        condition: :controller_turn?,
        effect: :noop
      }

      assert {:error, _} = Validator.validate_ability(bad_trigger_event)

      bad_struct_mana = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [:tap],
        effect: {:add_mana_tracked, MapSet.new([:G]), 1, %{}}
      }

      assert {:error, _} = Validator.validate_ability(bad_struct_mana)
    end
  end

  # --- Finding #19: Emblem subtypes & emblem ability restrictions ---

  describe "Finding #19: Emblem subtypes (CR 114.3) and emblem ability validation" do
    test "CardLoader gives emblems empty subtypes and Slots rejects permanent-only abilities on emblems" do
      raw_emblem = %{
        "oracle_id" => "f19-emblem",
        "name" => "Test Planeswalker Emblem",
        "layout" => "emblem",
        "type_line" => "Emblem — Test",
        "oracle_text" => "Creatures you control get +1/+1."
      }

      defn = CardLoader.parse_card(raw_emblem)
      assert defn.types == []
      assert defn.subtypes == []

      assert {:error, _} = Slots.parse_value(:quoted_ability, "{T}: Draw a card.", %{})

      assert {:error, _} =
               Slots.parse_value(:quoted_ability, "Enchanted creature gets +1/+1.", %{})
    end
  end

  # --- Finding #20: Normalizer punctuation card names and self_granting_clauses? ---

  describe "Finding #20: Normalizer punctuation names and self_granting_clauses? tightening" do
    test "replaces card names ending in punctuation and does not mis-rewrite possessive/coordinated/other-object grants" do
      assert [%{text: "{SELF} deals 2 damage to any target."}] =
               Normalizer.normalize("Boom! deals 2 damage to any target.", %{name: "Boom!"})

      # Must NOT mis-rewrite "{SELF}'s controller gains \"...\""
      assert [%{text: "{SELF}'s controller gains \"Draw a card.\""}] =
               Normalizer.normalize("Relic's controller gains \"Draw a card.\"", %{name: "Relic"})

      # Must NOT mis-rewrite "{SELF} and creatures you control gain \"...\""
      assert [%{text: text_coord}] =
               Normalizer.normalize(
                 "Relic and creatures you control gain \"{T}: Add {G}.\"",
                 %{name: "Relic"}
               )

      refute text_coord =~ "{SELF} gains"
    end
  end

  # --- Finding #21: VM departed-controller guards & non-reversible propagation ---

  describe "Finding #21: VM skips mana/delayed/reflexive triggers for departed players" do
    test "departed controller does not receive mana or register delayed triggers" do
      {state, _} = build_state(%{alice: %{life: 20}, bob: %{life: 20}})
      departed = update_in(state.players[:alice], &%{&1 | lost?: true})

      assert {:ok, st1, _} =
               VM.run(
                 departed,
                 {:add_mana, :G, 2},
                 %{controller_id: :alice},
                 {__MODULE__, :on_test_done, %{}}
               )

      assert ManaPool.non_zero_map(st1.players[:alice].mana_pool) == %{}

      dt_op =
        {:create_delayed_trigger,
         %{event: {:step_begins, :end_step}, effect: {:change_life, :gain, :controller, 1}}}

      assert {:ok, st2, _} =
               VM.run(departed, dt_op, %{controller_id: :alice}, {__MODULE__, :on_test_done, %{}})

      assert st2.delayed_triggers == []
    end
  end

  # --- Finding #22: Strict Expectations/Preflight/Setup validation ---

  describe "Finding #22: Expectations, Preflight, and Setup reject malformed inputs" do
    test "Expectations rejects non-list subtypes.includes/excludes", %{store: store} do
      scenario = %{
        "setup" => %{
          "alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}
        }
      }

      assert {:ok, state, labels} = Setup.build(scenario, store)

      assert {:fail, _} =
               Expectations.check(
                 state,
                 %{"cub" => %{"subtypes" => %{"includes" => nil}}},
                 labels,
                 %{}
               )

      assert {:fail, _} =
               Expectations.check(
                 state,
                 %{"cub" => %{"subtypes" => %{"excludes" => "Bear"}}},
                 labels,
                 %{}
               )
    end

    test "Preflight rejects invalid seed, non-int life, zero counter counts, and unknown zone exclude refs",
         %{store: store} do
      assert {:blocked, _} =
               Preflight.check(%{"seed" => nil, "setup" => %{}, "steps" => []}, store)

      assert {:blocked, _} =
               Preflight.check(
                 %{"setup" => %{"alice" => %{"life" => "20"}}, "steps" => []},
                 store
               )

      assert {:blocked, _} =
               Preflight.check(
                 %{"setup" => %{"alice" => %{"counters" => %{"poison" => 0}}}, "steps" => []},
                 store
               )

      assert {:blocked, _} =
               Preflight.check(
                 %{
                   "setup" => %{
                     "alice" => %{
                       "battlefield" => [
                         %{"cub" => %{"card" => "Bear Cub", "counters" => %{"+1/+1" => 0}}}
                       ]
                     }
                   },
                   "steps" => []
                 },
                 store
               )

      assert {:blocked, _} =
               Preflight.check(
                 %{
                   "setup" => %{},
                   "steps" => [
                     %{
                       "expect" => %{
                         "alice" => %{"hand" => %{"excludes" => ["Totally Unknown Ref"]}}
                       }
                     }
                   ]
                 },
                 store
               )
    end

    test "Setup rejects 0 non-loyalty counter count", %{store: store} do
      scenario = %{
        "setup" => %{
          "alice" => %{
            "battlefield" => [
              %{"cub" => %{"card" => "Bear Cub", "counters" => %{"+1/+1" => 0}}}
            ]
          }
        }
      }

      assert {:error, {:invalid_counter_count, "+1/+1", 0}} = Setup.build(scenario, store)
    end
  end

  # --- Finding #23: Eval follows env[:"$moved_objects"] for info & LKI in count_distinct ---

  describe "Finding #23: Eval follows same-effect zone moves (CR 400.7j) and reads LKI in count_distinct" do
    test "resolve_objects_for_info follows env[:\"$moved_objects\"] and count_distinct reads LKI" do
      bear = vanilla_creature("f23-bear", "Bear", mana_value: 2, power: 3, toughness: 3)

      {state, labels} =
        build_state(%{alice: %{battlefield: [%{card_def: bear, label: "b"}]}, bob: %{life: 20}})

      old_oid = oid_for(state, labels, "b")

      new_oid = old_oid + 100
      moved_obj = %{state.objects[old_oid] | object_id: new_oid, zone: :exile}

      moved_state = %{
        state
        | objects: state.objects |> Map.delete(old_oid) |> Map.put(new_oid, moved_obj),
          zones: %{state.zones | battlefield: [], exile: [new_oid]}
      }

      env = %{:"$moved_objects" => %{old_oid => new_oid}}
      ctx = %{controller_id: :alice, targets: %{t1: [{:object, old_oid}]}}

      # CR 400.7j: reading mana_value of {:slot, :t1} follows old_oid -> new_oid via env!
      assert Eval.eval_int(moved_state, {:object_stat, :mana_value, {:slot, :t1}}, ctx, env) == 2

      # {:count_distinct, :mana_value, :sacrificed_cost_object} reads LKI for a departed object!
      lki_state = %{
        state
        | objects: Map.delete(state.objects, old_oid),
          lki: %{
            old_oid => %LKI{
              object_id: old_oid,
              zone: :battlefield,
              owner_id: :alice,
              controller_id: :alice,
              timestamp: 1,
              characteristics: Characteristics.get!(state, old_oid)
            }
          }
      }

      sac_ctx = %{controller_id: :alice, sacrificed_cost_objects: [old_oid]}

      assert Eval.eval_int(
               lki_state,
               {:count_distinct, :mana_value, :sacrificed_cost_object},
               sac_ctx,
               %{}
             ) == 1
    end
  end

  # --- Finding #24: Modal target budget, CreatureTypes apostrophe, ManaCost.parse/has_x? ---

  describe "Finding #24: Minor validator, parser, and typespec hardening" do
    test "Validator rejects modal ability exceeding 4 cumulative target slots and ModeSpec raises on overflow" do
      mk_mode = fn id ->
        %ModeSpec{
          id: id,
          label: "mode #{id}",
          effect: {:tap, {:slot, :t1}},
          targets: [%TargetSpec{id: :t1, filter: :creature, count: 1}]
        }
      end

      ab = %{
        id: {:line, 1},
        line: 1,
        kind: :spell_effect,
        modes: Enum.map(1..5, mk_mode),
        mode_count: {:exact, 5}
      }

      assert {:error, _} = Validator.validate_ability(ab)

      assert_raise ArgumentError, ~r/exceeds maximum slot pool/, fn ->
        ModeSpec.compile_chosen(ab.modes, [1, 2, 3, 4, 5])
      end
    end

    test "CreatureTypes canonicalizes curly apostrophe and rejects duplicate C'tan / C’tan" do
      assert {:ok, ["C'tan"]} = CreatureTypes.parse_list("C’tan")
      assert {:error, _} = CreatureTypes.parse_list("C'tan C’tan")
    end

    test "ManaCost.parse rejects {+3} and {01}, and has_x? requires integer X" do
      assert {:error, _} = ManaCost.parse("{+3}")
      assert {:error, _} = ManaCost.parse("{01}")
      assert {:ok, %{}} = ManaCost.parse("{0}")
      assert ManaCost.has_x?(%{X: nil}) == false
      assert ManaCost.has_x?(%{X: 1}) == true
    end
  end
end
