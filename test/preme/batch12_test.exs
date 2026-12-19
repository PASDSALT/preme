defmodule Preme.Batch12Test do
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
  alias Preme.Layers
  alias Preme.ManaPool
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.RuleEffects
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.TestCardStore
  alias Preme.Turn
  alias Preme.TurnHistory
  alias Preme.Zones

  @batch12_cards [
    "Feed the Swarm",
    "Sanguine Indulgence",
    "Midnight Snack",
    "Ruby, Daring Tracker",
    "Drake Hatcher",
    "Drakuseth, Maw of Flames",
    "Dwynen, Gilt-Leaf Daen",
    "Giant Cindermaw",
    "Felling Blow",
    "Fiery Annihilation",
    "Starlight Snare",
    "Garna, Bloodfist of Keld",
    "Kiora, the Rising Tide",
    "Leyline Axe",
    "Mazemind Tome",
    "Myojin of Night's Reach",
    "Slumbering Cerberus",
    "Spinner of Souls",
    "Affectionate Indrik",
    "Goblin Firebomb",
    "Primal Might",
    "Carnelian Orb of Dragonkind",
    "Circuitous Route",
    "Expedition Map",
    "Clinquant Skymage",
    "Curator of Destinies",
    "Stroke of Midnight",
    "Dragon Mage",
    "Halana and Alena, Partners",
    "Hare Apparent",
    "Hidetsugu's Second Rite",
    "Micromancer",
    "Ordeal of Nylea",
    "Prime Speaker Zegana",
    "Rise of the Dark Realms",
    "Ravenous Amulet",
    "Rune-Scarred Demon",
    "Springbloom Druid",
    "Trygon Predator",
    "Uncharted Voyage"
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
        active_player_id: Keyword.get(opts, :active, hd(turn_order)),
        step: Keyword.get(opts, :step, :precombat_main),
        seed: 12
      })

    state
  end

  defp put_custom_perm(state, ctrl, name, p, t, opts \\ []) do
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)
    zone = Keyword.get(opts, :zone, :battlefield)
    owner = Keyword.get(opts, :owner, ctrl)
    kws = Keyword.get(opts, :keywords, [])

    kw_abilities =
      if kws == [],
        do: [],
        else: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: kws}]

    card_def = %CardDefinition{
      oracle_id: "b12-test-#{oid}",
      name: name,
      layout: "normal",
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, []),
      power: p,
      toughness: t,
      abilities: kw_abilities ++ Keyword.get(opts, :abilities, []),
      supported?: true
    }

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      kind: Keyword.get(opts, :kind, :card),
      definition_id: card_def.oracle_id,
      base: card_def,
      owner_id: owner,
      controller_id: ctrl,
      observed_controller_id: ctrl,
      zone: zone,
      tapped?: Keyword.get(opts, :tapped?, false),
      counters: Keyword.get(opts, :counters, %{}),
      attached_to: Keyword.get(opts, :attached_to),
      entered_turn: 0,
      controlled_since_turn_start: ctrl,
      timestamp: ts
    }

    state = %{
      state
      | objects: Map.put(state.objects, oid, obj),
        zones: Map.update!(state.zones, zone, &(&1 ++ [oid]))
    }

    {oid, state}
  end

  describe "Batch 12 templates & Validator invariants" do
    test "all 40 Batch 12 cards compile cleanly under library v0.12.0", %{
      store: store,
      library: library
    } do
      assert Version.compare(library.library_version, "0.12.0") in [:eq, :gt]

      for name <- @batch12_cards do
        assert {:ok, %CardDefinition{supported?: true}} = CardStore.fetch_by_name(store, name),
               "expected #{name} to be supported"
      end
    end

    test "CR 603.4 + CR 603.8: state triggers require trigger_condition and allow intervening-if condition" do
      valid = %{
        kind: :triggered,
        event: :state_trigger,
        filter: :self,
        trigger_condition: {:cmp, :gte, {:object_stat, {:counters, "page"}, :self}, 4},
        condition: nil,
        effect: {:move_zone, :self, :exile, %{}}
      }

      assert :ok = Validator.validate_ability(valid)

      assert {:error, {:invalid_state_trigger_condition, _}} =
               Validator.validate_ability(%{valid | trigger_condition: nil})

      assert :ok =
               Validator.validate_ability(%{
                 valid
                 | condition: {:cmp, :gte, {:object_stat, {:counters, "page"}, :self}, 4}
               })
    end

    test "CR 115.3: cross-slot predicates must reference an earlier declared target slot" do
      valid_specs = [
        %TargetSpec{id: :t1, filter: :any_target, count: 1},
        %TargetSpec{
          id: :t2,
          filter: {:and, [:any_target, {:not_in_slot, :t1}]},
          count: {:up_to, 2}
        }
      ]

      assert :ok = Validator.validate_target_specs(valid_specs)

      forward_ref = [
        %TargetSpec{id: :t1, filter: {:and, [:any_target, {:not_in_slot, :t2}]}, count: 1},
        %TargetSpec{id: :t2, filter: :any_target, count: 1}
      ]

      assert {:error, {:invalid_cross_slot_ref, :not_in_slot, :t2, _}} =
               Validator.validate_target_specs(forward_ref)

      self_ref = [
        %TargetSpec{id: :t1, filter: {:and, [:permanent, {:attached_to_slot, :t1}]}, count: 1}
      ]

      assert {:error, {:invalid_cross_slot_ref, :attached_to_slot, :t1, _}} =
               Validator.validate_target_specs(self_ref)
    end

    test "CR 109.5 / CR 603.3d: {:controller, :triggering_player} allowed only on player-yielding triggers" do
      spec = %TargetSpec{
        id: :t1,
        filter: {:and, [:permanent, {:type, :artifact}, {:controller, :triggering_player}]},
        count: 1
      }

      assert :ok =
               Validator.validate_ability(%{
                 kind: :triggered,
                 event: :deals_combat_damage_to_player,
                 filter: :self,
                 targets: [spec],
                 effect: {:destroy, {:slot, :t1}}
               })

      assert {:error, {:invalid_triggering_player_context, _}} =
               Validator.validate_ability(%{
                 kind: :spell,
                 targets: [spec],
                 effect: {:destroy, {:slot, :t1}}
               })

      assert {:error, {:invalid_triggering_player_context, _}} =
               Validator.validate_ability(%{
                 kind: :triggered,
                 event: :enters_battlefield,
                 filter: :self,
                 targets: [spec],
                 effect: {:destroy, {:slot, :t1}}
               })
    end

    test "CR 614.1c: :was_cast_from_hand allowed only on ETB self-replacements" do
      assert :ok =
               Validator.validate_ability(%{
                 kind: :replacement,
                 event: :enters_battlefield,
                 applies_to: :self,
                 condition: :was_cast_from_hand,
                 replace_with: {:enters_with_counters, "divinity", 1}
               })

      assert {:error, {:invalid_was_cast_context, _}} =
               Validator.validate_ability(%{
                 kind: :triggered,
                 event: :enters_battlefield,
                 filter: :self,
                 condition: :was_cast_from_hand,
                 effect: {:draw_cards, :controller, 1}
               })
    end

    test "CR 605.1a: on_spend_effect mana ability remains a mana ability; pile split is a library op" do
      mana_ab = %{
        kind: :activated,
        cost: [:tap],
        targets: [],
        effect:
          {:add_mana, %{R: 1}, 1,
           %{
             on_spend_effect: %{
               filter: {:and, [:spell, {:type, :creature}, {:subtype, "Dragon"}]},
               duration: :until_end_of_turn,
               modifications: [{:layer6, {:grant_keyword, :haste}}]
             }
           }}
      }

      assert Characteristics.mana_ability?(mana_ab)

      pile_ab = %{
        kind: :activated,
        cost: [:tap],
        targets: [],
        effect:
          {:seq,
           [
             {:add_mana, %{U: 1}, 1},
             {:look_top_and_pile_split, :controller, :each_opponent, 5,
              %{piles: [:face_down, :face_up], chosen_dest: :hand, other_dest: :graveyard}}
           ]}
      }

      refute Characteristics.mana_ability?(pile_ab)
    end
  end

  describe "CR 119.7 & CR 614.17c: can't gain life, turn life tracking, and life exchanges" do
    test "cant_gain_life drops positive LifeChange before CR 616.1 replacements and records 0 turn life gained" do
      state = base_state()

      # Static "Players can't gain life" + static "+1 life when you gain life" replacement.
      {_blocker, state} =
        put_custom_perm(state, :bob, "Blocker", 4, 3,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              filter: {:player, :all},
              modifications: [{:rule, :cant_gain_life}]
            }
          ]
        )

      {_enhancer, state} =
        put_custom_perm(state, :alice, "Enhancer", 2, 2,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :replacement,
              pattern: {:gain_life, :you},
              modification: {:add_amount, 1}
            }
          ]
        )

      {next_state, evs} =
        EventPipeline.apply_all(state, [
          %Events.LifeChange{player_id: :alice, delta: 3, new_life: 23, reason: :effect}
        ])

      assert next_state.players[:alice].life == 20
      assert TurnHistory.life_gained(next_state.turn_history, :alice) == 0
      assert Enum.filter(evs, &match?(%Events.LifeChange{}, &1)) == []

      # CR 119.7: life exchange is prevented if either player's life total would increase while prohibited.
      rules = Layers.rule_effects(next_state)
      refute RuleEffects.can_exchange_life?(rules, {:alice, 10}, {:bob, 20})
      refute RuleEffects.can_exchange_life?(rules, {:alice, 20}, {:bob, 10})
      assert RuleEffects.can_exchange_life?(rules, {:alice, 15}, {:bob, 15})
    end

    test "gross TurnHistory.life_gained is not offset by subsequent life loss" do
      state = base_state()

      {state, _} =
        EventPipeline.apply_all(state, [
          %Events.LifeChange{player_id: :alice, delta: 4, new_life: 24, reason: :effect},
          %Events.LifeChange{player_id: :alice, delta: -6, new_life: 18, reason: :damage}
        ])

      assert state.players[:alice].life == 18
      assert TurnHistory.life_gained(state.turn_history, :alice) == 4
    end
  end

  describe "CR 603.8: state triggers" do
    test "state trigger fires once, obeys single-instance guard, resolves even if counters drop, and re-triggers if exiled off stack" do
      state = base_state()

      state_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :state_trigger,
        filter: :self,
        trigger_condition: {:cmp, :gte, {:object_stat, {:counters, "page"}, :self}, 4},
        condition: nil,
        targets: [],
        effect: {:change_life, :gain, :controller, 4},
        source_zones: [:battlefield]
      }

      {tome, state} =
        put_custom_perm(state, :alice, "Book", nil, nil,
          types: [:artifact],
          counters: %{"page" => 3},
          abilities: [state_ab]
        )

      # Adding a 4th page counter queues exactly one pending state trigger.
      {state, _} =
        EventPipeline.apply_all(state, [
          %Events.AddCounter{object_id: tome, kind: "page", amount: 1, from_effect?: false}
        ])

      assert length(state.pending_triggers) == 1

      # Adding another counter while already pending does NOT queue a second instance (CR 603.8).
      {state, _} =
        EventPipeline.apply_all(state, [
          %Events.AddCounter{object_id: tome, kind: "page", amount: 1, from_effect?: false}
        ])

      assert length(state.pending_triggers) == 1

      # Put the state trigger on the stack via SBA/priority.
      {:ok, state, _} = Turn.grant_priority_with_sba(state, :alice, [])
      assert length(Zones.ids(state, :stack)) == 1
      assert state.pending_triggers == []

      # Adding more counters while on the stack still does not re-trigger (CR 603.8).
      {state, _} =
        EventPipeline.apply_all(state, [
          %Events.AddCounter{object_id: tome, kind: "page", amount: 2, from_effect?: false}
        ])

      assert state.pending_triggers == []

      # CR 603.8: If the stacked state trigger leaves the stack (e.g. countered/exiled) while
      # the state is still true (7 page counters >= 4), it immediately triggers again.
      [stacked_oid] = Zones.ids(state, :stack)

      {retrig_state, _} =
        EventPipeline.apply_all(state, [
          %Events.MoveZone{
            object_id: stacked_oid,
            from: :stack,
            to: :exile,
            controller_id: :alice,
            reason: :countered
          }
        ])

      assert length(retrig_state.pending_triggers) == 1
      assert hd(retrig_state.pending_triggers).event == :state_trigger

      # Removing counters below 4 while on the stack does NOT prevent resolution (no intervening-if, CR 603.4/603.8).
      {state, _} =
        EventPipeline.apply_all(state, [
          %Events.RemoveCounter{object_id: tome, kind: "page", amount: 5}
        ])

      assert state.objects[tome].counters["page"] == 2
      # Both players pass -> trigger resolves and gains 4 life!
      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)
      {:ok, state, _} = Engine.handle_action(state, :bob, :pass_priority)
      assert state.players[:alice].life == 24
    end
  end

  describe "CR 700.3 & D13: piles separation and face-down redaction" do
    test "Projection hides face-down pile identities from the choosing opponent" do
      state = base_state()
      {c1, state} = put_custom_perm(state, :alice, "Card One", 1, 1, zone: {:library, :alice})
      {c2, state} = put_custom_perm(state, :alice, "Card Two", 2, 2, zone: {:library, :alice})
      {c3, state} = put_custom_perm(state, :alice, "Card Three", 3, 3, zone: {:library, :alice})

      op =
        {:look_top_and_pile_split, :controller, :each_opponent, 3,
         %{piles: [:face_down, :face_up], chosen_dest: :hand, other_dest: :graveyard}}

      ctx = %{controller_id: :alice, source_object_id: nil, targets: %{}, x_value: 0}

      {:awaiting_input, :alice, %Prompt{kind: :separate_piles} = p1, state, evs1} =
        VM.run(state, op, ctx)

      assert length(p1.options.cards) == 3
      assert Enum.any?(evs1, &match?(%Events.CardsShown{viewers: [:alice], reason: :look}, &1))

      # Invalid split (missing c3) is rejected.
      assert {:error, _} =
               Engine.handle_action(state, :alice, {:respond, %{face_down: [c1], face_up: [c2]}})

      # Valid split: c1 face-down, [c2, c3] face-up.
      {:awaiting_input, :bob, %Prompt{kind: :choose_pile}, state, evs2} =
        Engine.handle_action(state, :alice, {:respond, %{face_down: [c1], face_up: [c2, c3]}})

      assert Enum.any?(evs2, &match?(%Events.CardsShown{reason: :face_up_pile}, &1))

      # D13: Bob's projection exposes ONLY face_up cards and face_down_count (never c1!).
      bob_view = Projection.for_player(state, :bob)
      assert bob_view.pending_prompt.kind == :choose_pile
      assert bob_view.pending_prompt.options.face_down_count == 1

      assert Enum.map(bob_view.pending_prompt.options.face_up, & &1.name) == [
               "Card Two",
               "Card Three"
             ]

      refute Map.has_key?(bob_view.pending_prompt.options, :face_down)

      # Serialization round-trip check with `:safe`.
      roundtripped = state |> :erlang.term_to_binary() |> :erlang.binary_to_term([:safe])
      assert roundtripped == state

      # Bob chooses :face_down -> c1 goes to Alice's hand, c2 and c3 go to Alice's graveyard.
      {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = p3, state, _evs3} =
        Engine.handle_action(state, :bob, {:respond, :face_down})

      # CR 404.3: c2 and c3 entered Alice's graveyard at the same time.
      assert {:ok, final_state, _evs4} =
               Engine.handle_action(state, :alice, {:respond, p3.id, p3.options.cards})

      assert Zones.count(final_state, {:hand, :alice}) == 1
      assert Zones.count(final_state, {:graveyard, :alice}) == 2
    end
  end

  describe "CR 103.6: pregame opening-hand actions" do
    test "Turn.begin_game prompts players in turn order and queues pregame ETB triggers for Turn 1 upkeep" do
      state = base_state(step: :pregame)
      opening_ab = %{id: {:line, 1}, line: 1, kind: :opening_hand, action: :begin_on_battlefield}

      etb_ab = %{
        id: {:line, 2},
        line: 2,
        kind: :triggered,
        event: :enters_battlefield,
        filter: :self,
        targets: [],
        effect: {:change_life, :gain, :controller, 2},
        source_zones: [:battlefield]
      }

      {axe_a, state} =
        put_custom_perm(state, :alice, "Opening Artifact", nil, nil,
          zone: {:hand, :alice},
          types: [:artifact],
          abilities: [opening_ab, etb_ab]
        )

      {vanilla_a, state} =
        put_custom_perm(state, :alice, "Vanilla", 2, 2, zone: {:hand, :alice})

      {axe_b, state} =
        put_custom_perm(state, :bob, "Opening Artifact B", nil, nil,
          zone: {:hand, :bob},
          types: [:artifact],
          abilities: [opening_ab]
        )

      {:awaiting_input, :alice, %Prompt{kind: :opening_hand} = pa, state, _} =
        Turn.begin_game(state)

      assert pa.options.candidates == [axe_a]

      # Selecting a non-candidate card is rejected.
      assert {:error, :invalid_opening_hand_choice} =
               Engine.handle_action(state, :alice, {:respond, [vanilla_a]})

      # Alice begins with axe_a on battlefield; ETB triggers during pregame and waits
      # (not yet on the stack) while Bob answers their opening-hand prompt.
      {:awaiting_input, :bob, %Prompt{kind: :opening_hand} = pb, state, _} =
        Engine.handle_action(state, :alice, {:respond, [axe_a]})

      assert pb.options.candidates == [axe_b]
      assert length(state.pending_triggers) == 1
      assert Zones.count(state, :stack) == 0

      # Bob declines with []; Turn 1 begins and the pregame ETB trigger goes on the stack
      # in Turn 1's upkeep step before Alice receives priority (CR 103.6a, 603.6a, 603.3, 503.1a).
      {:ok, state, _} = Engine.handle_action(state, :bob, {:respond, []})
      assert state.status == :in_progress
      assert state.turn_number == 1
      assert state.step == :upkeep
      assert state.turn_schedule.skip_first_draw? == true
      assert Zones.count(state, :battlefield) == 1
      assert Zones.count(state, {:hand, :alice}) == 1
      assert Zones.count(state, {:hand, :bob}) == 1
      assert state.pending_triggers == []
      assert Zones.count(state, :stack) == 1

      # Resolving the trigger in Turn 1 upkeep gains Alice 2 life.
      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)
      {:ok, state, _} = Engine.handle_action(state, :bob, :pass_priority)
      assert Zones.count(state, :stack) == 0
      assert state.players[:alice].life == 22
    end
  end

  describe "CR 106.6 & CR 400.7a: mana with conditional on_spend_effect" do
    test "spend_tracked_with_effects prefers matching on_spend_effect units and migrates CE from stack to battlefield" do
      dragon_filter = {:and, [:spell, {:type, :creature}, {:subtype, "Dragon"}]}

      eff = %{
        filter: dragon_filter,
        duration: :until_end_of_turn,
        modifications: [{:layer6, {:grant_keyword, :haste}}]
      }

      pool =
        ManaPool.new()
        |> ManaPool.add(:R, 1)
        |> ManaPool.add_on_spend_effect(:R, eff, 1)

      dragon_ctx = %{
        kind: :spell,
        chars: %Characteristics{types: [:creature], subtypes: ["Dragon"], controller_id: :alice}
      }

      non_dragon_ctx = %{
        kind: :spell,
        chars: %Characteristics{types: [:creature], subtypes: ["Goblin"], controller_id: :alice}
      }

      # For a Dragon spell, spends the on_spend_effect unit first and returns `eff`.
      {:ok, _p1, _tags1, spent_effs1} =
        ManaPool.spend_tracked_with_effects(pool, %{R: 1}, nil, dragon_ctx)

      assert spent_effs1 == [eff]

      # For a non-Dragon spell, spends plain mana first so the on_spend_effect unit stays in pool.
      {:ok, _p2, _tags2, spent_effs2} =
        ManaPool.spend_tracked_with_effects(pool, %{R: 1}, nil, non_dragon_ctx)

      assert spent_effs2 == []

      # CR 400.7a migration: CE locked to stack spell migrates to new battlefield object_id.
      state = base_state()

      {spell_oid, state} =
        put_custom_perm(state, :alice, "Test Dragon", 4, 4,
          zone: :stack,
          types: [:creature],
          subtypes: ["Dragon"]
        )

      {ce_id, state} = GameState.allocate_effect_id(state)
      {ts, state} = GameState.allocate_timestamp(state)

      ce = %ContinuousEffect{
        id: ce_id,
        controller_id: :alice,
        timestamp: ts,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([spell_oid]),
        modifications: [{:layer6, {:grant_keyword, :haste}}]
      }

      state = %{state | continuous_effects: [ce]}

      {next_state, [%Events.MoveZone{new_object_id: bf_oid}]} =
        EventPipeline.apply_all(state, [
          %Events.MoveZone{
            object_id: spell_oid,
            from: :stack,
            to: :battlefield,
            controller_id: :alice,
            reason: :resolve
          }
        ])

      {:ok, chars} = Characteristics.get(next_state, bf_oid)
      assert MapSet.member?(chars.keywords, :haste)
    end
  end

  describe "CR 502.3 & CR 614.7: doesn't untap during untap step preserves stun counters" do
    test "Turn.start_turn skips UntapPermanent and preserves stun counter when blocked by static rule" do
      state = base_state(active: :bob, step: :end_step)

      {creature, state} =
        put_custom_perm(state, :alice, "Snared Beast", 3, 3,
          tapped?: true,
          counters: %{"stun" => 1},
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              filter: :self,
              modifications: [{:rule, :doesnt_untap_in_untap_step}]
            }
          ]
        )

      {:ok, next_state, evs} = Turn.start_turn(state, 2, :alice, [])
      assert next_state.objects[creature].tapped? == true
      assert next_state.objects[creature].counters["stun"] == 1
      refute Enum.any?(evs, &match?(%Events.UntapPermanent{object_id: ^creature}, &1))
    end
  end

  describe "CR 115.3 / 115.7d-e / 608.2b: cross-slot targeting & spell-copy retargeting" do
    test "retarget validation rejects changing :t1 onto :t2's unchanged target when :t2 has {:not_in_slot, :t1}" do
      state = base_state()
      {c1, state} = put_custom_perm(state, :bob, "Bear A", 2, 2)
      {c2, state} = put_custom_perm(state, :bob, "Bear B", 2, 2)

      specs = [
        %TargetSpec{id: :t1, filter: :any_target, count: 1},
        %TargetSpec{
          id: :t2,
          filter: {:and, [:any_target, {:not_in_slot, :t1}]},
          count: {:up_to, 2}
        }
      ]

      [spec1, spec2] = specs

      # Changing :t1 to c2 while leaving :t2 as [c2] violates CR 115.7d-e!
      bad_final = %{t1: [{:object, c2}], t2: [{:object, c2}]}

      assert {:error, {:new_target_invalidates_unchanged_target, _}} =
               Targeting.validate_changed_targets(
                 state,
                 spec2,
                 [{:object, c2}],
                 [{:object, c2}],
                 %{
                   controller_id: :alice,
                   source_object_id: nil,
                   chosen_targets: bad_final,
                   changed_slots: MapSet.new([:t1])
                 }
               )

      # Swapping :t1 -> c2 and :t2 -> c1 is valid!
      good_final = %{t1: [{:object, c2}], t2: [{:object, c1}]}

      assert :ok =
               Targeting.validate_changed_targets(
                 state,
                 spec1,
                 [{:object, c2}],
                 [{:object, c1}],
                 %{
                   controller_id: :alice,
                   source_object_id: nil,
                   chosen_targets: good_final,
                   changed_slots: MapSet.new([:t1, :t2])
                 }
               )

      assert :ok =
               Targeting.validate_changed_targets(
                 state,
                 spec2,
                 [{:object, c1}],
                 [{:object, c2}],
                 %{
                   controller_id: :alice,
                   source_object_id: nil,
                   chosen_targets: good_final,
                   changed_slots: MapSet.new([:t1, :t2])
                 }
               )
    end

    test "CR 608.2b: {:attached_to_slot, :t1} becomes illegal when :t1 is illegal on resolution" do
      state = base_state()
      {host, state} = put_custom_perm(state, :bob, "Host", 2, 2, keywords: [:hexproof])

      {equip, state} =
        put_custom_perm(state, :bob, "Sword", nil, nil,
          types: [:artifact],
          subtypes: ["Equipment"],
          attached_to: host
        )

      specs = [
        %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1},
        %TargetSpec{
          id: :t2,
          filter: {:and, [:permanent, {:subtype, "Equipment"}, {:attached_to_slot, :t1}]},
          count: {:up_to, 1}
        }
      ]

      {spell_oid, state} =
        put_custom_perm(state, :alice, "Spell", nil, nil, zone: :stack, types: [:instant])

      stack_obj = %{
        state.objects[spell_oid]
        | stack_data: %{
            controller_id: :alice,
            source_object_id: spell_oid,
            target_specs: specs,
            targets: %{t1: [{:object, host}], t2: [{:object, equip}]}
          }
      }

      # Host has hexproof -> :t1 is illegal -> :t2 is ALSO illegal -> fizzles!
      assert :fizzled = Targeting.revalidate_targets(state, stack_obj)
    end
  end

  describe "CR 101.4 & CR 109.5: APNAP owner_choice library move, simultaneous discard_hand, and cast_from_own_hand?" do
    test "owner_choice gathers choices from each owner in APNAP order before one simultaneous MoveZone batch" do
      state = base_state()
      {c_a, state} = put_custom_perm(state, :alice, "Alice Creature", 2, 2)
      {c_b, state} = put_custom_perm(state, :bob, "Bob Creature", 2, 2)

      op =
        {:move_zone, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}]}},
         :library, %{position: :owner_choice}}

      ctx = %{controller_id: :alice, source_object_id: nil, targets: %{}, x_value: 0}

      {:awaiting_input, :alice, %Prompt{kind: :choose_option, options: %{object_id: ^c_a}}, state,
       []} =
        VM.run(state, op, ctx)

      {:awaiting_input, :bob, %Prompt{kind: :choose_option, options: %{object_id: ^c_b}}, state,
       []} =
        Engine.handle_action(state, :alice, {:respond, :top})

      {:ok, state, evs} = Engine.handle_action(state, :bob, {:respond, :bottom})
      assert Zones.count(state, :battlefield) == 0
      assert length(Enum.filter(evs, &match?(%Events.MoveZone{to: {:library, _}}, &1))) == 2
    end

    test "discard_hand discards all players' hands simultaneously in one batch" do
      state = base_state()
      {_a1, state} = put_custom_perm(state, :alice, "A1", 1, 1, zone: {:hand, :alice})
      {_a2, state} = put_custom_perm(state, :alice, "A2", 1, 1, zone: {:hand, :alice})
      {_b1, state} = put_custom_perm(state, :bob, "B1", 1, 1, zone: {:hand, :bob})

      ctx = %{controller_id: :alice, source_object_id: nil, targets: %{}, x_value: 0}

      # CR 404.3: Alice's two discarded cards entered her graveyard at the same time.
      # D16: the batch's events ride the transition where the moves happened, i.e. the pause.
      {:awaiting_input, :alice, %Prompt{kind: :order_graveyard_cards} = order_prompt, state, evs} =
        VM.run(state, {:discard_hand, :each_player}, ctx)

      assert {:ok, state, []} =
               Engine.handle_action(
                 state,
                 :alice,
                 {:respond, order_prompt.id, order_prompt.options.cards}
               )

      assert Zones.count(state, {:hand, :alice}) == 0
      assert Zones.count(state, {:hand, :bob}) == 0
      assert length(Enum.filter(evs, &match?(%Events.DiscardCard{reason: :effect}, &1))) == 3
    end

    test "CR 109.5: cast_from_own_hand? is false when cast from opponent's hand" do
      state = base_state()

      {obj_id, state} =
        put_custom_perm(state, :alice, "Spirit", 5, 2,
          zone: :stack,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :replacement,
              event: :enters_battlefield,
              applies_to: :self,
              condition: :was_cast_from_hand,
              replace_with: {:enters_with_counters, "divinity", 1}
            }
          ]
        )

      {s_false, [%Events.MoveZone{new_object_id: bf_false}]} =
        EventPipeline.apply_all(state, [
          %Events.MoveZone{
            object_id: obj_id,
            from: :stack,
            to: :battlefield,
            controller_id: :alice,
            cast?: true,
            cast_from_own_hand?: false,
            reason: :resolve
          }
        ])

      assert Map.get(s_false.objects[bf_false].counters, "divinity", 0) == 0

      {s_true, [%Events.MoveZone{new_object_id: bf_true}]} =
        EventPipeline.apply_all(state, [
          %Events.MoveZone{
            object_id: obj_id,
            from: :stack,
            to: :battlefield,
            controller_id: :alice,
            cast?: true,
            cast_from_own_hand?: true,
            reason: :resolve
          }
        ])

      assert Map.get(s_true.objects[bf_true].counters, "divinity", 0) == 1
    end
  end

  describe "Batch 12 review regression tests" do
    test "CR 603.8: sibling trigger stacked before state trigger does not duplicate the state trigger" do
      state = base_state()

      state_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :state_trigger,
        filter: :self,
        trigger_condition: {:cmp, :gte, {:object_stat, {:counters, "page"}, :self}, 4},
        condition: nil,
        targets: [],
        effect: {:change_life, :gain, :controller, 4},
        source_zones: [:battlefield]
      }

      sibling_ab = %{
        id: {:line, 2},
        line: 2,
        kind: :triggered,
        event: :counters_put,
        filter: :self,
        targets: [],
        effect: {:change_life, :gain, :controller, 1},
        source_zones: [:battlefield]
      }

      {tome, state} =
        put_custom_perm(state, :alice, "Book", nil, nil,
          types: [:artifact],
          counters: %{"page" => 3},
          abilities: [state_ab, sibling_ab]
        )

      # Put Bob's trigger first in APNAP by making Bob active so Bob's trigger stacks first,
      # or give Alice both triggers and order sibling before state trigger.
      {state, _} =
        EventPipeline.apply_all(state, [
          %Events.AddCounter{object_id: tome, kind: "page", amount: 1, from_effect?: false}
        ])

      assert length(state.pending_triggers) == 2

      {:awaiting_input, :alice, %Preme.Prompt{kind: :order_triggers, options: opts}, state, _} =
        Turn.grant_priority_with_sba(state, :alice, [])

      # Put the counters_put trigger on the stack first, then the state trigger.
      ordered_ids =
        opts.triggers
        |> Enum.sort_by(fn t -> if t.line == 2, do: 0, else: 1 end)
        |> Enum.map(& &1.id)

      {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, ordered_ids})
      # Exactly 2 triggers on the stack — state trigger must NOT have duplicated!
      assert length(Zones.ids(state, :stack)) == 2
      assert state.pending_triggers == []
      assert MapSet.size(state.in_flight_state_triggers) == 0
    end

    test "CR 104.4b: untargetable mandatory state trigger ends in a draw instead of looping forever" do
      state = base_state()

      untargetable_state_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :state_trigger,
        filter: :self,
        trigger_condition: {:cmp, :gte, {:object_stat, {:counters, "page"}, :self}, 4},
        condition: nil,
        targets: [
          %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :planeswalker}]}, count: 1}
        ],
        effect: {:destroy, {:slot, :t1}},
        source_zones: [:battlefield]
      }

      {tome, state} =
        put_custom_perm(state, :alice, "Broken Relic", nil, nil,
          types: [:artifact],
          counters: %{"page" => 3},
          abilities: [untargetable_state_ab]
        )

      {state, _} =
        EventPipeline.apply_all(state, [
          %Events.AddCounter{object_id: tome, kind: "page", amount: 1, from_effect?: false}
        ])

      {:ok, %GameState{status: :finished, outcome: :draw}, _events} =
        Turn.grant_priority_with_sba(state, :alice, [])
    end

    test "CR 108.2b / CR 111.7: library card operations ignore tokens in library" do
      state = base_state()

      {card_oid, state} =
        put_custom_perm(state, :alice, "Real Card", 2, 2, zone: {:library, :alice})

      # Insert a transient token at the top of library before SBA cleans it up.
      {tok_oid, state} =
        put_custom_perm(state, :alice, "Ghost Token", 1, 1,
          zone: {:library, :alice},
          kind: :token
        )

      # Put token on top of library ahead of real card.
      state = %{state | zones: Map.put(state.zones, {:library, :alice}, [tok_oid, card_oid])}
      assert Zones.card_ids(state, {:library, :alice}) == [card_oid]

      # Drawing pulls the real card, skipping the token.
      {after_draw, _} = EventPipeline.apply_all(state, [%Events.DrawCard{player_id: :alice}])
      assert length(Zones.ids(after_draw, {:hand, :alice})) == 1
      [drawn_oid] = Zones.ids(after_draw, {:hand, :alice})
      assert after_draw.objects[drawn_oid].base.name == "Real Card"
    end

    test "CR 115.7d / CR 115.8: cross-slot targeting satisfiable?, retarget, and unchanged hexproof target" do
      state = base_state()
      {_c1, state} = put_custom_perm(state, :alice, "Bear A", 2, 2)
      {c2, state} = put_custom_perm(state, :bob, "Bear B", 2, 2, keywords: [:hexproof])

      # Joint satisfiability: 2 slots with `:not_in_slot, :t1` on only 1 legal creature -> false!
      spec1 = %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}

      spec2 = %TargetSpec{
        id: :t2,
        filter: {:and, [:permanent, {:type, :creature}, {:not_in_slot, :t1}]},
        count: 1
      }

      ctx = %{controller_id: :alice, source_object_id: nil, stack_object_id: nil}
      # Only c1 is legal for Alice (c2 has hexproof).
      refute Targeting.satisfiable?(state, [spec1, spec2], ctx)

      # CR 115.7d: Changing `:t1` on a copy/retarget while `:t2` stays unchanged on a now-hexproof
      # creature must NOT be rejected as long as the `:not_in_slot` constraint still holds.
      {c3, state} = put_custom_perm(state, :alice, "Bear C", 2, 2)

      # Change :t1 from c1 -> c3, keep :t2 on c2 (which has hexproof, pre-existing illegality):
      ctx_changed_ok =
        Map.merge(ctx, %{
          chosen_targets: %{t1: [{:object, c3}], t2: [{:object, c2}]},
          changed_slots: MapSet.new([:t1])
        })

      assert :ok =
               Targeting.validate_changed_targets(
                 state,
                 spec2,
                 [{:object, c2}],
                 [{:object, c2}],
                 ctx_changed_ok
               )

      # Changing :t1 from c1 -> c2 (colliding with unchanged :t2) MUST be rejected!
      {c2_plain, state2} = put_custom_perm(state, :bob, "Plain Bear", 2, 2)

      ctx_changed_bad =
        Map.merge(ctx, %{
          chosen_targets: %{t1: [{:object, c2_plain}], t2: [{:object, c2_plain}]},
          changed_slots: MapSet.new([:t1])
        })

      assert {:error, _} =
               Targeting.validate_changed_targets(
                 state2,
                 spec2,
                 [{:object, c2_plain}],
                 [{:object, c2_plain}],
                 ctx_changed_bad
               )
    end

    test "CR 800.4a: {:objects_in, :all_graveyards, pred} excludes lost players" do
      state =
        base_state(
          turn_order: [:alice, :bob, :carol],
          players: %{
            alice: %{name: "Alice", life: 20},
            bob: %{name: "Bob", life: 20},
            carol: %{name: "Carol", life: 20}
          }
        )

      {_a_gy, state} = put_custom_perm(state, :alice, "Elf A", 1, 1, zone: {:graveyard, :alice})
      {_c_gy, state} = put_custom_perm(state, :carol, "Elf C", 1, 1, zone: {:graveyard, :carol})

      # Mark Carol as lost.
      state = put_in(state.players[:carol].lost?, true)

      objs =
        Eval.resolve_objects(
          state,
          {:objects_in, :all_graveyards, {:and, [:card, {:type, :creature}]}},
          %{controller_id: :alice}
        )

      assert length(objs) == 1
    end

    test "ManaPool.add_special/4 preserves combined tag, restriction, on_spend_effect, and persist_until_eot?" do
      pool =
        ManaPool.new()
        |> ManaPool.add_special(:G, 1,
          tag: :my_tag,
          restriction: {:type, :creature},
          on_spend_effect: %{
            filter: {:type, :creature},
            duration: :until_end_of_turn,
            modifications: [{:layer6, {:grant_keyword, :haste}}]
          },
          persist_until_eot?: true
        )

      assert ManaPool.total(pool) == 1
      # Surviving step end (`ManaPool.empty/1`) keeps `persist_until_eot?` mana intact!
      {after_step, _removed} = ManaPool.empty(pool)
      assert ManaPool.total(after_step) == 1
      [unit] = after_step.units
      assert unit.tag == :my_tag
      assert unit.restriction == {:type, :creature}
      assert unit.on_spend_effect != nil
      assert unit.persist_until_eot? == true
    end

    test "Validator rejects cross-slot predicates outside TargetSpec and target slots in trigger condition" do
      assert {:error, {:unsupported_predicate, {:not_in_slot, :t1}}} =
               Validator.validate_predicate({:not_in_slot, :t1})

      assert {:error, {:unsupported_predicate, {:attached_to_slot, :t1}}} =
               Validator.validate_predicate({:attached_to_slot, :t1})

      bad_trigger = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :enters_battlefield,
        filter: :self,
        condition: {:exists, {:slot, :t1}},
        targets: [
          %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
        ],
        effect: {:destroy, {:slot, :t1}},
        source_zones: [:battlefield]
      }

      assert {:error, {:undeclared_target_slot, :t1, _}} = Validator.validate_ability(bad_trigger)
    end

    test "CR 107.1b: {:max_stat, :power, subj} returns negative signed max for non-empty negative creatures" do
      state = base_state()
      {_c1, state} = put_custom_perm(state, :alice, "Weakling A", -2, 2)
      {_c2, state} = put_custom_perm(state, :alice, "Weakling B", -5, 2)

      assert {:ok, -2} =
               Eval.eval_int_checked(
                 state,
                 {:max_stat, :power,
                  {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}]}}},
                 %{controller_id: :alice},
                 %{}
               )

      # Empty set still returns 0.
      assert {:ok, 0} =
               Eval.eval_int_checked(
                 state,
                 {:max_stat, :power,
                  {:objects_in, :battlefield, {:and, [:permanent, {:type, :artifact}]}}},
                 %{controller_id: :alice},
                 %{}
               )
    end

    test "CR 608.2b: register_effect keeps sibling modifications when dynamic modify_pt returns :no_information" do
      state = base_state()
      {c1, state} = put_custom_perm(state, :alice, "Target", 2, 2)

      # :t1 is valid (c1), :t2 is illegal (empty in targets, present in illegal_targets)
      # so Eval.eval_int_checked({:object_stat, :power, {:slot, :t2}}) returns :no_information.
      op =
        {:register_effect, :continuous,
         %{
           duration: :until_end_of_turn,
           target: {:slot, :t1},
           modifications: [
             {:layer7c, {:modify_pt, {{:object_stat, :power, {:slot, :t2}}, 0}}},
             {:layer6, {:grant_keyword, :trample}}
           ]
         }}

      ctx = %{
        controller_id: :alice,
        source_object_id: nil,
        targets: %{t1: [{:object, c1}], t2: []},
        illegal_targets: %{t2: [{:object, 99_999}]}
      }

      assert :no_information =
               Eval.eval_int_checked(state, {:object_stat, :power, {:slot, :t2}}, ctx, %{})

      {:ok, next_state, _events} = VM.run(state, op, ctx)

      assert [%ContinuousEffect{modifications: [{:layer6, {:grant_keyword, :trample}}]}] =
               next_state.continuous_effects

      chars = Preme.Characteristics.get!(next_state, c1)
      assert MapSet.member?(chars.keywords, :trample)
      assert chars.power == 2
    end
  end
end
