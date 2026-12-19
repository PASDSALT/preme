defmodule Preme.QualityGateReviewFixesTest do
  @moduledoc """
  Regression tests for the Quality Gate 2 review findings across engine,
  IR validator/eval, templates, and oracle adapter.
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.CombatState
  alias Preme.ContinuousEffect
  alias Preme.DelayedTrigger
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.IR.Validator
  alias Preme.Layers
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.ReplacementEffect
  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Slots
  alias Preme.TestCardStore
  alias Preme.Triggers
  alias Preme.Zones

  setup_all do
    {:ok, library} = Templates.load()
    store = TestCardStore.default!()
    %{library: library, store: store}
  end

  defp base_state(alice_opts, bob_opts \\ []) do
    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: %{
          alice: Map.merge(%{name: "Alice", life: 20}, Map.new(alice_opts)),
          bob: Map.merge(%{name: "Bob", life: 20}, Map.new(bob_opts))
        }
      })

    {state, labels}
  end

  defp oid_for(state, labels, lbl) do
    Projection.omniscient(state).entity_to_object[labels[lbl]]
  end

  describe "Finding #1: {X} activated ability with X=0 checks non-mana costs" do
    test "rejects activating tapped permanent when X=0" do
      art = %CardDefinition{
        oracle_id: "qgr-f1",
        name: "Test X Tapper",
        layout: "normal",
        types: [:artifact],
        mana_cost: %{generic: 1},
        mana_value: 1,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [{:mana, %{X: 1}}, :tap],
            targets: [],
            effect: {:change_life, :gain, :controller, 1},
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      {state, labels} = base_state(battlefield: [%{card_def: art, label: "art", tapped?: true}])
      art_oid = oid_for(state, labels, "art")

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_x}, st1, _} =
               Engine.handle_action(state, :alice, {:activate_ability, art_oid, {:line, 1}})

      assert {:error, :already_tapped} = Engine.handle_action(st1, :alice, {:respond, 0})
    end
  end

  describe "Finding #3: floating ReplacementEffect defaults affected_object_ids to nil" do
    test "permanent floating replacement survives cleanup step" do
      {state, _} = base_state([])

      rep = %ReplacementEffect{
        id: 1,
        kind: :replacement,
        source_object_id: 999,
        controller_id: :alice,
        duration: :permanent,
        pattern: {:gain_life, :you},
        modification: {:multiply, 2},
        timestamp: 1
      }

      assert rep.affected_object_ids == nil
      state = %{state | replacement_effects: [rep]}

      {after_cleanup, _} =
        EventPipeline.apply_all(state, [
          %Events.ExpireContinuousEffects{duration: :until_end_of_turn}
        ])

      assert length(after_cleanup.replacement_effects) == 1
    end
  end

  describe "Finding #4: instants/sorceries cannot enter battlefield and MoveZone enforces owner private zones" do
    test "MoveZone drops instant moving to battlefield and redirects hand to owner" do
      inst = %CardDefinition{
        oracle_id: "qgr-f4",
        name: "Test Instant",
        layout: "normal",
        types: [:instant],
        mana_cost: %{U: 1},
        mana_value: 1,
        supported?: true
      }

      {state, labels} = base_state(graveyard: [%{card_def: inst, label: "inst"}])
      inst_oid = oid_for(state, labels, "inst")

      {st1, evs1} =
        EventPipeline.apply_all(state, [
          %Events.MoveZone{
            object_id: inst_oid,
            from: {:graveyard, :alice},
            to: :battlefield,
            controller_id: :alice,
            reason: :effect
          }
        ])

      assert evs1 == []
      assert Zones.ids(st1, :battlefield) == []
      assert inst_oid in Zones.ids(st1, {:graveyard, :alice})

      # CR 400.3: moving Alice's card to Bob's hand redirects to Alice's hand.
      {st2, _} =
        EventPipeline.apply_all(state, [
          %Events.MoveZone{
            object_id: inst_oid,
            from: {:graveyard, :alice},
            to: {:hand, :bob},
            controller_id: :bob,
            reason: :effect
          }
        ])

      assert Zones.ids(st2, {:hand, :bob}) == []
      assert length(Zones.ids(st2, {:hand, :alice})) == 1
    end
  end

  describe "Finding #10: GameState serialization version bump and struct validation" do
    test "format_version is 10 and rejects stale envelopes and corrupted nested structs", %{
      store: store
    } do
      {state, _} = base_state([])
      assert state.format_version == 10
      bin = GameState.to_binary(state)
      assert {:ok, decoded} = GameState.from_binary(bin)
      assert decoded.format_version == 10

      stale_v9 = :erlang.term_to_binary({:preme_game_state, 9, %{state | format_version: 9}})
      assert {:error, {:unsupported_state_version, 9}} = GameState.from_binary(stale_v9)

      stale_v8 = :erlang.term_to_binary({:preme_game_state, 8, %{state | format_version: 8}})
      assert {:error, {:unsupported_state_version, 8}} = GameState.from_binary(stale_v8)

      stale_v7 = :erlang.term_to_binary({:preme_game_state, 7, %{state | format_version: 7}})
      assert {:error, {:unsupported_state_version, 7}} = GameState.from_binary(stale_v7)

      stale_v6 = :erlang.term_to_binary({:preme_game_state, 6, %{state | format_version: 6}})
      assert {:error, {:unsupported_state_version, 6}} = GameState.from_binary(stale_v6)

      stale_v1 = :erlang.term_to_binary({:preme_game_state, 1, %{state | format_version: 1}})
      assert {:error, {:unsupported_state_version, 1}} = GameState.from_binary(stale_v1)

      stale_v2 = :erlang.term_to_binary({:preme_game_state, 2, %{state | format_version: 2}})
      assert {:error, {:unsupported_state_version, 2}} = GameState.from_binary(stale_v2)

      stale_v3 = :erlang.term_to_binary({:preme_game_state, 3, %{state | format_version: 3}})
      assert {:error, {:unsupported_state_version, 3}} = GameState.from_binary(stale_v3)

      stale_v4 = :erlang.term_to_binary({:preme_game_state, 4, %{state | format_version: 4}})
      assert {:error, {:unsupported_state_version, 4}} = GameState.from_binary(stale_v4)

      stale_v5 = :erlang.term_to_binary({:preme_game_state, 5, %{state | format_version: 5}})
      assert {:error, {:unsupported_state_version, 5}} = GameState.from_binary(stale_v5)

      bad_counters = :erlang.term_to_binary({:preme_game_state, 10, %{state | counters: %{}}})
      assert {:error, :invalid_saved_state} = GameState.from_binary(bad_counters)

      bad_sched = :erlang.term_to_binary({:preme_game_state, 10, %{state | turn_schedule: %{}}})
      assert {:error, :invalid_saved_state} = GameState.from_binary(bad_sched)

      bad_combat = :erlang.term_to_binary({:preme_game_state, 10, %{state | combat: %{}}})
      assert {:error, :invalid_saved_state} = GameState.from_binary(bad_combat)

      # Non-nil %CombatState{} reached through Engine.handle_action round-trips cleanly in v3
      {:ok, cub} = Preme.CardStore.fetch_by_name(store, "Bear Cub")

      {c_state, c_labels} =
        base_state([battlefield: [%{card_def: cub, label: "atk"}]],
          battlefield: [%{card_def: cub, label: "blk"}]
        )

      {:ok, c1, _} = Engine.handle_action(c_state, :alice, :pass_priority)
      {:ok, c2, _} = Engine.handle_action(c1, :bob, :pass_priority)
      {:ok, c3, _} = Engine.handle_action(c2, :alice, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :declare_attackers} = atk_pr, c4, _} =
        Engine.handle_action(c3, :bob, :pass_priority)

      atk_oid = oid_for(c4, c_labels, "atk")
      blk_oid = oid_for(c4, c_labels, "blk")

      {:ok, c5, _} =
        Engine.handle_action(c4, :alice, {:respond, atk_pr.id, %{atk_oid => {:player, :bob}}})

      {:ok, c6, _} = Engine.handle_action(c5, :alice, :pass_priority)

      {:awaiting_input, :bob, %Prompt{kind: :declare_blockers} = blk_pr, c7, _} =
        Engine.handle_action(c6, :bob, :pass_priority)

      {:ok, c8, _} = Engine.handle_action(c7, :bob, {:respond, blk_pr.id, %{blk_oid => atk_oid}})
      assert %CombatState{attackers_declared?: true, blockers_declared?: true} = c8.combat

      c8_bin = GameState.to_binary(c8)
      assert {:ok, c8_decoded} = GameState.from_binary(c8_bin)
      assert %CombatState{attackers_declared?: true, blockers_declared?: true} = c8_decoded.combat
      assert c8_decoded.combat == c8.combat

      # Malformed v5 %CombatState{} missing :blockers_declared? or with non-boolean value is rejected
      missing_field_combat = Map.delete(c8.combat, :blockers_declared?)

      bad_v5_missing =
        :erlang.term_to_binary({:preme_game_state, 10, %{c8 | combat: missing_field_combat}})

      assert {:error, :invalid_saved_state} = GameState.from_binary(bad_v5_missing)

      bad_v5_nil_flag =
        :erlang.term_to_binary(
          {:preme_game_state, 10, %{c8 | combat: %{c8.combat | blockers_declared?: nil}}}
        )

      assert {:error, :invalid_saved_state} = GameState.from_binary(bad_v5_nil_flag)
    end
  end

  describe "Finding #17: granted :static_group propagates granted_timestamp" do
    test "granted static_group uses granting effect timestamp over older permanent timestamp" do
      cre = %CardDefinition{
        oracle_id: "qgr-f17",
        name: "Test Bear",
        layout: "normal",
        types: [:creature],
        subtypes: ["Bear"],
        power: 2,
        toughness: 2,
        supported?: true
      }

      {state, labels} = base_state(battlefield: [%{card_def: cre, label: "cre"}])
      cre_oid = oid_for(state, labels, "cre")

      static_group = %{
        kind: :static_group,
        statics: [
          %{
            kind: :static,
            filter: :self,
            modifications: [{:layer7b, {:set_base_pt, {5, 5}}}],
            source_zones: [:battlefield]
          }
        ]
      }

      # Older direct set_base_pt {1, 1} at timestamp 50; newer grant of static_group {5, 5} at timestamp 100.
      ce_old = %ContinuousEffect{
        id: 1,
        source_object_id: cre_oid,
        controller_id: :alice,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([cre_oid]),
        modifications: [{:layer7b, {:set_base_pt, {1, 1}}}],
        timestamp: 50
      }

      ce_grant = %ContinuousEffect{
        id: 2,
        source_object_id: cre_oid,
        controller_id: :alice,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([cre_oid]),
        modifications: [{:layer6, {:grant_ability, static_group}}],
        timestamp: 100
      }

      state = %{state | continuous_effects: [ce_old, ce_grant]}
      chars = Layers.evaluate_object(state, cre_oid)
      assert chars.power == 5
      assert chars.toughness == 5
    end
  end

  describe "Finding #20 & #37: strict keyword separators and canonical mana costs" do
    test "split_keyword_tokens rejects malformed commas around ward", %{library: lib} do
      info = %{name: "Test", types: [:creature], supertypes: []}
      assert {:unsupported, _} = Templates.compile(", ward—{2}.", info, lib)
      assert {:unsupported, _} = Templates.compile("Flying, , ward—{2}.", info, lib)
      assert {:ok, _} = Templates.compile("Flying, ward—{2}.", info, lib)
    end

    test "Slots rejects non-canonical mana costs" do
      assert {:error, _} = Slots.parse_value(:mana_cost, "{0}{W}", %{})
      assert {:error, _} = Slots.parse_value(:mana_cost, "{01}", %{})
      assert {:error, _} = Slots.parse_value(:mana_cost, "{1}{2}", %{})
      assert {:error, _} = Slots.parse_value(:mana_cost, "{W}{1}", %{})
      assert {:ok, %{generic: 2, W: 1}} = Slots.parse_value(:mana_cost, "{2}{W}", %{})
    end

    test "match_reflexive_body rejects unanchored 'it'", %{library: lib} do
      assert {:error, _} = Matcher.match_reflexive_body(lib, "Exile it.")
    end
  end

  describe "Finding #21, #22, #23: Validator hardening" do
    test "rejects layer7a CDAs and modify_pt_scaled in :effect scope" do
      assert {:error, _} = Validator.validate_modification({:layer7a, {:set_pt_cda, 3}})
      assert {:error, _} = Validator.validate_modification({:layer7a, {:set_cda_power, 3}})

      assert {:error, _} =
               Validator.validate_modification({:layer7c, {:modify_pt_scaled, {1, 1}, 2}})
    end

    test "returns error tuple instead of crashing on malformed targets" do
      bad_trig = %{
        kind: :triggered,
        event: :dies,
        filter: :self,
        targets: [:not_a_spec],
        effect: {:change_life, :gain, :controller, 1}
      }

      assert {:error, _} = Validator.validate_ability(bad_trig)
      assert {:error, _} = Validator.validate_reflexive_body({:draw_cards, :controller, 1}, :bad)
    end

    test "rejects non-player target slot in :set_controller" do
      bad_spell = %{
        kind: :spell,
        targets: [%TargetSpec{id: :t1, filter: {:type, :creature}, count: 1}],
        effect:
          {:register_effect, :continuous,
           %{
             duration: :until_end_of_turn,
             target: {:slot, :t1},
             modifications: [{:layer2, {:set_controller, {:slot, :t1}}}]
           }}
      }

      assert {:error, {:controller_slot_requires_player_target, :t1, _}} =
               Validator.validate_ability(bad_spell)
    end
  end

  describe "Finding #29: delayed end-step trigger respects dt.filter" do
    test "only fires on the matching player's end step" do
      {state, _} = base_state([])

      dt = %DelayedTrigger{
        id: 1,
        source_object_id: 1,
        source_name: "Test Source",
        controller_id: :alice,
        event: {:step_begins, :end_step},
        filter: :opponent,
        targets: [],
        effect: {:draw_cards, :controller, 1}
      }

      state = %{state | delayed_triggers: [dt], active_player_id: :alice}
      ev = %Events.StepChanged{phase: :ending, step: :end_step}

      {st_alice, fired_alice} = Triggers.collect(state, [ev], state)
      assert fired_alice == []
      assert length(st_alice.delayed_triggers) == 1

      bob_state = %{state | active_player_id: :bob}
      {st_bob, fired_bob} = Triggers.collect(bob_state, [ev], bob_state)
      assert length(fired_bob) == 1
      assert st_bob.delayed_triggers == []
    end
  end

  describe "Finding #24: cant_lose? applies to non-:effect PlayerLost events" do
    test "PlayerLost with :zero_life is prevented by cant_lose?" do
      angel = %CardDefinition{
        oracle_id: "qgr-f24",
        name: "Test Angel",
        layout: "normal",
        types: [:creature],
        power: 4,
        toughness: 4,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: {:player, :you},
            modifications: [{:rule, :cant_lose}],
            source_zones: [:battlefield]
          }
        ],
        supported?: true
      }

      {state, _} = base_state(battlefield: [%{card_def: angel, label: "angel"}])

      {after_loss, evs} =
        EventPipeline.apply_all(state, [
          %Events.PlayerLost{player_id: :alice, reason: :zero_life}
        ])

      assert evs == []
      refute after_loss.players[:alice].lost?
      assert after_loss.status == :in_progress
    end
  end

  describe "Finding #26: resolving Aura spell that is also a creature goes straight to graveyard" do
    test "CR 303.4d/i: Aura spell that is also a creature moves straight from stack to graveyard" do
      host_def = %CardDefinition{
        oracle_id: "qgr-f26-host",
        name: "Host Bear",
        layout: "normal",
        types: [:creature],
        power: 2,
        toughness: 2,
        supported?: true
      }

      aura_cre = %CardDefinition{
        oracle_id: "qgr-f26-aura",
        name: "Test Aura Creature",
        layout: "normal",
        types: [:enchantment, :creature],
        subtypes: ["Aura"],
        mana_cost: %{},
        mana_value: 0,
        power: 2,
        toughness: 2,
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :enchant, filter: {:type, :creature}}
        ],
        supported?: true
      }

      {state, labels} =
        base_state(
          battlefield: [%{card_def: host_def, label: "host"}],
          hand: [%{card_def: aura_cre, label: "aura"}]
        )

      host_oid = oid_for(state, labels, "host")
      aura_oid = oid_for(state, labels, "aura")

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_targets}, st1, _} =
               Engine.handle_action(state, :alice, {:cast_spell, aura_oid})

      assert {:ok, st2, _} = Engine.handle_action(st1, :alice, {:respond, [{:object, host_oid}]})
      assert {:ok, st3, _} = Engine.handle_action(st2, :alice, :pass_priority)
      assert {:ok, st4, evs} = Engine.handle_action(st3, :bob, :pass_priority)

      refute Enum.any?(evs, &match?(%Events.MoveZone{to: :battlefield}, &1))
      assert length(Zones.ids(st4, {:graveyard, :alice})) == 1
      assert length(Zones.ids(st4, :battlefield)) == 1
      assert {:ok, %Characteristics{types: [:creature]}} = Characteristics.get(st4, host_oid)
    end
  end
end
