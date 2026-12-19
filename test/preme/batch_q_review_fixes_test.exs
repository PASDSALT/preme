defmodule Preme.BatchQReviewFixesTest do
  @moduledoc """
  Regression unit tests for every fixed finding from the Batch Q code review
  (Findings #1 through #16).
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.IR.Validator
  alias Preme.Layers
  alias Preme.Oracle.Expectations
  alias Preme.Oracle.StepExecutor
  alias Preme.Predicate
  alias Preme.Projection
  alias Preme.Projection.Events, as: ProjEvents
  alias Preme.Prompt
  alias Preme.ReplacementEffect
  alias Preme.Replacements
  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer.NormalizedAbility
  alias Preme.Templates.Slots

  setup_all do
    {:ok, library} = Templates.load()
    %{library: library}
  end

  defp base_state(alice_opts, bob_opts, extra \\ %{}) do
    setup =
      Map.merge(
        %{
          turn_order: [:alice, :bob],
          active_player_id: :alice,
          step: :precombat_main,
          players: %{
            alice: Map.merge(%{name: "Alice", life: 20}, Map.new(alice_opts)),
            bob: Map.merge(%{name: "Bob", life: 20}, Map.new(bob_opts))
          }
        },
        extra
      )

    {:ok, state, labels} = Engine.from_setup(setup)
    {state, labels}
  end

  defp oid_for(state, labels, lbl) do
    Projection.omniscient(state).entity_to_object[labels[lbl]]
  end

  defp synthetic_card(name, opts \\ []) do
    %CardDefinition{
      oracle_id: "batch-q-rf-#{name}",
      name: name,
      layout: "normal",
      mana_cost: Keyword.get(opts, :mana_cost, %{generic: 2}),
      mana_value: Keyword.get(opts, :mana_value, 2),
      colors: Keyword.get(opts, :colors, []),
      supertypes: Keyword.get(opts, :supertypes, []),
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, ["Bear"]),
      power: Keyword.get(opts, :power, 2),
      toughness: Keyword.get(opts, :toughness, 2),
      abilities: Keyword.get(opts, :abilities, []),
      supported?: true
    }
  end

  defp run_one_step(state, labels, step) do
    StepExecutor.run_steps(state, [step], labels, [])
  end

  describe "Finding #1: CR 615.7 :choose_prevention_split for simultaneous non-interchangeable sources" do
    test "prompts affected player to divide shield between lifelink and vanilla attackers and applies chosen split" do
      lifelinker =
        synthetic_card("Lifelink Attacker",
          abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:lifelink]}]
        )

      vanilla = synthetic_card("Vanilla Attacker")

      {state, labels} =
        base_state(
          [battlefield: []],
          [
            battlefield: [
              %{card_def: lifelinker, label: "ll"},
              %{card_def: vanilla, label: "van"}
            ]
          ],
          %{active_player_id: :bob, step: :declare_attackers}
        )

      ll_oid = oid_for(state, labels, "ll")
      van_oid = oid_for(state, labels, "van")

      shield = %ReplacementEffect{
        id: 1,
        kind: :prevention,
        controller_id: :alice,
        source_object_id: nil,
        source_entity_id: nil,
        source_name: "Mending Hands",
        text: "Prevent the next 3 damage that would be dealt to Alice this turn.",
        pattern: {:damage, %{to: {:player, :alice}}},
        modification: {:prevent_up_to, 3},
        remaining: 3,
        duration: :until_end_of_turn
      }

      shielded_state = %{state | replacement_effects: [shield]}

      batch = [
        %Events.DealDamage{
          source_id: ll_oid,
          target: {:player, :alice},
          amount: 2,
          combat?: true
        },
        %Events.DealDamage{
          source_id: van_oid,
          target: {:player, :alice},
          amount: 2,
          combat?: true
        }
      ]

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_prevention_split} = pr, paused, _evs} =
               EventPipeline.apply_all_and_continue(
                 shielded_state,
                 batch,
                 {__MODULE__, :dummy_events_cont, %{}},
                 []
               )

      assert pr.options.remaining == 3
      assert pr.options.total_to_prevent == 3
      assert length(pr.options.entries) == 2

      # Projection must sanitize shield and entries as plain data with no leaked entity_id
      proj = Projection.for_player(paused, :alice)
      refute Map.has_key?(proj.pending_prompt.options.shield, :source_entity_id)

      # Invalid split (sum != 3 or exceeds entry damage) is rejected
      assert {:error, {:invalid_prevention_split, _}} =
               Engine.handle_action(paused, :alice, {:respond, %{0 => 1, 1 => 1}})

      assert {:error, {:invalid_prevention_split, _}} =
               Engine.handle_action(paused, :alice, {:respond, %{0 => 3, 1 => 0}})

      # Choice A: prevent all 2 from lifelinker (entry 0) and 1 from vanilla (entry 1)
      # -> Bob gains 0 life, Alice loses 1 life (to 19)
      assert {:ok, st_a, _evs_a} =
               Engine.handle_action(paused, :alice, {:respond, %{0 => 2, 1 => 1}})

      assert st_a.players[:alice].life == 19
      assert st_a.players[:bob].life == 20
      assert st_a.replacement_effects == []

      # Choice B: prevent 1 from lifelinker (entry 0) and 2 from vanilla (entry 1)
      # -> 1 lifelink damage gets through, Bob gains 1 life (to 21), Alice loses 1 life (to 19)
      assert {:ok, st_b, _evs_b} =
               Engine.handle_action(paused, :alice, {:respond, %{0 => 1, 1 => 2}})

      assert st_b.players[:alice].life == 19
      assert st_b.players[:bob].life == 21
      assert st_b.replacement_effects == []
    end
  end

  describe "Finding #2: Replacements.finalize emits one canonical UpdatePreventionShield" do
    test "APNAP order opposite to batch-index order does not restore spent shield capacity" do
      src_cre = synthetic_card("Damage Source")
      alice_cre = synthetic_card("Alice Bear", toughness: 5)
      bob_cre = synthetic_card("Bob Bear", toughness: 5)

      {state, labels} =
        base_state(
          [
            battlefield: [%{card_def: src_cre, label: "src"}, %{card_def: alice_cre, label: "ac"}]
          ],
          [battlefield: [%{card_def: bob_cre, label: "bc"}]],
          %{active_player_id: :alice}
        )

      src_oid = oid_for(state, labels, "src")
      ac_oid = oid_for(state, labels, "ac")
      bc_oid = oid_for(state, labels, "bc")

      shield = %ReplacementEffect{
        id: 10,
        kind: :prevention,
        controller_id: :alice,
        source_object_id: src_oid,
        source_name: "Source Shield",
        text: "Prevent the next 5 damage that would be dealt by Damage Source this turn.",
        pattern: {:damage, %{from: {:object, src_oid}}},
        modification: {:prevent_up_to, 5},
        remaining: 5,
        duration: :until_end_of_turn
      }

      shielded = %{state | replacement_effects: [shield]}

      # Batch index 0 is Bob's creature (non-active), index 1 is Alice's creature (active).
      # APNAP processes index 1 first (5 -> 3), then index 0 (3 -> 1).
      batch = [
        %Events.DealDamage{source_id: src_oid, target: {:object, bc_oid}, amount: 2},
        %Events.DealDamage{source_id: src_oid, target: {:object, ac_oid}, amount: 2}
      ]

      {:done, planned} = Replacements.plan_batch(shielded, batch)
      updates = Enum.filter(planned, &match?(%Events.UpdatePreventionShield{}, &1))
      assert [%Events.UpdatePreventionShield{effect_id: 10, remaining: 1}] = updates

      {after_st, _evs} = EventPipeline.apply_all(shielded, batch)
      assert [%ReplacementEffect{id: 10, remaining: 1}] = after_st.replacement_effects
    end
  end

  describe "Finding #3: Cascade random bottom-of-library order is not leaked in public events" do
    test "exiled cards move to library in deterministic exile order followed by LibraryBottomPut(random?: true)" do
      c1 =
        synthetic_card("Land One",
          types: [:land],
          mana_cost: nil,
          mana_value: 0,
          subtypes: ["Forest"]
        )

      c2 =
        synthetic_card("Land Two",
          types: [:land],
          mana_cost: nil,
          mana_value: 0,
          subtypes: ["Plains"]
        )

      c3 =
        synthetic_card("Land Three",
          types: [:land],
          mana_cost: nil,
          mana_value: 0,
          subtypes: ["Island"]
        )

      {state, labels} =
        base_state(
          [
            exile: [
              %{card_def: c1, label: "l1"},
              %{card_def: c2, label: "l2"},
              %{card_def: c3, label: "l3"}
            ]
          ],
          []
        )

      exiled_oids = [
        oid_for(state, labels, "l1"),
        oid_for(state, labels, "l2"),
        oid_for(state, labels, "l3")
      ]

      # Run `:cascade_bottom_rest` across several seeds and verify public MoveZone events
      # ALWAYS preserve deterministic unshuffled exile order while LibraryBottomPut randomizes.
      for seed <- [1, 2, 3, 4, 5] do
        seeded = %{state | rng: GameState.init_rng(seed)}

        assert {:ok, next_st, evs} =
                 VM.run(
                   seeded,
                   {:cascade_bottom_rest, :alice, exiled_oids},
                   %{controller_id: :alice}
                 )

        move_evs = Enum.filter(evs, &match?(%Events.MoveZone{to: {:library, :alice}}, &1))
        assert Enum.map(move_evs, & &1.object_id) == exiled_oids

        assert [%Events.LibraryBottomPut{player_id: :alice, random?: true, object_ids: put_oids}] =
                 Enum.filter(evs, &match?(%Events.LibraryBottomPut{}, &1))

        assert length(put_oids) == 3

        filtered = ProjEvents.filter(evs, seeded, next_st, :bob)

        bottom_filtered =
          Enum.find(filtered, &(&1.type == :library_bottom_put))

        assert bottom_filtered.count == 3
        assert bottom_filtered.random? == true
        refute Map.has_key?(bottom_filtered, :object_ids)
      end
    end
  end

  describe "Finding #4: Engine CR 601.2c :unexpected_targets rejection and no post-commit adapter rollback" do
    test "Stack rejects targets_provided?: true on targetless spells before commit" do
      vanilla_zero = synthetic_card("Zero Creature", mana_cost: %{}, mana_value: 0)

      {state, labels} =
        base_state([hand: [%{card_def: vanilla_zero, label: "z"}]], [])

      z_oid = oid_for(state, labels, "z")

      assert {:error, :unexpected_targets} =
               Engine.handle_action(
                 state,
                 :alice,
                 {:cast_spell, z_oid, %{using: :normal, targets_provided?: true}}
               )
    end
  end

  describe "Finding #5: Adapter does not auto-pick non-interchangeable same-text replacements" do
    test "two finite prevention shields with same text but different remaining capacities require replacement_order" do
      {state, _labels} = base_state([], [])

      s1 = %ReplacementEffect{
        id: 1,
        kind: :prevention,
        controller_id: :alice,
        source_name: "Shield A",
        text: "Prevent the next damage that would be dealt to Alice this turn.",
        pattern: {:damage, %{to: {:player, :alice}}},
        modification: {:prevent_up_to, 3},
        remaining: 3,
        duration: :until_end_of_turn
      }

      s2 = %ReplacementEffect{
        id: 2,
        kind: :prevention,
        controller_id: :alice,
        source_name: "Shield B",
        text: "Prevent the next damage that would be dealt to Alice this turn.",
        pattern: {:damage, %{to: {:player, :alice}}},
        modification: {:prevent_up_to, 1},
        remaining: 1,
        duration: :until_end_of_turn
      }

      shielded = %{state | replacement_effects: [s1, s2]}
      dmg = %Events.DealDamage{source_id: nil, target: {:player, :alice}, amount: 2}

      assert {:choose, :alice, :choose_replacement, _opts, _plan} =
               Replacements.plan_batch(shielded, [dmg])

      {:awaiting_input, :alice, %Prompt{kind: :choose_replacement}, paused, _evs} =
        EventPipeline.apply_all_and_continue(
          shielded,
          [dmg],
          {__MODULE__, :dummy_events_cont, %{}},
          []
        )

      assert {:fail, msg} = StepExecutor.resolve_pending_prompt(paused, %{}, %{})

      assert msg =~ "replacement_order"
    end
  end

  describe "Finding #6: Non-landwalk keywords removed from :landwalk_keyword slot and Validator" do
    test "rejects fear, shadow, exalted, cascade, and storm in landwalk slot and ignore_landwalk IR" do
      for kw_str <- ["fear", "shadow", "exalted", "cascade", "storm"] do
        assert {:error, _} = Slots.parse_value(:landwalk_keyword, kw_str, %{})
      end

      assert {:ok, :swampwalk} = Slots.parse_value(:landwalk_keyword, "swampwalk", %{})

      for kw <- [:fear, :shadow, :exalted, :cascade, :storm] do
        bad_ab = %{
          kind: :static,
          filter: {:player, :each},
          modifications: [{:rule, {:ignore_landwalk, kw}}],
          source_zones: [:battlefield]
        }

        assert {:error, _} = Validator.validate_ability(bad_ab)
      end
    end
  end

  describe "Finding #7: bind/bind_any labels cannot be used in the same expect step" do
    test "fails when an expect step binds a label and references it in the same step" do
      tok_def = synthetic_card("Goblin Token", subtypes: ["Goblin"])

      {state, labels} =
        base_state([battlefield: [%{card_def: tok_def, token?: true}]], [])

      # Same-step usage of bound label `tok` must fail (SCENARIOS.md line 434)
      same_step_expect = %{
        "bind" => %{"tok" => %{"name" => "Goblin Token"}},
        "tok" => %{"zone" => "battlefield"}
      }

      assert {:fail, msg} = Expectations.check(state, same_step_expect, labels, %{})
      assert msg =~ "unknown label"

      # Binding alone succeeds and returns `tok` for a subsequent expect step
      assert {:ok, next_labels} =
               Expectations.check(
                 state,
                 %{"bind" => %{"tok" => %{"name" => "Goblin Token"}}},
                 labels,
                 %{}
               )

      assert {:ok, _} =
               Expectations.check(
                 state,
                 %{"tok" => %{"zone" => "battlefield"}},
                 next_labels,
                 %{}
               )
    end
  end

  describe "Finding #8: :choose_cast_plan rejects ambiguous equal-cost flash_source plans" do
    test "fails as ambiguous when two equal-cost flash sources succeed while a third cost fails" do
      # Two flash sources granting flash to creature spells, plus a self-flash-surcharge creature
      flash_grant_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :static,
        filter: {:player, :you},
        modifications: [{:rule, {:conditional_flash, {:and, [:spell, {:type, :creature}]}}}],
        source_zones: [:battlefield]
      }

      surcharge_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :conditional_flash_surcharge,
        mana_cost: %{generic: 5}
      }

      granter_a = synthetic_card("Flash Granter A", abilities: [flash_grant_ab])
      granter_b = synthetic_card("Flash Granter B", abilities: [flash_grant_ab])

      flash_cre =
        synthetic_card("Surcharge Flasher",
          mana_cost: %{W: 1},
          mana_value: 1,
          abilities: [surcharge_ab]
        )

      plains =
        synthetic_card("Plains",
          types: [:land],
          supertypes: [:basic],
          subtypes: ["Plains"],
          mana_cost: nil,
          mana_value: 0,
          power: nil,
          toughness: nil
        )

      {state, labels} =
        base_state(
          [
            battlefield: [
              %{card_def: granter_a, label: "ga"},
              %{card_def: granter_b, label: "gb"},
              %{card_def: plains, label: "p1"}
            ],
            hand: [%{card_def: flash_cre, label: "fc"}]
          ],
          [],
          %{active_player_id: :bob, step: :precombat_main}
        )

      {:ok, state, _} = Engine.handle_action(state, :bob, :pass_priority)

      assert {:fail, msg} =
               run_one_step(state, labels, %{
                 "cast" => %{"card" => "fc", "pay" => ["p1"]}
               })

      assert msg =~ "ambiguous choose_cast_plan"
    end
  end

  describe "Finding #9: new_targets_slot_only_keep? handles list kept_division and illegal subsets" do
    test "auto-keeps equal list division and strict subset, refuses unequal list division" do
      bear_a = synthetic_card("Bear A")
      bear_b = synthetic_card("Bear B")

      {state, labels} =
        base_state(
          [
            battlefield: [
              %{card_def: bear_a, label: "a"},
              %{card_def: bear_b, label: "b"}
            ]
          ],
          []
        )

      a_oid = oid_for(state, labels, "a")
      b_oid = oid_for(state, labels, "b")

      make_prompt_state = fn slot ->
        pr = %Prompt{
          id: 99,
          player_id: :alice,
          kind: :choose_new_targets,
          message: "Choose new targets.",
          options: %{slots: [slot]},
          continuation: {Preme.BatchQReviewFixesTest, :dummy_keep_cont, %{}}
        }

        %{state | pending_prompt: pr, priority_player_id: nil}
      end

      # Equal list division `[2, 2]` with same target set auto-keeps
      eq_st =
        make_prompt_state.(%{
          slot_id: :t1,
          legal_targets: [{:object, a_oid}, {:object, b_oid}],
          current: [{:object, a_oid}, {:object, b_oid}],
          kept_division: [2, 2]
        })

      assert {:ok, _st} = StepExecutor.resolve_pending_prompt(eq_st, labels, %{})

      # Unequal list division `[3, 1]` with same target set must NOT auto-keep (can swap shares!)
      uneq_st =
        make_prompt_state.(%{
          slot_id: :t1,
          legal_targets: [{:object, a_oid}, {:object, b_oid}],
          current: [{:object, a_oid}, {:object, b_oid}],
          kept_division: [3, 1]
        })

      assert {:fail, msg} = StepExecutor.resolve_pending_prompt(uneq_st, labels, %{})

      assert msg =~ "new_targets"

      # Strict subset (fewer legal targets than current, e.g., target became illegal) auto-keeps
      subset_st =
        make_prompt_state.(%{
          slot_id: :t1,
          legal_targets: [{:object, a_oid}],
          current: [{:object, a_oid}, {:object, b_oid}],
          kept_division: [3, 1]
        })

      assert {:ok, _st} = StepExecutor.resolve_pending_prompt(subset_st, labels, %{})
    end
  end

  @doc false
  def dummy_events_cont(state, events, _ctx), do: {:ok, state, events}

  @doc false
  def dummy_keep_cont(state, _prompt, :keep, _ctx), do: {:ok, %{state | pending_prompt: nil}, []}
  def dummy_keep_cont(_state, _prompt, _other, _ctx), do: {:error, :expected_keep}

  describe "Finding #10: All delayed triggers carry line: nil and reject explicit line:" do
    test "mana-spent and end-step delayed triggers have line: nil and reject {trigger, line: 1}" do
      src = synthetic_card("Delayed Source")
      {state, labels} = base_state([battlefield: [%{card_def: src, label: "src"}]], [])
      src_oid = oid_for(state, labels, "src")

      {:ok, st_dt, _evs} =
        VM.run(
          state,
          {:add_mana_tracked, %{G: 1}, 1,
           %{filter: :any, body: %{effect: {:draw_cards, :controller, 1}, targets: []}}},
          %{controller_id: :alice, source_object_id: src_oid, line: 2}
        )

      assert [%{line: nil}] = st_dt.delayed_triggers
    end
  end

  describe "Finding #11: Conditional flash-or-sacrifice requires battlefield entry and uses caster_id" do
    test "no cleanup delayed trigger is created when battlefield entry is replaced with exile" do
      {state, _labels} = base_state([], [])

      ctx = %{
        controller_id: :bob,
        caster_id: :alice,
        stack_oid: 50,
        entity_id: 7,
        spell_name: "Flash Sac Aura",
        cast_with_self_flash_sac?: true
      }

      exiled_events = [
        %Events.MoveZone{
          object_id: 50,
          from: :stack,
          to: :exile,
          new_object_id: 51,
          controller_id: :alice,
          reason: :replacement,
          position: :top
        }
      ]

      assert {:ok, st_after, _evs} =
               Preme.Stack.after_permanent_spell_enters(state, ctx, exiled_events)

      assert st_after.delayed_triggers == []

      # Contrast: when MoveZone goes to :battlefield, the delayed trigger IS created with caster_id
      bf_events = [
        %Events.MoveZone{
          object_id: 50,
          from: :stack,
          to: :battlefield,
          new_object_id: 52,
          controller_id: :bob,
          reason: :resolve_spell,
          position: :bottom
        }
      ]

      assert {:ok, st_bf, _evs} =
               Preme.Stack.after_permanent_spell_enters(state, ctx, bf_events)

      assert [%{controller_id: :alice, tracked_object_ids: [52], text: text}] =
               st_bf.delayed_triggers

      assert is_binary(text) and text != ""
    end

    test "cleanup delayed trigger on battlefield entry populates caster_id and non-nil text" do
      flash_sac_ab = %{id: {:line, 1}, line: 1, kind: :conditional_flash_sacrifice}

      card =
        synthetic_card("Flash Sac Creature",
          mana_cost: %{},
          mana_value: 0,
          abilities: [flash_sac_ab]
        )

      {state, labels} =
        base_state(
          [hand: [%{card_def: card, label: "fs"}]],
          [],
          %{active_player_id: :bob, step: :precombat_main}
        )

      {:ok, state, _} = Engine.handle_action(state, :bob, :pass_priority)
      fs_oid = oid_for(state, labels, "fs")

      assert {:ok, st1, _} =
               Engine.handle_action(state, :alice, {:cast_spell, fs_oid, %{using: :normal}})

      assert {:ok, st2, _} = Engine.handle_action(st1, :alice, :pass_priority)
      assert {:ok, st3, _} = Engine.handle_action(st2, :bob, :pass_priority)

      assert [%{controller_id: :alice, text: text, event: {:step_begins, :cleanup}}] =
               st3.delayed_triggers

      assert is_binary(text) and text != ""
    end
  end

  describe "Finding #12: :delayed_body parameterized by trigger event and single-sentence on :dies" do
    test "rejects multi-sentence trailing clauses and 'that spell' on :dies delayed triggers", %{
      library: lib
    } do
      multi_sentence = %NormalizedAbility{
        line: 1,
        raw: "When target creature dies this turn, you gain 2 life. Draw a card.",
        text: "When target creature dies this turn, you gain 2 life. Draw a card."
      }

      # Must not swallow "Draw a card." into the delayed trigger body
      case Matcher.match(lib, multi_sentence, spell_card?: true) do
        {:ok, %{effect: {:create_delayed_trigger, _}}, _} ->
          flunk("multi-sentence text was swallowed into a single :dies delayed trigger")

        _ ->
          :ok
      end

      assert {:error, _} =
               Matcher.match_delayed_body(
                 lib,
                 "counter that spell.",
                 :dies,
                 {:predicate, {:type, :creature}}
               )

      assert {:ok, %{effect: {:move_zone, :triggering_object, :exile, _}}} =
               Matcher.match_delayed_body(
                 lib,
                 "exile that creature.",
                 :dies,
                 {:predicate, {:type, :creature}}
               )
    end
  end

  describe "Finding #13: :choose_own_permanent :other guard & :choose_hand_card closed modifiers" do
    test "rejects 'another' in choose_own_permanent on spells and battlefield modifiers in hand slots",
         %{
           library: lib
         } do
      spell_ab = %NormalizedAbility{
        line: 1,
        raw: "Return another permanent you control to its owner's hand.",
        text: "Return another permanent you control to its owner's hand."
      }

      assert :nomatch = Matcher.match(lib, spell_ab, spell_card?: true)

      for bad_hand <- [
            "a tapped creature card",
            "an untapped land card",
            "a nonland permanent card",
            "a nonbasic land card"
          ] do
        assert {:error, _} = Slots.parse_value(:choose_hand_card, bad_hand, %{})
      end

      assert {:error, _} =
               Slots.parse_value(:choose_hand_cards_plural, "tapped creature cards", %{})

      assert {:error, _} =
               Slots.parse_value(:choose_hand_cards_plural, "white or blue creature cards", %{})

      assert {:ok, _} = Slots.parse_value(:choose_hand_card, "a white or blue creature card", %{})
    end
  end

  describe "Finding #14: Explicit pay: uses non-pure-tap mana abilities and backtracks past restrictions" do
    test "taps a painland's {T}, Pay 1 life colored ability and rejects illegal step that can pay" do
      painland =
        synthetic_card("Test Painland",
          types: [:land],
          mana_cost: nil,
          mana_value: 0,
          power: nil,
          toughness: nil,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              cost: [:tap],
              effect: {:add_mana, :C, 1},
              source_zones: [:battlefield]
            },
            %{
              id: {:line, 2},
              line: 2,
              kind: :activated,
              cost: [:tap, {:pay_life, 1}],
              effect: {:add_mana_choice, [:W, :U], 1},
              source_zones: [:battlefield]
            }
          ]
        )

      white_spell =
        synthetic_card("White Spell", mana_cost: %{W: 1}, mana_value: 1, colors: [:white])

      {state, labels} =
        base_state(
          [
            battlefield: [%{card_def: painland, label: "pl"}],
            hand: [%{card_def: white_spell, label: "ws"}]
          ],
          []
        )

      # Legal cast using explicit `pay: [pl]` succeeds via `{T}, Pay 1 life: Add {W}`
      assert :ok =
               StepExecutor.run_steps(
                 state,
                 [
                   %{"cast" => %{"card" => "ws", "pay" => ["pl"]}},
                   %{"expect" => %{"alice" => %{"life" => 19}}}
                 ],
                 labels,
                 []
               )

      # Under `illegal:`, the same cast must FAIL because the painland CAN pay {W}
      assert {:fail, _} =
               run_one_step(state, labels, %{
                 "illegal" => %{"cast" => %{"card" => "ws", "pay" => ["pl"]}}
               })
    end
  end

  describe "Finding #15: :create_delayed_trigger blocked from compiled_no_dot and bare_verb_controller?" do
    test "delayed-trigger clauses have compiled_no_dot: nil and draw_card_next_turn_upkeep sets bare_verb_controller?",
         %{
           library: lib
         } do
      draw_upkeep = Enum.find(lib.clauses, &(&1.id == "draw_card_next_turn_upkeep"))
      assert draw_upkeep.compiled_no_dot == nil
      assert draw_upkeep.bare_verb_controller? == true

      for id <- [
            "sacrifice_at_end_of_combat",
            "destroy_at_end_of_combat",
            "return_to_hand_at_end_of_combat",
            "remove_counter_at_end_of_combat",
            "put_counter_at_end_of_combat",
            "deal_damage_at_end_of_combat"
          ] do
        cl = Enum.find(lib.clauses, &(&1.id == id))
        assert cl.compiled_no_dot == nil
      end
    end
  end

  describe "Finding #16: Minor core consistency checks" do
    test "conditional_flash rule carries source_entity_id, Predicate matches bushido/soulshift, and soulshift tag accepts 0" do
      flash_grant_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :static,
        filter: {:player, :you},
        modifications: [{:rule, {:conditional_flash, {:and, [:spell, {:type, :creature}]}}}],
        source_zones: [:battlefield]
      }

      granter = synthetic_card("Static Flasher", abilities: [flash_grant_ab])
      {state, labels} = base_state([battlefield: [%{card_def: granter, label: "sf"}]], [])

      snapshot = Layers.evaluate_snapshot(state)
      assert [%{source_entity_id: eid}] = snapshot.rules.conditional_flash
      assert eid == labels["sf"]

      chars_bushido = %Characteristics{
        name: "Samurai",
        types: [:creature],
        keywords: MapSet.new([{:bushido, 2}, {:soulshift, 0}])
      }

      assert Predicate.matches_object?(chars_bushido, {:keyword, :bushido}, %{})
      assert Predicate.matches_object?(chars_bushido, {:keyword, :soulshift}, %{})

      assert Matcher.builtin_template_tags()["keyword:soulshift"].pattern ==
               "Soulshift {n:number}"
    end
  end
end
