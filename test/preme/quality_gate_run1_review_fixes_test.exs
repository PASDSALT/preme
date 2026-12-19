defmodule Preme.QualityGateRun1ReviewFixesTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.CombatState
  alias Preme.ContinuousEffect
  alias Preme.Engine
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.IR.Eval
  alias Preme.IR.Validator
  alias Preme.LKI
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Triggers

  defp vanilla_creature(id, name, opts \\ []) do
    %CardDefinition{
      oracle_id: id,
      name: name,
      layout: "normal",
      types: [:creature],
      subtypes: Keyword.get(opts, :subtypes, ["Elf"]),
      colors: Keyword.get(opts, :colors, [:green]),
      mana_cost: Keyword.get(opts, :mana_cost, %{generic: 1, G: 1}),
      mana_value: Keyword.get(opts, :mana_value, 2),
      power: Keyword.get(opts, :power, 2),
      toughness: Keyword.get(opts, :toughness, 2),
      abilities: Keyword.get(opts, :abilities, []),
      supported?: true
    }
  end

  defp base_state(players_setup) do
    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: :alice,
        step: :precombat_main,
        players: players_setup
      })

    {state, labels}
  end

  defp oid_for(state, labels, label) do
    eid = Map.fetch!(labels, label)

    Enum.find_value(state.objects, fn
      {oid, %GameObject{entity_id: ^eid}} -> oid
      _ -> nil
    end)
  end

  describe "Finding #4 & #16: Layers -> Eval avoids infinite recursion and counts off-battlefield cards" do
    test "CDA count_distinct over graveyard and static condition with lki_matches terminate cleanly" do
      gy1 = vanilla_creature("gy1", "Card Alpha")
      gy2 = vanilla_creature("gy2", "Card Beta")

      cda_creature =
        vanilla_creature("cda1", "CDA Creature",
          power: {:dynamic, "*"},
          toughness: {:dynamic, "*"},
          abilities: [
            %{
              id: 1,
              kind: :static,
              filter: :self,
              modifications: [
                {:layer7a,
                 {:set_pt_cda, {:count_distinct, :name, {:objects_in, :your_graveyard, :card}}}}
              ]
            },
            %{
              id: 2,
              kind: :static,
              filter: :self,
              condition: {:lki_matches, :self, {:type, :creature}},
              modifications: [{:layer6, {:grant_keyword, :vigilance}}]
            }
          ]
        )

      {state, labels} =
        base_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [%{label: :cda, card_def: cda_creature}],
            graveyard: [%{card_def: gy1}, %{card_def: gy2}]
          },
          bob: %{name: "Bob", life: 20}
        })

      cda_oid = oid_for(state, labels, :cda)
      chars = Characteristics.get!(state, cda_oid)
      assert chars.power == 2
      assert chars.toughness == 2
      assert MapSet.member?(chars.keywords, :vigilance)
    end
  end

  describe "Finding #5: Cast Enchant-player Aura enters attached to player (CR 608.3c)" do
    test "resolving Enchant player Aura attaches to targeted player and survives SBA" do
      aura = %CardDefinition{
        oracle_id: "aura_player",
        name: "Curse Aura",
        layout: "normal",
        types: [:enchantment],
        subtypes: ["Aura"],
        colors: [:black],
        mana_cost: %{B: 1},
        mana_value: 1,
        abilities: [
          %{id: 1, kind: :enchant, filter: :player}
        ],
        supported?: true
      }

      {state, labels} =
        base_state(%{
          alice: %{name: "Alice", life: 20, hand: [%{label: :curse, card_def: aura}]},
          bob: %{name: "Bob", life: 20}
        })

      state = update_in(state.players[:alice].mana_pool, &Preme.ManaPool.add(&1, :B, 1))
      curse_oid = oid_for(state, labels, :curse)

      {:awaiting_input, :alice, %{kind: :choose_targets}, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, curse_oid})

      {:awaiting_input, :alice, %{kind: :pay_mana}, state, _} =
        Engine.handle_action(state, :alice, {:respond, [{:player, :bob}]})

      {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, %{pay: %{B: 1}}})
      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)
      {:ok, state, _} = Engine.handle_action(state, :bob, :pass_priority)

      live_curse_oid = oid_for(state, labels, :curse)
      curse_obj = Map.fetch!(state.objects, live_curse_oid)
      assert curse_obj.zone == :battlefield
      assert curse_obj.attached_to == {:player, :bob}
    end
  end

  describe "Finding #7: CR 122.1b keyword counters" do
    test "grants decayed/exalted/shadow, ignores defender, and applies to off-battlefield cards" do
      cre = vanilla_creature("kw1", "Counter Bear")

      {state, labels} =
        base_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [%{label: :bf, card_def: cre}],
            exile: [%{label: :ex, card_def: cre}]
          },
          bob: %{name: "Bob", life: 20}
        })

      bf_oid = oid_for(state, labels, :bf)
      ex_oid = oid_for(state, labels, :ex)

      state =
        state
        |> put_in([Access.key!(:objects), bf_oid, Access.key!(:counters)], %{
          "decayed" => 1,
          "exalted" => 1,
          "shadow" => 1,
          "defender" => 1
        })
        |> put_in([Access.key!(:objects), ex_oid, Access.key!(:counters)], %{"flying" => 1})

      bf_chars = Characteristics.get!(state, bf_oid)
      assert MapSet.member?(bf_chars.keywords, :decayed)
      assert MapSet.member?(bf_chars.keywords, :exalted)
      assert MapSet.member?(bf_chars.keywords, :shadow)
      refute MapSet.member?(bf_chars.keywords, :defender)

      ex_chars = Characteristics.get!(state, ex_oid)
      assert MapSet.member?(ex_chars.keywords, :flying)
    end
  end

  describe "Finding #12: Failed-condition player continuous effect does not apply (CR 613.6)" do
    test "player keyword and rule effects stay inactive when condition fails in earlier layer" do
      {state, _labels} =
        base_state(%{
          alice: %{name: "Alice", life: 20},
          bob: %{name: "Bob", life: 20}
        })

      eff = %ContinuousEffect{
        id: 1,
        source_object_id: nil,
        source_entity_id: nil,
        controller_id: :alice,
        timestamp: 1,
        duration: :permanent,
        filter: {:player, :you},
        condition: {:cmp, :gte, {:life_total, :controller}, 30},
        modifications: [
          {:layer6, {:grant_keyword, :flying}},
          {:player, {:grant_keyword, :hexproof}},
          {:rule, {:extra_land_plays, 2}}
        ]
      }

      state = %{state | continuous_effects: [eff]}
      rules = Characteristics.rule_effects(state)

      refute MapSet.member?(Map.get(rules.player_keywords, :alice, MapSet.new()), :hexproof)
      assert Map.get(rules.extra_land_plays, :alice, 0) == 0

      # Positive control: when condition is met at 30 life, both player keyword and rule apply.
      state_at_30 = put_in(state.players[:alice].life, 30)
      rules_at_30 = Characteristics.rule_effects(state_at_30)
      assert MapSet.member?(Map.get(rules_at_30.player_keywords, :alice, MapSet.new()), :hexproof)
      assert Map.get(rules_at_30.extra_land_plays, :alice, 0) == 2
    end
  end

  describe "Finding #13: hexproof_from uses LKI zone/kind for departed permanent sources" do
    test "ability from departed permanent does not match hexproof_from :spell but still blocks matching color/permanent" do
      hex_spell_cre =
        vanilla_creature("h1", "Hexproof Spell Target",
          abilities: [%{id: 1, kind: :keyword, keywords: [{:hexproof_from, :spell}]}]
        )

      hex_green_cre =
        vanilla_creature("h2", "Hexproof Green Target",
          abilities: [
            %{id: 1, kind: :keyword, keywords: [{:hexproof_from, {:color, :green}}]}
          ]
        )

      hex_perm_cre =
        vanilla_creature("h3", "Hexproof Permanent Target",
          abilities: [%{id: 1, kind: :keyword, keywords: [{:hexproof_from, :permanent}]}]
        )

      src_cre = vanilla_creature("s1", "Departed Green Source", colors: [:green])

      {state, labels} =
        base_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [
              %{label: :target_spell, card_def: hex_spell_cre},
              %{label: :target_green, card_def: hex_green_cre},
              %{label: :target_perm, card_def: hex_perm_cre}
            ]
          },
          bob: %{name: "Bob", life: 20, battlefield: [%{label: :src, card_def: src_cre}]}
        })

      target_spell_oid = oid_for(state, labels, :target_spell)
      target_green_oid = oid_for(state, labels, :target_green)
      target_perm_oid = oid_for(state, labels, :target_perm)
      src_oid = oid_for(state, labels, :src)
      src_lki = LKI.capture(state, src_oid)

      state = %{
        state
        | objects: Map.delete(state.objects, src_oid),
          zones: Map.update!(state.zones, :battlefield, &List.delete(&1, src_oid)),
          lki: Map.put(state.lki, src_oid, src_lki)
      }

      ctx = %{controller_id: :bob, source_object_id: src_oid, source_lki: src_lki}
      assert Targeting.can_be_targeted?(state, {:object, target_spell_oid}, ctx)
      refute Targeting.can_be_targeted?(state, {:object, target_green_oid}, ctx)
      refute Targeting.can_be_targeted?(state, {:object, target_perm_oid}, ctx)
    end
  end

  describe "Finding #14 & #15: Eval illegal-target recursion and departed blocker LKI" do
    test "illegal_target_slot catches graveyard_of and predicate slot refs" do
      {state, _labels} =
        base_state(%{
          alice: %{name: "Alice", life: 20},
          bob: %{name: "Bob", life: 20}
        })

      ctx = %{
        controller_id: :alice,
        targets: %{t1: []},
        illegal_targets: %{t1: [{:player, :bob}]}
      }

      assert :no_information ==
               Eval.eval_int_checked(
                 state,
                 {:count, {:objects_in, {:graveyard_of, {:slot, :t1}}, :card}},
                 ctx
               )

      assert :no_information ==
               Eval.eval_int_checked(
                 state,
                 {:count, {:objects_in, :battlefield, {:controller, {:slot, :t1}}}},
                 ctx
               )
    end

    test "lki_matches recognizes departed blockers via blocking? and returns false on empty non-target" do
      cre = vanilla_creature("b1", "Blocker")

      {state, labels} =
        base_state(%{
          alice: %{name: "Alice", life: 20},
          bob: %{name: "Bob", life: 20, battlefield: [%{label: :blk, card_def: cre}]}
        })

      blk_oid = oid_for(state, labels, :blk)
      state = %{state | combat: %CombatState{blockers: %{blk_oid => [999]}}}
      lki = LKI.capture(state, blk_oid)
      assert lki.blocking? == true

      state = %{
        state
        | objects: Map.delete(state.objects, blk_oid),
          zones: Map.update!(state.zones, :battlefield, &List.delete(&1, blk_oid)),
          lki: Map.put(state.lki, blk_oid, lki)
      }

      assert {:ok, true} ==
               Eval.eval_bool_checked(
                 state,
                 {:lki_matches, :self, :attacking_or_blocking},
                 %{controller_id: :bob, source_object_id: blk_oid}
               )

      assert {:ok, false} ==
               Eval.eval_bool_checked(
                 state,
                 {:lki_matches, :enchanted_object, {:type, :creature}},
                 %{controller_id: :bob, source_object_id: blk_oid}
               )
    end
  end

  describe "Finding #17: change_all retargeting forbids permuting a single non-divided slot (CR 115.7a)" do
    test "swapping [A, B] -> [B, A] in one non-divided multi-target slot is rejected" do
      cre1 = vanilla_creature("c1", "Bear One")
      cre2 = vanilla_creature("c2", "Bear Two")

      spell = %CardDefinition{
        oracle_id: "sp1",
        name: "Two Target Spell",
        layout: "normal",
        types: [:instant],
        colors: [:blue],
        mana_cost: %{U: 1},
        mana_value: 1,
        abilities: [
          %{
            id: 1,
            kind: :spell,
            targets: [
              %TargetSpec{id: :t1, count: 2, filter: {:and, [:permanent, {:type, :creature}]}}
            ],
            effect: {:tap, {:slot, :t1}}
          }
        ],
        supported?: true
      }

      {state, labels} =
        base_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [%{label: :a, card_def: cre1}, %{label: :b, card_def: cre2}],
            hand: [%{label: :sp, card_def: spell}]
          },
          bob: %{name: "Bob", life: 20}
        })

      a_oid = oid_for(state, labels, :a)
      b_oid = oid_for(state, labels, :b)
      sp_oid = oid_for(state, labels, :sp)
      state = update_in(state.players[:alice].mana_pool, &Preme.ManaPool.add(&1, :U, 1))

      {:awaiting_input, :alice, %{kind: :choose_targets}, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, sp_oid})

      {:awaiting_input, :alice, %{kind: :pay_mana}, state, _} =
        Engine.handle_action(state, :alice, {:respond, [{:object, a_oid}, {:object, b_oid}]})

      {:ok, state, _} = Engine.handle_action(state, :alice, {:respond, %{pay: %{U: 1}}})
      [stack_oid] = state.zones[:stack]

      assert :no_other_legal_targets == Targeting.build_retarget_options(state, stack_oid)

      assert {:error, :must_change_target} ==
               Targeting.validate_retarget(state, stack_oid, [{:object, b_oid}, {:object, a_oid}])
    end
  end

  describe "Finding #19 & #20: IR.Validator rejects silent no-ops and multiplayer-unsafe singular expressions" do
    test "rejects invalid activated discard cost, multi-player singulars, state_trigger in any_of, and bad replacements" do
      assert {:error, _} = Validator.validate_cost_element({:discard, :card, 0})

      assert {:error, _} =
               Validator.validate_value_expr(
                 {:life_total, :each_opponent},
                 nil,
                 MapSet.new(),
                 %{}
               )

      assert {:error, _} =
               Validator.validate_effect(
                 {:register_effect, :continuous,
                  %{
                    duration: :permanent,
                    target: :self,
                    modifications: [{:layer2, {:set_controller, :each_opponent}}]
                  }}
               )

      assert {:error, _} =
               Validator.validate_ability(%{
                 kind: :triggered,
                 event: {:any_of, [:state_trigger, :dies]},
                 filter: :self,
                 effect: {:draw_cards, :controller, 1}
               })

      assert {:error, _} =
               Validator.validate_ability(%{
                 kind: :replacement,
                 pattern: {:zone_move, %{object: :any, from: :any, to: :battlefield}},
                 modification: {:redirect, :exile}
               })

      assert {:error, _} =
               Validator.validate_ability(%{
                 kind: :replacement,
                 pattern: {:damage, %{source: :any, recipient: :any}},
                 modification: :enters_tapped
               })

      assert :ok ==
               Validator.validate_effect(
                 {:let_int, :n, 2,
                  {:create_delayed_trigger,
                   %{
                     event: :cast_spell,
                     filter: :spell,
                     body: %{effect: {:draw_cards, :controller, {:var_int, :n}}}
                   }}}
               )
    end
  end

  describe "Finding #24: leaves_battlefield triggers fire on battlefield CeaseToExist (CR 603.6c)" do
    test "collects leaves_battlefield trigger on battlefield CeaseToExist" do
      ltb_cre =
        vanilla_creature("ltb1", "Observer",
          abilities: [
            %{
              id: 1,
              kind: :triggered,
              event: :leaves_battlefield,
              filter: {:predicate, {:and, [:permanent, {:type, :creature}]}},
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        )

      leaving_cre = vanilla_creature("ltb2", "Leaving Creature")

      {before_state, labels} =
        base_state(%{
          alice: %{name: "Alice", life: 20, battlefield: [%{label: :obs, card_def: ltb_cre}]},
          bob: %{name: "Bob", life: 20, battlefield: [%{label: :leaver, card_def: leaving_cre}]}
        })

      leaver_oid = oid_for(before_state, labels, :leaver)
      lki = LKI.capture(before_state, leaver_oid)

      after_state = %{
        before_state
        | objects: Map.delete(before_state.objects, leaver_oid),
          zones: Map.update!(before_state.zones, :battlefield, &List.delete(&1, leaver_oid)),
          lki: Map.put(before_state.lki, leaver_oid, lki)
      }

      cease_ev = %Events.CeaseToExist{
        object_id: leaver_oid,
        lki_snapshot: lki
      }

      {queued_state, _evs} = Triggers.collect(before_state, [cease_ev], after_state)
      assert length(queued_state.pending_triggers) == 1
    end
  end

  describe "Finding #25: Eval raises ArgumentError on malformed IR nodes" do
    test "eval_int_checked and eval_bool_checked raise instead of silently returning defaults" do
      {state, _} = base_state(%{alice: %{name: "Alice", life: 20}, bob: %{name: "Bob", life: 20}})

      assert_raise ArgumentError, fn ->
        Eval.eval_int_checked(state, {:bogus_expr, 1}, %{})
      end

      assert_raise ArgumentError, fn ->
        Eval.eval_bool_checked(state, {:bogus_cond, 1}, %{})
      end
    end
  end
end
