defmodule Preme.BatchJEngineTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.CostSolver
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.Layers
  alias Preme.LegalActions
  alias Preme.ManaPool
  alias Preme.PaymentPlanner
  alias Preme.PaymentPlanner.Prober
  alias Preme.Projection.Descriptions
  alias Preme.Stack
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Triggers
  alias Preme.Turn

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
        seed: 42
      })

    state
  end

  defp put_obj(state, ctrl, name, p, t, opts \\ []) do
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
      oracle_id: "bj-test-#{oid}",
      name: name,
      layout: "normal",
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, []),
      mana_cost: Keyword.get(opts, :mana_cost, %{}),
      power: p,
      toughness: t,
      abilities: kw_abilities ++ Keyword.get(opts, :abilities, []),
      supported?: true
    }

    zone_key =
      case zone do
        :battlefield -> :battlefield
        :stack -> :stack
        :exile -> :exile
        :command -> :command
        z -> {z, owner}
      end

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      kind: Keyword.get(opts, :kind, :card),
      definition_id: card_def.oracle_id,
      base: card_def,
      owner_id: owner,
      controller_id: ctrl,
      observed_controller_id: ctrl,
      zone: zone_key,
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
        zones: Map.update!(state.zones, zone_key, &(&1 ++ [oid]))
    }

    {oid, state}
  end

  defp add_mana(state, player_id, mana_map) do
    update_in(state.players[player_id].mana_pool, fn pool ->
      Enum.reduce(mana_map, pool, fn {type, amt}, acc -> ManaPool.add(acc, type, amt) end)
    end)
  end

  defp pass_both(state) do
    {:ok, state, _} = Engine.handle_action(state, state.priority_player_id, :pass_priority)
    {:ok, state, _} = Engine.handle_action(state, state.priority_player_id, :pass_priority)
    state
  end

  describe "Block #48 + CR 113.6m: activated ability moving :self from :hand onto :battlefield" do
    test "derives source_zones: [:hand], activates legally from :hand, and is rejected from :battlefield" do
      ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [{:mana, %{generic: 2}}],
        targets: [],
        effect: {:move_zone, :self, :battlefield, %{from: :hand}},
        source_zones: [:battlefield]
      }

      assert Characteristics.source_zones(ab, %{}) == [:hand]

      # Activate from :hand succeeds:
      state = base_state() |> add_mana(:alice, %{G: 2})

      {hand_oid, state} =
        put_obj(state, :alice, "Hand Land", nil, nil,
          zone: :hand,
          types: [:land],
          abilities: [ab]
        )

      legal_hand = Engine.legal_actions(state, :alice)
      assert {:activate_ability, hand_oid, {:line, 1}} in legal_hand

      {:awaiting_input, :alice, prompt, state, _} =
        Engine.handle_action(state, :alice, {:activate_ability, hand_oid, {:line, 1}})

      {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, prompt.id, :auto_pay})

      state = pass_both(state)

      assert Enum.any?(state.zones[:battlefield], fn id ->
               state.objects[id].base.name == "Hand Land"
             end)

      # Same ability on the battlefield is NOT legally activatable:
      state2 = base_state() |> add_mana(:alice, %{G: 2})

      {bf_oid, state2} =
        put_obj(state2, :alice, "BF Land", nil, nil,
          zone: :battlefield,
          types: [:land],
          abilities: [ab]
        )

      refute {:activate_ability, bf_oid, {:line, 1}} in Engine.legal_actions(state2, :alice)
    end
  end

  describe "Block #38: CR 606.2 loyalty ability granted to non-planeswalker permanent" do
    test "non-planeswalker with granted +1 loyalty ability activates once per turn and gains loyalty counters" do
      loyalty_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [{:loyalty, 1}],
        targets: [],
        effect: {:change_life, :gain, :controller, 2},
        timing: :sorcery,
        source_zones: [:battlefield]
      }

      granter_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :static,
        filter: {:and, [:permanent, {:type, :creature}, {:controller, :you}]},
        modifications: [{:layer6, {:grant_ability, loyalty_ab}}],
        source_zones: [:battlefield]
      }

      state = base_state()
      {creature_oid, state} = put_obj(state, :alice, "Bear", 2, 2)

      {_granter_oid, state} =
        put_obj(state, :alice, "Loyalty Granter", nil, nil,
          types: [:enchantment],
          abilities: [granter_ab]
        )

      legal = Engine.legal_actions(state, :alice)
      act = Enum.find(legal, &match?({:activate_ability, ^creature_oid, _}, &1))
      assert act != nil

      {:ok, state, _} = Engine.handle_action(state, :alice, act)
      assert Map.get(state.objects[creature_oid].counters, "loyalty") == 1
      state = pass_both(state)
      assert state.players[:alice].life == 22

      # Cannot activate a second loyalty ability on the same permanent this turn (CR 606.3):
      refute Enum.any?(
               Engine.legal_actions(state, :alice),
               &match?({:activate_ability, ^creature_oid, _}, &1)
             )
    end
  end

  describe "Block #17: nonstandard P/T counters (+1/+0, -0/-1) in layer 7c" do
    test "modifies P/T in layer 7c and does not cancel +1/+0 against -0/-1" do
      state = base_state()

      {oid, state} =
        put_obj(state, :alice, "Test Creature", 2, 2, counters: %{"+1/+0" => 2, "-0/-1" => 1})

      chars = Layers.evaluate_object(state, oid)
      assert chars.power == 4
      assert chars.toughness == 1
    end
  end

  describe "Block #39 + #12/#23: custom token with CDA static and noncreature Equipment token" do
    test "CDA token computes P/T dynamically and noncreature Equipment token has nil P/T" do
      cda_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :static,
        filter: :self,
        modifications: [
          {:layer7a,
           {:set_pt_cda,
            {:count,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}}}
        ],
        source_zones: [:battlefield]
      }

      equip_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [{:mana, %{generic: 2}}],
        targets: [
          %TargetSpec{
            id: :t1,
            filter: {:and, [:permanent, {:type, :creature}, {:controller, :you}]},
            count: 1
          }
        ],
        effect: {:attach_self, {:slot, :t1}},
        timing: :sorcery,
        equip?: true,
        source_zones: [:battlefield]
      }

      state = base_state()
      {src_oid, state} = put_obj(state, :alice, "Bear", 2, 2)
      ctx = %{source_id: src_oid, controller_id: :alice, targets: %{}, vars: %{}}

      {:ok, state, _} =
        VM.run(
          state,
          {:seq,
           [
             {:create_token, :controller,
              {:custom,
               %{
                 power: 0,
                 toughness: 0,
                 colors: [:green],
                 types: [:creature],
                 subtypes: ["Elemental"],
                 abilities: [cda_ab]
               }, []}, 1},
             {:create_token, :controller,
              {:custom,
               %{
                 power: nil,
                 toughness: nil,
                 colors: [],
                 types: [:artifact],
                 subtypes: ["Equipment"],
                 name: "Blade",
                 abilities: [equip_ab]
               }, []}, 1}
           ]},
          ctx
        )

      elem_oid =
        Enum.find(state.zones[:battlefield], &("Elemental" in state.objects[&1].base.subtypes))

      blade_oid =
        Enum.find(state.zones[:battlefield], &(state.objects[&1].base.name == "Blade"))

      assert elem_oid != nil
      assert blade_oid != nil

      # Bear + Elemental = 2 creatures -> Elemental is 2/2:
      elem_chars = Layers.evaluate_object(state, elem_oid)
      assert elem_chars.power == 2
      assert elem_chars.toughness == 2

      # Noncreature Equipment token has nil power & toughness (CR 208.3):
      blade_chars = Layers.evaluate_object(state, blade_oid)
      assert blade_chars.power == nil
      assert blade_chars.toughness == nil
    end
  end

  describe "Block #7: mandatory look_top_and_pick auto-resolves without prompting (Reviewer Finding #8)" do
    test "auto-resolves reveal_all + filter: :any + up_to?: false to :hand, and prompts on :library_top with >= 2 cards" do
      state = base_state()
      {src_oid, state} = put_obj(state, :alice, "Source", 1, 1)
      {_c1, state} = put_obj(state, :alice, "Card A", 1, 1, zone: :library)
      {_c2, state} = put_obj(state, :alice, "Card B", 1, 1, zone: :library)

      ctx = %{source_id: src_oid, controller_id: :alice, targets: %{}, vars: %{}}

      # To :hand -> auto-resolves with zero prompt!
      {:ok, state_hand, _} =
        VM.run(
          state,
          {:look_top_and_pick, :controller, 2, :any,
           %{
             max: 2,
             up_to?: false,
             reveal_all?: true,
             destination: :hand,
             rest_destination: :bottom_random
           }},
          ctx
        )

      assert length(state_hand.zones[{:hand, :alice}]) == 2

      # To :library_top with 2 cards -> MUST prompt for ordering (Reviewer Finding #8)!
      assert {:awaiting_input, :alice, _prompt, _state_top, _} =
               VM.run(
                 state,
                 {:look_top_and_pick, :controller, 2, :any,
                  %{
                    max: 2,
                    up_to?: false,
                    reveal_all?: true,
                    destination: :library_top,
                    rest_destination: :bottom_random
                  }},
                 ctx
               )
    end
  end

  describe "Block #47: Targeting :attached predicate resolves live host and departed LKI" do
    test "matches live attached host, rejects live unattached, and falls back to LKI when departed" do
      state = base_state()
      {host_oid, state} = put_obj(state, :alice, "Host Bear", 2, 2)
      {other_oid, state} = put_obj(state, :alice, "Other Bear", 2, 2)

      {aura_oid, state} =
        put_obj(state, :alice, "Test Aura", nil, nil,
          types: [:enchantment],
          subtypes: ["Aura"],
          attached_to: host_oid
        )

      ctx = %{controller_id: :alice, source_object_id: aura_oid}
      assert Targeting.matches_filter?(state, :attached, {:object, host_oid}, ctx)
      refute Targeting.matches_filter?(state, :attached, {:object, other_oid}, ctx)

      # Live unattached Aura does NOT fall back to stale LKI:
      unattached_state = put_in(state.objects[aura_oid].attached_to, nil)
      refute Targeting.matches_filter?(unattached_state, :attached, {:object, host_oid}, ctx)

      # Departed Aura (moved to graveyard -> LKI snapshot keeps attached_to: host_oid) falls back to LKI:
      {departed_state, _events} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: aura_oid,
          to: {:graveyard, :alice},
          controller_id: :alice,
          reason: :destroy,
          position: :top
        })

      refute Map.has_key?(departed_state.objects, aura_oid)
      assert Map.has_key?(departed_state.lki, aura_oid)
      assert Targeting.matches_filter?(departed_state, :attached, {:object, host_oid}, ctx)
      refute Targeting.matches_filter?(departed_state, :attached, {:object, other_oid}, ctx)
    end
  end

  describe "Blocks #42, #22, #33, #49, #30: runtime op/eval/description behaviors" do
    test "Block #42: {:sacrifice_by, :controller, :self} executes cleanly" do
      state = base_state()
      {oid, state} = put_obj(state, :alice, "Sac Target", 1, 1)
      ctx = %{source_object_id: oid, controller_id: :alice, targets: %{}, vars: %{}}

      {:ok, state2, _} = VM.run(state, {:sacrifice_by, :controller, :self}, ctx)
      refute oid in state2.zones[:battlefield]
    end

    test "Block #22: {:count, :each_opponent} excludes lost players" do
      state =
        base_state(
          turn_order: [:alice, :bob, :carol],
          players: %{
            alice: %{name: "Alice", life: 20},
            bob: %{name: "Bob", life: 20},
            carol: %{name: "Carol", life: 20}
          }
        )

      {src_oid, state} = put_obj(state, :alice, "Src", 1, 1)
      ctx = %{source_id: src_oid, controller_id: :alice, targets: %{}, vars: %{}}

      assert {:ok, 2} = Eval.eval_int_checked(state, {:count, :each_opponent}, ctx)

      state_bob_lost = put_in(state.players[:bob].lost?, true)
      assert {:ok, 1} = Eval.eval_int_checked(state_bob_lost, {:count, :each_opponent}, ctx)
    end

    test "Block #33: {:objects_in, :battlefield, {:attached_to_slot, :t1}} short-circuits to [] when :t1 is illegal (CR 608.2b)" do
      state = base_state()
      {host_oid, state} = put_obj(state, :alice, "Host", 2, 2)

      {_aura_oid, state} =
        put_obj(state, :alice, "Aura", nil, nil,
          types: [:enchantment],
          subtypes: ["Aura"],
          attached_to: host_oid
        )

      ctx = %{
        source_id: host_oid,
        controller_id: :alice,
        targets: %{t1: []},
        illegal_targets: %{t1: [{:object, host_oid}]},
        vars: %{}
      }

      assert [] =
               Eval.resolve_refs(
                 state,
                 {:objects_in, :battlefield, {:and, [:permanent, {:attached_to_slot, :t1}]}},
                 ctx
               )
    end

    test "Block #49: {:same_name_as, :triggering_object} formats cleanly in Projection.Descriptions" do
      assert {:ok, label} =
               Descriptions.format_predicate(
                 {:and, [:permanent, {:same_name_as, :triggering_object}]},
                 %{}
               )

      assert String.contains?(label, "same name")
    end

    test "Block #30: spell with additional sacrifice cost resolves :sacrificed_cost_object power" do
      spell_add_cost = %{
        id: {:line, 1},
        line: 1,
        kind: :additional_cost,
        cost: [{:sacrifice, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, 1}]
      }

      spell_effect = %{
        id: {:line, 2},
        line: 2,
        kind: :spell,
        targets: [],
        effect:
          {:change_life, :gain, :controller, {:object_stat, :power, :sacrificed_cost_object}}
      }

      state = base_state() |> add_mana(:alice, %{B: 1})
      {sac_oid, state} = put_obj(state, :alice, "Big Bear", 5, 5)

      {spell_oid, state} =
        put_obj(state, :alice, "Sac Gain Spell", nil, nil,
          zone: :hand,
          types: [:sorcery],
          mana_cost: %{B: 1},
          abilities: [spell_add_cost, spell_effect]
        )

      {:awaiting_input, :alice, mana_prompt, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, spell_oid})

      {:awaiting_input, :alice, sac_prompt, state, _} =
        Engine.handle_action(state, :alice, {:respond, mana_prompt.id, :auto_pay})

      {:ok, state, _} =
        Engine.handle_action(state, :alice, {:respond, sac_prompt.id, [sac_oid]})

      state = pass_both(state)
      assert state.players[:alice].life == 25
    end
  end

  describe "Blocks #19, #37, #40, #43: repeatable delayed trigger, state trigger + intervening-if, life_gained & nth_card_drawn opponent/any" do
    test "Block #19: repeatable delayed cast_spell trigger (once?: false) fires twice in the same turn" do
      state = base_state() |> add_mana(:alice, %{U: 2})
      {src_oid, state} = put_obj(state, :alice, "Src", 1, 1)
      ctx = %{source_id: src_oid, controller_id: :alice, targets: %{}, vars: %{}}

      {:ok, state, _} =
        VM.run(
          state,
          {:create_delayed_trigger,
           %{
             event: :cast_spell,
             filter: :spell,
             expires: :end_of_turn,
             once?: false,
             body: %{targets: [], effect: {:change_life, :gain, :controller, 1}}
           }},
          ctx
        )

      {s1, state} =
        put_obj(state, :alice, "Ping 1", nil, nil,
          zone: :hand,
          types: [:instant],
          mana_cost: %{U: 1},
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              targets: [],
              effect: {:change_life, :gain, :controller, 0}
            }
          ]
        )

      {s2, state} =
        put_obj(state, :alice, "Ping 2", nil, nil,
          zone: :hand,
          types: [:instant],
          mana_cost: %{U: 1},
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              targets: [],
              effect: {:change_life, :gain, :controller, 0}
            }
          ]
        )

      {:awaiting_input, :alice, p1, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, s1})

      {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, p1.id, :auto_pay})
      state = pass_both(state)
      state = pass_both(state)
      assert state.players[:alice].life == 21
      # Delayed trigger STILL present because once?: false!
      assert length(state.delayed_triggers) == 1

      {:awaiting_input, :alice, p2, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, s2})

      {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, p2.id, :auto_pay})
      state = pass_both(state)
      state = pass_both(state)
      assert state.players[:alice].life == 22
    end

    test "Blocks #40 & #43: :life_gained and {:nth_card_drawn, 2} trigger for :opponent and ignore :controller" do
      life_trig = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :life_gained,
        filter: :opponent,
        condition: nil,
        targets: [],
        effect: {:change_life, :lose, :each_opponent, 1},
        source_zones: [:battlefield]
      }

      draw_trig = %{
        id: {:line, 2},
        line: 2,
        kind: :triggered,
        event: {:nth_card_drawn, 2},
        filter: :opponent,
        condition: nil,
        targets: [],
        effect: {:change_life, :gain, :controller, 3},
        source_zones: [:battlefield]
      }

      state = base_state()

      {src_oid, state} =
        put_obj(state, :alice, "Watcher", 1, 1, abilities: [life_trig, draw_trig])

      {_a1, state} = put_obj(state, :alice, "A1", 1, 1, zone: :library)
      {_a2, state} = put_obj(state, :alice, "A2", 1, 1, zone: :library)
      {_b1, state} = put_obj(state, :bob, "B1", 1, 1, zone: :library)
      {_b2, state} = put_obj(state, :bob, "B2", 1, 1, zone: :library)

      # Controller (:alice) gaining life and drawing 2 cards MUST NOT trigger filter: :opponent:
      alice_ctx = %{source_id: src_oid, controller_id: :alice, targets: %{}, vars: %{}}

      {:ok, state_after_alice, _} =
        VM.run(
          state,
          {:seq, [{:change_life, :gain, :controller, 2}, {:draw_cards, :controller, 2}]},
          alice_ctx
        )

      assert state_after_alice.pending_triggers == []

      # Opponent (:bob) gaining life and drawing 2 cards triggers both:
      bob_ctx = %{source_id: src_oid, controller_id: :bob, targets: %{}, vars: %{}}

      {:ok, state2, _events} =
        VM.run(
          state_after_alice,
          {:seq, [{:change_life, :gain, :controller, 2}, {:draw_cards, :controller, 2}]},
          bob_ctx
        )

      assert length(state2.pending_triggers) == 2
    end

    test "Block #37: :state_trigger with intervening-if enforces trigger check, CR 603.8 suppression, and CR 603.4 resolution recheck" do
      state_trig = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :state_trigger,
        filter: :self,
        trigger_condition: {:cmp, :gte, {:object_stat, {:counters, "page"}, :self}, 4},
        condition: :during_your_turn,
        targets: [],
        effect: {:move_zone, :self, :exile, %{}},
        source_zones: [:battlefield]
      }

      # Active player is :bob (NOT :alice's turn) -> intervening-if false -> does NOT trigger:
      state_bob_turn = base_state(active: :bob)

      {_oid, state_bob_turn} =
        put_obj(state_bob_turn, :alice, "Page Book", nil, nil,
          types: [:artifact],
          counters: %{"page" => 4},
          abilities: [state_trig]
        )

      {state_bob_turn, _} = Triggers.collect_state_triggers(state_bob_turn)
      assert state_bob_turn.pending_triggers == []

      # Active player is :alice -> both trigger_condition AND condition true -> triggers once:
      state_alice_turn = base_state(active: :alice)

      {book_oid, state_alice_turn} =
        put_obj(state_alice_turn, :alice, "Page Book", nil, nil,
          types: [:artifact],
          counters: %{"page" => 4},
          abilities: [state_trig]
        )

      {state_with_pending, _} = Triggers.collect_state_triggers(state_alice_turn)
      assert length(state_with_pending.pending_triggers) == 1

      # Flush onto stack:
      {:ok, on_stack_state, _} = Turn.grant_priority_with_sba(state_with_pending, :alice, [])
      assert length(on_stack_state.zones[:stack]) == 1

      # CR 603.8: While the state trigger is on the stack, it MUST NOT trigger a second time:
      {after_recollect, _} = Triggers.collect_state_triggers(on_stack_state)
      assert after_recollect.pending_triggers == []

      # CR 603.4: If the intervening-if condition becomes false before resolution, nothing happens:
      false_at_res = %{on_stack_state | active_player_id: :bob, priority_player_id: :bob}
      after_false_res = pass_both(false_at_res)
      assert book_oid in after_false_res.zones[:battlefield]

      # Contrast: when intervening-if remains true on resolution, the permanent IS exiled:
      true_at_res = %{on_stack_state | priority_player_id: :alice}
      after_true_res = pass_both(true_at_res)
      refute book_oid in after_true_res.zones[:battlefield]
    end
  end

  describe "Audit F1: simultaneous non-mana cost payability (CR 118.3, 601.2h, 602.2b)" do
    test "Exile self and Return self to hand exclude source from combined sacrifice cost" do
      exile_sac_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [{:exile, :self}, {:sacrifice, {:and, [:permanent, {:type, :artifact}]}, 1}],
        targets: [],
        effect: {:draw_cards, :controller, 1},
        source_zones: [:battlefield]
      }

      return_sac_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [
          {:return_to_hand, :self},
          {:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1}
        ],
        targets: [],
        effect: {:draw_cards, :controller, 1},
        source_zones: [:battlefield]
      }

      # Lone artifact with Exile self + Sacrifice artifact -> unpayable upfront, absent from legal_actions
      state = base_state()

      {art_oid, state} =
        put_obj(state, :alice, "ExileAndSac", nil, nil,
          types: [:artifact],
          abilities: [exile_sac_ab]
        )

      refute {:activate_ability, art_oid, {:line, 1}} in LegalActions.for_player(state, :alice)

      assert {:error, :unpayable_cost} =
               Engine.handle_action(state, :alice, {:activate_ability, art_oid, {:line, 1}})

      # Adding a second artifact makes it legal, and candidates exclude self:
      {other_art, state_with_2} =
        put_obj(state, :alice, "Fodder", nil, nil, types: [:artifact])

      assert {:activate_ability, art_oid, {:line, 1}} in LegalActions.for_player(
               state_with_2,
               :alice
             )

      assert {:awaiting_input, :alice, %{kind: :pay_cost_objects, options: %{candidates: cands}},
              _, _} =
               Engine.handle_action(
                 state_with_2,
                 :alice,
                 {:activate_ability, art_oid, {:line, 1}}
               )

      assert cands == [other_art]

      # Animated Recurring Nightmare shape: creature with Return self + Sacrifice creature -> unpayable alone
      state2 = base_state()

      {rn_oid, state2} =
        put_obj(state2, :alice, "ReturnAndSac", 3, 3,
          types: [:enchantment, :creature],
          abilities: [return_sac_ab]
        )

      refute {:activate_ability, rn_oid, {:line, 1}} in LegalActions.for_player(state2, :alice)

      assert {:error, :unpayable_cost} =
               Engine.handle_action(state2, :alice, {:activate_ability, rn_oid, {:line, 1}})
    end

    test "multi-sacrifice cost checks disjoint assignment upfront, rejects deadlocking step-1 pick, and succeeds via LegalActions when assignable" do
      multi_sac_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [
          {:sacrifice, {:and, [:permanent, {:type, :artifact}]}, 1},
          {:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1}
        ],
        targets: [],
        effect: {:draw_cards, :controller, 1},
        source_zones: [:battlefield]
      }

      # Single artifact creature cannot pay both Sacrifice artifact AND Sacrifice creature
      state1 = base_state()

      {src_oid, state1} =
        put_obj(state1, :alice, "Engine", nil, nil,
          types: [:enchantment],
          abilities: [multi_sac_ab]
        )

      {art_creat, state1} =
        put_obj(state1, :alice, "Myr", 1, 1, types: [:artifact, :creature])

      refute {:activate_ability, src_oid, {:line, 1}} in LegalActions.for_player(state1, :alice)

      assert {:error, :unpayable_cost} =
               Engine.handle_action(state1, :alice, {:activate_ability, src_oid, {:line, 1}})

      # Adding a noncreature artifact creates a unique valid assignment (artifact -> Fodder, creature -> Myr)
      # Note: art_creat has a LOWER object_id than plain_art, so naive Enum.take(cands, 1) would deadlock!
      {plain_art, state2} = put_obj(state1, :alice, "Bauble", nil, nil, types: [:artifact])

      assert {:activate_ability, src_oid, {:line, 1}} in LegalActions.for_player(state2, :alice)

      assert {:awaiting_input, :alice, p1, st1, _} =
               Engine.handle_action(state2, :alice, {:activate_ability, src_oid, {:line, 1}})

      # Picking art_creat for step 1 deadlocks step 2 -> rejected immediately as :invalid_cost_objects
      assert {:error, :invalid_cost_objects} =
               Engine.handle_action(st1, :alice, {:respond, p1.id, [art_creat]})

      # Picking plain_art for step 1 and art_creat for step 2 commits cleanly!
      assert {:awaiting_input, :alice, p2, st2, _} =
               Engine.handle_action(st1, :alice, {:respond, p1.id, [plain_art]})

      # CR 404.3: Fodder and Myr entered the graveyard at the same time.
      {:awaiting_input, :alice, %Preme.Prompt{kind: :order_graveyard_cards} = p3, st3, _} =
        Engine.handle_action(st2, :alice, {:respond, p2.id, [art_creat]})

      assert {:ok, final_st, _} =
               Engine.handle_action(st3, :alice, {:respond, p3.id, p3.options.cards})

      assert length(final_st.zones[:stack]) == 1
    end

    test "combined tap_objects + Crew checks min-weight disjoint assignment upfront" do
      tap_and_crew_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [
          {:tap_objects, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, 1},
          {:tap_creatures_total_power, 3}
        ],
        targets: [],
        effect: {:draw_cards, :controller, 1},
        source_zones: [:battlefield]
      }

      # Lone 3/3 creature cannot pay BOTH tap a creature AND Crew 3
      state1 = base_state()

      {veh_oid, state1} =
        put_obj(state1, :alice, "Vehicle", nil, nil,
          types: [:artifact],
          subtypes: ["Vehicle"],
          abilities: [tap_and_crew_ab]
        )

      {_big, state1} = put_obj(state1, :alice, "Beast", 3, 3)

      refute {:activate_ability, veh_oid, {:line, 1}} in LegalActions.for_player(state1, :alice)

      assert {:error, :unpayable_cost} =
               Engine.handle_action(state1, :alice, {:activate_ability, veh_oid, {:line, 1}})

      # Adding a 1/1 creature allows tapping 1/1 for tap_objects and 3/3 for Crew 3
      {_small, state2} = put_obj(state1, :alice, "Token", 1, 1)

      assert {:activate_ability, veh_oid, {:line, 1}} in LegalActions.for_player(state2, :alice)
    end

    test "CR 601.2h allows tapping a permanent and then sacrificing it for the same ability" do
      tap_and_sac_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [:tap, {:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1}],
        targets: [],
        effect: {:draw_cards, :controller, 1},
        source_zones: [:battlefield]
      }

      state = base_state()
      {c_oid, state} = put_obj(state, :alice, "Shaman", 1, 1, abilities: [tap_and_sac_ab])

      assert {:activate_ability, c_oid, {:line, 1}} in LegalActions.for_player(state, :alice)

      assert {:awaiting_input, :alice, p1, st1, _} =
               Engine.handle_action(state, :alice, {:activate_ability, c_oid, {:line, 1}})

      assert p1.options.candidates == [c_oid]
      assert {:ok, final_st, _} = Engine.handle_action(st1, :alice, {:respond, p1.id, [c_oid]})
      refute c_oid in final_st.zones[:battlefield]
      assert length(final_st.zones[:stack]) == 1
    end

    test "spell with overlapping discard or remove_counters_among costs checks joint assignment upfront" do
      dual_discard_spell = %{
        id: {:line, 1},
        line: 1,
        kind: :spell,
        targets: [],
        effect: {:draw_cards, :controller, 1}
      }

      add_d1 = %{
        id: {:line, 2},
        line: 2,
        kind: :additional_cost,
        cost: [{:discard, {:type, :creature}, 1}]
      }

      add_d2 = %{
        id: {:line, 3},
        line: 3,
        kind: :additional_cost,
        cost: [{:discard, :any, 1}]
      }

      state = base_state()

      {sp_oid, state} =
        put_obj(state, :alice, "DualDiscard", nil, nil,
          zone: :hand,
          types: [:sorcery],
          mana_cost: %{},
          abilities: [dual_discard_spell, add_d1, add_d2]
        )

      {_c_card, state} = put_obj(state, :alice, "Bear", 2, 2, zone: :hand)

      # Only 1 other card in hand -> rejected upfront without opening :pay_cost_objects
      assert {:error, :unpayable_cost} =
               Engine.handle_action(state, :alice, {:cast_spell, sp_oid})

      # Overlapping remove_counters_among: 1 counter fails, 2 counters on SAME permanent succeeds (CR 122.1/601.2h)
      add_rc1 = %{
        id: {:line, 2},
        line: 2,
        kind: :additional_cost,
        cost: [{:remove_counters_among, {:and, [:permanent, {:type, :creature}]}, "+1/+1", 1}]
      }

      add_rc2 = %{
        id: {:line, 3},
        line: 3,
        kind: :additional_cost,
        cost: [{:remove_counters_among, :permanent, :any, 1}]
      }

      state_rc1 = base_state()

      {sp_rc1, state_rc1} =
        put_obj(state_rc1, :alice, "DualRC", nil, nil,
          zone: :hand,
          types: [:sorcery],
          mana_cost: %{},
          abilities: [dual_discard_spell, add_rc1, add_rc2]
        )

      {c1_oid, state_rc1} =
        put_obj(state_rc1, :alice, "OneCounter", 1, 1, counters: %{"+1/+1" => 1})

      assert {:error, :unpayable_cost} =
               Engine.handle_action(state_rc1, :alice, {:cast_spell, sp_rc1})

      state_rc2 = put_in(state_rc1.objects[c1_oid].counters, %{"+1/+1" => 2})

      assert {:cast_spell, sp_rc1, %{using: :normal}} in LegalActions.for_player(
               state_rc2,
               :alice
             )
    end

    test "PaymentPlanner and LegalActions reject unpayable battlefield costs even with set-aside mana sources" do
      pain_mana_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [:tap, {:pay_life, 1}],
        targets: [],
        effect: {:add_mana, %{R: 1}, 1},
        source_zones: [:battlefield]
      }

      exile_sac_mana_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [
          {:mana, %{generic: 1}},
          {:exile, :self},
          {:sacrifice, {:and, [:permanent, {:type, :artifact}]}, 1}
        ],
        targets: [],
        effect: {:draw_cards, :controller, 1},
        source_zones: [:battlefield]
      }

      state = base_state()

      {_pain, state} =
        put_obj(state, :alice, "Pain Land", nil, nil,
          types: [:land],
          abilities: [pain_mana_ab]
        )

      {art_oid, state} =
        put_obj(state, :alice, "Lone Artifact", nil, nil,
          types: [:artifact],
          abilities: [exile_sac_mana_ab]
        )

      {actions, stats} = LegalActions.for_player_with_stats(state, :alice)
      refute {:activate_ability, art_oid, {:line, 1}} in actions
      assert stats.unsure_count == 0

      assert {:awaiting_input, :alice, _pay_prompt, pay_state, _} =
               Engine.handle_action(state, :alice, {:activate_ability, art_oid, {:line, 1}})

      assert {:error, :unpayable_cost} =
               PaymentPlanner.plan(pay_state, :alice, sources: :all_sources)
    end

    test "CostSolver solves capacitated counter redistribution across overlapping buckets" do
      # Demand 1 wants 2 from {b1, b2}; Demand 2 wants 2 from {b1}.
      # b1 has cap 2, b2 has cap 2 -> must assign b2 to Demand 1 and b1 to Demand 2!
      assert {:ok, [a1, a2]} =
               CostSolver.find_capacitated_assignment(
                 [{2, [:b1, :b2]}, {2, [:b1]}],
                 %{b1: 2, b2: 2}
               )

      assert a1 == %{b2: 2}
      assert a2 == %{b1: 2}

      refute CostSolver.capacitated_assignable?(
               [{2, [:b1, :b2]}, {2, [:b1]}],
               %{b1: 2, b2: 1}
             )
    end
  end

  describe "Audit review findings 1, 2, 3, 5" do
    test "Finding 1: LKI source after CR 601.2g mana ability does not crash PaymentPlanner or skip conflict OIDs" do
      act_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [
          {:mana, %{generic: 1}},
          {:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1}
        ],
        targets: [],
        effect: {:draw_cards, :controller, 1},
        source_zones: [:battlefield]
      }

      sac_mana_ab = %{
        id: {:line, 2},
        line: 2,
        kind: :activated,
        cost: [{:sacrifice, :self}],
        targets: [],
        effect: {:add_mana, %{G: 1}, 1},
        source_zones: [:battlefield]
      }

      # With another creature still on the battlefield, sacrificing the source to pay mana succeeds.
      state = base_state()

      {src_oid, state} =
        put_obj(state, :alice, "Sac Source", 1, 1, abilities: [act_ab, sac_mana_ab])

      {other_oid, state} = put_obj(state, :alice, "Other Bear", 2, 2)

      {:awaiting_input, :alice, _pay_pr, pay_state, _} =
        Engine.handle_action(state, :alice, {:activate_ability, src_oid, {:line, 1}})

      {:awaiting_input, :alice, _pay_pr2, after_mana, _} =
        Engine.handle_action(pay_state, :alice, {:activate_ability, src_oid, {:line, 2}})

      assert %Preme.LKI{} = Map.get(after_mana.lki, src_oid)
      refute Map.has_key?(after_mana.objects, src_oid)

      assert {:ok, _plan} = PaymentPlanner.plan(after_mana, :alice, sources: :all_sources)

      # Direct conflict computation on an LKI source still populates :tap_objects and :sacrifice conflicts.
      snap = Layers.evaluate_snapshot(after_mana)

      conflicts =
        Stack.non_mana_cost_conflict_oids(
          after_mana,
          :alice,
          src_oid,
          [
            {:tap_objects, {:and, [:permanent, {:type, :creature}]}, 1},
            {:sacrifice, {:and, [:permanent, {:type, :creature}, :other]}, 1}
          ],
          snap
        )

      assert MapSet.member?(conflicts.tap_or_leave, other_oid)
      assert MapSet.member?(conflicts.leave, other_oid)

      # When no other creature remains after sacrificing the source, PaymentPlanner returns :unpayable_cost (no crash).
      state_solo = base_state()

      {solo_src, state_solo} =
        put_obj(state_solo, :alice, "Solo Source", 1, 1, abilities: [act_ab, sac_mana_ab])

      {:awaiting_input, :alice, _pr, solo_pay, _} =
        Engine.handle_action(state_solo, :alice, {:activate_ability, solo_src, {:line, 1}})

      {:awaiting_input, :alice, _pr2, solo_after_mana, _} =
        Engine.handle_action(solo_pay, :alice, {:activate_ability, solo_src, {:line, 2}})

      assert %Preme.LKI{} = Map.get(solo_after_mana.lki, solo_src)

      assert {:error, :unpayable_cost} =
               PaymentPlanner.plan(solo_after_mana, :alice, sources: :all_sources)
    end

    test "Finding 2: CR 605.1a battlefield-altering mana ability keeps post-mana battlefield cost legal and payable" do
      token_mana_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [:tap],
        targets: [],
        effect:
          {:seq,
           [
             {:add_mana, %{G: 1}, 1},
             {:create_token, :controller,
              {:custom,
               %{
                 name: "Saproling",
                 power: 1,
                 toughness: 1,
                 colors: [:green],
                 types: [:creature],
                 subtypes: ["Saproling"]
               }, []}, 1}
           ]},
        source_zones: [:battlefield]
      }

      forest_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [:tap],
        targets: [],
        effect: {:add_mana, %{G: 1}, 1},
        source_zones: [:battlefield]
      }

      sac_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [
          {:mana, %{G: 1}},
          {:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1}
        ],
        targets: [],
        effect: {:draw_cards, :controller, 1},
        source_zones: [:battlefield]
      }

      assert Characteristics.mana_ability?(token_mana_ab)

      state = base_state()

      {land_oid, state} =
        put_obj(state, :alice, "Saproling Grove", nil, nil,
          types: [:land],
          abilities: [token_mana_ab]
        )

      {_forest_oid, state} =
        put_obj(state, :alice, "Plain Forest", nil, nil,
          types: [:land],
          abilities: [forest_ab]
        )

      {ench_oid, state} =
        put_obj(state, :alice, "Sac Altar", nil, nil,
          types: [:enchantment],
          abilities: [sac_ab]
        )

      # Zero creatures exist pre-CR 601.2g, yet the CR 605.1a mana ability creates one:
      # CR 601.2g–h allows that creature to pay the remaining sacrifice cost.
      assert {:activate_ability, ench_oid, {:line, 1}} in LegalActions.for_player(state, :alice)

      {:awaiting_input, :alice, pay_pr, pay_state, _} =
        Engine.handle_action(state, :alice, {:activate_ability, ench_oid, {:line, 1}})

      assert {:ok, %{activations: [{^land_oid, _, _}]}} =
               PaymentPlanner.plan(pay_state, :alice, sources: :all_sources)

      # Manual sequence: activate token-making mana ability during :pay_mana, pay {G}, sacrifice the Saproling.
      {:awaiting_input, :alice, pay_pr2, pay_state2, _} =
        Engine.handle_action(pay_state, :alice, {:activate_ability, land_oid, {:line, 1}})

      assert pay_pr2.id == pay_pr.id

      {:awaiting_input, :alice, sac_pr, sac_state, _} =
        Engine.handle_action(pay_state2, :alice, {:respond, pay_pr2.id, %{pay: %{G: 1}}})

      assert sac_pr.kind == :pay_cost_objects
      assert [saproling_oid] = sac_pr.options.candidates

      {:ok, final_state, _} =
        Engine.handle_action(sac_state, :alice, {:respond, sac_pr.id, [saproling_oid]})

      assert length(final_state.zones[:stack]) == 1
    end

    test "Finding 3: duplicate {:tap_creatures_total_power, n} costs are rejected at runtime instead of summed" do
      bad_double_crew = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [{:tap_creatures_total_power, 3}, {:tap_creatures_total_power, 3}],
        targets: [],
        effect: {:draw_cards, :controller, 1},
        source_zones: [:battlefield]
      }

      state = base_state()
      {_big, state} = put_obj(state, :alice, "Five-Five", 5, 5)
      {_small, state} = put_obj(state, :alice, "One-One", 1, 1)

      {veh_oid, state} =
        put_obj(state, :alice, "Bad Vehicle", nil, nil,
          types: [:artifact],
          abilities: [bad_double_crew]
        )

      refute {:activate_ability, veh_oid, {:line, 1}} in LegalActions.for_player(state, :alice)

      assert {:error, {:unsupported_cost_element, :multiple_tap_creatures_total_power}} =
               Engine.handle_action(state, :alice, {:activate_ability, veh_oid, {:line, 1}})
    end

    test "Finding 5: Prober invalidates cached object-cost probes when battlefield tap state changes without zone moves" do
      tap_mana_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [
          {:tap_objects, {:and, [:permanent, {:type, :artifact}, {:controller, :you}]}, 1},
          {:tap_objects, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, 1}
        ],
        targets: [],
        effect: {:add_mana, %{G: 1}, 1},
        source_zones: [:battlefield]
      }

      sink_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [{:mana, %{G: 1}}],
        targets: [],
        effect: {:draw_cards, :controller, 1},
        source_zones: [:battlefield]
      }

      state = base_state()

      # At initial probe time: AC (artifact creature) and C1 (creature) are untapped; A (artifact) is tapped.
      # Prober picks AC for step 1 (artifact) and C1 for step 2 (creature), recording candidates: [AC] for step 1.
      {ac_oid, state} =
        put_obj(state, :alice, "Artifact Creature", 1, 1, types: [:artifact, :creature])

      {a_oid, state} =
        put_obj(state, :alice, "Plain Artifact", nil, nil, types: [:artifact], tapped?: true)

      {_c1_oid, state} = put_obj(state, :alice, "Plain Creature", 1, 1)

      {mana_oid, state} =
        put_obj(state, :alice, "Dual Tap Mana", nil, nil,
          types: [:enchantment],
          abilities: [tap_mana_ab]
        )

      {sink_oid, state} =
        put_obj(state, :alice, "Green Sink", nil, nil,
          types: [:enchantment],
          abilities: [sink_ab]
        )

      {:awaiting_input, :alice, _pr, pay_state, _} =
        Engine.handle_action(state, :alice, {:activate_ability, sink_oid, {:line, 1}})

      catalog = Prober.probe_sources(pay_state, :alice)
      assert Map.has_key?(catalog.outcomes_by_oid, mana_oid)

      # Tap AC and untap A (no zone move, no life change). Now A + C1 can still pay the mana ability!
      tapped_state =
        pay_state
        |> put_in([Access.key(:objects), ac_oid, Access.key(:tapped?)], true)
        |> put_in([Access.key(:objects), a_oid, Access.key(:tapped?)], false)

      refute Prober.complete_for_state?(catalog, tapped_state, :alice)

      assert {:ok, %{activations: [{^mana_oid, _, _}]}} =
               PaymentPlanner.plan(tapped_state, :alice, probes: catalog, sources: :all_sources)
    end
  end
end
