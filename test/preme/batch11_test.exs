defmodule Preme.Batch11Test do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.Combat
  alias Preme.CombatState
  alias Preme.ContinuousEffect
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Validator
  alias Preme.Layers
  alias Preme.LKI
  alias Preme.ManaPool
  alias Preme.Oracle.Setup
  alias Preme.Templates
  alias Preme.TestCardStore
  alias Preme.Tokens
  alias Preme.Turn
  alias Preme.Zones

  @batch11_cards [
    "Aetherize",
    "Angelic Edict",
    "Archway Angel",
    "Armasaur Guide",
    "Authority of the Consuls",
    "Billowing Shriekmass",
    "Bloodthirsty Conqueror",
    "Crossway Troublemakers",
    "Demolition Field",
    "Dreadwing Scavenger",
    "Duress",
    "Elvish Archdruid",
    "Enigma Drake",
    "Felidar Retreat",
    "Feldon's Cane",
    "Finale of Revelation",
    "Goblin Negotiation",
    "Goblin Smuggler",
    "Harbinger of the Tides",
    "High-Society Hunter",
    "Hoarding Dragon",
    "Inspiring Paladin",
    "Joraga Invocation",
    "Juggernaut",
    "Kellan, Planar Trailblazer",
    "Maelstrom Pulse",
    "Massacre Wurm",
    "New Horizons",
    "Nine-Lives Familiar",
    "Niv-Mizzet, Visionary",
    "Pilfer",
    "Redcap Gutter-Dweller",
    "Savage Ventmaw",
    "Scrawling Crawler",
    "Slagstorm",
    "Sorcerous Spyglass",
    "Sphinx of Forgotten Lore",
    "Squad Rallier",
    "Sun-Blessed Healer",
    "Time Stop",
    "Twinblade Paladin"
  ]

  setup_all do
    store = TestCardStore.default!()
    {:ok, library} = Templates.load()
    %{store: store, library: library}
  end

  defp base_state(opts \\ []) do
    {:ok, state, _labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        players: %{
          alice: %{name: "Alice", life: Keyword.get(opts, :alice_life, 20)},
          bob: %{name: "Bob", life: Keyword.get(opts, :bob_life, 20)}
        },
        active_player_id: Keyword.get(opts, :active, :alice),
        step: Keyword.get(opts, :step, :precombat_main),
        seed: 11
      })

    state
  end

  defp put_custom_perm(state, ctrl, name, p, t, opts \\ []) do
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)
    zone = Keyword.get(opts, :zone, :battlefield)
    kws = Keyword.get(opts, :keywords, [])

    kw_abilities =
      if kws == [],
        do: [],
        else: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: kws}]

    card_def = %CardDefinition{
      oracle_id: "test-#{oid}",
      name: name,
      layout: "normal",
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, []),
      power: p,
      toughness: t,
      loyalty: Keyword.get(opts, :loyalty),
      abilities: kw_abilities ++ Keyword.get(opts, :abilities, []),
      supported?: true
    }

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      kind: Keyword.get(opts, :kind, :card),
      definition_id: card_def.oracle_id,
      owner_id: ctrl,
      controller_id: ctrl,
      observed_controller_id: ctrl,
      zone: zone,
      base: card_def,
      timestamp: ts,
      counters: Keyword.get(opts, :counters, %{}),
      damage_marked: Keyword.get(opts, :damage_marked, 0),
      entered_turn: 0,
      controlled_since_turn_start: ctrl
    }

    state = %{
      state
      | objects: Map.put(state.objects, oid, obj),
        zones: Map.update!(state.zones, zone, &(&1 ++ [oid]))
    }

    {state, oid}
  end

  defp add_card(state, store, name, owner, ctrl, zone) do
    {:ok, card_def} = CardStore.fetch_by_name(store, name)
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      kind: :card,
      definition_id: card_def.oracle_id,
      owner_id: owner,
      controller_id: ctrl,
      observed_controller_id: ctrl,
      zone: zone,
      base: card_def,
      timestamp: ts,
      entered_turn: 0,
      controlled_since_turn_start: ctrl
    }

    state = %{
      state
      | objects: Map.put(state.objects, oid, obj),
        zones: Map.update!(state.zones, zone, &(&1 ++ [oid]))
    }

    {state, oid}
  end

  describe "Batch 11 template compilation" do
    test "all 40 Batch 11 target cards plus Feldon's Cane compile cleanly", %{
      store: store,
      library: library
    } do
      assert Version.compare(library.library_version, "0.11.0") in [:eq, :gt]

      for name <- @batch11_cards do
        {:ok, card} = CardStore.fetch_by_name(store, name)
        assert card.supported?, "expected #{name} to be supported"
      end
    end

    test "CardStore valid_card_names includes real cards and excludes non-card token names", %{
      store: store
    } do
      assert MapSet.member?(store.valid_card_names, "Lightning Bolt")
      assert MapSet.member?(store.valid_card_names, "Sorcerous Spyglass")
      refute MapSet.member?(store.valid_card_names, "Legitimate Businessperson")
    end
  end

  describe "CR 509.1c global weighted must-be-blocked + menace solver" do
    test "maximizes weighted must-be-blocked requirements while respecting menace" do
      state = base_state(step: :declare_blockers)

      {state, menace_atk} =
        put_custom_perm(state, :alice, "Menace Attacker", 3, 3, keywords: [:menace])

      {state, plain_atk} = put_custom_perm(state, :alice, "Plain Attacker", 2, 2)
      {state, blk1} = put_custom_perm(state, :bob, "Blocker 1", 2, 2)
      {state, blk2} = put_custom_perm(state, :bob, "Blocker 2", 2, 2)

      # Plain attacker has 2 stacked must_be_blocked requirements (weight 2); menace has 1 (weight 1).
      effs = [
        %ContinuousEffect{
          id: 1,
          timestamp: 1,
          controller_id: :alice,
          source_object_id: plain_atk,
          duration: :until_end_of_turn,
          affected_object_ids: MapSet.new([plain_atk]),
          modifications: [{:rule, :must_be_blocked}]
        },
        %ContinuousEffect{
          id: 2,
          timestamp: 2,
          controller_id: :alice,
          source_object_id: plain_atk,
          duration: :until_end_of_turn,
          affected_object_ids: MapSet.new([plain_atk]),
          modifications: [{:rule, :must_be_blocked}]
        },
        %ContinuousEffect{
          id: 3,
          timestamp: 3,
          controller_id: :alice,
          source_object_id: menace_atk,
          duration: :until_end_of_turn,
          affected_object_ids: MapSet.new([menace_atk]),
          modifications: [{:rule, :must_be_blocked}]
        }
      ]

      combat = %CombatState{
        attackers: %{
          menace_atk => {:player, :bob},
          plain_atk => {:player, :bob}
        },
        attacker_defenders: %{
          menace_atk => :bob,
          plain_atk => :bob
        }
      }

      state = %{state | combat: combat, continuous_effects: effs}
      {:awaiting_input, :bob, _prompt, state, _evs} = Combat.enter_declare_blockers(state, [])

      # Blocking only the menace attacker (both blockers -> weight 1) fails because blocking
      # plain_atk satisfies weight 2.
      assert {:error, :must_be_blocked_requirement_unmet} =
               Engine.handle_action(
                 state,
                 :bob,
                 {:respond, %{blk1 => menace_atk, blk2 => menace_atk}}
               )

      # Blocking plain_atk with 1 blocker satisfies weight 2 (maximum possible since remaining
      # 1 blocker cannot legally block menace_atk).
      assert {:ok, _next, _events} =
               Engine.handle_action(state, :bob, {:respond, %{blk1 => plain_atk}})
    end
  end

  describe "CR 120.4a / CR 120.10 excess damage" do
    test "computes creature, deathtouch, indestructible, planeswalker, and dual-type excess damage" do
      state = base_state()
      {state, src} = put_custom_perm(state, :alice, "Source", 1, 1)

      {state, dt_src} =
        put_custom_perm(state, :alice, "Deathtouch Source", 1, 1, keywords: [:deathtouch])

      {state, bear} = put_custom_perm(state, :bob, "Bear", 2, 2, damage_marked: 1)
      {state, fresh_wall} = put_custom_perm(state, :bob, "Fresh Wall", 0, 5)

      {state, indest} =
        put_custom_perm(state, :bob, "Indestructible", 2, 3, keywords: [:indestructible])

      {state, pure_pw} =
        put_custom_perm(state, :bob, "Pure PW", nil, nil,
          types: [:planeswalker],
          counters: %{"loyalty" => 3}
        )

      {state, dual_c_wins} =
        put_custom_perm(state, :bob, "PW Creature 2/2 L5", 2, 2,
          types: [:creature, :planeswalker],
          counters: %{"loyalty" => 5}
        )

      {state, dual_pw_wins} =
        put_custom_perm(state, :bob, "PW Creature 5/5 L2", 5, 5,
          types: [:creature, :planeswalker],
          counters: %{"loyalty" => 2}
        )

      # Bear (2/2 with 1 marked): 1 remaining lethal, 5 damage -> 4 excess.
      {state, evs1} =
        EventPipeline.apply_event(state, %Events.DealDamage{
          source_id: src,
          target: {:object, bear},
          amount: 5,
          combat?: false
        })

      assert Enum.find(evs1, &match?(%Events.DealDamage{}, &1)).excess == 4

      # Indestructible 2/3 with 0 marked: 3 lethal (CR 120.4a ignores indestructible), 5 damage -> 2 excess.
      {state, evs2} =
        EventPipeline.apply_event(state, %Events.DealDamage{
          source_id: src,
          target: {:object, indest},
          amount: 5,
          combat?: false
        })

      assert Enum.find(evs2, &match?(%Events.DealDamage{}, &1)).excess == 2

      # CR 702.2c / CR 120.4a: Deathtouch source dealing 4 damage to fresh 0-damage 0/5:
      # lethal is 1, so excess is 3 (non-deathtouch would yield 0!).
      {state, evs3} =
        EventPipeline.apply_event(state, %Events.DealDamage{
          source_id: dt_src,
          target: {:object, fresh_wall},
          amount: 4,
          combat?: false
        })

      assert Enum.find(evs3, &match?(%Events.DealDamage{}, &1)).excess == 3

      # Pure planeswalker (3 loyalty) dealt 5 damage -> 2 excess.
      {state, evs_pw} =
        EventPipeline.apply_event(state, %Events.DealDamage{
          source_id: src,
          target: {:object, pure_pw},
          amount: 5,
          combat?: false
        })

      assert Enum.find(evs_pw, &match?(%Events.DealDamage{}, &1)).excess == 2

      # Dual-type 2/2 creature + 5-loyalty planeswalker dealt 4 damage:
      # creature excess = 2, planeswalker excess = 0 -> max(2, 0) = 2.
      {state, evs4} =
        EventPipeline.apply_event(state, %Events.DealDamage{
          source_id: src,
          target: {:object, dual_c_wins},
          amount: 4,
          combat?: false
        })

      assert Enum.find(evs4, &match?(%Events.DealDamage{}, &1)).excess == 2

      # Dual-type 5/5 creature + 2-loyalty planeswalker dealt 4 damage:
      # creature excess = 0, planeswalker excess = 2 -> max(0, 2) = 2.
      {_state, evs5} =
        EventPipeline.apply_event(state, %Events.DealDamage{
          source_id: src,
          target: {:object, dual_pw_wins},
          amount: 4,
          combat?: false
        })

      assert Enum.find(evs5, &match?(%Events.DealDamage{}, &1)).excess == 2
    end
  end

  describe "CR 106.4 / CR 514.2 / CR 500.5 persistent mana" do
    test "persists across step exits, loses persistence in CR 514.2, and empties on step exit" do
      pool =
        ManaPool.new()
        |> ManaPool.add(:R, 1)
        |> ManaPool.add_persistent(:R, 2)
        |> ManaPool.add_persistent(:G, 3)

      # Normal step exit empties regular mana but keeps persistent mana.
      {after_step, _removed} = ManaPool.empty(pool)
      assert ManaPool.count(after_step, :R) == 2
      assert ManaPool.count(after_step, :G) == 3

      # Spending prefers non-persistent mana before persistent mana.
      mixed = ManaPool.add(after_step, :R, 1)
      {:ok, after_spend, _sources} = ManaPool.spend_tracked(mixed, %{R: 1})
      # Both remaining :R units should still be persistent!
      {after_spend_step, _} = ManaPool.empty(after_spend)
      assert ManaPool.count(after_spend_step, :R) == 2

      # CR 514.2 ExpireContinuousEffects clears persistence without emptying yet (CR 514.3a).
      state = base_state()
      state = put_in(state.players[:alice].mana_pool, after_step)

      {state, _} =
        EventPipeline.apply_event(state, %Events.ExpireContinuousEffects{
          duration: :until_end_of_turn
        })

      assert ManaPool.count(state.players[:alice].mana_pool, :R) == 2
      assert ManaPool.count(state.players[:alice].mana_pool, :G) == 3

      # Next CR 500.5 EmptyManaPool empties all of it.
      {state, _} = EventPipeline.apply_event(state, %Events.EmptyManaPool{player_id: :alice})
      assert ManaPool.total(state.players[:alice].mana_pool) == 0
    end
  end

  describe "CR 725.1 end-the-turn cleanup and queue clearing" do
    test "exiles stack, ceases abilities without flushing triggers, clears extra phases and combat" do
      state = base_state(step: :declare_attackers)
      {state, atk} = put_custom_perm(state, :alice, "Attacker", 2, 2)

      {state, ab_oid} =
        put_custom_perm(state, :alice, "Trigger", nil, nil,
          zone: :stack,
          kind: :ability,
          types: []
        )

      state = %{
        state
        | combat: %CombatState{attackers: %{atk => {:player, :bob}}},
          turn_schedule: %{
            state.turn_schedule
            | extra_phases_after: %{combat: [:combat]},
              pending_phase_queue: [:combat],
              extra_cleanup?: true
          },
          pending_triggers: [%{id: 99, controller_id: :alice}]
      }

      state = put_in(state.players[:alice].mana_pool, ManaPool.add(ManaPool.new(), :R, 3))

      {:ok, next, _events} = Turn.end_turn_now(state, [])

      # Stack is empty, ability ceased to exist (not left in exile).
      assert Zones.ids(next, :stack) == []
      assert Zones.ids(next, :exile) == []
      refute Map.has_key?(next.objects, ab_oid)

      # Combat, extra phases, pending phase queue, skip_first_draw?, and extra_cleanup? are cleared;
      # cleanup completed without taking extra combat phases and advanced directly to Bob's turn.
      assert next.combat == nil
      assert next.turn_schedule.extra_phases_after == %{}
      assert next.turn_schedule.pending_phase_queue == []
      assert next.turn_schedule.skip_first_draw? == false
      assert next.active_player_id == :bob
      assert next.phase == :beginning
      assert ManaPool.total(next.players[:alice].mana_pool) == 0
    end

    test "ending Turn 1 during upkeep clears skip_first_draw? so Turn 2 draws normally" do
      state = base_state(step: :upkeep)

      state = %{
        state
        | turn_number: 1,
          turn_schedule: %{state.turn_schedule | skip_first_draw?: true}
      }

      {:ok, next, _events} = Turn.end_turn_now(state, [])
      assert next.active_player_id == :bob
      assert next.turn_schedule.skip_first_draw? == false
    end
  end

  describe "CR 201.4 lossless GameState serialization (valid_card_names outside state)" do
    test "to_binary/1 |> from_binary/1 is lossless and never embeds Scryfall catalog" do
      state = base_state()
      refute Map.has_key?(state, :valid_card_names)

      bin = GameState.to_binary(state)
      assert {:ok, ^state} = GameState.from_binary(bin)
    end
  end

  describe "CR 406.6 / CR 400.7 linked exile & CR 604.3 power-only CDA" do
    test "linked_exiled_ids is captured in LKI and resets on zone change" do
      state = base_state()
      {state, dragon} = put_custom_perm(state, :alice, "Dragon", 4, 4)
      {state, relic} = put_custom_perm(state, :alice, "Relic", nil, nil, types: [:artifact])

      {state, _} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: relic,
          from: :battlefield,
          to: :exile,
          link_to_source_id: dragon
        })

      [exiled_id] = Zones.ids(state, :exile)
      dragon_obj = Map.fetch!(state.objects, dragon)
      assert dragon_obj.linked_exiled_ids == [exiled_id]

      lki = LKI.from_object(dragon_obj, Characteristics.get!(state, dragon))
      assert lki.linked_exiled_ids == [exiled_id]

      reset =
        GameObject.reset_for_zone(dragon_obj, {:graveyard, :alice},
          object_id: 999,
          timestamp: 999
        )

      assert reset.linked_exiled_ids == []
    end

    test "power-only CDA sets power across all zones while preserving printed toughness", %{
      store: store
    } do
      state = base_state()
      {state, bf_oid} = add_card(state, store, "Enigma Drake", :alice, :alice, :battlefield)
      {state, hand_oid} = add_card(state, store, "Enigma Drake", :alice, :alice, {:hand, :alice})

      {state, lib_oid} =
        add_card(state, store, "Enigma Drake", :alice, :alice, {:library, :alice})

      {state, gy_oid} =
        add_card(state, store, "Enigma Drake", :alice, :alice, {:graveyard, :alice})

      {state, stack_oid} = add_card(state, store, "Enigma Drake", :alice, :alice, :stack)
      {state, _} = add_card(state, store, "Lightning Bolt", :alice, :alice, {:graveyard, :alice})
      {state, _} = add_card(state, store, "Lightning Bolt", :alice, :alice, {:graveyard, :alice})
      {state, _} = add_card(state, store, "Lightning Bolt", :alice, :alice, {:graveyard, :alice})

      chars = Layers.evaluate_all(state)

      for oid <- [bf_oid, hand_oid, lib_oid, gy_oid, stack_oid] do
        assert chars[oid].power == 3
        assert chars[oid].toughness == 4
      end
    end
  end

  describe "Batch 11 audit fix regressions" do
    test "Layer 6 granted flashback adds :flashback keyword and handles nil mana_cost as :unpayable" do
      state = base_state()

      {state, no_cost_card} =
        put_custom_perm(state, :alice, "No Cost Sorcery", nil, nil,
          zone: {:graveyard, :alice},
          types: [:sorcery]
        )

      eff = %ContinuousEffect{
        id: 1,
        timestamp: 1,
        controller_id: :alice,
        source_object_id: no_cost_card,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([no_cost_card]),
        modifications: [{:layer6, {:grant_ability, %{kind: :flashback, cost: :card_mana_cost}}}]
      }

      state = %{state | continuous_effects: [eff]}
      chars = Layers.evaluate_object(state, no_cost_card)
      assert MapSet.member?(chars.keywords, :flashback)
      assert Enum.any?(chars.abilities, &(&1.kind == :flashback and &1.cost == :unpayable))
      assert {:error, _} = Engine.handle_action(state, :alice, {:cast_spell, no_cost_card})
    end

    test "CR 122.1b keyword counters grant keywords in Layer 6 and fast_characteristics" do
      state = base_state()

      {state, bear} =
        put_custom_perm(state, :alice, "Counter Bear", 2, 2,
          counters: %{"flying" => 1, "lifelink" => 1}
        )

      fast = Layers.fast_characteristics(state.objects[bear])
      assert MapSet.member?(fast.keywords, :flying)
      assert MapSet.member?(fast.keywords, :lifelink)

      # With a later lose_all_abilities effect, the earlier keyword counters are removed.
      eff = %ContinuousEffect{
        id: 1,
        timestamp: 100,
        controller_id: :bob,
        source_object_id: bear,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([bear]),
        modifications: [{:layer6, :lose_all_abilities}]
      }

      chars = Layers.evaluate_object(%{state | continuous_effects: [eff]}, bear)
      refute MapSet.member?(chars.keywords, :flying)
      refute MapSet.member?(chars.keywords, :lifelink)
    end

    test "Tokens.build_definition supports parameterized keywords, supertypes, and noncreature nil P/T" do
      defn =
        Tokens.build_definition(
          %{
            name: "Relic Token",
            supertypes: [:legendary],
            colors: [:blue],
            types: [:artifact],
            subtypes: ["Clue"]
          },
          [{:ward, [{:mana, %{generic: 2}}]}]
        )

      assert defn.supertypes == [:legendary]
      assert defn.power == nil
      assert defn.toughness == nil
      assert String.starts_with?(defn.oracle_id, "token:Relic Token:-:")
    end

    test "Validator rejects dead :cast_spell + :controller/:opponent and non-attacks first_time_each_turn?" do
      ab_cast = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :cast_spell,
        filter: :controller,
        effect: {:draw_cards, :controller, 1}
      }

      assert {:error, {:incompatible_trigger_filter, :cast_spell, :controller}} =
               Validator.validate_ability(ab_cast)

      ab_first = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :dies,
        filter: :self,
        first_time_each_turn?: true,
        effect: {:draw_cards, :controller, 1}
      }

      assert {:error, {:invalid_first_time_each_turn, true, :dies, _}} =
               Validator.validate_ability(ab_first)
    end

    test "Setup rejects unreachable starting states (pregame battlefield, count on label, non-bf token)",
         %{
           store: store
         } do
      assert {:error, :battlefield_in_pregame} =
               Setup.build(
                 %{
                   "setup" => %{
                     "turn" => %{"active" => "alice", "step" => "pregame"},
                     "alice" => %{"battlefield" => ["Bear Cub"]}
                   }
                 },
                 store,
                 %{}
               )

      assert {:error, {:count_on_labeled_entry, "cub"}} =
               Setup.build(
                 %{
                   "setup" => %{
                     "turn" => %{"active" => "alice", "step" => "precombat_main"},
                     "alice" => %{
                       "battlefield" => [%{"cub" => %{"card" => "Bear Cub", "count" => 2}}]
                     }
                   }
                 },
                 store,
                 %{}
               )

      assert {:error, {:nonpermanent_on_battlefield, "Shock"}} =
               Setup.build(
                 %{
                   "setup" => %{
                     "turn" => %{"active" => "alice", "step" => "precombat_main"},
                     "alice" => %{"battlefield" => ["Shock"]}
                   }
                 },
                 store,
                 %{}
               )
    end
  end

  describe "CR 104.4b / CR 733.4-733.5 mandatory loop vs finite lethal combo" do
    test "finite Conqueror + Blight-Priest combo kills opponent instead of falsely drawing", %{
      store: store
    } do
      state = base_state(bob_life: 10)
      {state, _} = add_card(state, store, "Bloodthirsty Conqueror", :alice, :alice, :battlefield)
      {state, _} = add_card(state, store, "Marauding Blight-Priest", :alice, :alice, :battlefield)
      {state, shock_id} = add_card(state, store, "Shock", :alice, :alice, {:hand, :alice})
      state = put_in(state.players[:alice].mana_pool, ManaPool.add(ManaPool.new(), :R, 1))

      {:awaiting_input, :alice, %{kind: :choose_targets}, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, shock_id})

      {:awaiting_input, :alice, %{kind: :pay_mana}, state, _} =
        Engine.handle_action(state, :alice, {:respond, [{:player, :bob}]})

      {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, %{pay: %{R: 1}}})

      state = pass_until_done(state)
      assert state.status == :finished
      assert state.outcome == {:win, :alice}
      assert state.players[:bob].life <= 0
    end

    test "unstoppable Conqueror + Blight-Priest + Herald loop draws even with untapped land", %{
      store: store
    } do
      state = base_state(bob_life: 4)
      {state, _} = add_card(state, store, "Bloodthirsty Conqueror", :alice, :alice, :battlefield)
      {state, _} = add_card(state, store, "Marauding Blight-Priest", :alice, :alice, :battlefield)
      {state, _} = add_card(state, store, "Mountain", :alice, :alice, :battlefield)
      {state, _} = add_card(state, store, "Herald of Eternal Dawn", :bob, :bob, :battlefield)
      {state, shock_id} = add_card(state, store, "Shock", :alice, :alice, {:hand, :alice})
      state = put_in(state.players[:alice].mana_pool, ManaPool.add(ManaPool.new(), :R, 1))

      {:awaiting_input, :alice, %{kind: :choose_targets}, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, shock_id})

      {:awaiting_input, :alice, %{kind: :pay_mana}, state, _} =
        Engine.handle_action(state, :alice, {:respond, [{:player, :bob}]})

      {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, %{pay: %{R: 1}}})

      state = pass_until_done(state)
      assert state.status == :finished
      assert state.outcome == :draw
    end
  end

  defp pass_until_done(state, limit \\ 200)
  defp pass_until_done(%GameState{status: :finished} = state, _), do: state

  defp pass_until_done(%GameState{} = state, n) when n > 0 do
    pid = state.priority_player_id
    {:ok, next, _} = Engine.handle_action(state, pid, :pass_priority)
    pass_until_done(next, n - 1)
  end
end
