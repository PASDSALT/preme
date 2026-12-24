defmodule Preme.PhaseBDepartureTest do
  use ExUnit.Case, async: true

  alias Preme.{
    CardDefinition,
    Combat,
    Effects.VM,
    Engine,
    Events,
    ModeSpec,
    PendingTrigger,
    TargetSpec,
    Triggers
  }

  defp card(name, attrs) do
    struct!(
      CardDefinition,
      [oracle_id: name, name: name, layout: "normal", supported?: true] ++ attrs
    )
  end

  defp creature(name, p, t, abilities \\ []) do
    card(name, types: [:creature], power: p, toughness: t, abilities: abilities)
  end

  describe "Triggers departure refresh unified via TargetPlan / TargetAnnouncement" do
    test "departure removes a trigger whose remaining mandatory slot has no legal target" do
      {:ok, s, _} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          players: %{
            alice: %{battlefield: [%{card_def: card("Source", types: [:artifact])}]},
            bob: %{battlefield: [%{card_def: creature("Bear", 2, 2)}]},
            carol: %{}
          }
        })

      [src, bear] = s.zones.battlefield

      trigger = %PendingTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: src,
        source_entity_id: s.objects[src].entity_id,
        source_name: "Source",
        ability_id: {:line, 1},
        line: 1,
        event: :enters_battlefield,
        targets: [%TargetSpec{id: :t1, filter: {:type, :creature}, count: 1}],
        effect: {:destroy, {:slot, :t1}}
      }

      {:awaiting_input, :alice, p, choosing, _} =
        Triggers.flush_pending(
          %{s | pending_triggers: [trigger]},
          [],
          {Preme.Turn, :grant_priority_with_sba, %{player_id: :alice}}
        )

      assert p.options.legal_targets == [{:object, bear}]
      assert {:ok, final, events} = Engine.handle_action(choosing, :bob, :concede)
      assert is_nil(final.pending_prompt)
      assert final.zones.stack == []
      assert Enum.any?(events, &match?(%Events.TriggerRemoved{}, &1))
    end

    test "handle_trigger_choose_targets keeps trigger when a prior slot's target departs" do
      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 11,
          players: %{
            alice: %{battlefield: [%{card_def: creature("Src", 1, 1)}]},
            bob: %{battlefield: [%{card_def: creature("BobBear", 2, 2)}]},
            carol: %{battlefield: [%{card_def: creature("CarolBear", 2, 2)}]}
          }
        })

      [src_oid] = Enum.filter(state.zones[:battlefield], &(state.objects[&1].owner_id == :alice))
      [bob_oid] = Enum.filter(state.zones[:battlefield], &(state.objects[&1].owner_id == :bob))

      [carol_oid] =
        Enum.filter(state.zones[:battlefield], &(state.objects[&1].owner_id == :carol))

      slot1 = %TargetSpec{id: :t1, filter: {:type, :creature}, count: 1}
      slot2 = %TargetSpec{id: :t2, filter: {:type, :creature}, count: 1}

      trig = %PendingTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: src_oid,
        source_entity_id: state.objects[src_oid].entity_id,
        source_name: "Src",
        ability_id: {:line, 1},
        line: 1,
        event: :enters_battlefield,
        targets: [slot1, slot2],
        effect: {:change_life, :gain, :controller, 1}
      }

      {:awaiting_input, :alice, p1, s1, _} =
        Triggers.flush_pending(
          %{state | pending_triggers: [trig]},
          [],
          {Preme.Turn, :grant_priority_with_sba, %{player_id: :alice}}
        )

      assert p1.kind == :choose_targets
      assert p1.options.slot_id == :t1

      # Choose Carol's creature for slot 1 -> prompts for slot 2
      {:awaiting_input, :alice, p2, s2, _} =
        Engine.handle_action(s1, :alice, {:respond, p1.id, [{:object, carol_oid}]})

      assert p2.kind == :choose_targets
      assert p2.options.slot_id == :t2
      assert {:object, bob_oid} in p2.options.legal_targets

      assert {:awaiting_input, :alice, refreshed, next, evs} =
               Engine.handle_action(s2, :carol, :concede)

      assert refreshed.id == p2.id
      refute Enum.any?(evs, &match?(%Events.TriggerRemoved{}, &1))

      assert {:ok, stacked, _} =
               Engine.handle_action(next, :alice, {:respond, refreshed.id, [{:object, bob_oid}]})

      assert [_] = stacked.zones.stack
    end

    test "handle_trigger_divide_among_targets keeps trigger when a chosen target departs" do
      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 12,
          players: %{
            alice: %{battlefield: [%{card_def: creature("Src", 1, 1)}]},
            bob: %{},
            carol: %{}
          }
        })

      [src_oid] = state.zones[:battlefield]

      slot = %TargetSpec{id: :t1, filter: :player, count: {:range, 1, 2}, divide: 3}

      trig = %PendingTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: src_oid,
        source_entity_id: state.objects[src_oid].entity_id,
        source_name: "Src",
        ability_id: {:line, 1},
        line: 1,
        event: :enters_battlefield,
        targets: [slot],
        effect: {:deal_damage, :self, {:slot, :t1}, {:divided, :t1}}
      }

      {:awaiting_input, :alice, p1, s1, _} =
        Triggers.flush_pending(
          %{state | pending_triggers: [trig]},
          [],
          {Preme.Turn, :grant_priority_with_sba, %{player_id: :alice}}
        )

      {:awaiting_input, :alice, p2, s2, _} =
        Engine.handle_action(s1, :alice, {:respond, p1.id, [{:player, :bob}, {:player, :carol}]})

      assert p2.kind == :divide_among_targets

      assert {:awaiting_input, :alice, refreshed, next, evs} =
               Engine.handle_action(s2, :carol, :concede)

      assert refreshed.id == p2.id
      refute Enum.any?(evs, &match?(%Events.TriggerRemoved{}, &1))

      assert {:ok, stacked, _} =
               Engine.handle_action(
                 next,
                 :alice,
                 {:respond, refreshed.id, %{{:player, :bob} => 2, {:player, :carol} => 1}}
               )

      assert [_] = stacked.zones.stack
    end

    test "handle_trigger_choose_modes refreshes options.min and options.max after departure" do
      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 13,
          players: %{
            alice: %{battlefield: [%{card_def: creature("Src", 1, 1)}]},
            bob: %{battlefield: [%{card_def: creature("BobBear", 2, 2)}]},
            carol: %{
              battlefield: [
                %{card_def: card("CarolRock", types: [:artifact], mana_cost: %{}, mana_value: 0)}
              ]
            }
          }
        })

      [src_oid] = Enum.filter(state.zones[:battlefield], &(state.objects[&1].owner_id == :alice))

      mode1 = %ModeSpec{
        id: 1,
        label: "Destroy creature",
        targets: [%TargetSpec{id: :t1, filter: {:type, :creature}, count: 1}],
        effect: {:destroy, {:slot, :t1}}
      }

      mode2 = %ModeSpec{
        id: 2,
        label: "Destroy artifact",
        targets: [%TargetSpec{id: :t1, filter: {:type, :artifact}, count: 1}],
        effect: {:destroy, {:slot, :t1}}
      }

      trig = %PendingTrigger{
        id: 1,
        controller_id: :alice,
        source_object_id: src_oid,
        source_entity_id: state.objects[src_oid].entity_id,
        source_name: "Src",
        ability_id: {:line, 1},
        line: 1,
        event: :enters_battlefield,
        modes: [mode1, mode2],
        mode_count: {:range, 1, 2},
        allow_repeat_modes?: false,
        targets: [],
        effect: nil
      }

      {:awaiting_input, :alice, p1, s1, _} =
        Triggers.flush_pending(
          %{state | pending_triggers: [trig]},
          [],
          {Preme.Turn, :grant_priority_with_sba, %{player_id: :alice}}
        )

      assert p1.kind == :choose_modes
      assert p1.options.legal_modes == [1, 2]
      assert p1.options.min == 1
      assert p1.options.max == 2

      # Simulate a checkpoint carrying stale offer bounds.
      s1 = put_in(s1.pending_prompt.options, %{p1.options | min: 0, max: 9})

      # Carol concedes, taking the only artifact -> only mode 1 remains legal (bounds follow ModeSpec.offer)
      assert {:awaiting_input, :alice, p2, s2, _} = Engine.handle_action(s1, :carol, :concede)
      assert p2.kind == :choose_modes
      assert p2.options.legal_modes == [1]
      assert p2.options.min == 1
      assert p2.options.max == 2

      assert {:error, :invalid_modes} =
               Engine.handle_action(s2, :alice, {:respond, p2.id, [1, 2]})

      # If mode_count requires 2 distinct modes and Carol concedes leaving only 1, trigger is removed
      {:awaiting_input, :alice, _p3, s3, _} =
        Triggers.flush_pending(
          %{state | pending_triggers: [%{trig | mode_count: 2}]},
          [],
          {Preme.Turn, :grant_priority_with_sba, %{player_id: :alice}}
        )

      assert {:ok, done, evs} = Engine.handle_action(s3, :carol, :concede)
      assert done.pending_prompt == nil
      assert Enum.any?(evs, &match?(%Events.TriggerRemoved{reason: :no_legal_modes}, &1))
    end
  end

  describe "Effects.Departure FaceDown multi-player more_pids preservation" do
    test "manifest from hand continues to Bob when Alice concedes" do
      bear = creature("Bear", 2, 2)

      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 21,
          players: %{
            alice: %{hand: [%{card_def: bear}]},
            bob: %{hand: [%{card_def: bear}]},
            carol: %{}
          }
        })

      {:awaiting_input, :alice, p1, s1, _} =
        VM.run(state, {:manifest, :each_player, :hand, %{}}, %{
          controller_id: :alice,
          source_object_id: nil
        })

      assert p1.options.reason == :choose_manifest_from_hand

      # Alice concedes -> Bob must still be prompted to manifest from hand
      assert {:awaiting_input, :bob, p2, _s2, _} = Engine.handle_action(s1, :alice, :concede)
      assert p2.options.reason == :choose_manifest_from_hand
      assert p2.player_id == :bob
    end

    test "manifest dread continues to Bob when Alice concedes" do
      bear = creature("Bear", 2, 2)

      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 22,
          players: %{
            alice: %{library: [%{card_def: bear}, %{card_def: bear}]},
            bob: %{library: [%{card_def: bear}, %{card_def: bear}]},
            carol: %{}
          }
        })

      {:awaiting_input, :alice, p1, s1, _} =
        VM.run(state, {:manifest_dread, :each_player, %{}}, %{
          controller_id: :alice,
          source_object_id: nil
        })

      assert p1.options.reason == :choose_manifest_dread

      # A resumed queue can still have cards for a seat marked lost.
      lost = put_in(state.players.alice.lost?, true)

      assert {:awaiting_input, :bob, _, _, _} =
               Preme.Effects.FaceDown.run_manifest_dread_players(
                 lost,
                 [:alice, :bob],
                 %{},
                 [],
                 %{controller_id: :bob},
                 %{},
                 [],
                 nil
               )

      # Alice concedes -> Bob must still be prompted to manifest dread
      assert {:awaiting_input, :bob, p2, _s2, _} = Engine.handle_action(s1, :alice, :concede)
      assert p2.options.reason == :choose_manifest_dread
      assert p2.player_id == :bob
    end
  end

  describe "LibraryActions opponent-library departure refresh" do
    test "handle_choose_objects and handle_order_library_cards skip cleanly when library owner departs" do
      bear = creature("Bear", 2, 2)

      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 31,
          players: %{
            alice: %{},
            bob: %{},
            carol: %{library: [%{card_def: bear}, %{card_def: bear}, %{card_def: bear}]}
          }
        })

      op =
        {:look_top_and_pick, :controller, 3, :card,
         %{
           library_owner: {:slot, :t1},
           max: 1,
           up_to?: true,
           reveal?: false,
           destination: :hand,
           rest_destination: :bottom_any_order
         }}

      ctx = %{controller_id: :alice, source_object_id: nil, targets: %{t1: [{:player, :carol}]}}

      # Case 1: Carol concedes during :handle_choose_objects
      {:awaiting_input, :alice, p1, s1, _} = VM.run(state, op, ctx)

      assert p1.kind == :choose_objects
      assert {:ok, done1, _} = Engine.handle_action(s1, :carol, :concede)
      assert done1.pending_prompt == nil
      assert done1.players.carol.lost?

      # Case 2: Alice picks 1 card -> prompted to order Carol's remaining 2 cards, then Carol concedes
      [pick | _] = p1.options.candidates

      {:awaiting_input, :alice, p2, s2, _} =
        Engine.handle_action(s1, :alice, {:respond, p1.id, [pick]})

      assert p2.kind == :order_library_cards
      assert p2.options.library_owner_id == :carol

      assert {:ok, done2, _} = Engine.handle_action(s2, :carol, :concede)
      assert done2.pending_prompt == nil
      assert done2.players.carol.lost?

      # A later plan can belong to a live chooser but a departed library owner; answering
      # the current prompt skips the lost library owner's plan cleanly.
      lost = put_in(s1.players.bob.lost?, true)
      {owner, handler, meta1} = p1.continuation
      bob_plan = %{(meta1.current |> elem(1)) | library_owner_id: :bob}
      meta1_with_bob = %{meta1 | waiting: [{:alice, bob_plan}]}
      p1_with_bob = %{p1 | continuation: {owner, handler, meta1_with_bob}}

      assert {:awaiting_input, :alice, fresh1, paused1, _} =
               owner.handle_other_player_departed(
                 lost,
                 p1_with_bob,
                 handler,
                 {:bob, meta1_with_bob},
                 []
               )

      assert {:awaiting_input, :alice, %{kind: :order_library_cards} = ord_p, _, _} =
               Engine.handle_action(paused1, :alice, {:respond, fresh1.id, [pick]})

      assert ord_p.options.library_owner_id == :carol

      lost2 = put_in(s2.players.bob.lost?, true)
      {owner2, handler2, meta2} = p2.continuation
      bob_ord = %{player_id: :alice, library_owner_id: :bob, cards: p2.options.cards}
      meta2_with_bob = %{meta2 | waiting: [{:alice, bob_ord}]}
      p2_with_bob = %{p2 | continuation: {owner2, handler2, meta2_with_bob}}

      assert {:awaiting_input, :alice, fresh2, paused2, _} =
               owner2.handle_other_player_departed(
                 lost2,
                 p2_with_bob,
                 handler2,
                 {:bob, meta2_with_bob},
                 []
               )

      assert {:ok, done_ord, _} =
               Engine.handle_action(paused2, :alice, {:respond, fresh2.id, fresh2.options.cards})

      assert done_ord.pending_prompt == nil
    end
  end

  describe "Combat departure refresh" do
    test "blocker damage assignment prunes stale attacker assignments when borrowed blocker's owner departs" do
      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :declare_attackers,
          seed: 41,
          players: %{
            alice: %{
              battlefield: [
                %{card_def: creature("BigAttacker", 4, 4), label: "big"},
                %{card_def: creature("SmallA", 1, 2), label: "sa"},
                %{card_def: creature("SmallB", 1, 2), label: "sb"}
              ]
            },
            bob: %{
              battlefield: [
                %{card_def: creature("BobBlocker", 2, 4), label: "bob_blk"},
                %{card_def: creature("BobMulti", 3, 3), label: "bob_multi"}
              ]
            },
            carol: %{
              battlefield: [
                %{card_def: creature("BorrowedBlk", 2, 2), label: "carol_blk"}
              ]
            }
          }
        })

      oid = fn label ->
        eid = Map.fetch!(labels, label)
        Enum.find_value(state.objects, fn {id, o} -> if o.entity_id == eid, do: id end)
      end

      big = oid.("big")
      sa = oid.("sa")
      sb = oid.("sb")
      bob_blk = oid.("bob_blk")
      bob_multi = oid.("bob_multi")
      carol_blk = oid.("carol_blk")

      # Give Bob control of Carol's blocker so Bob can block BigAttacker with both bob_blk and carol_blk
      state = put_in(state.objects[carol_blk].controller_id, :bob)

      # Set up combat state directly at combat_damage entry:
      # - BigAttacker (4/4) blocked by bob_blk (2/4) AND carol_blk (2/2, owned by carol)
      # - BobMulti (3/3) blocking SmallA and SmallB (so Bob gets a :blockers prompt after Alice)
      combat = %Preme.CombatState{
        attackers: %{big => {:player, :bob}, sa => {:player, :bob}, sb => {:player, :bob}},
        attacker_defenders: %{big => :bob, sa => :bob, sb => :bob},
        blockers: %{bob_blk => [big], carol_blk => [big], bob_multi => [sa, sb]},
        blocked_by: %{big => [bob_blk, carol_blk], sa => [bob_multi], sb => [bob_multi]},
        blocked_attackers: MapSet.new([big, sa, sb]),
        blockers_declared?: true
      }

      {:awaiting_input, :alice, p_atk, s1, _} =
        Combat.enter_combat_damage(%{state | step: :combat_damage, combat: combat}, [])

      assert p_atk.kind == :assign_combat_damage

      # Alice assigns 2 to bob_blk and 2 to carol_blk -> prompts Bob for bob_multi
      {:awaiting_input, :bob, p_blk, s2, _} =
        Engine.handle_action(
          s1,
          :alice,
          {:respond, p_atk.id, %{big => %{bob_blk => 2, carol_blk => 2}}}
        )

      assert p_blk.kind == :assign_combat_damage

      # Carol concedes! carol_blk leaves the game, leaving bob_blk as BigAttacker's ONLY blocker.
      {:awaiting_input, :bob, p_blk2, s3, _} = Engine.handle_action(s2, :carol, :concede)
      assert p_blk2.kind == :assign_combat_damage

      # Bob submits blocker damage -> BigAttacker MUST deal all 4 damage to bob_blk (killing it!),
      # not stale 2 damage!
      {:ok, after_dmg, _evs} =
        Engine.handle_action(s3, :bob, {:respond, p_blk2.id, %{bob_multi => %{sa => 2, sb => 1}}})

      # bob_blk was 2/4 and took 4 lethal damage -> moved to Bob's graveyard
      refute Map.has_key?(after_dmg.objects, bob_blk)
    end

    test "handle_enlist preserves prompt ID when another player concedes" do
      enlist_ability = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :enlist,
        targets: [],
        effect: :noop
      }

      {:ok, state, _} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :beginning_of_combat,
          seed: 42,
          players: %{
            alice: %{
              battlefield: [
                %{card_def: creature("Enlister", 2, 2, [enlist_ability])},
                %{card_def: creature("Helper", 2, 2)}
              ]
            },
            bob: %{},
            carol: %{}
          }
        })

      # Advance to declare_attackers
      {:ok, s1, _} = Engine.handle_action(state, :alice, :pass_priority)
      {:ok, s2, _} = Engine.handle_action(s1, :bob, :pass_priority)
      {:awaiting_input, :alice, p_atk, s3, _} = Engine.handle_action(s2, :carol, :pass_priority)
      assert p_atk.kind == :declare_attackers

      enlister =
        Enum.find(s3.zones[:battlefield], &(s3.objects[&1].base.name == "Enlister"))

      {:awaiting_input, :alice, p_enlist, s4, _} =
        Engine.handle_action(s3, :alice, {:respond, p_atk.id, %{enlister => {:player, :bob}}})

      assert p_enlist.kind == :choose_objects
      orig_id = p_enlist.id

      # Carol concedes during enlist -> rebuilt :declare_attackers prompt preserves orig_id
      assert {:awaiting_input, :alice, rebuilt, _s5, _} =
               Engine.handle_action(s4, :carol, :concede)

      assert rebuilt.kind == :declare_attackers
      assert rebuilt.id == orig_id
    end
  end

  describe "Announcement zombie mana-ability :choose_x cancellation" do
    test "mana ability :choose_x cancels when borrowed tap source leaves even with pre-existing shortage" do
      x_rock =
        card("XRock",
          types: [:artifact],
          mana_cost: %{},
          mana_value: 0,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              source_zones: [:battlefield],
              cost: [{:mana, %{X: 1, generic: 2}}, :tap],
              targets: [],
              effect: {:add_mana, :C, 1}
            }
          ]
        )

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 51,
          players: %{
            alice: %{},
            bob: %{},
            carol: %{battlefield: [%{card_def: x_rock, label: "xrock"}]}
          }
        })

      eid = Map.fetch!(labels, "xrock")
      xrock_oid = Enum.find_value(state.objects, fn {id, o} -> if o.entity_id == eid, do: id end)

      # Alice controls Carol's XRock with 0 mana available (pre-existing mana shortage for {X}{2}!)
      state = put_in(state.objects[xrock_oid].controller_id, :alice)

      {:awaiting_input, :alice, p_x, s1, _} =
        Engine.handle_action(state, :alice, {:activate_mana_ability, xrock_oid, {:line, 1}})

      assert p_x.kind == :choose_x

      # Carol concedes -> XRock leaves the game -> :choose_x MUST cancel cleanly instead of surviving as a zombie!
      assert {:ok, done, evs} = Engine.handle_action(s1, :carol, :concede)
      assert done.pending_prompt == nil
      assert Enum.any?(evs, &match?(%Events.ActionCancelled{}, &1))
    end
  end

  describe "Stage-1 replacement departure refresh and generic sub.applied cleanup" do
    def done(state, _ctx, events), do: {:ok, state, events}

    test "optional_return_for_counters refreshes and re-offers surviving candidates after departure" do
      forest = card("Forest", types: [:land], subtypes: ["Forest"], mana_cost: %{}, mana_value: 0)

      returner =
        creature("Returner", 2, 2, [
          %{
            id: {:line, 1},
            line: 1,
            kind: :replacement,
            event: :enters_battlefield,
            applies_to: :self,
            replace_with: {:optional, {:return, {:type, :land}}, [{:counters, "+1/+1", 1}], []}
          }
        ])

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 61,
          players: %{
            alice: %{
              hand: [%{card_def: returner, label: "ret"}],
              battlefield: [%{card_def: forest, label: "alice_land"}]
            },
            bob: %{},
            carol: %{battlefield: [%{card_def: forest, label: "carol_land"}]}
          }
        })

      oid = fn label ->
        eid = Map.fetch!(labels, label)
        Enum.find_value(state.objects, fn {id, o} -> if o.entity_id == eid, do: id end)
      end

      ret_oid = oid.("ret")
      alice_land = oid.("alice_land")
      carol_land = oid.("carol_land")

      # Alice controls Carol's Forest too
      state = put_in(state.objects[carol_land].controller_id, :alice)

      move = %Events.MoveZone{
        object_id: ret_oid,
        to: :battlefield,
        controller_id: :alice,
        reason: :effect,
        position: :bottom
      }

      {:awaiting_input, :alice, p1, s1, _} =
        Preme.EventPipeline.apply_all_and_continue(state, [move], {__MODULE__, :done, %{}}, [])

      assert p1.kind == :choose_objects
      assert p1.options.reason == :return
      assert Enum.sort(p1.options.candidates) == Enum.sort([alice_land, carol_land])

      # Carol concedes -> carol_land leaves; must re-offer [alice_land] (no KeyError, not skipped!)
      {:awaiting_input, :alice, p2, s2, _} = Engine.handle_action(s1, :carol, :concede)
      assert p2.kind == :choose_objects
      assert p2.options.reason == :return
      assert p2.options.candidates == [alice_land]

      # Returning alice_land succeeds cleanly and gives Returner a +1/+1 counter
      {:ok, done_s, _} = Engine.handle_action(s2, :alice, {:respond, p2.id, [alice_land]})

      ret_bf =
        Enum.find(done_s.zones[:battlefield], &(done_s.objects[&1].base.name == "Returner"))

      assert done_s.objects[ret_bf].counters["+1/+1"] == 1
    end

    test "enter_as_copy refreshes candidates and re-offers surviving creatures instead of copying departed LKI" do
      clone =
        creature("Clone", 0, 0, [
          %{
            id: {:line, 1},
            line: 1,
            kind: :replacement,
            event: :enters_battlefield,
            applies_to: :self,
            replace_with: {:enter_as_copy, {:and, [:permanent, {:type, :creature}]}, %{}, nil}
          }
        ])

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 62,
          players: %{
            alice: %{hand: [%{card_def: clone, label: "clone"}]},
            bob: %{battlefield: [%{card_def: creature("BobBear", 2, 2), label: "bob_bear"}]},
            carol: %{battlefield: [%{card_def: creature("CarolBear", 3, 3), label: "carol_bear"}]}
          }
        })

      oid = fn label ->
        eid = Map.fetch!(labels, label)
        Enum.find_value(state.objects, fn {id, o} -> if o.entity_id == eid, do: id end)
      end

      clone_oid = oid.("clone")
      bob_bear = oid.("bob_bear")
      carol_bear = oid.("carol_bear")

      move = %Events.MoveZone{
        object_id: clone_oid,
        to: :battlefield,
        controller_id: :alice,
        reason: :effect,
        position: :bottom
      }

      {:awaiting_input, :alice, p1, s1, _} =
        Preme.EventPipeline.apply_all_and_continue(state, [move], {__MODULE__, :done, %{}}, [])

      assert p1.options.reason == :enter_as_copy
      assert Enum.sort(p1.options.candidates) == Enum.sort([bob_bear, carol_bear])

      # Carol concedes -> re-offers ONLY [bob_bear], rejecting carol_bear
      {:awaiting_input, :alice, p2, s2, _} = Engine.handle_action(s1, :carol, :concede)
      assert p2.options.reason == :enter_as_copy
      assert p2.options.candidates == [bob_bear]
      assert {:error, _} = Engine.handle_action(s2, :alice, {:respond, p2.id, [carol_bear]})
      assert {:ok, done_s, _} = Engine.handle_action(s2, :alice, {:respond, p2.id, [bob_bear]})
      clone_bf = Enum.find(done_s.zones[:battlefield], &(done_s.objects[&1].owner_id == :alice))
      assert Preme.Characteristics.get!(done_s, clone_bf).name == "BobBear"
    end

    test "look_hand_opponent collapses to choose_card_name on sole surviving opponent when other departs" do
      peeker =
        creature("Peeker", 2, 2, [
          %{
            id: {:line, 1},
            line: 1,
            kind: :replacement,
            event: :enters_battlefield,
            applies_to: :self,
            replace_with: {:look_hand_and_choose_name, :opponent}
          }
        ])

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 63,
          players: %{
            alice: %{hand: [%{card_def: peeker, label: "peeker"}]},
            bob: %{hand: [%{card_def: creature("BobCard", 2, 2)}]},
            carol: %{hand: [%{card_def: creature("CarolCard", 2, 2)}]}
          }
        })

      eid = Map.fetch!(labels, "peeker")
      peeker_oid = Enum.find_value(state.objects, fn {id, o} -> if o.entity_id == eid, do: id end)

      move = %Events.MoveZone{
        object_id: peeker_oid,
        to: :battlefield,
        controller_id: :alice,
        reason: :effect,
        position: :bottom
      }

      {:awaiting_input, :alice, p1, s1, _} =
        Preme.EventPipeline.apply_all_and_continue(state, [move], {__MODULE__, :done, %{}}, [])

      assert p1.kind == :choose_player
      assert p1.options.reason == :look_hand

      # Carol concedes -> only Bob remains, collapses directly to :choose_card_name looking at Bob
      {:awaiting_input, :alice, p2, _s2, _} = Engine.handle_action(s1, :carol, :concede)
      assert p2.kind == :choose_card_name
      assert p2.options.looked_player == :bob
    end

    test "choose_attach and choose_prevention_split refresh cleanly when another player concedes" do
      aura =
        card("Ench",
          types: [:enchantment],
          subtypes: ["Aura"],
          mana_cost: %{},
          mana_value: 0,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :enchant, filter: {:type, :creature}}
          ]
        )

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 64,
          players: %{
            alice: %{
              hand: [%{card_def: aura, label: "aura"}],
              battlefield: [%{card_def: creature("AliceBear", 2, 2), label: "ab"}]
            },
            bob: %{battlefield: [%{card_def: creature("BobBear", 2, 2), label: "bb"}]},
            carol: %{battlefield: [%{card_def: creature("CarolBear", 2, 2), label: "cb"}]}
          }
        })

      oid = fn label ->
        eid = Map.fetch!(labels, label)
        Enum.find_value(state.objects, fn {id, o} -> if o.entity_id == eid, do: id end)
      end

      aura_oid = oid.("aura")
      ab = oid.("ab")
      bb = oid.("bb")
      cb = oid.("cb")

      # Case 1: :choose_attach
      move = %Events.MoveZone{
        object_id: aura_oid,
        to: :battlefield,
        controller_id: :alice,
        reason: :effect,
        position: :bottom
      }

      {:awaiting_input, :alice, p_att, s_att, _} =
        Preme.EventPipeline.apply_all_and_continue(state, [move], {__MODULE__, :done, %{}}, [])

      assert p_att.kind == :choose_attach
      assert {:object, cb} in p_att.options.legal_targets

      {:awaiting_input, :alice, p_att2, _s_att2, _} =
        Engine.handle_action(s_att, :carol, :concede)

      assert p_att2.kind == :choose_attach
      refute {:object, cb} in p_att2.options.legal_targets
      assert Enum.sort(p_att2.options.legal_targets) == Enum.sort([{:object, ab}, {:object, bb}])

      # Case 2: :choose_prevention_split (shield covers AliceBear + borrowed CarolBear)
      state_split = put_in(state.objects[cb].controller_id, :alice)

      shield = %Preme.ReplacementEffect{
        id: 500,
        controller_id: :alice,
        kind: :prevention,
        pattern: {:damage, %{target: {:and, [:permanent, {:controller, :you}]}}},
        modification: {:prevent_up_to, 3},
        remaining: 3
      }

      state_split = %{state_split | replacement_effects: [shield]}

      dmg_batch = [
        %Events.DealDamage{source_id: bb, target: {:object, ab}, amount: 2, combat?: false},
        %Events.DealDamage{source_id: bb, target: {:object, cb}, amount: 2, combat?: false}
      ]

      {:awaiting_input, :alice, p_sp, s_sp, _} =
        Preme.EventPipeline.apply_all_and_continue(
          state_split,
          dmg_batch,
          {__MODULE__, :done, %{}},
          []
        )

      assert p_sp.kind == :choose_prevention_split

      # Carol concedes -> cb leaves; only 2 damage to ab remains, covered completely by 3-point shield!
      assert {:ok, done_split, _} = Engine.handle_action(s_sp, :carol, :concede)
      assert done_split.pending_prompt == nil
      assert done_split.objects[ab].damage_marked == 0
    end

    test "non-refreshed replacement prompt still prunes departed player's later items in the batch" do
      chooser =
        creature("ColorPicker", 2, 2, [
          %{
            id: {:line, 1},
            line: 1,
            kind: :replacement,
            event: :enters_battlefield,
            applies_to: :self,
            replace_with: [{:choose, :color}]
          }
        ])

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 65,
          players: %{
            alice: %{hand: [%{card_def: chooser, label: "a_pick"}]},
            bob: %{hand: [%{card_def: chooser, label: "b_pick"}]},
            carol: %{}
          }
        })

      oid = fn label ->
        eid = Map.fetch!(labels, label)
        Enum.find_value(state.objects, fn {id, o} -> if o.entity_id == eid, do: id end)
      end

      a_pick = oid.("a_pick")
      b_pick = oid.("b_pick")

      batch = [
        %Events.MoveZone{
          object_id: a_pick,
          to: :battlefield,
          controller_id: :alice,
          reason: :effect,
          position: :bottom
        },
        %Events.MoveZone{
          object_id: b_pick,
          to: :battlefield,
          controller_id: :bob,
          reason: :effect,
          position: :bottom
        }
      ]

      {:awaiting_input, :alice, p1, s1, _} =
        Preme.EventPipeline.apply_all_and_continue(state, batch, {__MODULE__, :done, %{}}, [])

      assert p1.kind == :choose_color

      # Bob concedes while Alice is on :choose_color (not board-dependent):
      # Alice's prompt ID stays stable, and Bob's pending item is pruned so dead Bob is never prompted!
      {:awaiting_input, :alice, p2, s2, _} = Engine.handle_action(s1, :bob, :concede)
      assert p2.id == p1.id
      {_, _, %{plan: plan}} = p2.continuation
      assert %{finished?: true, subs: []} = Map.fetch!(plan.items, 1)

      assert {:ok, done_s, _} = Engine.handle_action(s2, :alice, {:respond, p2.id, :red})
      assert done_s.pending_prompt == nil
      assert [entered_oid] = done_s.zones[:battlefield]
      assert done_s.objects[entered_oid].choices.color == :red
    end

    test "departure recalculates a pending shield split over surviving hits" do
      doubler =
        card("DamageDoubler",
          types: [:enchantment],
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :replacement,
              pattern: {:damage, %{target: {:and, [:permanent, {:controller, :you}]}}},
              modification: {:multiply_amount, 2},
              text: "Double damage"
            }
          ]
        )

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 66,
          players: %{
            alice: %{
              battlefield: [
                %{card_def: creature("AliceBear1", 3, 5), label: "ab1"},
                %{card_def: creature("AliceBear2", 3, 5), label: "ab2"},
                %{card_def: doubler}
              ]
            },
            bob: %{battlefield: [%{card_def: creature("Source", 2, 2), label: "src"}]},
            carol: %{battlefield: [%{card_def: creature("CarolBear", 3, 5), label: "cb"}]}
          }
        })

      oid = fn label ->
        eid = Map.fetch!(labels, label)
        Enum.find_value(state.objects, fn {id, o} -> if o.entity_id == eid, do: id end)
      end

      ab1 = oid.("ab1")
      ab2 = oid.("ab2")
      cb = oid.("cb")
      src = oid.("src")

      state = put_in(state.objects[cb].controller_id, :alice)

      shield = %Preme.ReplacementEffect{
        id: 501,
        controller_id: :alice,
        kind: :prevention,
        pattern: {:damage, %{target: {:and, [:permanent, {:controller, :you}]}}},
        modification: {:prevent_up_to, 3},
        remaining: 3
      }

      state = %{state | replacement_effects: [shield]}

      batch = [
        %Events.DealDamage{source_id: src, target: {:object, ab1}, amount: 2, combat?: false},
        %Events.DealDamage{source_id: src, target: {:object, cb}, amount: 2, combat?: false},
        %Events.DealDamage{source_id: src, target: {:object, ab2}, amount: 2, combat?: false}
      ]

      {:awaiting_input, :alice, order, s1, _} =
        Preme.EventPipeline.apply_all_and_continue(state, batch, {__MODULE__, :done, %{}}, [])

      assert order.kind == :choose_replacement
      shield = Enum.find(order.options.candidates, &(&1.kind == :prevention))

      {:awaiting_input, :alice, split, s2, _} =
        Engine.handle_action(s1, :alice, {:respond, order.id, shield.id})

      assert split.kind == :choose_prevention_split
      assert length(split.options.entries) == 3

      {:awaiting_input, :alice, refreshed, s3, _} = Engine.handle_action(s2, :carol, :concede)
      assert refreshed.kind == :choose_replacement

      {:awaiting_input, :alice, surviving, s4, _} =
        Engine.handle_action(s3, :alice, {:respond, refreshed.id, shield.id})

      assert surviving.kind == :choose_prevention_split
      assert surviving.options.total_to_prevent == 3
      assert Enum.map(surviving.options.entries, & &1.target) == [{:object, ab1}, {:object, ab2}]

      assert {:ok, done_s, _} =
               Engine.handle_action(s4, :alice, {:respond, surviving.id, %{0 => 2, 1 => 1}})

      # ab1 had 2 prevented (0 dmg), ab2 had 1 prevented -> 1 doubled = 2 dmg
      assert done_s.objects[ab1].damage_marked == 0
      assert done_s.objects[ab2].damage_marked == 2
    end

    test "tapped plus choice does not mutate enters_tapped? before choice commits" do
      land =
        card("TapChooser",
          types: [:land],
          mana_cost: %{},
          mana_value: 0,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :replacement,
              event: :enters_battlefield,
              applies_to: :self,
              replace_with: [:tapped, {:choose, :color}]
            }
          ]
        )

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob],
          active_player_id: :alice,
          step: :precombat_main,
          seed: 67,
          players: %{alice: %{hand: [%{card_def: land, label: "land"}]}, bob: %{}}
        })

      eid = Map.fetch!(labels, "land")
      land_oid = Enum.find_value(state.objects, fn {id, o} -> if o.entity_id == eid, do: id end)

      move = %Events.MoveZone{
        object_id: land_oid,
        to: :battlefield,
        controller_id: :alice,
        reason: :effect,
        position: :bottom
      }

      {:awaiting_input, :alice, p1, paused, _} =
        Preme.EventPipeline.apply_all_and_continue(state, [move], {__MODULE__, :done, %{}}, [])

      assert p1.kind == :choose_color

      # While paused, the uncommitted sub event must NOT have enters_tapped?: true mutated yet
      {Preme.EventPipeline, :handle_replacement_choice, %{plan: plan}} = p1.continuation
      [sub] = plan.items[0].subs
      refute sub.event.enters_tapped?
      assert {:entry_value, :color, _, _, []} = sub.pending

      assert {:ok, done_s, _} = Engine.handle_action(paused, :alice, {:respond, p1.id, :green})
      [bf_land] = done_s.zones[:battlefield]
      assert done_s.objects[bf_land].tapped?
      assert done_s.objects[bf_land].choices.color == :green
    end
  end

  describe "Combat prompted-defender departure and departing-lord blocker re-validation" do
    test "prompted defender conceding during blocker damage prunes borrowed-blocker attacker assignments" do
      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :combat_damage,
          seed: 68,
          players: %{
            alice: %{
              battlefield: [
                %{card_def: creature("BigAttacker", 4, 4), label: "big"},
                %{card_def: creature("SmallA", 1, 2), label: "sa"},
                %{card_def: creature("SmallB", 1, 2), label: "sb"}
              ]
            },
            bob: %{
              battlefield: [
                %{card_def: creature("BobMulti", 3, 3), label: "bob_multi"},
                %{card_def: creature("BorrowedBobBlk", 2, 4), label: "bob_blk"}
              ]
            },
            carol: %{
              battlefield: [
                %{card_def: creature("CarolBlk", 2, 4), label: "carol_blk"}
              ]
            }
          }
        })

      oid = fn label ->
        eid = Map.fetch!(labels, label)
        Enum.find_value(state.objects, fn {id, o} -> if o.entity_id == eid, do: id end)
      end

      big = oid.("big")
      sa = oid.("sa")
      sb = oid.("sb")
      bob_multi = oid.("bob_multi")
      bob_blk = oid.("bob_blk")
      carol_blk = oid.("carol_blk")

      # Carol controls Bob's BorrowedBobBlk, blocking BigAttacker alongside CarolBlk.
      # Meanwhile Bob blocks SmallA & SmallB with BobMulti, so Bob is the prompted defender!
      state = put_in(state.objects[bob_blk].controller_id, :carol)

      combat = %Preme.CombatState{
        attackers: %{big => {:player, :carol}, sa => {:player, :bob}, sb => {:player, :bob}},
        attacker_defenders: %{big => :carol, sa => :bob, sb => :bob},
        blockers: %{bob_blk => [big], carol_blk => [big], bob_multi => [sa, sb]},
        blocked_by: %{big => [bob_blk, carol_blk], sa => [bob_multi], sb => [bob_multi]},
        blocked_attackers: MapSet.new([big, sa, sb]),
        blockers_declared?: true
      }

      {:awaiting_input, :alice, p_atk, s1, _} =
        Combat.enter_combat_damage(%{state | combat: combat}, [])

      {:awaiting_input, :bob, p_blk, s2, _} =
        Engine.handle_action(
          s1,
          :alice,
          {:respond, p_atk.id, %{big => %{bob_blk => 2, carol_blk => 2}}}
        )

      assert p_blk.player_id == :bob

      # Prompted defender Bob concedes! bob_blk leaves, so BigAttacker MUST deal all 4 to carol_blk!
      assert {:ok, done_s, _} = Engine.handle_action(s2, :bob, :concede)
      refute Map.has_key?(done_s.objects, carol_blk)
    end

    test "departing lord power drop re-prompts earlier defender whose blocker assignment became invalid" do
      merfolk_def =
        card("Merfolk",
          types: [:creature],
          subtypes: ["Merfolk"],
          power: 2,
          toughness: 2
        )

      lord_def =
        card("SymLord",
          types: [:creature],
          subtypes: ["Merfolk"],
          power: 2,
          toughness: 2,
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              filter: {:and, [:permanent, {:subtype, "Merfolk"}]},
              modifications: [{:layer7c, {:modify_pt, {1, 1}}}],
              source_zones: [:battlefield]
            }
          ]
        )

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol, :dave],
          active_player_id: :alice,
          step: :combat_damage,
          seed: 69,
          players: %{
            alice: %{
              battlefield: [
                %{card_def: creature("AtkB1", 1, 4), label: "ab1"},
                %{card_def: creature("AtkB2", 1, 4), label: "ab2"},
                %{card_def: creature("AtkC1", 1, 4), label: "ac1"},
                %{card_def: creature("AtkC2", 1, 4), label: "ac2"}
              ]
            },
            bob: %{battlefield: [%{card_def: merfolk_def, label: "bob_fish"}]},
            carol: %{battlefield: [%{card_def: creature("CarolBlk", 2, 4), label: "carol_blk"}]},
            dave: %{battlefield: [%{card_def: lord_def, label: "dave_lord"}]}
          }
        })

      oid = fn label ->
        eid = Map.fetch!(labels, label)
        Enum.find_value(state.objects, fn {id, o} -> if o.entity_id == eid, do: id end)
      end

      ab1 = oid.("ab1")
      ab2 = oid.("ab2")
      ac1 = oid.("ac1")
      ac2 = oid.("ac2")
      bob_fish = oid.("bob_fish")
      carol_blk = oid.("carol_blk")

      combat = %Preme.CombatState{
        attackers: %{
          ab1 => {:player, :bob},
          ab2 => {:player, :bob},
          ac1 => {:player, :carol},
          ac2 => {:player, :carol}
        },
        attacker_defenders: %{ab1 => :bob, ab2 => :bob, ac1 => :carol, ac2 => :carol},
        blockers: %{bob_fish => [ab1, ab2], carol_blk => [ac1, ac2]},
        blocked_by: %{
          ab1 => [bob_fish],
          ab2 => [bob_fish],
          ac1 => [carol_blk],
          ac2 => [carol_blk]
        },
        blocked_attackers: MapSet.new([ab1, ab2, ac1, ac2]),
        blockers_declared?: true
      }

      # Bob's Merfolk is boosted to 3/3 by Dave's SymLord -> Bob assigns 3 total damage (2 + 1)
      {:awaiting_input, :bob, p_bob, s1, _} =
        Combat.enter_combat_damage(%{state | combat: combat}, [])

      {:awaiting_input, :carol, p_carol, s2, _} =
        Engine.handle_action(s1, :bob, {:respond, p_bob.id, %{bob_fish => %{ab1 => 2, ab2 => 1}}})

      assert p_carol.player_id == :carol

      # Dave concedes -> SymLord leaves -> Bob's Merfolk drops to 2/2!
      # Carol's prompt stays active; after Carol submits, Bob MUST be re-prompted for power 2!
      {:awaiting_input, :carol, p_carol2, s3, _} = Engine.handle_action(s2, :dave, :concede)
      assert p_carol2.player_id == :carol

      {:awaiting_input, :bob, p_bob2, s4, _} =
        Engine.handle_action(
          s3,
          :carol,
          {:respond, p_carol2.id, %{carol_blk => %{ac1 => 1, ac2 => 1}}}
        )

      assert p_bob2.player_id == :bob
      assert p_bob2.options.attackers[bob_fish].power == 2

      assert {:ok, done_s, _} =
               Engine.handle_action(
                 s4,
                 :bob,
                 {:respond, p_bob2.id, %{bob_fish => %{ab1 => 1, ab2 => 1}}}
               )

      assert done_s.objects[ab1].damage_marked == 1
      assert done_s.objects[ab2].damage_marked == 1
    end
  end
end
