defmodule Preme.Batch3TriggersTest do
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.IR.Validator
  alias Preme.Oracle.StepExecutor
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.Templates
  alias Preme.Templates.Checker
  alias Preme.Templates.Slots
  alias Preme.TestCardStore
  alias Preme.Turn
  alias Preme.Zones

  setup_all do
    store = TestCardStore.default!()
    lib = Templates.load!()

    fdn =
      Path.join([File.cwd!(), "data", "derived", "fdn.json"]) |> File.read!() |> JSON.decode!()

    {:ok, store: store, lib: lib, fdn: fdn}
  end

  defp defn_by_name!(store, name) do
    {:ok, defn} = CardStore.fetch_by_name(store, name)
    defn
  end

  defp make_state(store, opts) do
    {:ok, state, labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        active_player_id: Keyword.get(opts, :active, :alice),
        step: Keyword.get(opts, :step, :precombat_main),
        seed: Keyword.get(opts, :seed, 0),
        predefined_tokens: CardStore.predefined_tokens(store),
        players: %{
          alice: Keyword.get(opts, :alice, %{}),
          bob: Keyword.get(opts, :bob, %{})
        }
      })

    {state, labels}
  end

  defp oid_for(state, labels, label) do
    view = Projection.omniscient(state)
    Map.fetch!(view.entity_to_object, Map.fetch!(labels, label))
  end

  describe "CR 603.10a look-back, CR 603.3b APNAP stacking & CR 603.4 intervening-if" do
    test "stolen permanent dying triggers for its pre-departure controller, not its owner", %{
      store: store
    } do
      barrier_def = defn_by_name!(store, "Gleaming Barrier")

      {state, labels} =
        make_state(store,
          alice: %{battlefield: [%{card_def: barrier_def, label: "barrier"}]},
          bob: %{}
        )

      barrier_oid = oid_for(state, labels, "barrier")

      # Simulate Bob controlling Alice's Gleaming Barrier before it dies.
      stolen_obj = %{Map.fetch!(state.objects, barrier_oid) | controller_id: :bob}
      state = %{state | objects: Map.put(state.objects, barrier_oid, stolen_obj)}

      {after_destroy, _evs} =
        EventPipeline.apply_event(state, %Events.DestroyPermanent{
          object_id: barrier_oid,
          reason: :destroy
        })

      assert {:ok, stacked_state, _} = Turn.grant_priority_with_sba(after_destroy, :alice, [])
      view = Projection.omniscient(stacked_state)

      assert [trigger_oid] = view.stack
      trigger_obj = Map.fetch!(view.objects, trigger_oid)
      assert trigger_obj.controller_id == :bob
      assert trigger_obj.stack_data.kind == :triggered_ability
      assert trigger_obj.stack_data.source_lki.controller_id == :bob

      # Resolve trigger: Bob gets the Treasure token, not Alice.
      {:ok, s1, _} = Engine.handle_action(stacked_state, :alice, :pass_priority)
      {:ok, s2, _} = Engine.handle_action(s1, :bob, :pass_priority)

      end_view = Projection.omniscient(s2)

      bob_tokens =
        end_view.battlefield
        |> Enum.map(&Map.fetch!(end_view.objects, &1))
        |> Enum.filter(&(&1.token? and &1.controller_id == :bob))

      alice_tokens =
        end_view.battlefield
        |> Enum.map(&Map.fetch!(end_view.objects, &1))
        |> Enum.filter(&(&1.token? and &1.controller_id == :alice))

      assert [%{name: "Treasure Token"}] = bob_tokens
      assert alice_tokens == []

      # Created Treasure token has compiled mana ability and can be activated!
      [treasure] = bob_tokens
      {:ok, s3, _} = Engine.handle_action(s2, :alice, :pass_priority)

      {:awaiting_input, :bob, %Prompt{kind: :choose_mana}, s4, _} =
        Engine.handle_action(s3, :bob, {:activate_ability, treasure.object_id, {:line, 1}})

      {:ok, s5, _} = Engine.handle_action(s4, :bob, {:respond, :R})
      assert Projection.omniscient(s5).players.bob.mana_pool == %{R: 1}
    end

    test "simultaneous triggers for both players stack in APNAP order (non-active resolves first)",
         %{
           store: store
         } do
      wurm_def = defn_by_name!(store, "Pelakka Wurm")
      barrier_def = defn_by_name!(store, "Gleaming Barrier")

      {state, labels} =
        make_state(store,
          active: :alice,
          alice: %{
            battlefield: [%{card_def: wurm_def, label: "a_wurm"}],
            library: [%{card_def: defn_by_name!(store, "Bear Cub"), label: "a_top"}]
          },
          bob: %{battlefield: [%{card_def: barrier_def, label: "b_barrier"}]}
        )

      a_oid = oid_for(state, labels, "a_wurm")
      b_oid = oid_for(state, labels, "b_barrier")

      {after_wrath, _} =
        EventPipeline.apply_all(state, [
          %Events.DestroyPermanent{object_id: a_oid, reason: :destroy},
          %Events.DestroyPermanent{object_id: b_oid, reason: :destroy}
        ])

      assert {:ok, stacked, _} = Turn.grant_priority_with_sba(after_wrath, :alice, [])
      view = Projection.omniscient(stacked)

      # CR 603.3b: Active player (Alice) puts hers on first (bottom), Bob puts his on top.
      assert [top_oid, bot_oid] = view.stack
      assert Map.fetch!(view.objects, top_oid).controller_id == :bob
      assert Map.fetch!(view.objects, bot_oid).controller_id == :alice
    end

    test "two triggers for one player prompt :order_triggers (bottom-to-top) and validate permutations",
         %{store: store} do
      wurm_def = defn_by_name!(store, "Pelakka Wurm")
      barrier_def = defn_by_name!(store, "Gleaming Barrier")

      {state, labels} =
        make_state(store,
          active: :alice,
          alice: %{
            battlefield: [
              %{card_def: wurm_def, label: "wurm"},
              %{card_def: barrier_def, label: "barrier"}
            ]
          },
          bob: %{}
        )

      w_oid = oid_for(state, labels, "wurm")
      b_oid = oid_for(state, labels, "barrier")

      {after_dies, _} =
        EventPipeline.apply_all(state, [
          %Events.DestroyPermanent{object_id: w_oid, reason: :destroy},
          %Events.DestroyPermanent{object_id: b_oid, reason: :destroy}
        ])

      assert {:awaiting_input, :alice, %Prompt{kind: :order_triggers} = prompt, paused, _} =
               Turn.grant_priority_with_sba(after_dies, :alice, [])

      assert prompt.options.order == :bottom_to_top
      [t1, t2] = prompt.options.triggers

      # Finding #6: Projection.for_player strips source_entity_id, while omniscient retains it.
      alice_proj = Projection.for_player(paused, :alice)

      assert Enum.all?(
               alice_proj.pending_prompt.options.triggers,
               &(not Map.has_key?(&1, :source_entity_id))
             )

      assert Enum.all?(prompt.options.triggers, &is_integer(&1.source_entity_id))

      bob_proj = Projection.for_player(paused, :bob)
      assert bob_proj.pending_prompt == %{waiting_for: :alice, kind: :order_triggers, source: nil}

      # Invalid permutations rejected
      assert {:error, :invalid_trigger_order} =
               Engine.handle_action(paused, :alice, {:respond, [t1.id]})

      assert {:error, :invalid_trigger_order} =
               Engine.handle_action(paused, :alice, {:respond, [t1.id, t1.id]})

      # Valid bottom-to-top ordering: t2 on bottom, t1 on top (resolves first)
      assert {:ok, stacked, _} = Engine.handle_action(paused, :alice, {:respond, [t2.id, t1.id]})
      view = Projection.omniscient(stacked)
      assert [top_oid, bot_oid] = view.stack
      assert Map.fetch!(view.objects, top_oid).stack_data.source_entity_id == t1.source_entity_id
      assert Map.fetch!(view.objects, bot_oid).stack_data.source_entity_id == t2.source_entity_id
    end

    test "CR 514.3a: trigger firing during cleanup schedules an extra cleanup step and grants priority",
         %{store: store} do
      # Reachable setup: a 0-toughness creature kept alive during end_step by an
      # :until_end_of_turn +0/+2 effect; when the effect expires in CR 514.2 cleanup,
      # SBA 704.5f puts it into the graveyard and its dies trigger fires in CR 514.3a.
      barrier_def = defn_by_name!(store, "Gleaming Barrier")
      zero_t_barrier = %{barrier_def | toughness: 0}

      {state, labels} =
        make_state(store,
          active: :alice,
          step: :end_step,
          alice: %{battlefield: [%{card_def: zero_t_barrier, label: "barrier"}]},
          bob: %{}
        )

      barrier_oid =
        state.objects
        |> Enum.find_value(fn {oid, obj} -> if obj.entity_id == labels["barrier"], do: oid end)

      eot_buff = %Preme.ContinuousEffect{
        id: 1,
        controller_id: :alice,
        timestamp: 1,
        duration: :until_end_of_turn,
        affected_object_ids: MapSet.new([barrier_oid]),
        modifications: [{:layer7c, {:modify_pt, {0, 2}}}]
      }

      state = %{state | continuous_effects: [eot_buff]}

      {:ok, s1, _} = Engine.handle_action(state, :alice, :pass_priority)
      # Still alive in end_step until both players pass to cleanup
      assert Map.has_key?(s1.objects, barrier_oid)
      {:ok, s2, _} = Engine.handle_action(s1, :bob, :pass_priority)

      view = Projection.omniscient(s2)
      assert view.phase == :ending
      assert view.step == :cleanup
      assert view.priority_player_id == :alice
      assert length(view.stack) == 1
      assert s2.turn_schedule.extra_cleanup? == true
    end

    test "CR 603.4 / 608.2a intervening-if condition is checked at trigger time and on resolution",
         %{
           store: store
         } do
      cond_false_card = %CardDefinition{
        oracle_id: "test-cond-false",
        name: "Cond False",
        layout: "normal",
        types: [:creature],
        power: 1,
        toughness: 1,
        supported?: true,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :triggered,
            event: :life_gained,
            filter: :controller,
            condition: false,
            targets: [],
            source_zones: [:battlefield],
            effect: {:draw_cards, :controller, 1}
          }
        ]
      }

      {state, _} =
        make_state(store,
          alice: %{battlefield: [%{card_def: cond_false_card, label: "c"}]}
        )

      {after_gain, _} =
        EventPipeline.apply_event(state, %Events.LifeChange{
          player_id: :alice,
          delta: 1,
          new_life: 21,
          reason: :life_gain
        })

      assert after_gain.pending_triggers == []

      # CR 603.4 / CR 608.2a: Condition checked again at resolution time; if false
      # when resolving, the trigger skips its effect and ceases to exist.
      {state2, _} =
        make_state(store,
          alice: %{
            battlefield: [
              %{
                card_def: %{
                  cond_false_card
                  | abilities: [%{hd(cond_false_card.abilities) | condition: true}]
                },
                label: "c"
              }
            ],
            library: [%{card_def: defn_by_name!(store, "Bear Cub"), label: "top_card"}]
          },
          bob: %{}
        )

      {after_gain2, _} =
        EventPipeline.apply_event(state2, %Events.LifeChange{
          player_id: :alice,
          delta: 1,
          new_life: 21,
          reason: :life_gain
        })

      assert {:ok, stacked, _} = Turn.grant_priority_with_sba(after_gain2, :alice, [])
      [trigger_oid] = Projection.omniscient(stacked).stack

      # Flip condition to false before resolution (simulating board state changing in response).
      trig_obj = Map.fetch!(stacked.objects, trigger_oid)
      updated_trig = %{trig_obj | stack_data: %{trig_obj.stack_data | condition: false}}
      mutated = %{stacked | objects: Map.put(stacked.objects, trigger_oid, updated_trig)}

      {:ok, s1, _} = Engine.handle_action(mutated, :alice, :pass_priority)
      {:ok, s2, _} = Engine.handle_action(s1, :bob, :pass_priority)

      view2 = Projection.omniscient(s2)
      assert view2.stack == []
      assert view2.players.alice.hand == []
    end

    test "VM handle_scry rejects improper lists cleanly without raising and skips departed players in multi-player scry",
         %{store: store} do
      cub = defn_by_name!(store, "Bear Cub")
      plains = defn_by_name!(store, "Plains")

      {state, labels} =
        make_state(store,
          active: :alice,
          alice: %{library: [%{card_def: cub, label: "a1"}, %{card_def: plains, label: "a2"}]},
          bob: %{library: [%{card_def: cub, label: "b1"}, %{card_def: plains, label: "b2"}]}
        )

      a1 = oid_for(state, labels, "a1")
      a2 = oid_for(state, labels, "a2")

      assert {:awaiting_input, :alice, %Prompt{kind: :scry}, s1, _} =
               VM.run(state, {:scry, :each_player, 1}, %{controller_id: :alice})

      # Improper list must return {:error, :invalid_scry_choice}, never raise ArgumentError.
      assert {:error, :invalid_scry_choice} =
               Engine.handle_action(s1, :alice, {:respond, %{top: [a1 | :bad], bottom: []}})

      # If Bob is marked lost while Alice's prompt is pending, Bob is not prompted and Alice's scry completes.
      bob_lost = %{s1.players.bob | lost?: true}
      s1_bob_lost = %{s1 | players: Map.put(s1.players, :bob, bob_lost)}

      assert {:ok, done_state, [%Events.ScryCompleted{player_id: :alice, top: [], bottom: [^a1]}]} =
               Engine.handle_action(s1_bob_lost, :alice, {:respond, %{top: [], bottom: [a1]}})

      assert Zones.ids(done_state, {:library, :alice}) == [a2, a1]
    end
  end

  describe "CR 701.22 Scry (single-player, multi-player APNAP, D13 hidden info & event pipeline)" do
    test "scry 2 reorders top/bottom, emits CardsShown once to scrier, projects cards, and rejects bad answers",
         %{store: store} do
      cub = defn_by_name!(store, "Bear Cub")
      lions = defn_by_name!(store, "Savannah Lions")
      plains = defn_by_name!(store, "Plains")

      {state, labels} =
        make_state(store,
          alice: %{
            library: [
              %{card_def: cub, label: "c1"},
              %{card_def: lions, label: "c2"},
              %{card_def: plains, label: "c3"}
            ]
          },
          bob: %{}
        )

      c1 = oid_for(state, labels, "c1")
      c2 = oid_for(state, labels, "c2")
      c3 = oid_for(state, labels, "c3")

      assert {:awaiting_input, :alice, %Prompt{kind: :scry} = prompt, paused, pause_events} =
               VM.run(state, {:scry, :controller, 2}, %{controller_id: :alice})

      assert prompt.options.cards == [c1, c2]

      # D13: CardsShown emitted for [alice] only, for c1 and c2 only
      assert [%Events.CardsShown{entity_ids: shown_eids, viewers: [:alice], reason: :scry}] =
               pause_events

      assert shown_eids == [labels["c1"], labels["c2"]]

      # Finding #6: Projection.for_player gives Alice projected cards (no entity_id) and redacts Bob's view
      alice_view = Projection.for_player(paused, :alice)

      assert [%{name: "Bear Cub"} = p1, %{name: "Savannah Lions"} = p2] =
               alice_view.pending_prompt.options.cards

      refute Map.has_key?(p1, :entity_id)
      refute Map.has_key?(p2, :entity_id)

      assert Projection.for_player(paused, :bob).pending_prompt == %{
               waiting_for: :alice,
               kind: :scry,
               source: nil
             }

      # Invalid answers rejected
      assert {:error, :invalid_scry_choice} =
               Engine.handle_action(paused, :alice, {:respond, %{top: [c1], bottom: []}})

      assert {:error, :invalid_scry_choice} =
               Engine.handle_action(paused, :alice, {:respond, %{top: [c1, c3], bottom: []}})

      # Valid answer: c2 on top, c1 on bottom; Finding #5: pause_events NOT duplicated on resume!
      assert {:ok, done_state, resume_events} =
               Engine.handle_action(paused, :alice, {:respond, %{top: [c2], bottom: [c1]}})

      refute Enum.any?(resume_events, &match?(%Events.CardsShown{}, &1))

      assert [
               %Events.ScryCompleted{
                 player_id: :alice,
                 top: [^c2],
                 bottom: [^c1],
                 looked_count: 2
               }
             ] =
               resume_events

      assert Zones.ids(done_state, {:library, :alice}) == [c2, c3, c1]
    end

    test "CR 701.22c: multi-player scry looks simultaneously, gathers choices in APNAP order, and moves simultaneously",
         %{store: store} do
      cub = defn_by_name!(store, "Bear Cub")
      plains = defn_by_name!(store, "Plains")

      {state, labels} =
        make_state(store,
          active: :alice,
          alice: %{library: [%{card_def: cub, label: "a1"}, %{card_def: plains, label: "a2"}]},
          bob: %{library: [%{card_def: cub, label: "b1"}, %{card_def: plains, label: "b2"}]}
        )

      a1 = oid_for(state, labels, "a1")
      a2 = oid_for(state, labels, "a2")
      b1 = oid_for(state, labels, "b1")
      b2 = oid_for(state, labels, "b2")

      assert {:awaiting_input, :alice, %Prompt{kind: :scry}, s1, evs1} =
               VM.run(state, {:scry, :each_player, 1}, %{controller_id: :alice})

      # Both players looked simultaneously
      assert [
               %Events.CardsShown{viewers: [:alice]},
               %Events.CardsShown{viewers: [:bob]}
             ] = evs1

      # Alice answers bottom, but library is NOT mutated yet until Bob chooses!
      assert {:awaiting_input, :bob, %Prompt{kind: :scry}, s2, evs2} =
               Engine.handle_action(s1, :alice, {:respond, %{top: [], bottom: [a1]}})

      assert evs2 == []
      assert Zones.ids(s2, {:library, :alice}) == [a1, a2]
      assert Zones.ids(s2, {:library, :bob}) == [b1, b2]

      # Bob answers bottom -> both libraries reorder simultaneously in one EventPipeline batch
      assert {:ok, s3, evs3} =
               Engine.handle_action(s2, :bob, {:respond, %{top: [], bottom: [b1]}})

      assert [
               %Events.ScryCompleted{player_id: :alice, top: [], bottom: [^a1]},
               %Events.ScryCompleted{player_id: :bob, top: [], bottom: [^b1]}
             ] = evs3

      assert Zones.ids(s3, {:library, :alice}) == [a2, a1]
      assert Zones.ids(s3, {:library, :bob}) == [b2, b1]
    end

    test "CR 701.22b/d: scry 0 is a no-op and scry on empty library completes without prompting",
         %{
           store: store
         } do
      {state, _} = make_state(store, alice: %{library: []}, bob: %{})

      assert {:ok, ^state, []} = VM.run(state, {:scry, :controller, 0}, %{controller_id: :alice})

      assert {:ok, _s2, [%Events.ScryCompleted{player_id: :alice, looked_count: 0}]} =
               VM.run(state, {:scry, :controller, 1}, %{controller_id: :alice})
    end
  end

  describe "Templates, Slots, Validator, Checker & CR 605.1a (Findings #1, #2, #3, #7, #8)" do
    test "CR 605.1a criterion 4: activated ability with :draw_cards is NOT a mana ability" do
      ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        targets: [],
        cost: [:tap],
        effect: {:seq, [{:add_mana, :G, 1}, {:draw_cards, :controller, 1}]}
      }

      refute Characteristics.mana_ability?(ab)
    end

    test "Matcher rejects modal abilities (bullets != nil) in Stages 2 and 3", %{lib: lib} do
      # Even if the header text matches a valid template, modal bullets must fail loudly!
      modal_text = "When this creature enters, draw a card.\n• You gain 1 life."

      assert {:unsupported, {:unmatched_ability, 1, _}} =
               Templates.compile(modal_text, %{name: "Modal Test", supertypes: []}, lib)

      modal_rep = "This land enters tapped.\n• Add {G}."

      assert {:unsupported, {:unmatched_ability, 1, _}} =
               Templates.compile(modal_rep, %{name: "Modal Land", supertypes: []}, lib)
    end

    test "strict singular/plural slots and Batch 3 counter_kind bounds", %{lib: lib} do
      subs = lib.subjects_by_domain

      # pos_number & number reject articles "a"/"an"
      assert {:error, _} = Slots.parse_value(:pos_number, "a", subs)
      assert {:error, _} = Slots.parse_value(:pos_number, "an", subs)
      assert {:error, _} = Slots.parse_value(:number, "a", subs)

      # singular_one accepts a/an/one/1 and rejects 2/0
      assert {:ok, 1} = Slots.parse_value(:singular_one, "a", subs)
      assert {:ok, 1} = Slots.parse_value(:singular_one, "an", subs)
      assert {:error, _} = Slots.parse_value(:singular_one, "2", subs)
      assert {:error, _} = Slots.parse_value(:singular_one, "two", subs)

      # plural_number accepts >= 2 and rejects 1/a/one
      assert {:ok, 2} = Slots.parse_value(:plural_number, "two", subs)
      assert {:ok, 3} = Slots.parse_value(:plural_number, "3", subs)
      assert {:error, _} = Slots.parse_value(:plural_number, "1", subs)
      assert {:error, _} = Slots.parse_value(:plural_number, "a", subs)

      # Unnatural grammar combinations fail template matching
      assert {:unsupported, _} =
               Templates.compile(
                 "When this land enters, scry a.",
                 %{name: "Bad", supertypes: []},
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile(
                 "When this creature enters, draw 2 card.",
                 %{name: "Bad", supertypes: []},
                 lib
               )

      assert {:unsupported, _} =
               Templates.compile(
                 "When this creature enters, draw a cards.",
                 %{name: "Bad", supertypes: []},
                 lib
               )

      # counter_kind accepts supported counter kinds ("+1/+1", "stun", "loyalty", "bait",
      # "poison", etc.) and rejects unknown ones
      assert {:ok, "+1/+1"} = Slots.parse_value(:counter_kind, "+1/+1", subs)
      assert {:ok, "-1/-1"} = Slots.parse_value(:counter_kind, "-1/-1", subs)
      assert {:ok, "stun"} = Slots.parse_value(:counter_kind, "stun", subs)
      assert {:ok, "loyalty"} = Slots.parse_value(:counter_kind, "loyalty", subs)
      assert {:error, _} = Slots.parse_value(:counter_kind, "+1/-1", subs)
      assert {:error, _} = Slots.parse_value(:counter_kind, "shield", subs)

      assert :ok = Validator.validate_effect({:modify_counters, :add, :self, "-1/-1", 1})

      assert {:error, {:unsupported_counter_kind, "+1/-1", _}} =
               Validator.validate_effect({:modify_counters, :add, :self, "+1/-1", 1})

      assert {:error, {:unsupported_counter_kind, "shield", _}} =
               Validator.validate_effect({:modify_counters, :add, :self, "shield", 1})

      assert :ok = Validator.validate_effect({:modify_counters, :add, :self, "loyalty", 1})
    end

    test "Checker derives card names purely from fdn.json and catches single-word card names", %{
      lib: lib,
      fdn: fdn
    } do
      for word <- ["Cancel", "Stab", "Duress", "Opt", "Negate"] do
        bad = %{
          lib
          | clauses: [
              %{
                id: "bad_clause",
                pattern: "#{word} {amount:pos_number}.",
                raw_ir: ["scry", "controller", "$amount"],
                ir: {:scry, :controller, {:slot_ref, "amount"}},
                compiled:
                  elem(Slots.compile_pattern("#{word} {amount:pos_number}.", %{}, false), 1),
                slots: [{"amount", :pos_number}],
                slot_refs: ["amount"]
              }
            ]
        }

        assert {:error, errs} = Checker.check_all(bad, fdn)

        assert Enum.any?(
                 errs,
                 &match?({:card_name_in_template, {:clauses, "bad_clause", ^word, _}}, &1)
               )
      end
    end

    test "Oracle adapter refuses to auto-order non-interchangeable triggers that share only an effect",
         %{store: store} do
      # Pelakka Wurm (dies -> draw a card) + Drogskol Reaver (gain life -> draw a card):
      # same effect {:draw_cards, :controller, 1}, DIFFERENT trigger texts/conditions!
      wurm_def = defn_by_name!(store, "Pelakka Wurm")
      reaver_def = defn_by_name!(store, "Drogskol Reaver")
      soldier_def = defn_by_name!(store, "Bishop's Soldier")
      vamp_def = defn_by_name!(store, "Highborn Vampire")

      {state, labels} =
        make_state(store,
          active: :alice,
          step: :precombat_main,
          alice: %{
            battlefield: [
              %{card_def: %{wurm_def | power: 2, toughness: 2}, label: "wurm"},
              %{card_def: reaver_def, label: "reaver"},
              %{card_def: soldier_def, label: "soldier"}
            ]
          },
          bob: %{battlefield: [%{card_def: vamp_def, label: "vamp"}]}
        )

      # Wurm (2/2) dies in combat to Vampire (4/3) at the same time Soldier deals lifelink damage ->
      # Both Wurm's dies trigger and Reaver's life-gain trigger wait for Alice!
      steps = [
        %{"attack" => ["wurm", "soldier"]},
        %{"block" => %{"vamp" => "wurm"}},
        %{"pass_until" => "combat_damage"}
      ]

      # Without choices.alice.trigger_order, the adapter MUST fail (not leniently auto-order)!
      assert {:fail, reason} = StepExecutor.run_steps(state, steps, labels)
      assert reason =~ "unanswered question: order_triggers"

      # With explicit trigger_order, it succeeds and puts the chosen one on top!
      steps_with_order = [
        %{"attack" => ["wurm", "soldier"]},
        %{"block" => %{"vamp" => "wurm"}},
        %{
          "pass_until" => "combat_damage",
          "choices" => %{
            "alice" => %{"trigger_order" => [%{"trigger" => "wurm", "line" => 3}, "reaver"]}
          }
        },
        %{
          "expect" => %{
            "stack" => [%{"trigger" => "wurm", "line" => 3}, %{"trigger" => "reaver"}]
          }
        }
      ]

      assert :ok = StepExecutor.run_steps(state, steps_with_order, labels)
    end

    test "Oracle adapter compares adapter-ordered interchangeable triggers order-insensitively on stack",
         %{store: store} do
      pridemate = defn_by_name!(store, "Ajani's Pridemate")
      soldier = defn_by_name!(store, "Bishop's Soldier")

      {state, labels} =
        make_state(store,
          alice: %{
            battlefield: [
              %{card_def: pridemate, label: "pm_a"},
              %{card_def: pridemate, label: "pm_b"},
              %{card_def: soldier, label: "s"}
            ]
          },
          bob: %{}
        )

      # Both Pridemates have identical normalized text and trigger from the same life gain.
      # Assert BOTH orderings on the same setup to prove order-insensitive comparison.
      steps_b_first = [
        %{"attack" => ["s"]},
        %{"pass_until" => "combat_damage"},
        %{"expect" => %{"stack" => [%{"trigger" => "pm_b"}, %{"trigger" => "pm_a"}]}}
      ]

      steps_a_first = [
        %{"attack" => ["s"]},
        %{"pass_until" => "combat_damage"},
        %{"expect" => %{"stack" => [%{"trigger" => "pm_a"}, %{"trigger" => "pm_b"}]}}
      ]

      assert :ok = StepExecutor.run_steps(state, steps_b_first, labels)
      assert :ok = StepExecutor.run_steps(state, steps_a_first, labels)
    end
  end
end
