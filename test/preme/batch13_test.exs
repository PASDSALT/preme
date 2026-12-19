defmodule Preme.Batch13Test do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.IR.Validator
  alias Preme.ManaPool
  alias Preme.ModeSpec
  alias Preme.Predicate
  alias Preme.Prompt
  alias Preme.ReplacementEffect
  alias Preme.Stack
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.TestCardStore
  alias Preme.TurnHistory
  alias Preme.Zones

  @batch13_cards [
    "Ayli, Eternal Pilgrim",
    "Devout Decree",
    "Wilt-Leaf Liege",
    "Perforating Artist",
    "Chart a Course",
    "Heraldic Banner",
    "Wishclaw Talisman",
    "An Offer You Can't Refuse",
    "Ancestor Dragon",
    "Angel of Finality",
    "Secluded Courtyard",
    "Leonin Vanguard",
    "Blanchwood Armor",
    "Crusader of Odric",
    "Bloodtithe Collector",
    "Cephalid Inkmage",
    "Deadly Plot",
    "Death Baron",
    "Dropkick Bomber",
    "Faebloom Trick",
    "Fake Your Own Death",
    "Undying Malice",
    "Fierce Empath",
    "Kalastria Highborn",
    "Lathliss, Dragon Queen",
    "Arahbo, the First Fang",
    "Lyra Dawnbringer",
    "Mischievous Pup",
    "River's Rebuke",
    "Soul-Shackled Zombie",
    "Stromkirk Bloodthief",
    "Strongbox Raider",
    "Aggressive Mammoth",
    "Cat Collector",
    "Vanguard Seraph",
    "Corsair Captain",
    "Cryptic Caves",
    "Voracious Greatshark",
    "Koma, World-Eater",
    "Deadly Riposte"
  ]

  setup_all do
    store = TestCardStore.default!()
    {:ok, library} = Templates.load()
    %{store: store, library: library}
  end

  defp base_state(opts \\ []) do
    players =
      Keyword.get(opts, :players, %{
        alice: %{name: "Alice", life: Keyword.get(opts, :alice_life, 20)},
        bob: %{name: "Bob", life: Keyword.get(opts, :bob_life, 20)}
      })

    turn_order = Keyword.get(opts, :turn_order, [:alice, :bob])

    {:ok, state, _labels} =
      Engine.from_setup(%{
        turn_order: turn_order,
        players: players,
        active_player_id: Keyword.get(opts, :active, :alice),
        step: Keyword.get(opts, :step, :precombat_main),
        turn_number: Keyword.get(opts, :turn_number, 1),
        objects: Keyword.get(opts, :objects, [])
      })

    state
  end

  defp add_card_to_zone(state, card_def, owner, zone, opts \\ []) do
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)
    ctrl = Keyword.get(opts, :controller, owner)
    choices = Keyword.get(opts, :choices, %{})
    counters = Keyword.get(opts, :counters, %{})

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      definition_id: card_def.oracle_id,
      base: card_def,
      owner_id: owner,
      controller_id: ctrl,
      zone: zone,
      tapped?: Keyword.get(opts, :tapped?, false),
      controlled_since_turn_start:
        if(Keyword.get(opts, :summoning_sick?, false), do: nil, else: ctrl),
      choices: choices,
      counters: counters,
      timestamp: ts,
      entered_turn: state.turn_number
    }

    state = %{
      state
      | objects: Map.put(state.objects, oid, obj),
        zones: Map.update(state.zones, zone, [oid], &(&1 ++ [oid]))
    }

    {oid, state}
  end

  defp synthetic_creature(name, power, toughness, opts \\ []) do
    %CardDefinition{
      oracle_id: "synth:" <> name,
      name: name,
      layout: "normal",
      types: Keyword.get(opts, :types, [:creature]),
      supertypes: Keyword.get(opts, :supertypes, []),
      subtypes: Keyword.get(opts, :subtypes, []),
      colors: Keyword.get(opts, :colors, []),
      mana_cost: Keyword.get(opts, :mana_cost, %{}),
      mana_value: Keyword.get(opts, :mana_value, 0),
      power: power,
      toughness: toughness,
      abilities: Keyword.get(opts, :abilities, [])
    }
  end

  describe "Batch 13 template coverage" do
    test "all 40 Batch 13 Foundations cards match cleanly with valid IR", %{
      store: store,
      library: library
    } do
      assert Version.compare(library.library_version, "0.13.0") in [:eq, :gt]

      for name <- @batch13_cards do
        assert {:ok, card} = CardStore.fetch_by_name(store, name), "missing card: #{name}"

        assert {:ok, abilities} = Templates.compile(card.oracle_text, card, library),
               "#{name} failed to compile"

        for ab <- abilities do
          assert :ok == Validator.validate_ability(ab),
                 "#{name} produced invalid ability #{inspect(ab)}"
        end
      end
    end
  end

  describe "CR 611.2a: until_end_of_your_next_turn duration" do
    test "expires on creator's next turn cleanup, not current turn or opponent's turn" do
      state = base_state(active: :alice)
      tn = state.turn_number

      eff = %ContinuousEffect{
        id: nil,
        timestamp: nil,
        controller_id: :alice,
        duration: :until_end_of_your_next_turn,
        filter: :any,
        modifications: [{:rule, :cant_block}]
      }

      {state, _} = EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{effect: eff})
      [registered] = state.continuous_effects
      assert registered.duration == {:until_end_of_player_next_turn, :alice, tn}

      # Turn tn (Alice): cleanup does NOT expire it
      {state, _} =
        EventPipeline.apply_event(state, %Events.ExpireContinuousEffects{
          duration: :until_end_of_turn
        })

      assert length(state.continuous_effects) == 1

      # Turn tn + 1 (Bob): cleanup does NOT expire it
      state = %{state | active_player_id: :bob, turn_number: tn + 1}

      {state, _} =
        EventPipeline.apply_event(state, %Events.ExpireContinuousEffects{
          duration: :until_end_of_turn
        })

      assert length(state.continuous_effects) == 1

      # Turn tn + 2 (Alice): cleanup DOES expire it
      state = %{state | active_player_id: :alice, turn_number: tn + 2}

      {state, _} =
        EventPipeline.apply_event(state, %Events.ExpireContinuousEffects{
          duration: :until_end_of_turn
        })

      assert state.continuous_effects == []
    end

    test "created during opponent's turn expires on creator's immediately following turn" do
      state = base_state(active: :bob)
      tn = state.turn_number

      eff = %ContinuousEffect{
        id: nil,
        timestamp: nil,
        controller_id: :alice,
        duration: :until_end_of_your_next_turn,
        filter: :any,
        modifications: [{:rule, :cant_block}]
      }

      {state, _} = EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{effect: eff})

      # Bob's turn cleanup: survives
      {state, _} =
        EventPipeline.apply_event(state, %Events.ExpireContinuousEffects{
          duration: :until_end_of_turn
        })

      assert length(state.continuous_effects) == 1

      # Alice's next turn cleanup: expires
      state = %{state | active_player_id: :alice, turn_number: tn + 1}

      {state, _} =
        EventPipeline.apply_event(state, %Events.ExpireContinuousEffects{
          duration: :until_end_of_turn
        })

      assert state.continuous_effects == []
    end
  end

  describe "CR 119.3 / 119.4 / 119.9 / 702.15e: life_lost & first life-gain event" do
    test "life_lost tracks gross loss (not offset by life gain) and resets on TurnStarted" do
      state = base_state()

      {state, _} =
        EventPipeline.apply_event(state, %Events.LifeChange{
          player_id: :bob,
          delta: -3,
          new_life: 17,
          reason: :effect
        })

      {state, _} =
        EventPipeline.apply_event(state, %Events.LifeChange{
          player_id: :bob,
          delta: 5,
          new_life: 22,
          reason: :effect
        })

      assert TurnHistory.life_lost(state.turn_history, :bob) == 3

      assert Eval.eval_bool(state, {:lost_life_this_turn, :each_opponent}, %{
               controller_id: :alice
             })

      {state, _} =
        EventPipeline.apply_event(state, %Events.TurnStarted{
          turn_number: 2,
          active_player_id: :bob
        })

      assert TurnHistory.life_lost(state.turn_history, :bob) == 0

      refute Eval.eval_bool(state, {:lost_life_this_turn, :each_opponent}, %{
               controller_id: :alice
             })
    end

    test "LifeChange stamps sequential gain_number per player and skips 0/negative deltas" do
      state = base_state()

      {state, []} =
        EventPipeline.apply_event(state, %Events.LifeChange{
          player_id: :alice,
          delta: 0,
          new_life: 20,
          reason: :effect
        })

      assert TurnHistory.life_gain_events(state.turn_history, :alice) == 0

      {state, [%Events.LifeChange{delta: -2, gain_number: nil}]} =
        EventPipeline.apply_event(state, %Events.LifeChange{
          player_id: :alice,
          delta: -2,
          new_life: 18,
          reason: :effect
        })

      assert TurnHistory.life_gain_events(state.turn_history, :alice) == 0

      {state, [%Events.LifeChange{gain_number: 1}]} =
        EventPipeline.apply_event(state, %Events.LifeChange{
          player_id: :alice,
          delta: 2,
          new_life: 20,
          reason: :effect
        })

      {state, [%Events.LifeChange{gain_number: 2}]} =
        EventPipeline.apply_event(state, %Events.LifeChange{
          player_id: :alice,
          delta: 3,
          new_life: 23,
          reason: :effect
        })

      assert TurnHistory.life_gain_events(state.turn_history, :alice) == 2

      {state, _} =
        EventPipeline.apply_event(state, %Events.TurnStarted{
          turn_number: 2,
          active_player_id: :bob
        })

      assert TurnHistory.life_gain_events(state.turn_history, :alice) == 0
    end
  end

  describe "CR 602.5: activation_condition checked only at activation" do
    test "rejects activation when unmet, but resolves if condition fails after activation" do
      ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [:tap],
        activation_condition:
          {:cmp, :gte, {:life_total, :controller}, {:add, {:starting_life, :controller}, 10}},
        targets: [],
        effect: {:change_life, :gain, :controller, 1}
      }

      card = synthetic_creature("Test Cleric", 2, 3, abilities: [ab])
      state = base_state(alice_life: 25)
      {oid, state} = add_card_to_zone(state, card, :alice, :battlefield)

      assert {:error, :activation_condition_not_met} =
               Stack.activate_ability(state, :alice, oid, {:line, 1})

      # Raise life to 30 -> activation succeeds
      state30 = put_in(state.players[:alice].life, 30)

      assert {:ok, after_act, _evs} =
               Stack.activate_ability(state30, :alice, oid, {:line, 1})

      # Drop life to 20 before resolution -> ability still resolves (CR 602.5)
      dropped = put_in(after_act.players[:alice].life, 20)
      assert {:ok, resolved, _evs} = Engine.handle_action(dropped, :alice, :pass_priority)
      assert {:ok, resolved, _evs} = Engine.handle_action(resolved, :bob, :pass_priority)
      assert resolved.players[:alice].life == 21
    end
  end

  describe "CR 608.2h: sacrificed_cost_object LKI toughness" do
    test "uses pre-sacrifice LKI toughness even if an anthem leaves before resolution" do
      ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [
          {:sacrifice, {:and, [:permanent, {:type, :creature}, :other, {:controller, :you}]}, 1}
        ],
        targets: [],
        effect:
          {:change_life, :gain, :controller, {:object_stat, :toughness, :sacrificed_cost_object}}
      }

      sac_source = synthetic_creature("Sac Engine", 2, 3, abilities: [ab])
      fodder = synthetic_creature("Fodder", 2, 2)

      anthem_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :static,
        filter: {:and, [:other, :permanent, {:type, :creature}, {:controller, :you}]},
        modifications: [{:layer7c, {:modify_pt, {1, 2}}}]
      }

      anthem = synthetic_creature("Anthem", 1, 1, abilities: [anthem_ab])

      state = base_state()
      {src_oid, state} = add_card_to_zone(state, sac_source, :alice, :battlefield)
      {fodder_oid, state} = add_card_to_zone(state, fodder, :alice, :battlefield)
      {anthem_oid, state} = add_card_to_zone(state, anthem, :alice, :battlefield)

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects}, state, _} =
               Stack.activate_ability(state, :alice, src_oid, {:line, 1})

      assert {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, [fodder_oid]})

      # Remove anthem before resolving the activated ability
      {state, _} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: anthem_oid,
          from: :battlefield,
          to: {:graveyard, :alice},
          reason: :destroy
        })

      assert {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)
      assert {:ok, resolved, _} = Engine.handle_action(state, :bob, :pass_priority)
      # Fodder had base 2 + anthem +2 = 4 toughness when sacrificed
      assert resolved.players[:alice].life == 24
    end
  end

  describe "CR 118.12a / 101.4: unless_player_acts" do
    test "always emits choose_option prompt even when only lose_life is legal, and rejects illegal options" do
      state = base_state()

      op =
        {:unless_player_acts, :each_opponent, %{option: :lose_life, kind: :lose_life, amount: 3},
         [
           %{option: :sacrifice, kind: :sacrifice, filter: :nonland_permanent, count: 1},
           %{option: :discard, kind: :discard, filter: :card, count: 1}
         ]}

      # Bob has no nonland permanents and no cards in hand -> only :lose_life is legal
      assert {:awaiting_input, :bob, %Prompt{kind: :choose_option, options: opts}, st1, _} =
               VM.run(state, op, %{controller_id: :alice, source_object_id: nil})

      assert opts.options == [:lose_life]
      assert opts.reason == :unless_action

      # Illegal option rejected
      assert {:error, :invalid_option_choice} =
               Engine.handle_action(st1, :bob, {:respond, :discard})

      # Legal :lose_life resolves
      assert {:ok, st2, _} = Engine.handle_action(st1, :bob, {:respond, :lose_life})
      assert st2.players[:bob].life == 17
    end
  end

  describe "CR 614.1a / 113.6b / 616.1f: opponent-caused discard replacement" do
    test "redirects opponent-caused discard to battlefield, ignores own/cleanup/already-exiled discards" do
      rep_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :replacement,
        pattern: {:discard, %{object: :self, by: :opponent}},
        modification: {:redirect, :battlefield, %{controller: :owner}},
        source_zones: [:hand]
      }

      liege = synthetic_creature("Hand Liege", 4, 4, abilities: [rep_ab])

      # Opponent-caused discard -> enters battlefield under owner (Bob), DiscardCard still fires
      state = base_state()
      {oid, state} = add_card_to_zone(state, liege, :bob, {:hand, :bob})

      {next, evs} =
        EventPipeline.apply_event(state, %Events.DiscardCard{
          player_id: :bob,
          object_id: oid,
          reason: :effect,
          caused_by_controller_id: :alice
        })

      assert Enum.any?(evs, &match?(%Events.DiscardCard{player_id: :bob}, &1))
      assert length(Zones.ids(next, :battlefield)) == 1
      assert Zones.ids(next, {:graveyard, :bob}) == []

      # Self-caused discard -> goes to graveyard normally
      state2 = base_state()
      {oid2, state2} = add_card_to_zone(state2, liege, :bob, {:hand, :bob})

      {next2, _} =
        EventPipeline.apply_event(state2, %Events.DiscardCard{
          player_id: :bob,
          object_id: oid2,
          reason: :effect,
          caused_by_controller_id: :bob
        })

      assert Zones.ids(next2, :battlefield) == []
      assert length(Zones.ids(next2, {:graveyard, :bob})) == 1

      # Cleanup TBA discard -> goes to graveyard normally
      state3 = base_state()
      {oid3, state3} = add_card_to_zone(state3, liege, :bob, {:hand, :bob})

      {next3, _} =
        EventPipeline.apply_event(state3, %Events.DiscardCard{
          player_id: :bob,
          object_id: oid3,
          reason: :cleanup,
          caused_by_controller_id: nil
        })

      assert Zones.ids(next3, :battlefield) == []
      assert length(Zones.ids(next3, {:graveyard, :bob})) == 1

      # Battlefield copy does not interfere with discarding another card (no global leak)
      state4 = base_state()
      other = synthetic_creature("Other Card", 2, 2)
      {_bf_oid, state4} = add_card_to_zone(state4, liege, :bob, :battlefield)
      {other_oid, state4} = add_card_to_zone(state4, other, :bob, {:hand, :bob})

      {next4, _} =
        EventPipeline.apply_event(state4, %Events.DiscardCard{
          player_id: :bob,
          object_id: other_oid,
          reason: :effect,
          caused_by_controller_id: :alice
        })

      assert length(Zones.ids(next4, :battlefield)) == 1
      assert length(Zones.ids(next4, {:graveyard, :bob})) == 1
    end
  end

  describe "CR 106.6 / 109.2c / 607.2d: chosen-color and ability_source restricted mana" do
    test "chosen-color mana adds chosen color or no-ops when unchosen" do
      banner = synthetic_creature("Test Banner", nil, nil, types: [:artifact])

      state = base_state()

      {oid_green, state} =
        add_card_to_zone(state, banner, :alice, :battlefield, choices: %{color: :green})

      {oid_none, state} = add_card_to_zone(state, banner, :alice, :battlefield, choices: %{})

      assert {:ok, st1, _} =
               VM.run(state, {:add_mana, {:chosen, :color}, 1}, %{
                 controller_id: :alice,
                 source_object_id: oid_green
               })

      assert ManaPool.count(st1.players[:alice].mana_pool, :G) == 1

      assert {:ok, st2, _} =
               VM.run(state, {:add_mana, {:chosen, :color}, 1}, %{
                 controller_id: :alice,
                 source_object_id: oid_none
               })

      assert ManaPool.total(st2.players[:alice].mana_pool) == 0
    end

    test "ability_source restricted mana pays for matching creature spells and graveyard creature abilities, refuses ward" do
      restriction = %{
        spell: {:and, [:spell, {:type, :creature}, {:subtype, "Skeleton"}]},
        ability_source: {:and, [{:type, :creature}, {:subtype, "Skeleton"}]}
      }

      pool = ManaPool.add_restricted(ManaPool.new(), :B, restriction, 1)

      skel_spell = %{
        kind: :spell,
        chars: %{types: [:creature], subtypes: ["Skeleton"]},
        pred_ctx: %{zone: :stack, kind: :card}
      }

      skel_gy_ability = %{
        kind: :ability,
        chars: %{types: [:creature], subtypes: ["Skeleton"]},
        pred_ctx: %{zone: {:graveyard, :alice}}
      }

      zombie_ability = %{
        kind: :ability,
        chars: %{types: [:creature], subtypes: ["Zombie"]},
        pred_ctx: %{zone: :battlefield}
      }

      ward_opt = %{kind: :optional_cost, chars: nil, pred_ctx: %{}}

      assert ManaPool.can_pay?(pool, %{B: 1}, spend_context: skel_spell)
      assert ManaPool.can_pay?(pool, %{B: 1}, spend_context: skel_gy_ability)
      refute ManaPool.can_pay?(pool, %{B: 1}, spend_context: zombie_ability)
      refute ManaPool.can_pay?(pool, %{B: 1}, spend_context: ward_opt)
    end
  end

  describe "CR 603.12 / 605.1a: queue_reflexive_trigger" do
    test "queues pending trigger with ctx.line and is excluded from moves_library_card?" do
      body = %{
        targets: [
          %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
        ],
        effect: {:tap, {:slot, :t1}},
        text: "tap target creature."
      }

      op = {:queue_reflexive_trigger, body}

      # CR 605.1a: reflexive trigger with library search does not disqualify an activated mana ability
      mana_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [:tap],
        targets: [],
        effect:
          {:seq,
           [
             {:add_mana, :G, 1},
             {:queue_reflexive_trigger,
              %{targets: [], effect: {:draw_cards, :controller, 1}, text: "draw a card."}}
           ]}
      }

      assert Characteristics.mana_ability?(mana_ab)

      state = base_state()

      assert {:ok, next, _} =
               VM.run(state, op, %{
                 controller_id: :alice,
                 source_object_id: nil,
                 line: 3
               })

      assert [%Preme.PendingTrigger{line: 3, event: :reflexive, effect: {:tap, {:slot, :t1}}}] =
               next.pending_triggers
    end
  end

  describe "CR 115.3 / 608.2b: same_zone targeting and controller slot resolution" do
    test "same_zone rejects cross-graveyard targets and accepts same-graveyard targets" do
      state = base_state()
      c = synthetic_creature("Bear", 2, 2)
      {a1, state} = add_card_to_zone(state, c, :alice, {:graveyard, :alice})
      {a2, state} = add_card_to_zone(state, c, :alice, {:graveyard, :alice})
      {b1, state} = add_card_to_zone(state, c, :bob, {:graveyard, :bob})

      spec = %TargetSpec{
        id: :t1,
        filter: {:and, [:card, {:in_zone, :graveyard}]},
        count: {:up_to, 2},
        constraint: :same_zone
      }

      ctx = %{controller_id: :alice}

      assert {:ok, _} =
               Targeting.validate_slot_selection(state, spec, [{:object, a1}, {:object, a2}], ctx)

      assert {:error, _} =
               Targeting.validate_slot_selection(state, spec, [{:object, a1}, {:object, b1}], ctx)
    end

    test "controller slot predicate ignores illegal target slot during resolution (no fallback to chosen_targets)" do
      state = base_state()
      bear = synthetic_creature("Bear", 2, 2)
      {bob_bear, state} = add_card_to_zone(state, bear, :bob, :battlefield)

      pred = {:and, [:nonland_permanent, {:controller, {:slot, :t1}}]}

      # Legal target :bob -> matches Bob's permanent
      assert [^bob_bear] =
               Eval.resolve_objects(
                 state,
                 {:objects_in, :battlefield, pred},
                 %{controller_id: :alice, targets: %{t1: [{:player, :bob}]}},
                 %{}
               )

      # Illegal target (empty ctx.targets[:t1], even if chosen_targets still has :bob) -> matches nothing
      assert [] ==
               Eval.resolve_objects(
                 state,
                 {:objects_in, :battlefield, pred},
                 %{
                   controller_id: :alice,
                   targets: %{t1: []},
                   chosen_targets: %{t1: [{:player, :bob}]}
                 },
                 %{}
               )

      # Direct Predicate check during 601.2c target selection (only chosen_targets present)
      assert Predicate.matches_object?(
               %{controller_id: :bob},
               {:controller, {:slot, :t1}},
               %{chosen_targets: %{t1: [{:player, :bob}]}}
             )
    end
  end

  describe "Validator Batch 13 structural rejections" do
    test "rejects duplicate unless options, invalid sacrificed_cost_object, same_zone on players, and non-player controller slot" do
      # Duplicate unless option colliding with default :lose_life
      assert {:error, {:duplicate_unless_options, _, _}} =
               Validator.validate_effect(
                 {:unless_player_acts, :each_opponent,
                  %{option: :lose_life, kind: :lose_life, amount: 3},
                  [%{option: :lose_life, kind: :discard, filter: :card, count: 1}]}
               )

      # Duplicate unless options across alternatives
      assert {:error, {:duplicate_unless_options, _, _}} =
               Validator.validate_effect(
                 {:unless_player_acts, :each_opponent,
                  %{option: :lose_life, kind: :lose_life, amount: 3},
                  [
                    %{option: :discard, kind: :discard, filter: :card, count: 1},
                    %{option: :discard, kind: :discard, filter: :card, count: 2}
                  ]}
               )

      # :sacrificed_cost_object outside sacrifice-cost activated ability
      assert {:error, {:sacrificed_cost_object_without_sacrifice_cost, _}} =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :activated,
                 cost: [:tap],
                 effect:
                   {:change_life, :gain, :controller,
                    {:object_stat, :toughness, :sacrificed_cost_object}}
               })

      # :same_zone on player-matching target spec
      assert {:error, {:same_zone_requires_object_filter, _}} =
               Validator.validate_target_spec(%TargetSpec{
                 id: :t1,
                 filter: :any_target,
                 count: 2,
                 constraint: :same_zone
               })

      # {:controller, {:slot, :t1}} pointing to creature-only target slot
      assert {:error, {:controller_slot_requires_player_target, :t1, _}} =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :spell,
                 targets: [
                   %TargetSpec{
                     id: :t1,
                     filter: {:and, [:permanent, {:type, :creature}]},
                     count: 1
                   }
                 ],
                 effect:
                   {:move_zone,
                    {:objects_in, :battlefield,
                     {:and, [:nonland_permanent, {:controller, {:slot, :t1}}]}}, :hand, %{}}
               })
    end

    test "Finding 1: resolves and expires until_end_of_your_next_turn on replacement, entering, and on_spend effects" do
      state = base_state(active: :alice)
      tn = state.turn_number
      bear = synthetic_creature("Bear", 2, 2)
      {oid, state} = add_card_to_zone(state, bear, :alice, :battlefield)

      # 1) Floating ReplacementEffect with :until_end_of_your_next_turn
      rep = %ReplacementEffect{
        controller_id: :alice,
        duration: :until_end_of_your_next_turn,
        affected_object_ids: MapSet.new([oid]),
        kind: :prevention,
        pattern: {:damage, %{recipient: :affected, combat: :any}},
        modification: :prevent
      }

      {state, _} =
        EventPipeline.apply_event(state, %Events.RegisterReplacementEffect{effect: rep})

      assert [%ReplacementEffect{duration: {:until_end_of_player_next_turn, :alice, ^tn}}] =
               state.replacement_effects

      # 2) MoveZone entering_effects with :until_end_of_your_next_turn
      {gy_oid, state} = add_card_to_zone(state, bear, :alice, {:graveyard, :alice})

      entering_eff = %ContinuousEffect{
        id: nil,
        timestamp: nil,
        controller_id: :alice,
        duration: :until_end_of_your_next_turn,
        modifications: [{:layer6, {:grant_keyword, :haste}}]
      }

      {state, _} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: gy_oid,
          from: {:graveyard, :alice},
          to: :battlefield,
          controller_id: :alice,
          entering_effects: [entering_eff]
        })

      assert [%ContinuousEffect{duration: {:until_end_of_player_next_turn, :alice, ^tn}}] =
               state.continuous_effects

      # 3) SpendMana on_spend_effect with :until_end_of_your_next_turn
      {stack_oid, state} = add_card_to_zone(state, bear, :alice, :stack)

      on_spend_spec = %{
        filter: {:and, [:spell, {:type, :creature}]},
        duration: :until_end_of_your_next_turn,
        modifications: [{:layer6, {:grant_keyword, :haste}}]
      }

      state =
        update_in(
          state.players[:alice].mana_pool,
          &ManaPool.add_on_spend_effect(&1, :R, on_spend_spec, 1)
        )

      {state, _} =
        EventPipeline.apply_event(state, %Events.SpendMana{
          player_id: :alice,
          allocation: %{R: 1},
          spent_on: stack_oid,
          spend_context: %{
            kind: :spell,
            chars: Characteristics.get!(state, stack_oid),
            pred_ctx: %{}
          }
        })

      assert length(state.continuous_effects) == 2

      assert Enum.all?(state.continuous_effects, fn ce ->
               ce.duration == {:until_end_of_player_next_turn, :alice, tn}
             end)

      # Current turn cleanup (Alice, tn) and opponent's turn cleanup (Bob, tn + 1): all survive
      {state, _} =
        EventPipeline.apply_event(state, %Events.ExpireContinuousEffects{
          duration: :until_end_of_turn
        })

      assert length(state.replacement_effects) == 1
      assert length(state.continuous_effects) == 2

      state = %{state | active_player_id: :bob, turn_number: tn + 1}

      {state, _} =
        EventPipeline.apply_event(state, %Events.ExpireContinuousEffects{
          duration: :until_end_of_turn
        })

      assert length(state.replacement_effects) == 1
      assert length(state.continuous_effects) == 2

      # Creator's next turn cleanup (Alice, tn + 2): all expire
      state = %{state | active_player_id: :alice, turn_number: tn + 2}

      {state, _} =
        EventPipeline.apply_event(state, %Events.ExpireContinuousEffects{
          duration: :until_end_of_turn
        })

      assert state.replacement_effects == []
      assert state.continuous_effects == []
    end

    test "Findings 2 & 3: gates {:controller, {:slot, id}} by context, validates all target scopes, and enforces cross-slot Targeting" do
      # Rejected in plain predicates (static filter, enchant filter, replacement pattern,
      # search_library, graveyard objects_in)
      assert {:error, {:unsupported_predicate, {:controller, {:slot, :t1}}}} =
               Validator.validate_predicate({:controller, {:slot, :t1}})

      assert {:error, _} =
               Validator.validate_effect(
                 {:move_zone,
                  {:objects_in, :your_graveyard, {:and, [:card, {:controller, {:slot, :t1}}]}},
                  :exile, %{from: :graveyard}},
                 MapSet.new([:t1])
               )

      assert {:error, _} =
               Validator.validate_effect(
                 {:move_zone,
                  {:objects_in, {:graveyard_of, {:slot, :t1}}, {:controller, {:slot, :t1}}},
                  :exile, %{from: :graveyard}},
                 MapSet.new([:t1])
               )

      # TargetSpec cross-slot ordering: forward/self/non-player slot rejected; prior player slot accepted
      assert {:error, {:invalid_cross_slot_ref, :controller_slot, :t1, _}} =
               Validator.validate_target_specs([
                 %TargetSpec{
                   id: :t1,
                   filter: {:and, [:permanent, {:type, :creature}, {:controller, {:slot, :t1}}]},
                   count: 1
                 }
               ])

      assert {:error, {:invalid_cross_slot_ref, :controller_slot, :t1, _}} =
               Validator.validate_target_specs([
                 %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1},
                 %TargetSpec{
                   id: :t2,
                   filter: {:and, [:permanent, {:type, :creature}, {:controller, {:slot, :t1}}]},
                   count: 1
                 }
               ])

      valid_cross_specs = [
        %TargetSpec{id: :t1, filter: :player, count: 1},
        %TargetSpec{
          id: :t2,
          filter: {:and, [:permanent, {:type, :creature}, {:controller, {:slot, :t1}}]},
          count: 1
        }
      ]

      assert :ok == Validator.validate_target_specs(valid_cross_specs)

      # Targeting.satisfiable? enforces joint satisfiability across {:controller, {:slot, :t1}}
      state = base_state()
      refute Targeting.satisfiable?(state, valid_cross_specs, %{controller_id: :alice})

      bear = synthetic_creature("Bear", 2, 2)
      {_bob_bear, state_with_bear} = add_card_to_zone(state, bear, :bob, :battlefield)
      assert Targeting.satisfiable?(state_with_bear, valid_cross_specs, %{controller_id: :alice})

      # Modal spell & reflexive body validate controller_slot_refs
      bad_eff =
        {:move_zone,
         {:objects_in, :battlefield, {:and, [:nonland_permanent, {:controller, {:slot, :t1}}]}},
         :hand, %{}}

      creature_slot = [
        %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
      ]

      assert {:error, {:controller_slot_requires_player_target, :t1, _}} =
               Validator.validate_reflexive_body(bad_eff, creature_slot)

      assert {:error, {:controller_slot_requires_player_target, :t1, _}} =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :spell,
                 modes: [
                   %ModeSpec{id: 1, label: "Bounce", targets: creature_slot, effect: bad_eff},
                   %ModeSpec{
                     id: 2,
                     label: "Gain",
                     targets: [],
                     effect: {:change_life, :gain, :controller, 1}
                   }
                 ]
               })
    end
  end
end
