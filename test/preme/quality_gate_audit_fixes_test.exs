defmodule Preme.QualityGateAuditFixesTest do
  @moduledoc """
  Unit tests for every finding (F1–F12, F14–F20) from the audit of the
  quality-gate cleanup. Each test exercises the fixed root cause and fails
  if its fix is reverted.
  """

  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardLoader
  alias Preme.Characteristics
  alias Preme.CombatState
  alias Preme.ContinuationFrame
  alias Preme.ContinuousEffect
  alias Preme.Effects.LibraryActions
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.IR.Validator
  alias Preme.LKI
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.Oracle.ChoicePool
  alias Preme.Oracle.Expectations
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.Player
  alias Preme.Predicate
  alias Preme.Prompt
  alias Preme.Stack
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Normalizer.NormalizedAbility
  alias Preme.Templates.Slots
  alias Preme.TestCardStore
  alias Preme.Tokens
  alias Preme.Turn

  setup_all do
    {:ok, store: TestCardStore.default!(), lib: Templates.load!()}
  end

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

  defp mark_lost(state, pid) do
    update_in(state.players[pid], fn %Player{} = p -> %{p | lost?: true} end)
  end

  describe "F1: resolve_ability/3 forwards snapshotted triggering_player_id" do
    test "attack trigger against a planeswalker that changes controller before resolution still affects original defending player" do
      pw = %CardDefinition{
        oracle_id: "f1-pw",
        name: "Test Walker",
        layout: "normal",
        types: [:planeswalker],
        subtypes: ["Test"],
        loyalty: 4,
        supported?: true
      }

      atk =
        vanilla_creature("f1-atk", "Attack Trigger Bear",
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :triggered,
              event: :attacks,
              filter: :self,
              condition: {:cmp, :gte, {:life_total, :triggering_player}, 15},
              effect: {:change_life, :lose, :triggering_player, 3}
            }
          ]
        )

      {state, labels} =
        build_state(
          %{
            alice: %{name: "Alice", life: 20, battlefield: [%{label: :atk, card_def: atk}]},
            bob: %{
              name: "Bob",
              life: 20,
              battlefield: [%{label: :pw, card_def: pw, counters: %{"loyalty" => 4}}]
            },
            carol: %{name: "Carol", life: 10}
          },
          turn_order: [:alice, :bob, :carol],
          phase: :combat,
          step: :declare_attackers
        )

      atk_oid = oid_for(state, labels, :atk)
      pw_oid = oid_for(state, labels, :pw)

      # Trigger fires when attacking Bob's planeswalker -> triggering_player_id snapshots :bob.
      {st1, _} =
        EventPipeline.apply_event(state, %Events.DeclareAttackers{
          player_id: :alice,
          attackers: %{atk_oid => {:object, pw_oid}}
        })

      {:ok, st2, _} = Turn.grant_priority_with_sba(st1, :alice)

      # Before resolution, Carol steals control of the planeswalker!
      steal = %ContinuousEffect{
        id: 50,
        timestamp: 50,
        controller_id: :carol,
        duration: :permanent,
        affected_object_ids: MapSet.new([pw_oid]),
        modifications: [{:layer2, {:set_controller, {:player, :carol}}}]
      }

      st3 = %{st2 | continuous_effects: [steal]}
      assert Characteristics.get!(st3, pw_oid).controller_id == :carol

      # Resolve the trigger: if it re-derived from live PW controller (:carol, life 10),
      # intervening-if (>= 15) would fail and Bob would not lose 3 life.
      {:ok, st4, _} = Engine.handle_action(st3, :alice, :pass_priority)
      {:ok, st5, _} = Engine.handle_action(st4, :bob, :pass_priority)
      {:ok, st6, _} = Engine.handle_action(st5, :carol, :pass_priority)

      assert st6.players[:bob].life == 17
      assert st6.players[:carol].life == 10
    end
  end

  describe "F2: bind_may_players preserves non-player targets and unrelated player params" do
    test ":may_pay_cost with bind_players?: true does not overwrite object target in :deal_damage or :controller in :seq" do
      target_cre = vanilla_creature("f2-c", "Target Bear", power: 3, toughness: 3)

      {state, labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            library: [%{card_def: vanilla_creature("f2-l1", "Card")}]
          },
          bob: %{
            name: "Bob",
            life: 20,
            battlefield: [%{label: :cre, card_def: target_cre}],
            library: [%{card_def: vanilla_creature("f2-l2", "Bob Card")}]
          }
        })

      cre_oid = oid_for(state, labels, :cre)

      op =
        {:may_pay_cost, :each_opponent, [{:pay_life, 1}],
         %{
           if_paid: {:seq, [{:deal_damage, {:slot, :t1}, 2}, {:draw_cards, :controller, 1}]},
           if_not_paid: nil,
           bind_players?: true
         }}

      ctx = %{controller_id: :alice, source_object_id: 1, targets: %{t1: [{:object, cre_oid}]}}

      {:awaiting_input, :bob, %Prompt{continuation: {VM, fun, cont}} = prompt, st1, _} =
        VM.run(state, op, ctx)

      assert {:ok, st2, _} = apply(VM, fun, [st1, prompt, true, cont])

      # Damage went to creature {:slot, :t1} (NOT redirected to Bob!), and Alice (controller) drew.
      assert st2.objects[cre_oid].damage_marked == 2
      assert st2.players[:bob].life == 19
      assert length(st2.zones[{:hand, :alice}]) == 1
      assert st2.zones[{:hand, :bob}] == []
    end

    test ":may_pay_cost with bind_players?: true preserves chooser in :reveal_hand_and_choose_discard" do
      card = vanilla_creature("f2-h", "Bob Hand Card")

      {state, labels} =
        build_state(%{
          alice: %{name: "Alice", life: 20},
          bob: %{name: "Bob", life: 20, hand: [%{label: :h, card_def: card}]}
        })

      h_oid = oid_for(state, labels, :h)

      op =
        {:may_pay_cost, :each_opponent, [{:pay_life, 2}],
         %{
           if_paid: nil,
           if_not_paid: {:reveal_hand_and_choose_discard, :controller, :each_opponent, :any},
           bind_players?: true
         }}

      {:awaiting_input, :bob, %Prompt{continuation: {VM, fun, cont}} = prompt, st1, _} =
        VM.run(state, op, %{controller_id: :alice, source_object_id: 1})

      # Bob declines; Alice (chooser, NOT Bob!) is prompted to choose which card Bob discards.
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_objects, player_id: :alice} = p2,
              st2, _} = apply(VM, fun, [st1, prompt, false, cont])

      assert p2.options.candidates == [h_oid]
      assert {:ok, st3, _} = Engine.handle_action(st2, :alice, {:respond, [h_oid]})
      assert st3.zones[{:hand, :bob}] == []
      assert length(st3.zones[{:graveyard, :bob}]) == 1
    end

    test "{:may, :each_player, {:seq, ...}} rebinds :controller inside :seq to consenting players" do
      c1 = vanilla_creature("f2-s1", "A Card")
      c2 = vanilla_creature("f2-s2", "B Card")

      {state, _} =
        build_state(%{
          alice: %{name: "Alice", life: 20, library: [%{card_def: c1}]},
          bob: %{name: "Bob", life: 20, library: [%{card_def: c2}]}
        })

      op =
        {:may, :each_player,
         {:seq, [{:draw_cards, :controller, 1}, {:change_life, :gain, :controller, 2}]}}

      {:awaiting_input, :alice, %Prompt{kind: :confirm_may}, st1, _} =
        VM.run(state, op, %{controller_id: :alice, source_object_id: 1})

      # Alice declines, Bob accepts -> ONLY Bob draws and gains 2 life!
      {:awaiting_input, :bob, %Prompt{kind: :confirm_may}, st2, _} =
        Engine.handle_action(st1, :alice, {:respond, false})

      {:ok, st3, _} = Engine.handle_action(st2, :bob, {:respond, true})
      assert st3.zones[{:hand, :alice}] == []
      assert st3.players[:alice].life == 20
      assert length(st3.zones[{:hand, :bob}]) == 1
      assert st3.players[:bob].life == 22
    end
  end

  describe "F3: CR 800.4a multiplayer departure cleanup" do
    test "exiles default-controlled stolen permanents and stolen card spells on stack, and triggers CeaseToExist/exile_links/LTB" do
      bob_cre = vanilla_creature("f3-bc", "Bob Stolen Bear")
      carol_spell = vanilla_creature("f3-cs", "Carol Stolen Spell")
      alice_exiler = vanilla_creature("f3-ae", "Alice Oblivion Ring")
      bob_exiled = vanilla_creature("f3-be", "Bob Exiled Card")

      carol_watcher =
        vanilla_creature("f3-cw", "Carol LTB Watcher",
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :triggered,
              event: :leaves_battlefield,
              filter: {:predicate, {:type, :creature}},
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        )

      {state, labels} =
        build_state(
          %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [%{label: :ae, card_def: alice_exiler}]
            },
            bob: %{
              name: "Bob",
              life: 20,
              battlefield: [%{label: :bc, card_def: bob_cre}],
              exile: [%{label: :be, card_def: bob_exiled}]
            },
            carol: %{
              name: "Carol",
              life: 20,
              battlefield: [%{label: :cw, card_def: carol_watcher}],
              hand: [%{label: :cs, card_def: carol_spell}]
            }
          },
          turn_order: [:alice, :bob, :carol]
        )

      ae_oid = oid_for(state, labels, :ae)
      bc_oid = oid_for(state, labels, :bc)
      be_oid = oid_for(state, labels, :be)
      cs_oid = oid_for(state, labels, :cs)

      # 1. Bob's creature entered under Alice's default control (no layer-2 continuous effect).
      state = put_in(state.objects[bc_oid].controller_id, :alice)
      # 2. Carol's card is on the stack as a `kind: :card` spell controlled by Alice.
      {state, _} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: cs_oid,
          from: {:hand, :carol},
          to: :stack,
          controller_id: :alice
        })

      [stack_cs_oid] = state.zones.stack
      # 3. Bob's exiled card is linked to Alice's permanent (CR 610.3 exile_links).
      state = %{state | exile_links: [%{source_object_id: ae_oid, exiled_object_id: be_oid}]}

      assert {:awaiting_input, :carol, %Prompt{kind: :order_triggers}, after_st, events} =
               Engine.handle_action(state, :alice, :concede)

      # Alice's own permanent ceased to exist -> emitted CeaseToExist with LKI ->
      # Carol's LTB trigger fired AND Bob's linked exiled card returned to battlefield!
      assert Enum.any?(events, &match?(%Events.CeaseToExist{object_id: ^ae_oid}, &1))
      refute Map.has_key?(after_st.objects, ae_oid)
      assert after_st.exile_links == []
      # Bob's exiled card returned to battlefield!
      assert Enum.any?(after_st.zones.battlefield, fn oid ->
               after_st.objects[oid].entity_id == Map.fetch!(labels, :be)
             end)

      # Non-layer-2 stolen permanent (Bob's creature) and stolen card spell (Carol's spell)
      # were BOTH moved to :exile (not left on battlefield, not deleted from game!).
      refute Map.has_key?(after_st.objects, bc_oid)
      refute Map.has_key?(after_st.objects, stack_cs_oid)
      assert after_st.zones.stack == []

      exile_eids = Enum.map(after_st.zones.exile, &after_st.objects[&1].entity_id)
      assert Map.fetch!(labels, :bc) in exile_eids
      assert Map.fetch!(labels, :cs) in exile_eids
    end
  end

  describe "F4: multiplayer :concede resumes continuations and prunes suspended_prompts" do
    test "conceding in :pregame during :opening_hand advances to next player and starts :in_progress" do
      leyline = %CardDefinition{
        oracle_id: "f4-ley",
        name: "Test Leyline",
        layout: "normal",
        types: [:enchantment],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :opening_hand, action: :begin_on_battlefield}
        ],
        supported?: true
      }

      {:ok, state, _labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :carol],
          active_player_id: :alice,
          step: :pregame,
          players: %{
            alice: %{name: "Alice", life: 20, hand: [%{card_def: leyline}]},
            bob: %{name: "Bob", life: 20, hand: [%{card_def: leyline}]},
            carol: %{name: "Carol", life: 20}
          }
        })

      assert {:awaiting_input, :alice, %Prompt{kind: :opening_hand}, st1, _} =
               Turn.begin_game(state)

      # Alice concedes during opening hand -> must prompt Bob (NOT wedge in :pregame)!
      assert {:awaiting_input, :bob, %Prompt{kind: :opening_hand}, st2, _} =
               Engine.handle_action(st1, :alice, :concede)

      # CR 103.6: Every live player in turn order is asked :opening_hand, even with no candidates.
      assert {:awaiting_input, :carol, %Prompt{kind: :opening_hand, options: %{candidates: []}},
              st3, _} =
               Engine.handle_action(st2, :bob, {:respond, []})

      assert {:ok, st4, _} = Engine.handle_action(st3, :carol, {:respond, []})
      assert st4.status == :in_progress
      assert st4.active_player_id == :bob
      assert st4.priority_player_id == :bob
    end

    test "conceding during multi-defender :declare_blockers prompts the next defender" do
      a1 = vanilla_creature("f4-a1", "Attacker 1")
      a2 = vanilla_creature("f4-a2", "Attacker 2")
      b1 = vanilla_creature("f4-b1", "Bob Blocker")
      c1 = vanilla_creature("f4-c1", "Carol Blocker")

      {state, labels} =
        build_state(
          %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [%{label: :a1, card_def: a1}, %{label: :a2, card_def: a2}]
            },
            bob: %{name: "Bob", life: 20, battlefield: [%{label: :b1, card_def: b1}]},
            carol: %{name: "Carol", life: 20, battlefield: [%{label: :c1, card_def: c1}]}
          },
          turn_order: [:alice, :bob, :carol],
          phase: :combat,
          step: :declare_blockers
        )

      a1_oid = oid_for(state, labels, :a1)
      a2_oid = oid_for(state, labels, :a2)

      combat = %CombatState{
        attackers_declared?: true,
        any_attacker_declared?: true,
        attackers: %{a1_oid => {:player, :bob}, a2_oid => {:player, :carol}},
        attacker_defenders: %{a1_oid => :bob, a2_oid => :carol}
      }

      {:awaiting_input, :bob, %Prompt{kind: :declare_blockers}, st1, _} =
        Preme.Combat.enter_declare_blockers(%{state | combat: combat}, [])

      # Bob concedes -> Carol is prompted to declare blockers (NOT skipped)!
      assert {:awaiting_input, :carol, %Prompt{kind: :declare_blockers}, st2, _} =
               Engine.handle_action(st1, :bob, :concede)

      assert {:ok, st3, _} = Engine.handle_action(st2, :carol, {:respond, %{}})
      assert st3.priority_player_id == :alice
    end

    test "conceding during :cleanup_discard completes cleanup (clears damage & expires EOT) and prunes suspended_prompts" do
      cards = for i <- 1..8, do: %{card_def: vanilla_creature("f4-h#{i}", "Card #{i}")}
      bob_cre = vanilla_creature("f4-bc", "Damaged Bear", power: 3, toughness: 3)

      {state, labels} =
        build_state(
          %{
            alice: %{name: "Alice", life: 20, hand: cards},
            bob: %{name: "Bob", life: 20, battlefield: [%{label: :bc, card_def: bob_cre}]},
            carol: %{name: "Carol", life: 20}
          },
          turn_order: [:alice, :bob, :carol],
          step: :end_step
        )

      bc_oid = oid_for(state, labels, :bc)
      state = put_in(state.objects[bc_oid].damage_marked, 2)

      frame =
        ContinuationFrame.new({Turn, :after_priority_sba, %{player_id: :alice}},
          owner_ids: [:alice]
        )

      state = %{state | suspended_prompts: [frame]}

      {:ok, st1, _} = Engine.handle_action(state, :alice, :pass_priority)
      {:ok, st2, _} = Engine.handle_action(st1, :bob, :pass_priority)

      {:awaiting_input, :alice, %Prompt{kind: :cleanup_discard}, st3, _} =
        Engine.handle_action(st2, :carol, :pass_priority)

      assert {:ok, st4, _} = Engine.handle_action(st3, :alice, :concede)
      # Cleanup completed: damage cleared, turn advanced to Bob, Alice's suspended frame pruned.
      assert st4.objects[bc_oid].damage_marked == 0
      assert st4.active_player_id == :bob
      assert st4.suspended_prompts == []
    end
  end

  describe "F5: SBA state_fingerprint ignores monotonic object_ids on dangling attachments and includes chars.name" do
    test "dangling attachment to freshly minted object_id produces identical fingerprint across passes" do
      host = vanilla_creature("f5-h", "Host")

      aura = %CardDefinition{
        oracle_id: "f5-a",
        name: "Test Aura",
        layout: "normal",
        types: [:enchantment],
        subtypes: ["Aura"],
        abilities: [%{id: {:line, 1}, line: 1, kind: :enchant, filter: {:type, :creature}}],
        supported?: true
      }

      # Simulate a zone-changing infinite SBA loop: a permanent with a dangling attachment
      # that has a replacement returning it to the battlefield with a new monotonic object_id
      # on every SBA pass (CR 104.4b).
      looping_aura = %{
        aura
        | abilities: [
            %{id: {:line, 1}, line: 1, kind: :enchant, filter: {:type, :creature}},
            %{
              id: {:line, 2},
              line: 2,
              kind: :replacement,
              pattern: {:zone_move, %{object: :self, to: :graveyard}},
              modification: {:redirect, :battlefield}
            }
          ]
      }

      {state, labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [
              %{label: :host, card_def: host},
              %{label: :aura, card_def: looping_aura, attached_to_label: :host}
            ]
          },
          bob: %{name: "Bob", life: 20}
        })

      host_oid = oid_for(state, labels, :host)
      # Remove host directly so aura has a dangling attachment to host_oid.
      state = %{
        state
        | objects: Map.delete(state.objects, host_oid),
          zones: Map.update!(state.zones, :battlefield, &List.delete(&1, host_oid))
      }

      # Must detect the infinite SBA loop and end in a draw (CR 104.4b), NOT loop forever.
      assert {:ok, final_state, _events} = Turn.grant_priority_with_sba(state, :alice)

      assert final_state.status == :finished
      assert final_state.outcome == :draw
    end
  end

  describe "F6: CR 734.1 partial mana reversal fixes" do
    test "F6.1: apply_mana_spend_to_pools refuses replay that would substitute tagged mana for untagged mana" do
      # Reversible land produces untagged {G}.
      # Pre-existing tagged {G} sits in pool.
      # Non-reversible artifact spends {G} (untagged) and reveals library to add {R}.
      rev_land = %CardDefinition{
        oracle_id: "f6-l",
        name: "Untagged Land",
        layout: "normal",
        types: [:land],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :activated, cost: [:tap], effect: {:add_mana, :G, 1}}
        ],
        supported?: true
      }

      non_rev_filter = %CardDefinition{
        oracle_id: "f6-nr",
        name: "Scry Filter",
        layout: "normal",
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [{:mana, %{G: 1}}],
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

      spell =
        vanilla_creature("f6-sp", "Expensive Spell",
          mana_cost: %{generic: 5, G: 1},
          mana_value: 6
        )

      {state, labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [
              %{label: :rev, card_def: rev_land},
              %{label: :nr, card_def: non_rev_filter}
            ],
            hand: [%{label: :spell, card_def: spell}],
            library: [%{label: :top, card_def: rev_land}]
          },
          bob: %{name: "Bob", life: 20}
        })

      # Pre-seed Alice's pool with a TAGGED {G} unit.
      state =
        update_in(state.players[:alice].mana_pool, fn pool ->
          ManaPool.add_tagged(pool, :G, :my_special_tag)
        end)

      spell_oid = oid_for(state, labels, :spell)
      rev_oid = oid_for(state, labels, :rev)
      nr_oid = oid_for(state, labels, :nr)
      top_oid = oid_for(state, labels, :top)

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, spell_oid})

      # Tap reversible land -> adds untagged {G} (pool now has 1 tagged {G} + 1 untagged {G}).
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st2, _} =
        Engine.handle_action(st1, :alice, {:activate_mana_ability, rev_oid, {:line, 1}})

      # Activate non-reversible filter paying untagged {G} (prefer_tags: []).
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st3, _} =
        Engine.handle_action(st2, :alice, {:activate_mana_ability, nr_oid, {:line, 1}})

      {:awaiting_input, :alice, %Prompt{kind: :scry}, st4a, _} =
        Engine.handle_action(st3, :alice, {:respond, %{pay: %{G: 1}, tags: []}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st4, _} =
        Engine.handle_action(st4a, :alice, {:respond, %{top: [top_oid], bottom: []}})

      # Cancel cast -> reversing rev_land would force nr_filter to replay by spending the
      # TAGGED {G} instead of untagged {G}; replay must refuse so rev_land stays tapped and
      # the tagged {G} unit remains intact!
      {:ok, st5, _} = Engine.handle_action(st4, :alice, {:respond, :cancel})
      assert st5.objects[rev_oid].tapped?
      assert length(st5.players[:alice].mana_pool.units) == 1
      assert hd(st5.players[:alice].mana_pool.units).tag == :my_special_tag
    end

    test "F6.2: reversing a reversible mana ability that sacrificed an attacking creature restores combat membership" do
      sac_attacker =
        vanilla_creature("f6-sa", "Sac Attacker",
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :activated,
              cost: [{:sacrifice, :self}],
              effect: {:add_mana, :G, 1}
            }
          ]
        )

      non_rev_src = %CardDefinition{
        oracle_id: "f6-nr2",
        name: "Scry Source 2",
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

      instant = %CardDefinition{
        oracle_id: "f6-inst",
        name: "Expensive Instant",
        layout: "normal",
        mana_cost: %{generic: 5, R: 1},
        mana_value: 6,
        types: [:instant],
        abilities: [
          %{id: {:line, 1}, line: 1, kind: :spell, effect: {:change_life, :gain, :controller, 1}}
        ],
        supported?: true
      }

      {state, labels} =
        build_state(
          %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [
                %{label: :atk, card_def: sac_attacker},
                %{label: :nr, card_def: non_rev_src}
              ],
              hand: [%{label: :inst, card_def: instant}],
              library: [
                %{
                  label: :top,
                  card_def:
                    vanilla_creature("f6-l", "Forest",
                      types: [:land],
                      subtypes: ["Forest"],
                      power: nil,
                      toughness: nil
                    )
                }
              ]
            },
            bob: %{name: "Bob", life: 20}
          },
          phase: :combat,
          step: :declare_attackers
        )

      atk_oid = oid_for(state, labels, :atk)
      nr_oid = oid_for(state, labels, :nr)
      inst_oid = oid_for(state, labels, :inst)
      top_oid = oid_for(state, labels, :top)

      combat = %CombatState{
        attackers_declared?: true,
        any_attacker_declared?: true,
        attackers: %{atk_oid => {:player, :bob}},
        attacker_defenders: %{atk_oid => :bob}
      }

      state = %{state | combat: combat}

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, inst_oid})

      # 1. Sacrifice attacking creature for {G} (reversible).
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st2, _} =
        Engine.handle_action(st1, :alice, {:activate_mana_ability, atk_oid, {:line, 1}})

      refute CombatState.attacking?(st2.combat, atk_oid)

      # 2. Activate non-reversible mana ability (forces partial rollback on cancel).
      {:awaiting_input, :alice, %Prompt{kind: :scry}, st3a, _} =
        Engine.handle_action(st2, :alice, {:activate_mana_ability, nr_oid, {:line, 1}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st3, _} =
        Engine.handle_action(st3a, :alice, {:respond, %{top: [top_oid], bottom: []}})

      # 3. Cancel cast -> reverses sac_attacker AND restores it to state.combat.attackers!
      {:ok, st4, _} = Engine.handle_action(st3, :alice, {:respond, :cancel})
      assert Map.has_key?(st4.objects, atk_oid)
      assert CombatState.attacking?(st4.combat, atk_oid)
      assert st4.combat.attackers[atk_oid] == {:player, :bob}
    end

    test "F6.3: mana ability scrying before pausing at :choose_mana is marked non-reversible" do
      scry_choice_rock = %CardDefinition{
        oracle_id: "f6-rcr",
        name: "Scry Choice Rock",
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
                 {:add_mana_choice, [:G, :R], 1, %{}}
               ]}
          }
        ],
        supported?: true
      }

      spell =
        vanilla_creature("f6-sp3", "Big Spell 3", mana_cost: %{generic: 5, G: 1}, mana_value: 6)

      {state, labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [%{label: :rock, card_def: scry_choice_rock}],
            hand: [%{label: :spell, card_def: spell}],
            library: [
              %{
                label: :top,
                card_def:
                  vanilla_creature("f6-l3", "Forest",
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

      rock_oid = oid_for(state, labels, :rock)
      spell_oid = oid_for(state, labels, :spell)
      top_oid = oid_for(state, labels, :top)

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, spell_oid})

      # Activate rock -> scries library (non-reversible!), then pauses at :choose_mana.
      {:awaiting_input, :alice, %Prompt{kind: :scry}, st2a, _} =
        Engine.handle_action(st1, :alice, {:activate_mana_ability, rock_oid, {:line, 1}})

      {:awaiting_input, :alice, %Prompt{kind: :choose_mana}, st2, _} =
        Engine.handle_action(st2a, :alice, {:respond, %{top: [top_oid], bottom: []}})

      {:awaiting_input, :alice, %Prompt{kind: :pay_mana} = pay_p, st3, _} =
        Engine.handle_action(st2, :alice, {:respond, :G})

      {_m, _f, pay_ctx} = pay_p.continuation
      assert pay_ctx.non_reversible?
      assert [%{reversible?: false}] = pay_ctx.mana_abilities_activated

      {:ok, st4, _} = Engine.handle_action(st3, :alice, {:respond, :cancel})
      # Because rock was non-reversible, it remains tapped and its {G} stays in pool.
      assert st4.objects[rock_oid].tapped?
      assert ManaPool.count(st4.players[:alice].mana_pool, :G) == 1
    end
  end

  describe "F7: Layer 2 :set_controller and :move_zone entering_effects cannot assign control to a lost player" do
    test "static {:layer2, {:set_controller, :source_controller}} and entering_effects skip lost players (CR 800.4b)" do
      cre = vanilla_creature("f7-c", "Target Bear")
      gy_cre = vanilla_creature("f7-gy", "GY Bear")

      {state, labels} =
        build_state(
          %{
            alice: %{name: "Alice", life: 20, graveyard: [%{label: :gy, card_def: gy_cre}]},
            bob: %{name: "Bob", life: 20, battlefield: [%{label: :cre, card_def: cre}]},
            carol: %{name: "Carol", life: 20}
          },
          turn_order: [:alice, :bob, :carol]
        )

      cre_oid = oid_for(state, labels, :cre)
      gy_oid = oid_for(state, labels, :gy)

      # Static / surviving Layer 2 effect pointing at :carol after Carol lost.
      lost_ctrl_eff = %ContinuousEffect{
        id: 1,
        timestamp: 5,
        controller_id: :carol,
        duration: :permanent,
        affected_object_ids: MapSet.new([cre_oid]),
        modifications: [{:layer2, {:set_controller, :source_controller}}]
      }

      st_lost = %{mark_lost(state, :carol) | continuous_effects: [lost_ctrl_eff]}
      assert Characteristics.get!(st_lost, cre_oid).controller_id == :bob

      # :move_zone with entering_effects trying to set_controller to lost player :carol.
      op =
        {:move_zone, {:slot, :t1}, :battlefield,
         %{controller: :owner, effects: [{:layer2, {:set_controller, {:player, :carol}}}]}}

      ctx = %{controller_id: :alice, source_object_id: 1, targets: %{t1: [{:object, gy_oid}]}}
      assert {:ok, st_after, _} = VM.run(mark_lost(state, :carol), op, ctx)
      [entered_oid] = Enum.filter(st_after.zones.battlefield, &(&1 != cre_oid))
      assert Characteristics.get!(st_after, entered_oid).controller_id == :alice
    end
  end

  describe "F8, F9, F10: Oracle adapter strictness" do
    test "F8: bare label in pay: [label] does not fall back to non-tap line 1 mana ability", %{
      store: store
    } do
      # Skirk Prospector (or Goldvein Pick / Treasure / custom non-tap line-1 artifact):
      # Use a Treasure token whose line 1 is `{T}, Sacrifice this artifact` — wait, Treasure has :tap!
      # Instead build a permanent whose line 1 is a non-tap mana ability (e.g. Sacrifice: Add {R})!
      non_tap_mana = %CardDefinition{
        oracle_id: "f8-nt",
        name: "Non-Tap Mana Perm",
        layout: "normal",
        types: [:artifact],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :activated,
            cost: [{:sacrifice, :self}],
            effect: {:add_mana, :G, 1}
          }
        ],
        supported?: true
      }

      {:ok, bear} = Preme.CardStore.fetch_by_name(store, "Bear Cub")
      {:ok, forest} = Preme.CardStore.fetch_by_name(store, "Forest")

      {:ok, state, labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob],
          active_player_id: :alice,
          step: :precombat_main,
          players: %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [
                %{label: "nt", card_def: non_tap_mana},
                %{label: "f", card_def: forest}
              ],
              hand: [%{label: "cub", card_def: bear}]
            },
            bob: %{name: "Bob", life: 20}
          }
        })

      # Bare label "nt" in pay must NOT activate line 1 (sacrifice mana ability)!
      steps = [%{"cast" => %{"card" => "cub", "pay" => ["f", "nt"]}}]
      assert {:fail, _reason} = StepExecutor.run_steps(state, steps, labels)
    end

    test "F9: stack_object_refs_for checks triggering_subject, tracked, from_object, and divisions" do
      gob_tok = %CardDefinition{
        oracle_id: "f9-gob",
        name: "Goblin Token",
        layout: "token",
        types: [:creature],
        subtypes: ["Goblin"],
        colors: [:red],
        power: 1,
        toughness: 1,
        supported?: true
      }

      {state, labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [
              %{kind: :token, card_def: gob_tok},
              %{kind: :token, card_def: gob_tok}
            ]
          },
          bob: %{name: "Bob", life: 20}
        })

      [tok1, tok2] = state.zones.battlefield

      # Place TWO stack abilities:
      # - bottom item (`div_spell`) divides damage {tok1 => 2, tok2 => 1} and references tok1
      #   via triggering_subject;
      # - top item (`sac_spell`) resolves and asks Alice to sacrifice a creature.
      # While `sac_spell` resolves, `div_spell` is still on the stack, so StepExecutor MUST
      # treat tok1 and tok2 as non-interchangeable and fail when `sacrifice` is unanswered!
      {soid1, state} = GameState.allocate_object_id(state)
      {seid1, state} = GameState.allocate_entity_id(state)
      {ts1, state} = GameState.allocate_timestamp(state)
      {soid2, state} = GameState.allocate_object_id(state)
      {seid2, state} = GameState.allocate_entity_id(state)
      {ts2, state} = GameState.allocate_timestamp(state)

      div_spell = %GameObject{
        object_id: soid1,
        entity_id: seid1,
        kind: :ability,
        owner_id: :alice,
        controller_id: :alice,
        zone: :stack,
        timestamp: ts1,
        stack_data: %{
          kind: :triggered_ability,
          controller_id: :alice,
          source_object_id: soid1,
          source_entity_id: seid1,
          line: 1,
          targets: %{t1: [{:object, tok1}, {:object, tok2}]},
          divisions: %{t1: %{{:object, tok1} => 2, {:object, tok2} => 1}},
          triggering_subject: {:object, tok1},
          effect: {:change_life, :gain, :controller, 1}
        }
      }

      sac_spell = %GameObject{
        object_id: soid2,
        entity_id: seid2,
        kind: :ability,
        owner_id: :alice,
        controller_id: :alice,
        zone: :stack,
        timestamp: ts2,
        stack_data: %{
          kind: :triggered_ability,
          controller_id: :alice,
          source_object_id: soid2,
          source_entity_id: seid2,
          line: 1,
          targets: %{},
          effect: {:choose_and_sacrifice, :controller, {:type, :creature}, 1}
        }
      }

      state = %{
        state
        | objects: state.objects |> Map.put(soid1, div_spell) |> Map.put(soid2, sac_spell),
          zones: Map.update!(state.zones, :stack, &[soid2, soid1 | &1])
      }

      # Resolve without answering `sacrifice`: because tok1 and tok2 have different division shares
      # and triggering_subject, StepExecutor MUST reject auto-choosing them as interchangeable!
      steps = [%{"pass" => "alice"}, %{"pass" => "bob"}]
      assert {:fail, _} = StepExecutor.run_steps(state, steps, labels)
    end

    test "F10: rejects malformed tokens, conflicting card/token_of, non-bool tapped/sick, empty subtypes",
         %{store: store} do
      # 1. Conflicting card + token_of / card + token_name
      bad_both = %{
        "id" => "f10-both",
        "setup" => %{
          "alice" => %{
            "battlefield" => [%{"card" => "Bear Cub", "token_of" => "Searslicer Goblin"}]
          }
        },
        "steps" => []
      }

      assert {:blocked, _} = Preflight.check(bad_both, store)
      assert {:error, _} = Setup.build(bad_both, store)

      bad_tok_name = %{
        "id" => "f10-tname",
        "setup" => %{
          "alice" => %{"battlefield" => [%{"card" => "Bear Cub", "token_name" => "Goblin"}]}
        },
        "steps" => []
      }

      assert {:blocked, _} = Preflight.check(bad_tok_name, store)
      assert {:error, _} = Setup.build(bad_tok_name, store)

      # 2. Non-boolean tapped / sick
      bad_bool = %{
        "id" => "f10-bool",
        "setup" => %{
          "alice" => %{"battlefield" => [%{"card" => "Bear Cub", "tapped" => "false"}]}
        },
        "steps" => []
      }

      assert {:blocked, _} = Preflight.check(bad_bool, store)
      assert {:error, _} = Setup.build(bad_bool, store)

      # 3. Empty subtypes: {}
      bad_subtypes = %{
        "id" => "f10-sub",
        "setup" => %{"alice" => %{"battlefield" => [%{"cub" => "Bear Cub"}]}},
        "steps" => [%{"expect" => %{"cub" => %{"subtypes" => %{}}}}]
      }

      assert {:blocked, _} = Preflight.check(bad_subtypes, store)

      {:ok, state, labels} = Setup.build(%{bad_subtypes | "steps" => []}, store)
      assert {:fail, _} = Expectations.check(state, %{"cub" => %{"subtypes" => %{}}}, labels, %{})

      # 4. tokens with extra key or cancelling negative count
      bad_tokens_extra = %{
        "id" => "f10-tok-extra",
        "setup" => %{"alice" => %{}},
        "steps" => [
          %{
            "expect" => %{
              "alice" => %{
                "battlefield" => %{
                  "tokens" => [%{"name" => "Goblin Token", "count" => 1, "bogus" => true}]
                }
              }
            }
          }
        ]
      }

      assert {:blocked, _} = Preflight.check(bad_tokens_extra, store)

      assert {:fail, _} =
               Expectations.check(
                 state,
                 %{
                   "alice" => %{
                     "battlefield" => %{
                       "tokens" => [
                         %{"name" => "Goblin Token", "count" => 2},
                         %{"name" => "Goblin Token", "count" => -1}
                       ]
                     }
                   }
                 },
                 labels,
                 %{}
               )
    end
  end

  describe "F11: that_player gating and anaphora" do
    test "rejects misbinding 'that player' on attacks_with_count and controller-only triggers", %{
      lib: lib
    } do
      for text <- [
            "Whenever you attack, that player loses 2 life.",
            "When {SELF} dies, that player loses 2 life.",
            "Whenever you cast a creature spell, that player loses 2 life."
          ] do
        norm = %NormalizedAbility{line: 1, raw: text, text: text, bullets: nil}
        assert Matcher.all_matches(lib, norm, spell_card?: false) == []
      end
    end

    test "target_artifact_or_enchantment_that_player_controls resolves anaphorically",
         %{lib: lib} do
      # On a combat-damage-to-player trigger without explicit player target -> :triggering_player
      t1 =
        "Whenever {SELF} deals combat damage to a player, destroy target artifact or enchantment that player controls."

      assert {:ok, compiled1, _} =
               Matcher.match(
                 lib,
                 %NormalizedAbility{line: 1, raw: t1, text: t1, bullets: nil},
                 spell_card?: false
               )

      assert [%TargetSpec{filter: {:and, preds1}}] = compiled1.targets
      assert {:controller, :triggering_player} in preds1

      # On a spell with an explicit player target -> {:controller, {:slot, :t1}}
      t2 =
        "Target opponent loses 1 life. Destroy target artifact or enchantment that player controls."

      assert {:ok, compiled2, _} =
               Matcher.match(
                 lib,
                 %NormalizedAbility{line: 1, raw: t2, text: t2, bullets: nil},
                 spell_card?: true
               )

      assert [%TargetSpec{id: :t1}, %TargetSpec{id: :t2, filter: {:and, preds2}}] =
               compiled2.targets

      assert {:controller, {:slot, :t1}} in preds2
    end

    test "two-object fight clause rejects self-binding {:slot, :t1} and keeps cross-clause anaphora",
         %{lib: lib} do
      # Same-clause pronoun must NOT self-bind {:slot, :t1} -> {:fight, {:slot, :t1}, {:slot, :t1}}!
      bad_self_fight = "Target creature you control fights that creature."

      assert :nomatch ==
               Matcher.match(
                 lib,
                 %NormalizedAbility{
                   line: 1,
                   raw: bad_self_fight,
                   text: bad_self_fight,
                   bullets: nil
                 },
                 spell_card?: true
               )

      # Prior-clause target followed by an intervening token creation + pronoun must NOT wipe
      # prior_specs and misbind `:it`!
      ambiguous =
        "Destroy target creature. #{Preme.TestText.line!(:soldier_token)} Exile it."

      assert :nomatch ==
               Matcher.match(
                 lib,
                 %NormalizedAbility{line: 1, raw: ambiguous, text: ambiguous, bullets: nil},
                 spell_card?: true
               )
    end
  end

  describe "F12: live_player? guards in Turn draw step, VM, LibraryActions, and EventPipeline" do
    test "draw step skips DrawCard when active player has already left a 3-player game" do
      {state, _} =
        build_state(
          %{
            alice: %{name: "Alice", life: 20},
            bob: %{name: "Bob", life: 20},
            carol: %{name: "Carol", life: 20}
          },
          turn_order: [:alice, :bob, :carol],
          phase: :beginning,
          step: :upkeep
        )

      {:ok, st1, _} = Engine.handle_action(state, :alice, :concede)

      # Bob and Carol pass in Alice's upkeep -> enters Alice's draw step without emitting DrawCard.
      {:ok, st2, _} = Engine.handle_action(st1, :bob, :pass_priority)
      {:ok, st3, events} = Engine.handle_action(st2, :carol, :pass_priority)
      assert st3.step == :draw
      refute Enum.any?(events, &match?(%Events.DrawCard{}, &1))
    end

    test "VM skips :add_mana_choice, :retarget, and chosen-opponent control prompts for a lost controller" do
      cre = vanilla_creature("f12-c", "Bear")

      {state, labels} =
        build_state(
          %{
            alice: %{name: "Alice", life: 20, battlefield: [%{label: :cre, card_def: cre}]},
            bob: %{name: "Bob", life: 20},
            carol: %{name: "Carol", life: 20}
          },
          turn_order: [:alice, :bob, :carol]
        )

      cre_oid = oid_for(state, labels, :cre)
      lost_state = mark_lost(state, :alice)
      ctx = %{controller_id: :alice, source_object_id: 1, targets: %{t1: [{:object, cre_oid}]}}

      # 1. :add_mana_choice
      assert {:ok, st1, []} = VM.run(lost_state, {:add_mana_choice, [:G, :R], 1, %{}}, ctx)
      assert st1.pending_prompt == nil

      # 2. step_register_chosen_opponent_control
      ctrl_op =
        {:register_effect, :continuous,
         %{
           duration: :permanent,
           target: {:slot, :t1},
           modifications: [{:layer2, {:set_controller, :chosen_opponent}}]
         }}

      assert {:ok, st2, []} = VM.run(lost_state, ctrl_op, ctx)
      assert st2.pending_prompt == nil

      # 3. :retarget
      {soid, st_r} = GameState.allocate_object_id(lost_state)
      {seid, st_r} = GameState.allocate_entity_id(st_r)
      {ts, st_r} = GameState.allocate_timestamp(st_r)

      spell_obj = %GameObject{
        object_id: soid,
        entity_id: seid,
        kind: :card,
        owner_id: :bob,
        controller_id: :bob,
        zone: :stack,
        timestamp: ts,
        base: vanilla_creature("f12-sp", "Shock", types: [:instant]),
        stack_data: %{
          kind: :spell,
          controller_id: :bob,
          source_object_id: soid,
          source_entity_id: seid,
          target_specs: [%TargetSpec{id: :t1, filter: :player, count: 1}],
          targets: %{t1: [{:player, :bob}]}
        }
      }

      st_r = %{
        st_r
        | objects: Map.put(st_r.objects, soid, spell_obj),
          zones: Map.update!(st_r.zones, :stack, &[soid | &1])
      }

      assert {:ok, st3, []} =
               VM.run(st_r, {:retarget, {:slot, :t1}, :change_all}, %{
                 controller_id: :alice,
                 source_object_id: 1,
                 targets: %{t1: [{:object, soid}]}
               })

      assert st3.pending_prompt == nil
    end

    test "LibraryActions skips lost player and EventPipeline guards PlayerWon/CreateEmblem/DrawCard" do
      # 1. LibraryActions skips lost player
      c1 = vanilla_creature("f12-lc", "Lib Card")

      {state, labels} =
        build_state(
          %{
            alice: %{name: "Alice", life: 20, library: [%{label: :c1, card_def: c1}]},
            bob: %{name: "Bob", life: 20},
            carol: %{name: "Carol", life: 20}
          },
          turn_order: [:alice, :bob, :carol]
        )

      c1_oid = oid_for(state, labels, :c1)
      lost_st = mark_lost(state, :alice)

      k = %{
        live_picks: [%{player_id: :alice, looked: [c1_oid], chosen: [c1_oid]}],
        dest: :library_top,
        rest_dest: :library_bottom,
        frames: [],
        ctx: %{controller_id: :alice},
        env: %{},
        on_complete: nil
      }

      assert {:ok, _st_after, evs} =
               LibraryActions.after_look_pick_chosen_moves(lost_st, k, [], [])

      refute Enum.any?(evs, &match?(%Events.LibraryTopPut{}, &1))

      # 2. Simultaneous PlayerLost + PlayerWon: Bob controls "Your opponents can't win the game".
      # In the same simultaneous batch Bob loses AND Alice tries to win -> pre-batch rule_effects
      # STILL had cant_win? for Alice, so Alice's PlayerWon event is prevented!
      platinum_angel = %CardDefinition{
        oracle_id: "f12-pa",
        name: "Opponent Cant Win",
        layout: "normal",
        types: [:artifact, :creature],
        power: 4,
        toughness: 4,
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: {:player, :opponents},
            modifications: [{:rule, :cant_win}]
          }
        ],
        supported?: true
      }

      {st_pw, _} =
        build_state(
          %{
            alice: %{name: "Alice", life: 20},
            bob: %{name: "Bob", life: 20, battlefield: [%{card_def: platinum_angel}]},
            carol: %{name: "Carol", life: 20}
          },
          turn_order: [:alice, :bob, :carol]
        )

      {after_pw, pw_evs} =
        EventPipeline.apply_all(st_pw, [
          %Events.PlayerLost{player_id: :bob, reason: :effect},
          %Events.PlayerWon{player_id: :alice, reason: :effect}
        ])

      assert after_pw.status == :in_progress
      refute Enum.any?(pw_evs, &match?(%Events.PlayerWon{}, &1))

      # 3. CreateEmblem and DrawCard skip lost players
      {_, emb_evs} =
        EventPipeline.apply_event(lost_st, %Events.CreateEmblem{
          controller_id: :alice,
          emblem_name: "Test Emblem",
          ability: %{id: {:line, 1}, line: 1, kind: :static, filter: :self, modifications: []}
        })

      assert emb_evs == []

      {_, draw_evs} = EventPipeline.apply_event(lost_st, %Events.DrawCard{player_id: :alice})
      assert draw_evs == []
    end
  end

  describe "F14: exile_resolution_cast_plans preserves surcharge-free / permission-free resolution plans" do
    test "casting from exile during resolution keeps permission-free normal plan alongside static permission_use plan" do
      bear =
        vanilla_creature("f14-b", "Exiled Bear", mana_cost: %{generic: 1, G: 1}, mana_value: 2)

      # Static permanent granting once-per-turn play from exile (creates a plan with permission_use)
      perm_granter = %CardDefinition{
        oracle_id: "f14-pg",
        name: "Exile Granter",
        layout: "normal",
        types: [:enchantment],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :static,
            filter: {:player, :you},
            modifications: [
              {:rule,
               {:play_permission,
                %{
                  from: :exile,
                  filter: {:type, :creature},
                  allow_lands?: false,
                  per_permanent_type_per_turn?: true
                }}}
            ]
          }
        ],
        supported?: true
      }

      {state, labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [%{label: :pg, card_def: perm_granter}],
            exile: [%{label: :bear, card_def: bear}]
          },
          bob: %{name: "Bob", life: 20}
        })

      bear_oid = oid_for(state, labels, :bear)

      # Cast during resolution with paid cost (from_exile_free?: false, from_exile_resolution?: true).
      # Must offer BOTH the permission-free resolution plan AND the static permission_use plan
      # (not drop the permission-free plan!).
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_cast_plan} = p, _st1, _} =
               Stack.cast_spell_during_resolution(
                 state,
                 :alice,
                 bear_oid,
                 %{from_exile_free?: false},
                 {Turn, :after_priority_sba, %{player_id: :alice}}
               )

      assert Enum.any?(p.options.plans, &is_nil(&1.permission_source))
      assert Enum.any?(p.options.plans, &(not is_nil(&1.permission_source)))
    end
  end

  describe "F15: mode_targets_satisfiable?/4 defers slots dependent on deferred kicker/X slots" do
    test "spell with X-dependent :t1 and unconditional :t2 attached_to_slot :t1 is accepted for casting" do
      cre = vanilla_creature("f15-c", "Equipped Bear", mana_value: 2)

      equip = %CardDefinition{
        oracle_id: "f15-eq",
        name: "Test Sword",
        layout: "normal",
        types: [:artifact],
        subtypes: ["Equipment"],
        supported?: true
      }

      spell = %CardDefinition{
        oracle_id: "f15-sp",
        name: "X Bounce Equipment",
        layout: "normal",
        mana_cost: %{X: 1, U: 1},
        mana_value: 1,
        types: [:sorcery],
        abilities: [
          %{
            id: {:line, 1},
            line: 1,
            kind: :spell,
            targets: [
              %TargetSpec{
                id: :t1,
                filter: {:and, [:permanent, {:type, :creature}, {:mana_value_eq, :x}]},
                count: 1
              },
              %TargetSpec{
                id: :t2,
                filter: {:and, [:permanent, {:subtype, "Equipment"}, {:attached_to_slot, :t1}]},
                count: 1
              }
            ],
            effect: {:move_zone, {:slot, :t2}, :hand}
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
              %{label: :cre, card_def: cre},
              %{label: :eq, card_def: equip, attached_to_label: :cre}
            ],
            hand: [%{label: :sp, card_def: spell}]
          },
          bob: %{name: "Bob", life: 20}
        })

      sp_oid = oid_for(state, labels, :sp)
      # Must reach :choose_x rather than being falsely rejected before X is chosen!
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_x}, _st1, _} =
               Engine.handle_action(state, :alice, {:cast_spell, sp_oid})
    end
  end

  describe "F16: Validator invariants and runtime pred_ctx" do
    test "rejects CDAs in non-static scopes, plural controller_of, deferred trigger refs, bad filter, improper lists" do
      # 1. Layer 7a CDA in on_spend_effect & move_zone effects
      assert {:error, _} =
               Validator.validate_effect(
                 {:add_mana, :G, 1,
                  %{
                    on_spend_effect: %{
                      filter: {:type, :creature},
                      duration: :until_end_of_turn,
                      modifications: [{:layer7a, {:set_pt_cda, 3}}]
                    }
                  }}
               )

      assert {:error, _} =
               Validator.validate_effect(
                 {:move_zone, :self, :battlefield, %{effects: [{:layer7a, {:set_pt_cda, 3}}]}}
               )

      # 2. Player subject / plural object subject inside {:controller_of, ...}
      assert {:error, {:non_object_subject, :each_opponent, _}} =
               Validator.validate_effect(
                 {:change_life, :gain, {:controller_of, :each_opponent}, 1}
               )

      assert {:error, {:non_singular_object_subject, :each_creature, _}} =
               Validator.validate_value_expr(
                 {:life_total, {:controller_of, :each_creature}},
                 :root,
                 nil,
                 %{}
               )

      # 3. Deferred trigger referents inside :register_effect, :add_mana, :create_token
      bad_trig_reg = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :attacks,
        filter: :self,
        effect:
          {:register_effect, :continuous,
           %{
             duration: :until_end_of_turn,
             filter: {:player, :you},
             modifications: [
               {:rule,
                {:play_permission,
                 %{from: :exile, filter: {:and, [:card, {:controller, :triggering_player}]}}}}
             ]
           }}
      }

      assert {:error, {:invalid_triggering_player_context, _}} =
               Validator.validate_ability(bad_trig_reg)

      bad_trig_mana = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :attacks,
        filter: :self,
        effect: {:add_mana, :G, 1, %{only_for: {:controller, :triggering_player}}}
      }

      assert {:error, {:invalid_triggering_player_context, _}} =
               Validator.validate_ability(bad_trig_mana)

      # 4. Invalid delayed step_begins filter
      assert {:error, {:invalid_delayed_step_filter, :bogus, _}} =
               Validator.validate_effect(
                 {:create_delayed_trigger,
                  %{
                    event: {:step_begins, :end_step},
                    filter: :bogus,
                    tracked_source: :triggering_move,
                    body: %{effect: {:move_zone, {:tracked, 0}, :battlefield}}
                  }}
               )

      # 5. Improper lists return {:error, _} instead of raising FunctionClauseError
      improper_mods = [{:layer7c, {:modify_pt, {1, 1}}} | :tail]

      assert {:error, _} =
               Validator.validate_ability(%{
                 id: {:line, 1},
                 line: 1,
                 kind: :static,
                 filter: {:type, :creature},
                 modifications: improper_mods
               })

      assert {:error, _} =
               Validator.validate_effect(
                 {:move_zone, :self, :battlefield, %{effects: improper_mods}}
               )
    end

    test "VM battlefield predicate context evaluates :attacking, :attached, and :other accurately" do
      atk = vanilla_creature("f16-a", "Attacking Bear")
      idle = vanilla_creature("f16-i", "Idle Bear")

      {state, labels} =
        build_state(
          %{
            alice: %{
              name: "Alice",
              life: 20,
              battlefield: [
                %{label: :atk, card_def: atk},
                %{label: :idle, card_def: idle}
              ]
            },
            bob: %{name: "Bob", life: 20}
          },
          phase: :combat,
          step: :declare_attackers
        )

      atk_oid = oid_for(state, labels, :atk)
      idle_oid = oid_for(state, labels, :idle)

      combat = %CombatState{
        attackers_declared?: true,
        any_attacker_declared?: true,
        attackers: %{atk_oid => {:player, :bob}},
        attacker_defenders: %{atk_oid => :bob}
      }

      state = %{state | combat: combat}

      # Only the attacking creature matches {:and, [:permanent, :attacking]}!
      assert {:awaiting_input, :alice,
              %Prompt{kind: :sacrifice_objects, options: %{candidates: [^atk_oid]}}, st1, _} =
               VM.run(
                 state,
                 {:choose_and_sacrifice, :controller, {:and, [:permanent, :attacking]}, 1},
                 %{controller_id: :alice, source_object_id: idle_oid}
               )

      assert {:ok, st2, _} = Engine.handle_action(st1, :alice, {:respond, [atk_oid]})
      refute Map.has_key?(st2.objects, atk_oid)
      assert Map.has_key?(st2.objects, idle_oid)
    end
  end

  describe "F17: Tokens.build_definition unique ability IDs & CardLoader Time Lord subtypes" do
    test "Tokens.build_definition assigns unique {:line, idx} IDs (including static_group children)" do
      ab1 = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :dies,
        filter: :self,
        effect: {:draw_cards, :controller, 1}
      }

      ab2 = %{
        id: {:line, 1},
        line: 1,
        kind: :static_group,
        statics: [
          %{
            id: {:line, 1, 1},
            line: 1,
            kind: :static,
            filter: :self,
            modifications: [{:layer7c, {:modify_pt, {1, 1}}}]
          }
        ]
      }

      defn =
        Tokens.build_definition(
          %{
            power: 1,
            toughness: 1,
            colors: [:white],
            types: [:creature],
            subtypes: ["Spirit"],
            abilities: [ab1, ab2]
          },
          [:flying]
        )

      assert Enum.map(defn.abilities, &{&1.id, &1.line}) == [
               {{:line, 1}, 1},
               {{:line, 2}, 2},
               {{:line, 3}, 3}
             ]

      sg = Enum.at(defn.abilities, 2)
      assert [%{id: {:line, 3, 1}, line: 3}] = sg.statics
    end

    test "CardLoader merges CR 205.3m two-word creature subtype Time Lord", %{lib: lib} do
      record = %{
        "oracle_id" => "f17-tl",
        "name" => "Test Doctor",
        "layout" => "normal",
        "mana_cost" => "{1}{U}",
        "cmc" => 2,
        "type_line" => "Legendary Creature — Time Lord Doctor",
        "oracle_text" => "",
        "colors" => ["U"],
        "power" => "2",
        "toughness" => "2"
      }

      defn = CardLoader.parse_card(record, lib)
      assert defn.subtypes == ["Time Lord", "Doctor"]
    end
  end

  describe "F18: Slots filtering and Normalizer lead-ins" do
    test "Slots rejects Equip on granted/quoted, self-ETB, and non-battlefield abilities (and admits granted loyalty & token Equip)",
         %{lib: lib} do
      ctx = %{library: lib}

      assert {:error, _} = Slots.parse_value(:quoted_ability, "Equip {2}", ctx)
      assert {:error, _} = Slots.parse_value(:quoted_ability, "+1: You gain 1 life.", ctx)
      assert {:error, _} = Slots.parse_value(:quoted_ability, "{SELF} enters tapped.", ctx)

      assert {:error, _} = Slots.parse_value(:granted_ability, "Equip {2}", ctx)

      assert {:ok, %{kind: :activated, cost: [loyalty: 1]}} =
               Slots.parse_value(:granted_ability, "+1: You gain 1 life.", ctx)

      assert {:error, _} = Slots.parse_value(:granted_ability, "{SELF} enters tapped.", ctx)

      assert {:ok, [%{kind: :activated, equip?: true}]} =
               Slots.parse_value(:token_ability, "Equip {2}", ctx)

      assert {:error, _} = Slots.parse_value(:token_ability, "+1: You gain 1 life.", ctx)
      assert {:error, _} = Slots.parse_value(:token_ability, "{SELF} enters tapped.", ctx)

      assert {:error, _} =
               Slots.parse_value(:copy_exceptions, "it has haste and \"Equip {2}\"", ctx)
    end

    test "Normalizer preserves {SELF} across comma-separated keyword lists and chained grant verbs" do
      t1 =
        "Test Beast gains flying, first strike, and \"When Test Beast dies, you gain 1 life.\""

      assert [%NormalizedAbility{text: n1}] = Normalizer.normalize(t1, %{name: "Test Beast"})

      assert n1 ==
               "{SELF} gains flying, first strike, and \"When {SELF} dies, you gain 1 life.\""

      t2 =
        "Test Beast gains \"When Test Beast dies, draw a card.\" and has \"Whenever Test Beast attacks, you gain 1 life.\""

      assert [%NormalizedAbility{text: n2}] = Normalizer.normalize(t2, %{name: "Test Beast"})

      assert n2 ==
               "{SELF} gains \"When {SELF} dies, draw a card.\" and has \"Whenever {SELF} attacks, you gain 1 life.\""
    end
  end

  describe "F19: Minor adapter, core, and VM/Eval fixes" do
    test "F19.1: bare trigger_targets entry without from does not steal a granted trigger" do
      pool =
        ChoicePool.new(%{
          "alice" => %{
            "trigger_targets" => [%{"trigger" => "cre", "targets" => ["bob"]}]
          }
        })

      labels = %{"cre" => 10, "grantor" => 20}

      # Granted trigger (from_entity_id: 20) must NOT match bare entry without "from".
      assert :none =
               ChoicePool.pop_trigger_target(pool, :alice, 10, 1, labels,
                 from_entity_id: 20,
                 from_line: 1
               )

      # Native trigger (from_entity_id: nil) DOES match.
      assert {:ok, %{"trigger" => "cre"}, _} =
               ChoicePool.pop_trigger_target(pool, :alice, 10, 1, labels,
                 from_entity_id: nil,
                 from_line: nil
               )
    end

    test "F19.2: illegal top-level cast respects default :normal using (not masked by alternative plan)",
         %{store: store} do
      # Blasphemous Edict in hand: normal cost {B}, alternative cost {B} + 13 creatures? Actually
      # use Think Twice in graveyard (only flashback, NO :normal plan): `illegal: { cast: { card: tt } }`
      # with enough mana for flashback must be rejected as illegal because default `using` is `:normal`!
      # Wait: from graveyard without `using`, `:normal` isn't available -> let's test a card in hand
      # with Omniscience on battlefield: without `using: without_paying`, Alice has NO mana to pay {1}{G}
      # for Bear Cub normally, so `illegal: { cast: { card: cub } }` MUST pass (rejected under :normal)!
      {:ok, state, labels} =
        Setup.build(
          %{
            "id" => "f19-2-using",
            "setup" => %{
              "alice" => %{
                "battlefield" => ["Omniscience"],
                "hand" => [%{"cub" => "Bear Cub"}]
              }
            }
          },
          store
        )

      steps = [%{"illegal" => %{"cast" => %{"card" => "cub"}}}]
      assert :ok = StepExecutor.run_steps(state, steps, labels)
    end

    test "F19.3: ManaCost.normalize/1 rejects float 0.0" do
      assert {:error, {:invalid_mana_cost, _}} = ManaCost.normalize(%{G: 0.0})
      assert {:ok, %{}} = ManaCost.normalize(%{G: 0})
    end

    test "F19.4: Predicate {:attached_to_slot, :t1} checks :targets during resolution Eval" do
      assert Predicate.matches_object?(
               %{},
               {:attached_to_slot, :t1},
               %{attached_to: 42, targets: %{t1: [{:object, 42}]}}
             )
    end

    test "F19.5: Targeting.enumerate_relaxed_slots excludes unkeepable current when include_current?: false" do
      c1 = vanilla_creature("f19-c1", "Creature 1")
      c2 = vanilla_creature("f19-c2", "Creature 2")

      eq1 = %CardDefinition{
        oracle_id: "f19-e1",
        name: "Sword 1",
        layout: "normal",
        types: [:artifact],
        subtypes: ["Equipment"],
        supported?: true
      }

      eq2 = %CardDefinition{
        oracle_id: "f19-e2",
        name: "Sword 2",
        layout: "normal",
        types: [:artifact],
        subtypes: ["Equipment"],
        supported?: true
      }

      {state, labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [
              %{label: :c1, card_def: c1},
              %{label: :c2, card_def: c2},
              %{label: :eq1, card_def: eq1, attached_to_label: :c1},
              %{label: :eq2, card_def: eq2, attached_to_label: :c2}
            ]
          },
          bob: %{name: "Bob", life: 20}
        })

      c1_oid = oid_for(state, labels, :c1)
      eq1_oid = oid_for(state, labels, :eq1)
      eq2_oid = oid_for(state, labels, :eq2)

      spec1 = %TargetSpec{id: :t1, filter: {:type, :creature}, count: 1}

      spec2 = %TargetSpec{
        id: :t2,
        filter: {:and, [{:subtype, "Equipment"}, {:attached_to_slot, :t1}]},
        count: 1
      }

      chars_map = Characteristics.all(state)

      slots =
        Targeting.enumerate_relaxed_slots(
          state,
          [{spec1, [{:object, c1_oid}]}, {spec2, [{:object, eq1_oid}]}],
          %{controller_id: :alice},
          chars_map,
          include_current?: false
        )

      [_s1, s2] = slots
      # Because :t1 cannot keep c1 under :change_all, eq1 (attached to c1) must NOT be advertised!
      assert s2.legal_targets == [{:object, eq2_oid}]
    end

    test "F19.7: VM choices merge, mixed copy tokens, may :let legality, Eval off-board name" do
      # 1. lookup_source_choices_for_mana merges obj.choices + ctx.choices
      banner = %CardDefinition{
        oracle_id: "f19-ban",
        name: "Banner",
        layout: "normal",
        types: [:artifact],
        supported?: true
      }

      c1 = vanilla_creature("f19-c1", "Live Bear")
      c2 = vanilla_creature("f19-c2", "Departed Bear")

      {state, labels} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [
              %{label: :ban, card_def: banner},
              %{label: :c1, card_def: c1},
              %{label: :c2, card_def: c2}
            ],
            hand: [%{label: :hcard, card_def: c1}]
          },
          bob: %{name: "Bob", life: 20}
        })

      ban_oid = oid_for(state, labels, :ban)
      c1_oid = oid_for(state, labels, :c1)
      c2_oid = oid_for(state, labels, :c2)
      h_oid = oid_for(state, labels, :hcard)

      # Object has %{color: :green}, ctx has unrelated %{creature_type: "Bear"} -> must merge!
      st_ban = put_in(state.objects[ban_oid].choices, %{color: :green})

      assert {:ok, st_mana, _} =
               VM.run(st_ban, {:add_mana, {:chosen, :color}, 1, %{}}, %{
                 controller_id: :alice,
                 source_object_id: ban_oid,
                 choices: %{creature_type: "Bear"}
               })

      assert ManaPool.count(st_mana.players[:alice].mana_pool, :G) == 1

      # 2. Mixed live + departed objects in :create_token {:copy_of, ...}
      c2_lki = LKI.capture(state, c2_oid)

      st_mix = %{
        state
        | objects: Map.delete(state.objects, c2_oid),
          zones: Map.update!(state.zones, :battlefield, &List.delete(&1, c2_oid)),
          lki: Map.put(state.lki, c2_oid, c2_lki)
      }

      {:ok, st_copies, _} =
        VM.run(
          st_mix,
          {:create_token, :controller, {:copy_of, {:slot, :t1}, %{}}, 1},
          %{
            controller_id: :alice,
            source_object_id: ban_oid,
            targets: %{t1: [{:object, c1_oid}, {:object, c2_oid}]}
          }
        )

      token_names =
        st_copies.zones.battlefield
        |> Enum.map(&st_copies.objects[&1])
        |> Enum.filter(&(&1.kind == :token))
        |> Enum.map(& &1.base.name)
        |> Enum.sort()

      assert token_names == ["Departed Bear", "Live Bear"]

      # 3. may_option_legal? unwraps {:let, ...} (Alice has 0 cards in library -> cannot mill 1,
      #    so choice is not offered and life is unchanged)
      op_let_mill =
        {:may, :controller,
         {:let, :m, {:mill, :controller, 1}, {:change_life, :gain, :controller, 1}}}

      assert {:ok, st_m, [%Events.OptionalActionDeclined{player_id: :alice, action: :mill}]} =
               VM.run(state, op_let_mill, %{controller_id: :alice, source_object_id: ban_oid})

      assert st_m.players[:alice].life == state.players[:alice].life

      # 4. Eval.lookup_object_name on live off-battlefield card with partial chars_map
      partial_chars = %{c1_oid => Characteristics.get!(state, c1_oid)}

      assert Eval.resolve_objects(
               state,
               {:objects_in, :battlefield, {:same_name_as, {:slot, :t1}}},
               %{
                 controller_id: :alice,
                 source_object_id: ban_oid,
                 chars_map: partial_chars,
                 targets: %{t1: [{:object, h_oid}]}
               }
             ) == [c1_oid]
    end
  end

  describe "F20: CR 115.7a / CR 115.7f divided slot equal-share swap rejected under change_all" do
    test "swapping equal shares {A: 1, B: 1} -> {B: 1, A: 1} is rejected and requires targets outside {A, B}" do
      c1 = vanilla_creature("f20-1", "Bear A")
      c2 = vanilla_creature("f20-2", "Bear B")
      c3 = vanilla_creature("f20-3", "Bear C")
      c4 = vanilla_creature("f20-4", "Bear D")

      {state2, labels2} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [%{label: :a, card_def: c1}, %{label: :b, card_def: c2}]
          },
          bob: %{name: "Bob", life: 20}
        })

      a_oid = oid_for(state2, labels2, :a)
      b_oid = oid_for(state2, labels2, :b)

      div_spec = %TargetSpec{
        id: :t1,
        filter: {:type, :creature},
        count: {:range, 1, 2},
        divide: 2
      }

      {soid, state2} = GameState.allocate_object_id(state2)
      {seid, state2} = GameState.allocate_entity_id(state2)
      {ts, state2} = GameState.allocate_timestamp(state2)

      spell_obj = %GameObject{
        object_id: soid,
        entity_id: seid,
        kind: :card,
        owner_id: :alice,
        controller_id: :alice,
        zone: :stack,
        timestamp: ts,
        base: vanilla_creature("f20-sp", "Split Bolt", types: [:instant]),
        stack_data: %{
          kind: :spell,
          controller_id: :alice,
          source_object_id: soid,
          source_entity_id: seid,
          target_specs: [div_spec],
          targets: %{t1: [{:object, a_oid}, {:object, b_oid}]},
          divisions: %{t1: %{{:object, a_oid} => 1, {:object, b_oid} => 1}}
        }
      }

      st_two = %{
        state2
        | objects: Map.put(state2.objects, soid, spell_obj),
          zones: Map.update!(state2.zones, :stack, &[soid | &1])
      }

      # With only A and B on battlefield, swapping {A: 1, B: 1} -> {B: 1, A: 1} leaves no target changed!
      assert :no_other_legal_targets = Targeting.build_retarget_options(st_two, soid)

      assert {:error, :must_change_target} =
               Targeting.validate_retarget(st_two, soid, [{:object, b_oid}, {:object, a_oid}])

      # With C and D also on battlefield, replacing with [C, D] succeeds while swapping [B, A] still fails!
      {state4, labels4} =
        build_state(%{
          alice: %{
            name: "Alice",
            life: 20,
            battlefield: [
              %{label: :a, card_def: c1},
              %{label: :b, card_def: c2},
              %{label: :c, card_def: c3},
              %{label: :d, card_def: c4}
            ]
          },
          bob: %{name: "Bob", life: 20}
        })

      a4 = oid_for(state4, labels4, :a)
      b4 = oid_for(state4, labels4, :b)
      c4_oid = oid_for(state4, labels4, :c)
      d4_oid = oid_for(state4, labels4, :d)

      {soid4, state4} = GameState.allocate_object_id(state4)
      {seid4, state4} = GameState.allocate_entity_id(state4)
      {ts4, state4} = GameState.allocate_timestamp(state4)

      spell4 = %{
        spell_obj
        | object_id: soid4,
          entity_id: seid4,
          timestamp: ts4,
          stack_data: %{
            spell_obj.stack_data
            | source_object_id: soid4,
              source_entity_id: seid4,
              targets: %{t1: [{:object, a4}, {:object, b4}]},
              divisions: %{t1: %{{:object, a4} => 1, {:object, b4} => 1}}
          }
      }

      st_four = %{
        state4
        | objects: Map.put(state4.objects, soid4, spell4),
          zones: Map.update!(state4.zones, :stack, &[soid4 | &1])
      }

      assert {:ok, _opts} = Targeting.build_retarget_options(st_four, soid4)

      assert {:error, :must_change_target} =
               Targeting.validate_retarget(st_four, soid4, [{:object, b4}, {:object, a4}])

      assert {:error, :must_change_target} =
               Targeting.validate_retarget(st_four, soid4, [{:object, c4_oid}, {:object, a4}])

      assert {:ok, %{t1: [{:object, ^c4_oid}, {:object, ^d4_oid}]}, _, :alice} =
               Targeting.validate_retarget(st_four, soid4, [{:object, c4_oid}, {:object, d4_oid}])
    end
  end
end
