defmodule Preme.BatchZTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Effects.VM
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.IR.Validator
  alias Preme.LKI
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.Oracle.TokenIndex
  alias Preme.Projection
  alias Preme.SBA
  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.Templates.Checker
  alias Preme.Templates.RuntimeSemantics
  alias Preme.TestCardStore
  alias Preme.Zones

  setup_all do
    store = TestCardStore.default!()
    {:ok, token_index} = TokenIndex.load_default()
    {:ok, library} = Templates.load(Templates.default_dir())
    %{store: store, token_index: token_index, library: library}
  end

  def sba_done(state, _ctx, events, _any?),
    do: {:ok, %{state | priority_player_id: state.active_player_id}, events}

  defp run_sba(state),
    do: SBA.check_and_continue(state, [], {__MODULE__, :sba_done, %{}})

  defp build_state(setup_map, store, token_index) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map}, store, token_index)
    {state, labels}
  end

  defp obj_id_for_label(state, labels, label) do
    eid = Map.fetch!(labels, label)
    view = Projection.omniscient(state)
    Map.fetch!(view.entity_to_object, eid)
  end

  defp synthetic_card(name, types, opts \\ []) do
    %CardDefinition{
      oracle_id: Keyword.get(opts, :oracle_id, "test-" <> name),
      name: name,
      layout: Keyword.get(opts, :layout, "normal"),
      types: types,
      subtypes: Keyword.get(opts, :subtypes, []),
      colors: Keyword.get(opts, :colors, []),
      mana_cost: Keyword.get(opts, :mana_cost, %{}),
      mana_value: Keyword.get(opts, :mana_value, 0),
      power: Keyword.get(opts, :power),
      toughness: Keyword.get(opts, :toughness),
      abilities: Keyword.get(opts, :abilities, []),
      supported?: true
    }
  end

  defp add_object(state, card_def, zone, owner_id, opts \\ []) do
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)
    ctrl = Keyword.get(opts, :controller_id, owner_id)

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      kind: Keyword.get(opts, :kind, :card),
      definition_id: card_def.oracle_id,
      owner_id: owner_id,
      controller_id: ctrl,
      zone: zone,
      base: card_def,
      stack_data: Keyword.get(opts, :stack_data),
      attached_to: Keyword.get(opts, :attached_to),
      kicked?: Keyword.get(opts, :kicked?, false),
      bestowed?: Keyword.get(opts, :bestowed?, false),
      controlled_since_turn_start:
        if(zone == :battlefield, do: Keyword.get(opts, :controlled_since_turn_start, ctrl)),
      timestamp: ts,
      entered_turn: 0
    }

    state = %{
      state
      | objects: Map.put(state.objects, oid, obj),
        zones: Map.update!(state.zones, zone, &(&1 ++ [oid]))
    }

    {oid, state}
  end

  # ============================================================================
  # Item 1: "{SELF} from your graveyard" checks controller's graveyard (CR 109.5)
  # ============================================================================

  describe "Item 1: self move_zone from graveyard enforces controller's graveyard (CR 109.5)" do
    test "move_zone :self from :graveyard to :battlefield does not move card from another player's graveyard",
         %{store: store, token_index: tidx} do
      {state, _labels} = build_state(%{"alice" => %{}, "bob" => %{}}, store, tidx)
      card = synthetic_card("Returning Aura", [:enchantment])
      {oid, state} = add_object(state, card, {:graveyard, :alice}, :alice)

      # Bob controls the trigger, so "your graveyard" is Bob's graveyard, not Alice's.
      ctx_bob = %{controller_id: :bob, source_object_id: oid, source_entity_id: oid}

      assert {:ok, st_bob, evs_bob} =
               VM.run(state, {:move_zone, :self, :battlefield, %{from: :graveyard}}, ctx_bob, nil)

      assert evs_bob == []
      assert Map.fetch!(st_bob.objects, oid).zone == {:graveyard, :alice}
      assert Zones.ids(st_bob, :battlefield) == []

      # When Alice controls the trigger, "your graveyard" is Alice's graveyard and it returns.
      ctx_alice = %{controller_id: :alice, source_object_id: oid, source_entity_id: oid}

      assert {:ok, st_alice, evs_alice} =
               VM.run(
                 state,
                 {:move_zone, :self, :battlefield, %{from: :graveyard}},
                 ctx_alice,
                 nil
               )

      assert Enum.any?(evs_alice, &match?(%Events.MoveZone{to: :battlefield}, &1))
      assert length(Zones.ids(st_alice, :battlefield)) == 1
      assert Zones.ids(st_alice, {:graveyard, :alice}) == []
    end

    test "move_zone :self from :graveyard to :hand, :library, and inside :may all check controller's graveyard",
         %{store: store, token_index: tidx} do
      {state, _labels} = build_state(%{"alice" => %{}, "bob" => %{}}, store, tidx)
      card = synthetic_card("Self GY Card", [:enchantment])
      {oid, state} = add_object(state, card, {:graveyard, :alice}, :alice)

      ctx_bob = %{controller_id: :bob, source_object_id: oid, source_entity_id: oid}

      assert {:ok, st_hand, []} =
               VM.run(state, {:move_zone, :self, :hand, %{from: :graveyard}}, ctx_bob, nil)

      assert Map.fetch!(st_hand.objects, oid).zone == {:graveyard, :alice}

      assert {:ok, st_lib, []} =
               VM.run(
                 state,
                 {:move_zone, :self, :library, %{from: :graveyard, position: :top}},
                 ctx_bob,
                 nil
               )

      assert Map.fetch!(st_lib.objects, oid).zone == {:graveyard, :alice}

      # Optional "you may return this card from your graveyard" auto-declines when in opponent's graveyard.
      assert {:ok, st_may, evs_may} =
               VM.run(
                 state,
                 {:may, :controller, {:move_zone, :self, :battlefield, %{from: :graveyard}}},
                 ctx_bob,
                 nil
               )

      assert Enum.any?(evs_may, &match?(%Events.OptionalActionDeclined{player_id: :bob}, &1))
      assert Map.fetch!(st_may.objects, oid).zone == {:graveyard, :alice}

      # Regression: self move_zone WITHOUT `from: :graveyard` (e.g. "return it to its owner's hand")
      # still returns from owner's graveyard even when another player controls the trigger.
      assert {:ok, st_owner_return, evs_owner} =
               VM.run(state, {:move_zone, :self, :hand, %{}}, ctx_bob, nil)

      assert Enum.any?(evs_owner, &match?(%Events.MoveZone{to: {:hand, :alice}}, &1))
      assert Zones.ids(st_owner_return, {:graveyard, :alice}) == []
    end

    test "control-changed Aura stays in owner's graveyard and passes graveyard includes check",
         %{store: store, token_index: tidx} do
      setup = %{
        "alice" => %{
          "battlefield" => [
            %{"screams" => %{"card" => "Screams from Within", "attached_to" => "bob_cub"}},
            %{"m1" => "Mountain"},
            %{"m2" => "Mountain"},
            %{"m3" => "Mountain"},
            %{"s1" => "Swamp"}
          ],
          "hand" => [%{"offering" => "Harmless Offering"}, %{"stab" => "Stab"}]
        },
        "bob" => %{
          "battlefield" => [%{"bob_cub" => "Bear Cub"}, %{"bob_vampire" => "Highborn Vampire"}]
        }
      }

      {state, labels} = build_state(setup, store, tidx)

      steps = [
        %{
          "cast" => %{
            "card" => "offering",
            "targets" => ["bob", "screams"],
            "pay" => ["m1", "m2", "m3"]
          }
        },
        %{"pass_until" => "stack_empty"},
        %{"cast" => %{"card" => "stab", "targets" => ["bob_cub"], "pay" => ["s1"]}},
        %{"pass" => "alice"},
        %{"pass" => "bob"},
        %{"pass" => "alice"},
        %{"pass" => "bob"},
        %{
          "expect" => %{
            "stack" => [],
            "screams" => %{"zone" => "graveyard", "owner" => "alice"},
            "alice" => %{"graveyard" => %{"count" => 3, "includes" => ["screams"]}},
            "bob" => %{"graveyard" => %{"excludes" => ["screams"]}},
            "bob_vampire" => %{"zone" => "battlefield", "power" => 4, "toughness" => 3}
          }
        }
      ]

      assert :ok =
               StepExecutor.run_steps(state, steps, labels,
                 valid_card_names: store.valid_card_names
               )
    end

    test "explicit from: :your_graveyard validates/runs, RuntimeSemantics reports self gy from, and Checker blocks non-your-graveyard self move_zone",
         %{store: store, token_index: tidx, library: library} do
      assert :ok =
               Validator.validate_effect(
                 {:move_zone, :self, :battlefield, %{from: :your_graveyard}},
                 MapSet.new()
               )

      {state, _labels} = build_state(%{"alice" => %{}, "bob" => %{}}, store, tidx)
      card = synthetic_card("Explicit Your GY", [:enchantment])
      {oid, state} = add_object(state, card, {:graveyard, :alice}, :alice)

      assert {:ok, st_bob, []} =
               VM.run(
                 state,
                 {:move_zone, :self, :battlefield, %{from: :your_graveyard}},
                 %{controller_id: :bob, source_object_id: oid, source_entity_id: oid},
                 nil
               )

      assert Map.fetch!(st_bob.objects, oid).zone == {:graveyard, :alice}

      # RuntimeSemantics surfaces controller-graveyard restriction for self move_zone from: :graveyard.
      md =
        %{kind: :triggered, effect: {:move_zone, :self, :battlefield, %{from: :graveyard}}}
        |> RuntimeSemantics.analyze_ability()
        |> RuntimeSemantics.format_markdown()
        |> Enum.join("\n")

      assert md =~ "from: :your_graveyard (CR 109.5)"

      # Checker rejects authoring {:move_zone, :self, _, %{from: :graveyard}} without "from your graveyard".
      bad_clause = %{
        id: "bad_owner_gy_return",
        pattern: "Return {SELF} from its owner's graveyard to the battlefield.",
        slots: [],
        slot_refs: [],
        targets: [],
        raw_ir: %{},
        ir: {:move_zone, :self, :battlefield, %{from: :graveyard}}
      }

      bad_lib = %{library | clauses: [bad_clause]}

      assert {:error, errs} = Checker.check_all(bad_lib, %{"cards" => [], "tokens" => []})

      assert {:self_move_zone_from_graveyard_requires_your_graveyard, "bad_owner_gy_return"} in errs

      bad_subj = %{
        id: "bad_gy_return_self",
        domain: :gy_return,
        pattern: "{SELF} from a graveyard",
        slots: [],
        slot_refs: [],
        raw_ir: "self",
        ir: :self
      }

      bad_subj_lib = %{
        library
        | subjects: [bad_subj],
          subjects_by_domain: %{gy_return: [bad_subj]}
      }

      assert {:error, subj_errs} =
               Checker.check_all(bad_subj_lib, %{"cards" => [], "tokens" => []})

      assert {:invalid_self_gy_return_pattern, "bad_gy_return_self"} in subj_errs
    end
  end

  # ============================================================================
  # Item 2: Attachment cleanup on zone departure & Aura LKI (CR 701.3d, 608.2h)
  # ============================================================================

  describe "Item 2: attachment cleanup on zone departure & Aura LKI (CR 701.3d, 608.2h)" do
    test "sequential host death clears attached_to before SBA 704.5m so Aura LKI has attached_to: nil",
         %{store: store, token_index: tidx} do
      setup = %{
        "alice" => %{
          "battlefield" => [
            %{"cub" => "Bear Cub"},
            %{"footsteps" => %{"card" => "Followed Footsteps", "attached_to" => "cub"}}
          ]
        },
        "bob" => %{}
      }

      {state, labels} = build_state(setup, store, tidx)
      cub_oid = obj_id_for_label(state, labels, "cub")
      footsteps_oid = obj_id_for_label(state, labels, "footsteps")

      # Step 1: Bear Cub dies (host leaves battlefield first).
      {after_cub_dies, _evs1} =
        EventPipeline.apply_event(state, %Events.DestroyPermanent{
          object_id: cub_oid,
          reason: :effect
        })

      # Immediately after Bear Cub leaves, Followed Footsteps is still on :battlefield with attached_to: nil.
      assert Map.fetch!(after_cub_dies.objects, footsteps_oid).zone == :battlefield
      assert Map.fetch!(after_cub_dies.objects, footsteps_oid).attached_to == nil

      # Step 2: SBA 704.5m puts unattached Followed Footsteps into Alice's graveyard.
      {:ok, after_sba, _evs2} = run_sba(after_cub_dies)

      refute Map.has_key?(after_sba.objects, footsteps_oid)
      assert %LKI{attached_to: nil} = Map.fetch!(after_sba.lki, footsteps_oid)

      ctx = %{source_object_id: footsteps_oid, controller_id: :alice}
      assert Eval.resolve_refs(after_sba, :enchanted_object, ctx) == []

      assert {:ok, after_copy, copy_evs} =
               VM.run(
                 after_sba,
                 {:create_token, :controller, {:copy_of, :enchanted_object, %{}}, 1},
                 ctx,
                 nil
               )

      assert copy_evs == []
      assert Zones.ids(after_copy, :battlefield) == []
    end

    test "non-death sequential host departure (bounce to hand) clears attached_to before SBA 704.5m",
         %{store: store, token_index: tidx} do
      setup = %{
        "alice" => %{
          "battlefield" => [
            %{"cub" => "Bear Cub"},
            %{"footsteps" => %{"card" => "Followed Footsteps", "attached_to" => "cub"}}
          ]
        },
        "bob" => %{}
      }

      {state, labels} = build_state(setup, store, tidx)
      cub_oid = obj_id_for_label(state, labels, "cub")
      footsteps_oid = obj_id_for_label(state, labels, "footsteps")

      {after_bounce, _} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: cub_oid,
          to: {:hand, :alice},
          reason: :effect
        })

      assert Map.fetch!(after_bounce.objects, footsteps_oid).attached_to == nil
      {:ok, after_sba, _} = run_sba(after_bounce)
      assert %LKI{attached_to: nil} = Map.fetch!(after_sba.lki, footsteps_oid)

      assert Eval.resolve_refs(after_sba, :enchanted_object, %{source_object_id: footsteps_oid}) ==
               []
    end

    test "simultaneous departure preserves Aura LKI attached_to in both event orders (CR 608.2h)",
         %{store: store, token_index: tidx} do
      setup = %{
        "alice" => %{
          "battlefield" => [
            %{"cub" => "Bear Cub"},
            %{"footsteps" => %{"card" => "Followed Footsteps", "attached_to" => "cub"}}
          ]
        },
        "bob" => %{}
      }

      {state, labels} = build_state(setup, store, tidx)
      cub_oid = obj_id_for_label(state, labels, "cub")
      footsteps_oid = obj_id_for_label(state, labels, "footsteps")

      move_cub = %Events.MoveZone{object_id: cub_oid, to: {:hand, :alice}, reason: :effect}
      move_aura = %Events.MoveZone{object_id: footsteps_oid, to: {:hand, :alice}, reason: :effect}

      for batch <- [[move_cub, move_aura], [move_aura, move_cub]] do
        {after_batch, _} = EventPipeline.apply_all(state, batch)
        assert %LKI{attached_to: ^cub_oid} = Map.fetch!(after_batch.lki, footsteps_oid)

        ctx = %{source_object_id: footsteps_oid, controller_id: :alice}
        assert Eval.resolve_refs(after_batch, :enchanted_object, ctx) == [{:object, cub_oid}]

        assert {:ok, _st_copy, copy_evs} =
                 VM.run(
                   after_batch,
                   {:create_token, :controller, {:copy_of, :enchanted_object, %{}}, 1},
                   ctx,
                   nil
                 )

        assert Enum.any?(copy_evs, &match?(%Events.CreateToken{object_ids: [_]}, &1))
      end
    end

    test "Aura leaving first while host stays on battlefield preserves attached_to in LKI",
         %{store: store, token_index: tidx} do
      setup = %{
        "alice" => %{
          "battlefield" => [
            %{"cub" => "Bear Cub"},
            %{"footsteps" => %{"card" => "Followed Footsteps", "attached_to" => "cub"}}
          ]
        },
        "bob" => %{}
      }

      {state, labels} = build_state(setup, store, tidx)
      cub_oid = obj_id_for_label(state, labels, "cub")
      footsteps_oid = obj_id_for_label(state, labels, "footsteps")

      {after_destroy, _} =
        EventPipeline.apply_event(state, %Events.DestroyPermanent{
          object_id: footsteps_oid,
          reason: :effect
        })

      assert %LKI{attached_to: ^cub_oid} = Map.fetch!(after_destroy.lki, footsteps_oid)
      ctx = %{source_object_id: footsteps_oid, controller_id: :alice}
      assert Eval.resolve_refs(after_destroy, :enchanted_object, ctx) == [{:object, cub_oid}]
    end

    test "CeaseToExist on host and Equipment after host leaves clear attached_to immediately (CR 701.3d)",
         %{store: store, token_index: tidx} do
      setup = %{
        "alice" => %{
          "battlefield" => [
            %{"cub" => "Bear Cub"},
            %{"boots" => %{"card" => "Swiftfoot Boots", "attached_to" => "cub"}}
          ]
        },
        "bob" => %{}
      }

      {state, labels} = build_state(setup, store, tidx)
      cub_oid = obj_id_for_label(state, labels, "cub")
      boots_oid = obj_id_for_label(state, labels, "boots")

      {after_move, _} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: cub_oid,
          to: {:graveyard, :alice},
          reason: :sacrifice
        })

      assert Map.fetch!(after_move.objects, boots_oid).attached_to == nil

      assert Eval.resolve_refs(after_move, :equipped_creature, %{source_object_id: boots_oid}) ==
               []

      {after_cease, _} =
        EventPipeline.apply_event(state, %Events.CeaseToExist{object_id: cub_oid})

      assert Map.fetch!(after_cease.objects, boots_oid).attached_to == nil
    end

    test "Bestow regression: bestowed Aura still unbestows cleanly at SBA after host leaves (CR 702.103f)",
         %{store: store, token_index: tidx} do
      {state, _labels} = build_state(%{"alice" => %{}, "bob" => %{}}, store, tidx)
      host_def = synthetic_card("Host Bear", [:creature], power: 2, toughness: 2)

      bestow_def =
        synthetic_card("Bestow Eidolon", [:enchantment, :creature],
          power: 1,
          toughness: 1,
          abilities: [%{id: {:line, 1}, line: 1, kind: :bestow, cost: %{W: 4}}]
        )

      {host_oid, state} = add_object(state, host_def, :battlefield, :alice)

      {eidolon_oid, state} =
        add_object(state, bestow_def, :battlefield, :alice,
          attached_to: host_oid,
          bestowed?: true
        )

      {after_host_dies, _} =
        EventPipeline.apply_event(state, %Events.DestroyPermanent{
          object_id: host_oid,
          reason: :effect
        })

      # Immediately unattached, still bestowed until SBA 702.103f runs.
      assert Map.fetch!(after_host_dies.objects, eidolon_oid).attached_to == nil
      assert Map.fetch!(after_host_dies.objects, eidolon_oid).bestowed? == true

      {:ok, after_sba, _} = run_sba(after_host_dies)

      # Unbestowed in place as a creature on the battlefield.
      eidolon = Map.fetch!(after_sba.objects, eidolon_oid)
      assert eidolon.zone == :battlefield
      assert eidolon.attached_to == nil
      assert eidolon.bestowed? == false
    end
  end

  # ============================================================================
  # Item 3: Single-legal-answer :divide_among_targets in adapter (CR 601.2d)
  # ============================================================================

  describe "Item 3: single-legal-answer :divide_among_targets in StepExecutor" do
    test "triggered ability with 1 target auto-answers divide_among_targets with full total",
         %{store: store, token_index: tidx} do
      setup = %{
        "alice" => %{
          "battlefield" => [
            %{"m1" => "Mountain"},
            %{"p1" => "Plains"},
            %{"p2" => "Plains"},
            %{"p3" => "Plains"},
            %{"p4" => "Plains"},
            %{"p5" => "Plains"},
            %{"p6" => "Plains"},
            %{"p7" => "Plains"},
            %{"p8" => "Plains"}
          ],
          "hand" => [%{"angel" => "Angel of Salvation"}, %{"bolt" => "Burst Lightning"}]
        },
        "bob" => %{"battlefield" => [%{"dino" => "Gigantosaurus"}]}
      }

      {state, labels} = build_state(setup, store, tidx)

      steps = [
        %{
          "cast" => %{
            "card" => "angel",
            "pay" => ["p1", "p2", "p3", "p4", "p5", "p6", "p7", "p8"]
          }
        },
        %{
          "pass_until" => "stack_empty",
          "choices" => %{
            "alice" => %{"trigger_targets" => [%{"trigger" => "angel", "targets" => ["dino"]}]}
          }
        },
        %{"cast" => %{"card" => "bolt", "targets" => ["dino"], "pay" => ["m1"]}},
        %{"pass_until" => "stack_empty"},
        %{"expect" => %{"dino" => %{"zone" => "battlefield", "damage" => 0}}}
      ]

      assert :ok =
               StepExecutor.run_steps(state, steps, labels,
                 valid_card_names: store.valid_card_names
               )
    end

    test "triggered ability with length(targets) == total auto-answers 1 to each target",
         %{store: store, token_index: tidx} do
      setup = %{
        "alice" => %{
          "battlefield" => [
            %{"c1" => "Bear Cub"},
            %{"c2" => "Bear Cub"},
            %{"c3" => "Bear Cub"},
            %{"c4" => "Bear Cub"},
            %{"c5" => "Bear Cub"},
            %{"p1" => "Plains"},
            %{"p2" => "Plains"},
            %{"p3" => "Plains"},
            %{"p4" => "Plains"},
            %{"p5" => "Plains"},
            %{"p6" => "Plains"},
            %{"p7" => "Plains"},
            %{"p8" => "Plains"},
            %{"m1" => "Mountain"}
          ],
          "hand" => [%{"angel" => "Angel of Salvation"}, %{"bolt" => "Burst Lightning"}]
        },
        "bob" => %{}
      }

      {state, labels} = build_state(setup, store, tidx)

      # 5 targets for 5 prevention -> only one legal division: 1 to each target.
      # Burst Lightning (2 damage) to c1 has 1 prevented, leaving 1 damage marked on c1.
      steps = [
        %{
          "cast" => %{
            "card" => "angel",
            "pay" => ["p1", "p2", "p3", "p4", "p5", "p6", "p7", "p8"]
          }
        },
        %{
          "pass_until" => "stack_empty",
          "choices" => %{
            "alice" => %{
              "trigger_targets" => [
                %{"trigger" => "angel", "targets" => ["c1", "c2", "c3", "c4", "c5"]}
              ]
            }
          }
        },
        %{"cast" => %{"card" => "bolt", "targets" => ["c1"], "pay" => ["m1"]}},
        %{"pass_until" => "stack_empty"},
        %{"expect" => %{"c1" => %{"zone" => "battlefield", "damage" => 1}}}
      ]

      assert :ok =
               StepExecutor.run_steps(state, steps, labels,
                 valid_card_names: store.valid_card_names
               )
    end

    test "triggered ability with multiple legal divisions fails loudly instead of guessing",
         %{store: store, token_index: tidx} do
      setup = %{
        "alice" => %{
          "battlefield" => [
            %{"c1" => "Bear Cub"},
            %{"c2" => "Bear Cub"},
            %{"p1" => "Plains"},
            %{"p2" => "Plains"},
            %{"p3" => "Plains"},
            %{"p4" => "Plains"},
            %{"p5" => "Plains"},
            %{"p6" => "Plains"},
            %{"p7" => "Plains"},
            %{"p8" => "Plains"}
          ],
          "hand" => [%{"angel" => "Angel of Salvation"}]
        },
        "bob" => %{}
      }

      {state, labels} = build_state(setup, store, tidx)

      # 2 targets for 5 prevention has 4 legal divisions -> must fail loudly.
      steps = [
        %{
          "cast" => %{
            "card" => "angel",
            "pay" => ["p1", "p2", "p3", "p4", "p5", "p6", "p7", "p8"]
          }
        },
        %{
          "pass_until" => "stack_empty",
          "choices" => %{
            "alice" => %{
              "trigger_targets" => [%{"trigger" => "angel", "targets" => ["c1", "c2"]}]
            }
          }
        }
      ]

      assert {:fail, msg} =
               StepExecutor.run_steps(state, steps, labels,
                 valid_card_names: store.valid_card_names
               )

      assert msg =~ "unanswered prompt :divide_among_targets"
    end

    test "cast omitting divide auto-answers when length(targets) == total, fails when ambiguous, and rejects bad explicit divide",
         %{store: store, token_index: tidx} do
      setup = %{
        "alice" => %{
          "battlefield" => [
            %{"c1" => "Bear Cub"},
            %{"c2" => "Bear Cub"},
            %{"c3" => "Bear Cub"},
            %{"c4" => "Bear Cub"},
            %{"m1" => "Mountain"},
            %{"m2" => "Mountain"},
            %{"m3" => "Mountain"},
            %{"m4" => "Mountain"},
            %{"m5" => "Mountain"}
          ],
          "hand" => [%{"pyro" => "Pyrotechnics"}]
        },
        "bob" => %{}
      }

      {state, labels} = build_state(setup, store, tidx)

      # 4 targets for 4 damage without divide -> unique legal division (1 each).
      ok_steps = [
        %{"cast" => %{"card" => "pyro", "targets" => ["c1", "c2", "c3", "c4"]}},
        %{"pass_until" => "stack_empty"},
        %{
          "expect" => %{
            "c1" => %{"damage" => 1},
            "c2" => %{"damage" => 1},
            "c3" => %{"damage" => 1},
            "c4" => %{"damage" => 1}
          }
        }
      ]

      assert :ok =
               StepExecutor.run_steps(state, ok_steps, labels,
                 valid_card_names: store.valid_card_names
               )

      # 2 targets for 4 damage without divide -> ambiguous -> must fail loudly.
      ambig_steps = [%{"cast" => %{"card" => "pyro", "targets" => ["c1", "c2"]}}]

      assert {:fail, msg} =
               StepExecutor.run_steps(state, ambig_steps, labels,
                 valid_card_names: store.valid_card_names
               )

      assert msg =~ "unanswered divide_among_targets"

      # Explicit illegal divide on 1 target (wrong sum 3 instead of 4) is still forwarded and refused.
      illegal_steps = [
        %{
          "illegal" => %{
            "cast" => %{"card" => "pyro", "targets" => ["c1"], "divide" => %{"c1" => 3}}
          }
        }
      ]

      assert :ok =
               StepExecutor.run_steps(state, illegal_steps, labels,
                 valid_card_names: store.valid_card_names
               )
    end

    test "triggered divide_among_targets surfaced post-commit on cast routes through resolve_prompts and fails as accepted under illegal",
         %{store: store, token_index: tidx} do
      {state, _labels} = build_state(%{"alice" => %{}, "bob" => %{}}, store, tidx)

      cast_div_trigger = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :cast_spell,
        caster: :you,
        filter: :any,
        condition: nil,
        targets: [
          %TargetSpec{id: :t1, filter: :any_target, count: {:range, 0, :infinity}, divide: 3}
        ],
        effect: {:deal_damage, {:slot, :t1}, {:divided, :t1}},
        source_zones: [:battlefield]
      }

      observer = synthetic_card("Cast Divider", [:enchantment], abilities: [cast_div_trigger])

      zero_spell =
        synthetic_card("Free Spell", [:sorcery],
          mana_cost: %{},
          mana_value: 0,
          abilities: [
            %{id: {:line, 1}, line: 1, kind: :spell, effect: {:seq, []}, targets: []}
          ]
        )

      {obs_oid, state} = add_object(state, observer, :battlefield, :alice)
      {spell_oid, state} = add_object(state, zero_spell, {:hand, :alice}, :alice)

      labels = %{
        "obs" => state.objects[obs_oid].entity_id,
        "free" => state.objects[spell_oid].entity_id
      }

      # Normal cast: on-cast trigger's :divide_among_targets (1 target: bob, total: 3) auto-answers.
      ok_steps = [
        %{
          "cast" => %{"card" => "free"},
          "choices" => %{
            "alice" => %{"trigger_targets" => [%{"trigger" => "obs", "targets" => ["bob"]}]}
          }
        },
        %{"pass_until" => "stack_empty"},
        %{"expect" => %{"bob" => %{"life" => 17}}}
      ]

      assert :ok =
               StepExecutor.run_steps(state, ok_steps, labels,
                 valid_card_names: store.valid_card_names
               )

      # Illegal wrapper around a legal cast that triggers a divided trigger: must fail as accepted!
      illegal_steps = [
        %{
          "illegal" => %{"cast" => %{"card" => "free"}}
        }
      ]

      assert {:fail, msg} =
               StepExecutor.run_steps(state, illegal_steps, labels,
                 valid_card_names: store.valid_card_names
               )

      assert msg =~ "illegal step was accepted by engine"
    end
  end

  # ============================================================================
  # Item 4: "if it was kicked" referring to another object (CR 702.33d)
  # ============================================================================

  describe "Item 4: {:paid_cost?, :kicker, subject} and trailing 'if it was kicked.'" do
    test "Templates.compile compiles 'Counter target spell if it was kicked.' to check target slot, not {SELF}",
         %{library: library} do
      assert {:ok, [ab]} =
               Templates.compile(
                 "Counter target spell if it was kicked.",
                 %{name: "Test Counter", types: [:instant]},
                 library
               )

      assert ab.effect ==
               {:if, {:paid_cost?, :kicker, {:slot, :t1}}, {:counter_stack_object, {:slot, :t1}},
                nil}

      assert [%TargetSpec{id: :t1, filter: :spell, count: 1}] = ab.targets

      # Prefix "When {SELF} enters, if it was kicked, ..." still checks {SELF}.
      assert {:ok, [kicker_ab, trig_ab]} =
               Templates.compile(
                 "Kicker {1}\nWhen Test Kicked Creature enters, if it was kicked, draw a card.",
                 %{name: "Test Kicked Creature", types: [:creature]},
                 library
               )

      assert kicker_ab.kind == :kicker
      assert trig_ab.condition == {:paid_cost?, :kicker}

      # Sentence-level "If {SELF} was kicked, ..." still checks {SELF}.
      assert {:ok, [kicker_ab2, spell_ab]} =
               Templates.compile(
                 "Kicker {1}\nDraw a card. If Test Kicked Spell was kicked, draw a card.",
                 %{name: "Test Kicked Spell", types: [:sorcery]},
                 library
               )

      assert kicker_ab2.kind == :kicker

      assert {:seq,
              [
                {:draw_cards, :controller, 1},
                {:if, {:paid_cost?, :kicker}, {:draw_cards, :controller, 1}, nil}
              ]} = spell_ab.effect

      # Ambiguous trailing "if it was kicked." with player, player-capable, non-kickable, or
      # non-self object subjects is refused (CR 115.4, CR 702.33a/d).
      for {name, types, text} <- [
            {"Bad Player Kicked", [:sorcery], "Target player draws a card if it was kicked."},
            {"Bad Any Target Kicked", [:instant],
             "Bad Any Target Kicked deals 2 damage to any target if it was kicked."},
            {"Bad Player Or PW Kicked", [:instant],
             "Bad Player Or PW Kicked deals 2 damage to target player or planeswalker if it was kicked."},
            {"Bad Enchanted Kicked", [:enchantment],
             "When Bad Enchanted Kicked enters, destroy enchanted creature if it was kicked."},
            {"Bad GY Card Kicked", [:sorcery],
             "Exile target card from a graveyard if it was kicked."}
          ] do
        assert {:unsupported, _} = Templates.compile(text, %{name: name, types: types}, library),
               "expected #{inspect(text)} to be refused"
      end
    end

    test "Validator accepts object subjects for {:paid_cost?, :kicker, subj} and rejects undeclared slots and player subjects",
         _ctx do
      for ok_subj <- [{:slot, :t1}, :self, :enchanted_object] do
        assert :ok =
                 Validator.validate_cond_expr(
                   {:paid_cost?, :kicker, ok_subj},
                   :root,
                   MapSet.new([:t1]),
                   %{}
                 )
      end

      assert {:error, _} =
               Validator.validate_cond_expr(
                 {:paid_cost?, :kicker, {:slot, :t2}},
                 :root,
                 MapSet.new([:t1]),
                 %{}
               )

      for bad_player_subj <- [
            :controller,
            :owner,
            :active_player,
            :each_player,
            :each_opponent,
            {:players_matching, :opponent, :discarded_card_this_turn}
          ] do
        assert {:error, _} =
                 Validator.validate_cond_expr(
                   {:paid_cost?, :kicker, bad_player_subj},
                   :root,
                   MapSet.new([:t1]),
                   %{}
                 ),
               "expected player subject #{inspect(bad_player_subj)} to be rejected"
      end
    end

    test "Eval checks stack_data.kicked?, battlefield kicked?, LKI, and returns :no_information on illegal target",
         %{store: store, token_index: tidx} do
      {state, _labels} = build_state(%{"alice" => %{}, "bob" => %{}}, store, tidx)
      spell_def = synthetic_card("Kicked Bolt", [:instant])
      perm_def = synthetic_card("Kicked Bear", [:creature], power: 2, toughness: 2)

      {kicked_stack_oid, state} =
        add_object(state, spell_def, :stack, :bob, stack_data: %{kind: :spell, kicked?: true})

      {unkicked_stack_oid, state} =
        add_object(state, spell_def, :stack, :bob, stack_data: %{kind: :spell, kicked?: false})

      {kicked_bf_oid, state} =
        add_object(state, perm_def, :battlefield, :bob, kicked?: true)

      cond_expr = {:paid_cost?, :kicker, {:slot, :t1}}

      assert {:ok, true} =
               Eval.eval_bool_checked(state, cond_expr, %{
                 controller_id: :alice,
                 kicked?: false,
                 targets: %{t1: [{:object, kicked_stack_oid}]}
               })

      assert {:ok, false} =
               Eval.eval_bool_checked(state, cond_expr, %{
                 controller_id: :alice,
                 kicked?: true,
                 targets: %{t1: [{:object, unkicked_stack_oid}]}
               })

      assert {:ok, true} =
               Eval.eval_bool_checked(state, cond_expr, %{
                 controller_id: :alice,
                 kicked?: false,
                 targets: %{t1: [{:object, kicked_bf_oid}]}
               })

      # CR 608.2b: illegal target slot yields :no_information.
      assert :no_information =
               Eval.eval_bool_checked(state, cond_expr, %{
                 controller_id: :alice,
                 targets: %{t1: []},
                 illegal_targets: %{t1: [{:object, kicked_stack_oid}]}
               })

      # LKI fallback for a kicked spell that left the stack.
      lki_entry = LKI.capture(state, kicked_stack_oid)

      state_lki = %{
        state
        | objects: Map.delete(state.objects, kicked_stack_oid),
          lki: Map.put(state.lki, kicked_stack_oid, lki_entry)
      }

      assert {:ok, true} =
               Eval.eval_bool_checked(state_lki, cond_expr, %{
                 controller_id: :alice,
                 targets: %{t1: [{:object, kicked_stack_oid}]}
               })
    end

    test "Ertai's Trickery counters kicked Burst Lightning and leaves unkicked Burst Lightning uncountered",
         %{store: store, token_index: tidx} do
      setup = %{
        "turn" => %{"active" => "bob"},
        "alice" => %{
          "battlefield" => [%{"i1" => "Island"}, %{"i2" => "Island"}],
          "hand" => [%{"t_a" => "Ertai's Trickery"}, %{"t_b" => "Ertai's Trickery"}]
        },
        "bob" => %{
          "battlefield" => [%{"card" => "Mountain", "count" => 6}],
          "hand" => [%{"bolt_kicked" => "Burst Lightning"}, %{"bolt_plain" => "Burst Lightning"}]
        }
      }

      {state, labels} = build_state(setup, store, tidx)

      steps = [
        %{"cast" => %{"card" => "bolt_kicked", "targets" => ["alice"], "kicked" => true}},
        %{"pass" => "bob"},
        %{"cast" => %{"card" => "t_a", "targets" => ["bolt_kicked"], "pay" => ["i1"]}},
        %{"pass_until" => "stack_empty"},
        %{"expect" => %{"alice" => %{"life" => 20}, "bolt_kicked" => %{"zone" => "graveyard"}}},
        %{"cast" => %{"card" => "bolt_plain", "targets" => ["alice"]}},
        %{"pass" => "bob"},
        %{"cast" => %{"card" => "t_b", "targets" => ["bolt_plain"], "pay" => ["i2"]}},
        %{"pass_until" => "stack_empty"},
        %{"expect" => %{"alice" => %{"life" => 18}, "bolt_plain" => %{"zone" => "graveyard"}}}
      ]

      assert :ok =
               StepExecutor.run_steps(state, steps, labels,
                 valid_card_names: store.valid_card_names
               )
    end
  end
end
