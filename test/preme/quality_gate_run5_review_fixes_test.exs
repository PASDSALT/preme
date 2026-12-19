defmodule Preme.QualityGateRun5ReviewFixesTest do
  @moduledoc """
  Unit tests for the Run 5 quality-gate review fixes and previously untested
  Run 1 & Run 2 fixes (F13). Each test is structured to fail if its underlying
  fix is reverted.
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
  alias Preme.LKI
  alias Preme.ManaPool
  alias Preme.PendingTrigger
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.Replacements
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Triggers
  alias Preme.Turn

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

  defp add_mana_to_pool(state, pid, mana_map) do
    update_in(state.players[pid].mana_pool, fn pool ->
      Enum.reduce(mana_map, pool, fn {mt, amt}, acc -> ManaPool.add(acc, mt, amt) end)
    end)
  end

  describe "Run 5 SBA fixes: two-pass Aura-creature attachment and multi-enchant Auras" do
    test "two-pass Aura-creature unattach -> graveyard does not falsely draw (CR 704.5p -> CR 704.5m)" do
      host = vanilla_creature("h1", "Host Bear")

      aura_creature = %CardDefinition{
        oracle_id: "ac1",
        name: "Living Aura",
        layout: "normal",
        types: [:enchantment, :creature],
        subtypes: ["Aura"],
        power: 2,
        toughness: 2,
        abilities: [%{id: {:line, 1}, line: 1, kind: :enchant, filter: {:type, :creature}}],
        supported?: true
      }

      {state, labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [
              %{label: :host, card_def: host},
              %{label: :aura, card_def: aura_creature, attached_to_label: :host}
            ]
          },
          bob: %{name: "Bob", life: 20}
        })

      aura_oid = oid_for(state, labels, :aura)

      assert {:ok, final_state, events} = Turn.grant_priority_with_sba(state, :alice)

      assert final_state.status == :in_progress
      assert final_state.outcome == nil
      assert final_state.zones.battlefield == [oid_for(state, labels, :host)]
      assert length(final_state.zones[{:graveyard, :alice}]) == 1
      assert Enum.any?(events, &match?(%Events.UnattachPermanent{object_id: ^aura_oid}, &1))
    end

    test "CR 702.5c: Aura with two enchant abilities must satisfy all of them" do
      art_cre =
        vanilla_creature("ac-host", "Artifact Bear", types: [:artifact, :creature])

      plain_cre = vanilla_creature("p-host", "Plain Bear", types: [:creature])

      dual_aura = %CardDefinition{
        oracle_id: "dual-aura",
        name: "Dual Enchant Aura",
        layout: "normal",
        types: [:enchantment],
        subtypes: ["Aura"],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :enchant, filter: {:type, :creature}},
          %{id: {:line, 2}, line: 2, kind: :enchant, filter: {:type, :artifact}}
        ],
        supported?: true
      }

      {state, labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [
              %{label: :good_host, card_def: art_cre},
              %{label: :bad_host, card_def: plain_cre},
              %{label: :good_aura, card_def: dual_aura, attached_to_label: :good_host},
              %{label: :bad_aura, card_def: dual_aura, attached_to_label: :bad_host}
            ]
          },
          bob: %{name: "Bob", life: 20}
        })

      good_aura_oid = oid_for(state, labels, :good_aura)
      bad_aura_oid = oid_for(state, labels, :bad_aura)

      assert {:ok, final_state, _events} = Turn.grant_priority_with_sba(state, :alice)

      assert Map.has_key?(final_state.objects, good_aura_oid)
      refute Map.has_key?(final_state.objects, bad_aura_oid)
      assert length(final_state.zones[{:graveyard, :alice}]) == 1
    end
  end

  describe "Run 5 Combat fix (CR 506.4): non-creature combatants removed from state.combat" do
    test "attacking and blocking permanents losing :creature type are removed from combat" do
      atk = vanilla_creature("atk1", "Attacker")
      blk = vanilla_creature("blk1", "Blocker")

      {state, labels} =
        build_state(
          %{
            alice: %{name: "Alice", life: 20, battlefield: [%{label: :atk, card_def: atk}]},
            bob: %{name: "Bob", life: 20, battlefield: [%{label: :blk, card_def: blk}]}
          },
          phase: :combat,
          step: :declare_blockers
        )

      atk_oid = oid_for(state, labels, :atk)
      blk_oid = oid_for(state, labels, :blk)

      combat = %CombatState{
        attackers_declared?: true,
        any_attacker_declared?: true,
        attackers: %{atk_oid => {:player, :bob}},
        attacker_defenders: %{atk_oid => :bob},
        blockers: %{blk_oid => [atk_oid]},
        blocked_by: %{atk_oid => [blk_oid]},
        blocked_attackers: MapSet.new([atk_oid])
      }

      state = %{state | combat: combat}

      deanimate_blk = %ContinuousEffect{
        id: 1,
        timestamp: 10,
        controller_id: :alice,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([blk_oid]),
        modifications: [{:layer4, {:type_change, %{card_types: {:set, [:enchantment]}}}}]
      }

      {st1, _} =
        EventPipeline.apply_event(state, %Events.RegisterContinuousEffect{effect: deanimate_blk})

      refute CombatState.blocking?(st1.combat, blk_oid)
      assert CombatState.attacking?(st1.combat, atk_oid)

      deanimate_atk = %ContinuousEffect{
        id: 2,
        timestamp: 11,
        controller_id: :bob,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([atk_oid]),
        modifications: [{:layer4, {:type_change, %{card_types: {:set, [:artifact]}}}}]
      }

      {st2, _} =
        EventPipeline.apply_event(st1, %Events.RegisterContinuousEffect{effect: deanimate_atk})

      refute CombatState.attacking?(st2.combat, atk_oid)
    end
  end

  describe "Run 5 CR 117.5 fixes: non-reversible cancel and non-final pass_priority run SBAs & flush triggers" do
    test "non-final pass_priority checks SBAs and flushes pending triggers before passing" do
      zero_cre = vanilla_creature("z1", "Doomed Bear", power: 0, toughness: 0)

      {state, labels} =
        build_state(%{
          alice: %{name: "Alice", life: 20, battlefield: [%{label: :doomed, card_def: zero_cre}]},
          bob: %{name: "Bob", life: 20}
        })

      doomed_oid = oid_for(state, labels, :doomed)
      assert {:ok, next_state, _events} = Engine.handle_action(state, :alice, :pass_priority)
      assert next_state.priority_player_id == :bob
      refute Map.has_key?(next_state.objects, doomed_oid)
      assert length(next_state.zones[{:graveyard, :alice}]) == 1
    end

    test "non-reversible :cancel during cast runs SBAs and flushes triggers before returning priority" do
      # Mana ability scries top of library (non-reversible under CR 734.1): cancelling the cast
      # cannot roll back and must check SBAs!
      non_rev_src = %CardDefinition{
        oracle_id: "nr-src",
        name: "Scry Mana Source",
        layout: "normal",
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [:tap],
            effect:
              {:seq,
               [
                 {:scry, :controller, 1},
                 {:add_mana, :G, 1}
               ]}
          }
        ],
        supported?: true
      }

      spell =
        vanilla_creature("sp1", "Expensive Bear", mana_cost: %{generic: 5, G: 1}, mana_value: 6)

      zero_cre = vanilla_creature("z2", "Zero Toughness Bear", power: 0, toughness: 0)

      {state, labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [
              %{label: :src, card_def: non_rev_src},
              %{label: :doomed, card_def: zero_cre}
            ],
            hand: [%{label: :spell, card_def: spell}],
            library: [
              %{
                label: :top,
                card_def:
                  vanilla_creature("l1", "Plains",
                    types: [:land],
                    subtypes: ["Plains"],
                    power: nil,
                    toughness: nil
                  )
              }
            ]
          },
          bob: %{name: "Bob", life: 20}
        })

      spell_oid = oid_for(state, labels, :spell)
      src_oid = oid_for(state, labels, :src)
      doomed_oid = oid_for(state, labels, :doomed)
      top_oid = oid_for(state, labels, :top)

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st1, _} =
               Engine.handle_action(state, :alice, {:cast_spell, spell_oid})

      assert {:awaiting_input, :alice, %Prompt{kind: :scry}, st2a, _} =
               Engine.handle_action(st1, :alice, {:activate_mana_ability, src_oid, {:line, 1}})

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st2, _} =
               Engine.handle_action(st2a, :alice, {:respond, %{top: [top_oid], bottom: []}})

      # Still on battlefield during CR 601.2g payment (no SBAs yet).
      assert Map.has_key?(st2.objects, doomed_oid)

      assert {:ok, st3, _events} = Engine.handle_action(st2, :alice, {:respond, :cancel})
      # Non-reversible cancel must run SBAs -> 0/0 creature goes to graveyard.
      refute Map.has_key?(st3.objects, doomed_oid)
      assert st3.priority_player_id == :alice
    end
  end

  describe "Run 5 Layer fixes: CR 208.5 nil P/T default to 0/0 and CR 613.8 Layer 4 dependencies" do
    test "CR 208.5: noncreature with nil P/T becoming a creature in Layer 4 defaults to 0/0 and takes +1/+1 buffs" do
      artifact = %CardDefinition{
        oracle_id: "art1",
        name: "Relic",
        layout: "normal",
        types: [:artifact],
        power: nil,
        toughness: nil,
        supported?: true
      }

      {state, labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [%{label: :art, card_def: artifact, counters: %{"+1/+1" => 2}}]
          },
          bob: %{name: "Bob", life: 20}
        })

      art_oid = oid_for(state, labels, :art)

      animate = %ContinuousEffect{
        id: 1,
        timestamp: 5,
        controller_id: :alice,
        duration: :permanent,
        affected_object_ids: MapSet.new([art_oid]),
        modifications: [
          {:layer4, {:type_change, %{card_types: {:add, [:creature]}}}},
          {:layer7c, {:modify_pt, {1, 1}}}
        ]
      }

      state = %{state | continuous_effects: [animate]}
      chars = Characteristics.get!(state, art_oid)
      # Base 0/0 (CR 208.5) + 1/1 layer7c + 2/2 counters = 3/3.
      assert chars.power == 3
      assert chars.toughness == 3
    end

    test "CR 613.8: Layer 4 basic-land-type dependency applies before subtype-filtered animation regardless of timestamp" do
      forest = %CardDefinition{
        oracle_id: "for1",
        name: "Forest",
        layout: "normal",
        supertypes: [:basic],
        types: [:land],
        subtypes: ["Forest"],
        supported?: true
      }

      {state, labels} =
        build_state(%{
          alice: %{name: "Alice", life: 20, battlefield: [%{label: :land, card_def: forest}]},
          bob: %{name: "Bob", life: 20}
        })

      land_oid = oid_for(state, labels, :land)

      # Earlier timestamp (ts=1): "Islands are creatures."
      islands_are_creatures = %ContinuousEffect{
        id: 1,
        timestamp: 1,
        controller_id: :alice,
        duration: :permanent,
        filter: {:and, [:permanent, {:subtype, "Island"}]},
        modifications: [{:layer4, {:type_change, %{card_types: {:add, [:creature]}}}}]
      }

      # Later timestamp (ts=2): "All lands are Islands."
      lands_are_islands = %ContinuousEffect{
        id: 2,
        timestamp: 2,
        controller_id: :alice,
        duration: :permanent,
        filter: {:and, [:permanent, {:type, :land}]},
        modifications: [{:layer4, {:type_change, %{subtypes: {:set, ["Island"]}}}}]
      }

      state = %{state | continuous_effects: [islands_are_creatures, lands_are_islands]}
      chars = Characteristics.get!(state, land_oid)
      assert "Island" in chars.subtypes
      assert :creature in chars.types
    end
  end

  describe "Run 5 Stack fixes: partial reversal, haste loss during 601.2g, post-mana controller check, X/hybrid mana abilities" do
    test "CR 734.1: per-mana-ability reversal reverses reversible tap while keeping non-reversible mana ability" do
      rev_land = %CardDefinition{
        oracle_id: "rev-l",
        name: "Reversible Land",
        layout: "normal",
        types: [:land],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :activated, cost: [:tap], effect: {:add_mana, :G, 1}}
        ],
        supported?: true
      }

      non_rev_src = %CardDefinition{
        oracle_id: "nr-l",
        name: "Non-Rev Source",
        layout: "normal",
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [:tap],
            effect:
              {:seq,
               [
                 {:scry, :controller, 1},
                 {:add_mana, :R, 1}
               ]}
          }
        ],
        supported?: true
      }

      spell = vanilla_creature("sp2", "Big Spell", mana_cost: %{generic: 5, G: 1}, mana_value: 6)

      {state, labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [
              %{label: :rev, card_def: rev_land},
              %{label: :nonrev, card_def: non_rev_src}
            ],
            hand: [%{label: :spell, card_def: spell}],
            library: [%{label: :top, card_def: rev_land}]
          },
          bob: %{name: "Bob", life: 20}
        })

      spell_oid = oid_for(state, labels, :spell)
      rev_oid = oid_for(state, labels, :rev)
      nonrev_oid = oid_for(state, labels, :nonrev)
      top_oid = oid_for(state, labels, :top)

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, spell_oid})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st2, _} =
        Engine.handle_action(st1, :alice, {:activate_mana_ability, rev_oid, {:line, 1}})

      {:awaiting_input, :alice, %Prompt{kind: :scry}, st3a, _} =
        Engine.handle_action(st2, :alice, {:activate_mana_ability, nonrev_oid, {:line, 1}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st3, _} =
        Engine.handle_action(st3a, :alice, {:respond, %{top: [top_oid], bottom: []}})

      {:ok, st4, _events} = Engine.handle_action(st3, :alice, {:respond, :cancel})

      # Reversible land was untapped & its G removed; non-reversible artifact stays tapped & its R stays.
      refute st4.objects[rev_oid].tapped?
      assert st4.objects[nonrev_oid].tapped?
      assert ManaPool.count(st4.players[:alice].mana_pool, :G) == 0
      assert ManaPool.count(st4.players[:alice].mana_pool, :R) == 1
    end

    test "CR 601.2g-h: losing haste during mana payment does not reject {T} cost at 601.2h" do
      # Summoning-sick creature has `{1}, {T}: Draw a card`.
      # Artifact grants haste and has `Sacrifice this: Add {C}`.
      sick_cre =
        vanilla_creature("sc1", "Sick Tapper",
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              cost: [{:mana, %{generic: 1}}, :tap],
              effect: {:draw_cards, :controller, 1}
            }
          ]
        )

      haste_rock = %CardDefinition{
        oracle_id: "hr1",
        name: "Haste Mana Rock",
        layout: "normal",
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: {:and, [:permanent, {:type, :creature}, {:controller, :you}]},
            modifications: [{:layer6, {:grant_keyword, :haste}}]
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :activated,
            cost: [{:sacrifice, :self}],
            effect: {:add_mana, :C, 1}
          }
        ],
        supported?: true
      }

      {state, labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [
              %{label: :cre, card_def: sick_cre, sick?: true},
              %{label: :rock, card_def: haste_rock}
            ],
            library: [%{card_def: vanilla_creature("lib1", "Card")}]
          },
          bob: %{name: "Bob", life: 20}
        })

      cre_oid = oid_for(state, labels, :cre)
      rock_oid = oid_for(state, labels, :rock)

      # Begin activating `{1}, {T}` while creature has haste.
      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st1, _} =
               Engine.handle_action(state, :alice, {:activate_ability, cre_oid, {:line, 1}})

      # Sacrifice haste rock for {C} during CR 601.2g (creature loses haste!).
      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st2, _} =
               Engine.handle_action(st1, :alice, {:activate_mana_ability, rock_oid, {:line, 2}})

      refute MapSet.member?(Characteristics.get!(st2, cre_oid).keywords, :haste)

      # Paying {1} completes activation and taps the creature cleanly at CR 601.2h!
      assert {:ok, st3, _} = Engine.handle_action(st2, :alice, {:respond, %{pay: %{C: 1}}})
      assert st3.objects[cre_oid].tapped?
      assert length(st3.zones.stack) == 1
    end

    test "post-mana controller check rejects :tap cost if source changed control during mana payment" do
      tap_art = %CardDefinition{
        oracle_id: "ta1",
        name: "Stolen Artifact",
        layout: "normal",
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [{:mana, %{generic: 1}}, :tap],
            effect: {:change_life, :gain, :controller, 1}
          }
        ],
        supported?: true
      }

      {state, labels} =
        build_state(%{
          alice: %{name: "Alice", life: 20, battlefield: [%{label: :art, card_def: tap_art}]},
          bob: %{name: "Bob", life: 20}
        })

      art_oid = oid_for(state, labels, :art)
      state = add_mana_to_pool(state, :alice, %{C: 1})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st1, _} =
        Engine.handle_action(state, :alice, {:activate_ability, art_oid, {:line, 1}})

      # Simulate Bob gaining control of the artifact during mana payment.
      steal = %ContinuousEffect{
        id: 99,
        timestamp: 99,
        controller_id: :bob,
        duration: :permanent,
        affected_object_ids: MapSet.new([art_oid]),
        modifications: [{:layer2, {:set_controller, {:player, :bob}}}]
      }

      st2 = %{st1 | continuous_effects: [steal]}

      assert {:error, :not_controller} =
               Engine.handle_action(st2, :alice, {:respond, %{pay: %{C: 1}}})
    end

    test "mana abilities with {X} and hybrid costs prompt and pay properly" do
      x_and_hybrid = %CardDefinition{
        oracle_id: "xh1",
        name: "Prism Engine",
        layout: "normal",
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [{:mana, %{X: 1}}],
            effect: {:add_mana, :G, :x}
          },
          %{
            id: {:line, 2},
            line: 2,
            kind: :activated,
            cost: [{:mana, %{{:hybrid, :W, :U} => 1}}],
            effect: {:add_mana, :C, 2}
          }
        ],
        supported?: true
      }

      {state, labels} =
        build_state(%{
          alice: %{name: "Alice", life: 20, battlefield: [%{label: :eng, card_def: x_and_hybrid}]},
          bob: %{name: "Bob", life: 20}
        })

      eng_oid = oid_for(state, labels, :eng)
      state = add_mana_to_pool(state, :alice, %{W: 3})

      # {X} mana ability
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_x}, st1, _} =
               Engine.handle_action(state, :alice, {:activate_mana_ability, eng_oid, {:line, 1}})

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st2, _} =
               Engine.handle_action(st1, :alice, {:respond, 2})

      assert {:ok, st3, _} = Engine.handle_action(st2, :alice, {:respond, %{pay: %{W: 2}}})
      assert ManaPool.count(st3.players[:alice].mana_pool, :G) == 2

      # Hybrid {W/U} mana ability
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_hybrid}, st4, _} =
               Engine.handle_action(st3, :alice, {:activate_mana_ability, eng_oid, {:line, 2}})

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st5, _} =
               Engine.handle_action(st4, :alice, {:respond, %{W: 1}})

      assert {:ok, st6, _} = Engine.handle_action(st5, :alice, {:respond, %{pay: %{W: 1}}})
      assert ManaPool.count(st6.players[:alice].mana_pool, :C) == 2
    end
  end

  describe "Run 5 Multiplayer, Projection, Targeting, Replacements, Triggers, Characteristics & ManaPool fixes" do
    test "multiplayer :concede clears priority and runs SBAs before next player gets priority" do
      zero_cre = vanilla_creature("z3", "Bob Zero", power: 0, toughness: 0)

      {state, labels} =
        build_state(
          %{
            alice: %{name: "Alice", life: 20},
            bob: %{name: "Bob", life: 20, battlefield: [%{label: :z, card_def: zero_cre}]},
            carol: %{name: "Carol", life: 20}
          },
          turn_order: [:alice, :bob, :carol]
        )

      z_oid = oid_for(state, labels, :z)
      assert {:ok, st1, _} = Engine.handle_action(state, :alice, :concede)
      assert st1.status == :in_progress
      assert st1.priority_player_id == :bob
      refute Map.has_key?(st1.objects, z_oid)
    end

    test "Projection.for_player/2 strips :from_entity_id inside nested :static_group" do
      cre = vanilla_creature("sg1", "Granted Bear")

      {state, labels} =
        build_state(%{
          alice: %{name: "Alice", life: 20, battlefield: [%{label: :cre, card_def: cre}]},
          bob: %{name: "Bob", life: 20}
        })

      cre_oid = oid_for(state, labels, :cre)

      sg = %{
        id: {:line, 1},
        line: 1,
        kind: :static_group,
        from_entity_id: 999,
        statics: [
          %{
            id: {:line, 1, 1},
            line: 1,
            kind: :static,
            from_entity_id: 999,
            filter: :self,
            modifications: [{:layer7c, {:modify_pt, {1, 1}}}]
          }
        ]
      }

      eff = %ContinuousEffect{
        id: 1,
        timestamp: 5,
        controller_id: :alice,
        source_object_id: cre_oid,
        source_entity_id: 999,
        duration: :permanent,
        affected_object_ids: MapSet.new([cre_oid]),
        modifications: [{:layer6, {:grant_ability, sg}}]
      }

      state = %{state | continuous_effects: [eff]}
      proj = Projection.for_player(state, :alice)
      [bf_obj] = proj.battlefield

      for ab <- bf_obj.abilities do
        refute Map.has_key?(ab, :from_entity_id)

        if ab.kind == :static_group do
          for sub <- ab.statics, do: refute(Map.has_key?(sub, :from_entity_id))
        end
      end
    end

    test "Targeting: cross_slot_refs_satisfied? handles :or/:not, :choices in pred ctx, and LKI fallback with source_chars" do
      elf = vanilla_creature("elf1", "Elf Warrior", subtypes: ["Elf"])
      gob = vanilla_creature("gob1", "Goblin Warrior", subtypes: ["Goblin"])

      hex_green =
        vanilla_creature("hg1", "Hex Green",
          abilities: [%{id: 1, kind: :keyword, keywords: [{:hexproof_from, {:color, :green}}]}]
        )

      {state, labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [
              %{label: :elf, card_def: elf},
              %{label: :gob, card_def: gob}
            ]
          },
          bob: %{name: "Bob", life: 20, battlefield: [%{label: :hex, card_def: hex_green}]}
        })

      elf_oid = oid_for(state, labels, :elf)
      gob_oid = oid_for(state, labels, :gob)
      hex_oid = oid_for(state, labels, :hex)

      # :or with :not_in_slot across two slots
      specs = [
        %TargetSpec{id: :t1, filter: {:type, :creature}, count: 1},
        %TargetSpec{
          id: :t2,
          filter: {:or, [{:not_in_slot, :t1}, {:subtype, "Elf"}]},
          count: 1
        }
      ]

      assert Targeting.satisfiable?(state, specs, %{controller_id: :alice})

      # :choices on source object matches {:subtype, {:chosen, :creature_type}}
      state_with_choice = put_in(state.objects[elf_oid].choices, %{creature_type: "Goblin"})
      choice_spec = %TargetSpec{id: :t1, filter: {:subtype, {:chosen, :creature_type}}, count: 1}

      assert Targeting.legal_targets(state_with_choice, choice_spec, %{
               controller_id: :alice,
               source_object_id: elf_oid
             }) == [{:object, gob_oid}]

      # Departed source with source_chars still respects hexproof_from via LKI fallback
      elf_lki = LKI.capture(state, elf_oid)

      departed_state = %{
        state
        | objects: Map.delete(state.objects, elf_oid),
          zones: Map.update!(state.zones, :battlefield, &List.delete(&1, elf_oid)),
          lki: Map.put(state.lki, elf_oid, elf_lki)
      }

      refute Targeting.can_be_targeted?(departed_state, {:object, hex_oid}, %{
               controller_id: :alice,
               source_object_id: elf_oid,
               source_chars: elf_lki.characteristics
             })
    end

    test "Replacements: choose_attach token name and matching_entering_ability? uses choices/x_value" do
      aura_tok_def = %CardDefinition{
        oracle_id: "at1",
        name: "My Aura Token",
        layout: "token",
        types: [:enchantment],
        subtypes: ["Aura"],
        abilities: [%{id: {:line, 1}, line: 1, kind: :enchant, filter: {:type, :creature}}],
        supported?: true
      }

      c1 = vanilla_creature("c1", "Host One")
      c2 = vanilla_creature("c2", "Host Two")

      {state, _labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [%{label: :c1, card_def: c1}, %{label: :c2, card_def: c2}]
          },
          bob: %{name: "Bob", life: 20}
        })

      ev = %Events.CreateToken{controller_id: :alice, token_def: aura_tok_def, amount: 1}
      assert {:choose, :alice, :choose_attach, opts, _plan} = Replacements.plan_batch(state, [ev])
      assert opts.aura_name == "My Aura Token"

      # matching_entering_ability? checks source choices/x_value on entering creature
      etb_counter_cre =
        vanilla_creature("etb1", "X Entry Bear",
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :replacement,
              applies_to: :self,
              event: :enters_battlefield,
              replace_with: {:enters_with_counters, "+1/+1", :x}
            }
          ]
        )

      {st2, lbls2} =
        build_state(%{
          alice: %{name: "Alice", life: 20, hand: [%{label: :xcre, card_def: etb_counter_cre}]},
          bob: %{name: "Bob", life: 20}
        })

      xcre_oid = oid_for(st2, lbls2, :xcre)

      move = %Events.MoveZone{
        object_id: xcre_oid,
        from: {:hand, :alice},
        to: :battlefield,
        controller_id: :alice,
        reason: :cast,
        x_value: 3
      }

      assert {:done, [%Events.MoveZone{enters_with_counters: %{"+1/+1" => 3}}]} =
               Replacements.plan_batch(st2, [move])
    end

    test "Triggers delayed SpendMana rejects non-spell spends; Characteristics mana_ability? & GY costs; ManaPool rejects 0.0" do
      # Delayed SpendMana rejects non-spell spend (e.g. activated ability spend)
      {state, _labels} =
        build_state(%{alice: %{name: "Alice", life: 20}, bob: %{name: "Bob", life: 20}})

      dt = %DelayedTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: 10,
        event: {:mana_spent, :special_tag},
        filter: {:type, :creature},
        effect: {:draw_cards, :controller, 1},
        once?: true
      }

      state = %{state | delayed_triggers: [dt]}

      ability_spend = %Events.SpendMana{
        player_id: :alice,
        allocation: %{G: 1},
        tags: [:special_tag],
        spend_context: %{kind: :ability, chars: %{types: [:creature]}}
      }

      {after_st, _} = Triggers.collect(state, [ability_spend], state)
      assert after_st.pending_triggers == []

      # Characteristics.mana_ability? ignores {:step_begins, :draw} in delayed trigger (CR 603.7)
      ab_with_draw_dt = %{
        kind: :activated,
        cost: [:tap],
        targets: [],
        effect:
          {:seq,
           [
             {:add_mana, :G, 1},
             {:create_delayed_trigger,
              %{event: {:step_begins, :draw}, body: %{effect: {:draw_cards, :controller, 1}}}}
           ]}
      }

      assert Characteristics.mana_ability?(ab_with_draw_dt)

      # Characteristics.source_zones handles :may_pay_cost GY costs and branch independence (CR 113.6m)
      ab_may_exile_self = %{
        kind: :activated,
        cost: [:tap],
        effect:
          {:may_pay_cost, :controller, [{:exile_from_graveyard, :self}],
           %{if_paid: {:draw_cards, :controller, 1}}}
      }

      assert Characteristics.source_zones(ab_may_exile_self) == [:graveyard]

      ab_sac_then_move = %{
        kind: :activated,
        cost: [],
        effect:
          {:may_pay_cost, :controller, [{:sacrifice, :self}],
           %{if_paid: {:move_zone, :self, :hand, %{from: :graveyard}}}}
      }

      assert Characteristics.source_zones(ab_sac_then_move) == [:battlefield]

      ab_not_paid_from_gy = %{
        kind: :activated,
        cost: [],
        effect:
          {:may_pay_cost, :controller, [{:sacrifice, :self}],
           %{if_not_paid: {:move_zone, :self, :hand, %{from: :graveyard}}}}
      }

      assert Characteristics.source_zones(ab_not_paid_from_gy) == [:graveyard]

      # ManaPool.spend_tracked_with_effects rejects 0.0 float
      pool = ManaPool.add(ManaPool.new(), :G, 1)
      assert {:error, _} = ManaPool.spend_tracked_with_effects(pool, %{G: 0.0}, [], %{})
    end
  end

  describe "Run 1 & Run 2 previously untested fixes (F13.4)" do
    test "Run 1 #6: non-reversible spell rollback preserves original object_id on return to hand" do
      non_rev_src = %CardDefinition{
        oracle_id: "r1-nr",
        name: "Scry Source",
        layout: "normal",
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [:tap],
            effect:
              {:seq,
               [
                 {:scry, :controller, 1},
                 {:add_mana, :G, 1}
               ]}
          }
        ],
        supported?: true
      }

      spell =
        vanilla_creature("r1-sp", "Expensive Spell",
          mana_cost: %{generic: 5, G: 1},
          mana_value: 6
        )

      {state, labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [%{label: :src, card_def: non_rev_src}],
            hand: [%{label: :spell, card_def: spell}],
            library: [
              %{
                label: :top,
                card_def:
                  vanilla_creature("l2", "Forest",
                    types: [:land],
                    subtypes: ["Forest"],
                    power: nil,
                    toughness: nil
                  )
              }
            ]
          },
          bob: %{name: "Bob", life: 20}
        })

      orig_spell_oid = oid_for(state, labels, :spell)
      src_oid = oid_for(state, labels, :src)
      top_oid = oid_for(state, labels, :top)

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, orig_spell_oid})

      {:awaiting_input, :alice, %Prompt{kind: :scry}, st2a, _} =
        Engine.handle_action(st1, :alice, {:activate_mana_ability, src_oid, {:line, 1}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st2, _} =
        Engine.handle_action(st2a, :alice, {:respond, %{top: [top_oid], bottom: []}})

      {:ok, st3, _} = Engine.handle_action(st2, :alice, {:respond, :cancel})
      # CR 734.1: Spell returns to hand with its ORIGINAL object_id preserved!
      assert Map.has_key?(st3.objects, orig_spell_oid)
      assert st3.objects[orig_spell_oid].zone == {:hand, :alice}
      assert orig_spell_oid in st3.zones[{:hand, :alice}]
    end

    test "Run 1 #11: intervening-if condition evaluates :triggering_player correctly" do
      # Trigger: "Whenever an opponent discards a card, if that player has 10 or less life, you gain 2 life."
      watcher = %CardDefinition{
        oracle_id: "r1-w",
        name: "Life Watcher",
        layout: "normal",
        types: [:enchantment],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :triggered,
            event: :discards_card,
            filter: :opponent,
            condition: {:cmp, :lte, {:life_total, :triggering_player}, 10},
            effect: {:change_life, :gain, :controller, 2}
          }
        ],
        supported?: true
      }

      card = vanilla_creature("r1-c", "Card")

      {state_low, labels_low} =
        build_state(%{
          alice: %{name: "Alice", life: 20, battlefield: [%{label: :w, card_def: watcher}]},
          bob: %{name: "Bob", life: 10, hand: [%{label: :c, card_def: card}]}
        })

      c_oid = oid_for(state_low, labels_low, :c)

      {st_low_after, _} =
        EventPipeline.apply_event(state_low, %Events.DiscardCard{
          player_id: :bob,
          object_id: c_oid
        })

      assert [%PendingTrigger{triggering_player_id: :bob}] = st_low_after.pending_triggers

      # Negative control: Bob at 20 life -> condition fails at trigger time, nothing queued.
      {state_high, labels_high} =
        build_state(%{
          alice: %{name: "Alice", life: 20, battlefield: [%{label: :w, card_def: watcher}]},
          bob: %{name: "Bob", life: 20, hand: [%{label: :c, card_def: card}]}
        })

      c_oid_h = oid_for(state_high, labels_high, :c)

      {st_high_after, _} =
        EventPipeline.apply_event(state_high, %Events.DiscardCard{
          player_id: :bob,
          object_id: c_oid_h
        })

      assert st_high_after.pending_triggers == []
    end

    test "Run 2 #24: CR 800.4a non-concede PlayerLost cleans up departing player's objects in 3-player game" do
      bob_cre = vanilla_creature("r2-b", "Bob Bear")
      carol_cre = vanilla_creature("r2-c", "Carol Bear")

      {state, labels} =
        build_state(
          %{
            alice: %{name: "Alice", life: 20},
            bob: %{name: "Bob", life: 0, battlefield: [%{label: :bcre, card_def: bob_cre}]},
            carol: %{name: "Carol", life: 20, battlefield: [%{label: :ccre, card_def: carol_cre}]}
          },
          turn_order: [:alice, :bob, :carol]
        )

      b_oid = oid_for(state, labels, :bcre)
      c_oid = oid_for(state, labels, :ccre)

      assert {:ok, after_sba, _} = Turn.grant_priority_with_sba(state, :alice)

      assert after_sba.status == :in_progress
      assert after_sba.players[:bob].lost?
      refute Map.has_key?(after_sba.objects, b_oid)
      assert Map.has_key?(after_sba.objects, c_oid)
    end
  end
end
