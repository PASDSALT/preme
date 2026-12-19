defmodule Preme.Batch13AuditFixesTest do
  @moduledoc """
  Regression tests for every finding from the Batch 13 audit (D1–D7).
  Each test fails without its corresponding fix.
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.CardStore
  alias Preme.Characteristics
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Validator
  alias Preme.ManaPool
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.Prompt
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.TestCardStore
  alias Preme.Zones

  @doc false
  def on_vm_done(state, _ctx, events), do: {:ok, state, events}

  setup_all do
    store = TestCardStore.default!()
    {:ok, library} = Templates.load()
    %{store: store, library: library}
  end

  defp base_state(opts \\ []) do
    players =
      Keyword.get(opts, :players, %{
        alice: %{name: "Alice", life: 20},
        bob: %{name: "Bob", life: 20}
      })

    turn_order = Keyword.get(opts, :turn_order, [:alice, :bob])

    {:ok, state, _labels} =
      Engine.from_setup(%{
        turn_order: turn_order,
        players: players,
        active_player_id: Keyword.get(opts, :active, :alice),
        step: Keyword.get(opts, :step, :precombat_main),
        seed: 42
      })

    state
  end

  defp put_custom_obj(state, owner, ctrl, name, opts \\ []) do
    {oid, state} = GameState.allocate_object_id(state)
    {eid, state} = GameState.allocate_entity_id(state)
    {ts, state} = GameState.allocate_timestamp(state)
    zone = Keyword.get(opts, :zone, :battlefield)

    card_def = %CardDefinition{
      oracle_id: "b13-audit-#{oid}",
      name: name,
      layout: "normal",
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, []),
      colors: Keyword.get(opts, :colors, []),
      mana_cost: Keyword.get(opts, :mana_cost),
      mana_value: Keyword.get(opts, :mana_value, 0),
      power: Keyword.get(opts, :power, 2),
      toughness: Keyword.get(opts, :toughness, 2),
      abilities: Keyword.get(opts, :abilities, []),
      supported?: true
    }

    obj = %GameObject{
      object_id: oid,
      entity_id: eid,
      kind: Keyword.get(opts, :kind, :card),
      definition_id: card_def.oracle_id,
      owner_id: owner,
      controller_id: ctrl,
      observed_controller_id: ctrl,
      zone: zone,
      base: card_def,
      stack_data: Keyword.get(opts, :stack_data),
      attached_to: Keyword.get(opts, :attached_to),
      counters: Keyword.get(opts, :counters, %{}),
      controlled_since_turn_start: if(zone == :battlefield, do: ctrl, else: nil),
      timestamp: ts
    }

    state = %{
      state
      | objects: Map.put(state.objects, oid, obj),
        zones: Map.update!(state.zones, zone, &(&1 ++ [oid]))
    }

    {oid, state}
  end

  defp run_oracle_scenario(store, setup_map, steps) do
    {:ok, state, labels} = Setup.build(%{"setup" => setup_map, "seed" => 42}, store)
    StepExecutor.run_steps(state, steps, labels, card_store: store)
  end

  # --- D1: resolve_anaphora(:it) with prior :self vs :triggering_object ---

  describe "D1: resolve_anaphora(:it) respects prior :self references in triggered abilities" do
    test "Ojutai Exemplars, Blistercoil Weird, Favored Hoplite, and Fearless Fledgling bind 'it' to :self",
         %{store: store} do
      {:ok, ojutai} = CardStore.fetch_by_name(store, "Ojutai Exemplars")
      assert ojutai.supported?
      [trig] = ojutai.abilities
      mode3 = Enum.find(trig.modes, &(&1.id == 3))

      assert mode3.effect ==
               {:seq,
                [
                  {:move_zone, :self, :exile, %{}},
                  {:move_zone, :self, :battlefield, %{controller: :owner, tapped?: true}}
                ]}

      {:ok, weird} = CardStore.fetch_by_name(store, "Blistercoil Weird")
      assert weird.supported?
      [weird_trig] = weird.abilities
      assert {:seq, [_pt_mod, {:untap, :self}]} = weird_trig.effect

      {:ok, hoplite} = CardStore.fetch_by_name(store, "Favored Hoplite")
      assert hoplite.supported?
      [hoplite_trig] = hoplite.abilities

      assert {:seq,
              [
                {:modify_counters, :add, :self, "+1/+1", 1},
                {:register_effect, :replacement, %{affected: :self}}
              ]} = hoplite_trig.effect

      {:ok, fledgling} = CardStore.fetch_by_name(store, "Fearless Fledgling")
      assert fledgling.supported?
      [fledgling_trig] = fledgling.abilities

      assert {:seq,
              [
                {:modify_counters, :add, :self, "+1/+1", 1},
                {:register_effect, :continuous, %{target: :self}}
              ]} = fledgling_trig.effect
    end

    test "Ojutai Exemplars mode 3 exiles and returns itself tapped, leaving the triggering spell on the stack",
         %{store: store} do
      {:ok, ojutai} = CardStore.fetch_by_name(store, "Ojutai Exemplars")
      [trig] = ojutai.abilities
      mode3 = Enum.find(trig.modes, &(&1.id == 3))

      state = base_state()

      {ojutai_oid, state} =
        put_custom_obj(state, :alice, :alice, "Ojutai Exemplars", abilities: [trig])

      {spell_oid, state} =
        put_custom_obj(state, :alice, :alice, "Noncreature Spell",
          types: [:instant],
          power: nil,
          toughness: nil,
          zone: :stack
        )

      ctx = %{
        controller_id: :alice,
        source_object_id: ojutai_oid,
        source_entity_id: state.objects[ojutai_oid].entity_id,
        triggering_subject: {:object, spell_oid}
      }

      assert {:ok, after_state, _evs} =
               VM.run(state, mode3.effect, ctx, {__MODULE__, :on_vm_done, %{}})

      # Triggering spell remains on the stack untouched.
      assert Map.has_key?(after_state.objects, spell_oid)
      assert after_state.objects[spell_oid].zone == :stack

      # Ojutai Exemplars returned to the battlefield tapped as a new object (CR 400.7j).
      refute Map.has_key?(after_state.objects, ojutai_oid)
      [returned_oid] = Zones.ids(after_state, :battlefield)
      returned = after_state.objects[returned_oid]
      assert returned.base.name == "Ojutai Exemplars"
      assert returned.tapped? == true
      assert returned.controller_id == :alice
      assert Zones.ids(after_state, :exile) == []
    end

    test "ambiguous 'it' after a prior op referencing both :self and :triggering_object fails loudly",
         %{library: library, store: store} do
      [norm] =
        Normalizer.normalize(
          "Whenever a creature you control enters, attach this Equipment to it. Untap it.",
          %{name: "Test Equip", supertypes: []}
        )

      assert :nomatch == Matcher.match(library, norm, spell_card?: false)

      # Trigger filters mentioning both a triggering spell and {SELF} make bare "it"
      # ambiguous — cards like Lagonna-Band Trailblazer and Fabled Hero must stay
      # unsupported rather than compiling counters onto the triggering spell (D18).
      {:ok, trailblazer} = CardStore.fetch_by_name(store, "Lagonna-Band Trailblazer")
      refute trailblazer.supported?

      {:ok, fabled} = CardStore.fetch_by_name(store, "Fabled Hero")
      refute fabled.supported?
    end

    test "legitimate :triggering_object 'it' (including when :self appears only inside a granted ability) still resolves to :triggering_object",
         %{library: library} do
      [norm] =
        Normalizer.normalize(
          Preme.TestText.line!(:nontoken_entry),
          %{name: "Test Ally", supertypes: []}
        )

      assert {:ok, ab, _meta} = Matcher.match(library, norm, spell_card?: false)

      assert {:seq,
              [
                {:modify_counters, :add, :triggering_object, "+1/+1", 1},
                {:register_effect, :continuous, %{target: :triggering_object}}
              ]} = ab.effect

      [norm_grant] =
        Normalizer.normalize(
          ~s(#{Preme.TestText.line!(:entry_boost)} Until end of turn, it gains "When this creature dies, draw a card." Untap it.),
          %{name: "Test Granter", supertypes: []}
        )

      assert {:ok, ab_grant, _meta} = Matcher.match(library, norm_grant, spell_card?: false)

      assert {:seq,
              [
                {:register_effect, :continuous, %{target: :triggering_object}},
                {:register_effect, :continuous, %{target: :triggering_object}},
                {:untap, :triggering_object}
              ]} = ab_grant.effect
    end
  end

  # --- D2: Adapter auto-pay & optional-cost payability respect activation_condition & timing ---

  describe "D2: StepExecutor respects activation_condition on mana abilities" do
    test "omitted pay skips Temple of the False God when fewer than five lands are controlled, allowing legal cast and failing illegal cast",
         %{store: store} do
      setup_with_forests = %{
        "turn" => %{"active" => "alice", "step" => "precombat_main"},
        "alice" => %{
          "battlefield" => [
            %{"temple" => "Temple of the False God"},
            %{"f1" => "Forest"},
            %{"f2" => "Forest"}
          ],
          "hand" => [%{"bear" => "Bear Cub"}]
        },
        "bob" => %{}
      }

      # Only 3 lands total: Temple cannot be activated, but f1 + f2 legally pay {1}{G}.
      assert :ok ==
               run_oracle_scenario(store, setup_with_forests, [
                 %{"cast" => %{"card" => "bear"}},
                 %{"expect" => %{"stack" => [%{"spell" => "bear"}]}}
               ])

      # Marking that legal cast as `illegal` MUST fail (proving adapter doesn't falsely pass
      # by tripping over Temple's :activation_condition_not_met).
      assert {:fail, _reason} =
               run_oracle_scenario(store, setup_with_forests, [
                 %{"illegal" => %{"cast" => %{"card" => "bear"}}}
               ])
    end

    test "omitted pay uses Temple of the False God when five or more lands are controlled",
         %{store: store} do
      setup_map = %{
        "turn" => %{"active" => "alice", "step" => "precombat_main"},
        "alice" => %{
          "battlefield" => [
            %{"temple" => "Temple of the False God"},
            %{"f1" => "Forest"},
            %{"f2" => "Forest"},
            %{"f3" => "Forest"},
            %{"f4" => "Forest"}
          ],
          "hand" => [%{"golem" => "Quakestrider Ceratops"}]
        },
        "bob" => %{}
      }

      # Quakestrider Ceratops costs {3}{G}{G}{G} (MV 6): needs Temple ({C}{C}) + 4 Forests ({G}{G}{G}{G}).
      assert :ok ==
               run_oracle_scenario(store, setup_map, [
                 %{"cast" => %{"card" => "golem"}},
                 %{"expect" => %{"stack" => [%{"spell" => "golem"}]}}
               ])
    end

    test "optional_cost_payable? respects Mox Opal's activation_condition (auto-declines ward when unmet, refuses auto-decline when met)",
         %{store: store} do
      # With Tolarian Terror (ward {2}), 2 Islands + Mox Opal + 1 other artifact:
      # Casting Unsummon ({U}) leaves 1 Island + unmet Mox Opal = 1 mana < ward {2}.
      # Adapter must auto-decline ward {2} without demanding `pay_cost`.
      unmet_setup = %{
        "turn" => %{"active" => "alice", "step" => "precombat_main"},
        "alice" => %{
          "battlefield" => [
            %{"opal" => "Mox Opal"},
            %{"boots" => "Swiftfoot Boots"},
            %{"u1" => "Island"},
            %{"u2" => "Island"}
          ],
          "hand" => [%{"unsummon" => "Unsummon"}]
        },
        "bob" => %{
          "battlefield" => [
            %{"terror" => "Tolarian Terror"}
          ]
        }
      }

      assert :ok ==
               run_oracle_scenario(store, unmet_setup, [
                 %{"cast" => %{"card" => "unsummon", "targets" => ["terror"]}},
                 %{"pass_until" => "stack_empty"},
                 %{
                   "expect" => %{
                     "bob" => %{"battlefield" => %{"includes" => ["terror"]}},
                     "alice" => %{"graveyard" => %{"includes" => ["unsummon"]}}
                   }
                 }
               ])

      met_setup = %{
        "turn" => %{"active" => "alice", "step" => "precombat_main"},
        "alice" => %{
          "battlefield" => [
            %{"opal" => "Mox Opal"},
            %{"boots1" => "Swiftfoot Boots"},
            %{"boots2" => "Swiftfoot Boots"},
            %{"u1" => "Island"},
            %{"u2" => "Island"}
          ],
          "hand" => [%{"unsummon" => "Unsummon"}]
        },
        "bob" => %{
          "battlefield" => [
            %{"terror" => "Tolarian Terror"}
          ]
        }
      }

      # With 3 artifacts (metalcraft met), Alice has 1 untapped Island + activatable Mox Opal = 2 mana,
      # so ward {2} IS payable and omitting `pay_cost` MUST fail as an unanswered prompt.
      assert {:fail, reason} =
               run_oracle_scenario(store, met_setup, [
                 %{"cast" => %{"card" => "unsummon", "targets" => ["terror"]}},
                 %{"pass_until" => "stack_empty"}
               ])

      assert reason =~ "pay_optional_cost"
    end
  end

  # --- D3: Targeting.enumerate_relaxed_slots/5 for {:controller, {:slot, sid}} ---

  describe "D3: retargeting and copy new-targets advertise candidates for {:controller, {:slot, :t1}}" do
    test "build_retarget_options and enumerate_relaxed_slots populate :t2 candidates for {:controller, {:slot, :t1}}" do
      state = base_state()
      {alice_bear, state} = put_custom_obj(state, :alice, :alice, "Alice Bear")
      {bob_bear, state} = put_custom_obj(state, :bob, :bob, "Bob Bear")

      specs = [
        %TargetSpec{id: :t1, filter: :player, count: 1},
        %TargetSpec{
          id: :t2,
          filter: {:and, [:permanent, {:type, :creature}, {:controller, {:slot, :t1}}]},
          count: 1
        }
      ]

      {stack_oid, state} =
        put_custom_obj(state, :alice, :alice, "Cross-Slot Spell",
          types: [:sorcery],
          power: nil,
          toughness: nil,
          zone: :stack,
          stack_data: %{
            kind: :spell,
            controller_id: :alice,
            target_specs: specs,
            targets: %{t1: [{:player, :alice}], t2: [{:object, alice_bear}]},
            effect: {:tap, {:slot, :t2}}
          }
        )

      # Retarget (:change_all, include_current?: false)
      assert {:ok, %{slots: [t1_entry, t2_entry]}} =
               Targeting.build_retarget_options(state, stack_oid)

      assert t1_entry.slot_id == :t1
      assert {:player, :bob} in t1_entry.other_legal_targets
      assert t2_entry.slot_id == :t2
      assert {:object, bob_bear} in t2_entry.legal_targets
      assert {:object, bob_bear} in t2_entry.other_legal_targets

      # Copy new targets (include_current?: true)
      chars_map = Characteristics.all(state)

      active_slots = [
        {Enum.at(specs, 0), [{:player, :alice}]},
        {Enum.at(specs, 1), [{:object, alice_bear}]}
      ]

      [copy_t1, copy_t2] =
        Targeting.enumerate_relaxed_slots(
          state,
          active_slots,
          %{controller_id: :alice, stack_object_id: stack_oid, source_object_id: stack_oid},
          chars_map,
          include_current?: true
        )

      assert {:player, :alice} in copy_t1.legal_targets
      assert {:player, :bob} in copy_t1.legal_targets
      assert {:object, alice_bear} in copy_t2.legal_targets
      assert {:object, bob_bear} in copy_t2.legal_targets

      # End-to-end VM retargeting succeeds when changing both slots to Bob + Bob Bear.
      retarget_eff = {:retarget, {:slot, :s1}, :change_all}

      assert {:awaiting_input, :alice, %Prompt{kind: :retarget_stack_object} = pr, st1, _evs} =
               VM.run(
                 state,
                 retarget_eff,
                 %{controller_id: :alice, targets: %{s1: [{:object, stack_oid}]}},
                 {__MODULE__, :on_vm_done, %{}}
               )

      assert {:ok, st2, _evs} =
               Engine.handle_action(
                 st1,
                 :alice,
                 {:respond, pr.id, [{:player, :bob}, {:object, bob_bear}]}
               )

      assert st2.objects[stack_oid].stack_data.targets == %{
               t1: [{:player, :bob}],
               t2: [{:object, bob_bear}]
             }
    end
  end

  # --- D4: Validator rejects {:redirect, :battlefield, %{}} ---

  describe "D4: Validator requires explicit controller: :owner for {:redirect, :battlefield, opts}" do
    test "rejects empty or nil controller opts and accepts %{controller: :owner}" do
      assert {:error, {:invalid_redirect_opts, %{}, :test}} =
               Validator.validate_replacement_modification({:redirect, :battlefield, %{}}, :test)

      assert {:error, {:invalid_redirect_opts, %{controller: nil}, :test}} =
               Validator.validate_replacement_modification(
                 {:redirect, :battlefield, %{controller: nil}},
                 :test
               )

      assert {:error, {:invalid_redirect_opts, %{controller: :you}, :test}} =
               Validator.validate_replacement_modification(
                 {:redirect, :battlefield, %{controller: :you}},
                 :test
               )

      assert :ok ==
               Validator.validate_replacement_modification(
                 {:redirect, :battlefield, %{controller: :owner}},
                 :test
               )
    end
  end

  # --- D5: N-player liveness guards in VM ---

  describe "D5: N-player liveness guards on sacrifice decisions and opponent control choice" do
    test "gather_unless_choices skips sacrifice chosen by a player who conceded before batch execution" do
      state =
        base_state(
          turn_order: [:alice, :bob, :carol],
          players: %{
            alice: %{name: "Alice", life: 20},
            bob: %{name: "Bob", life: 20},
            carol: %{name: "Carol", life: 20}
          }
        )

      {bob_bear, state} = put_custom_obj(state, :bob, :bob, "Bob Bear")
      {carol_bear, state} = put_custom_obj(state, :carol, :carol, "Carol Bear")

      eff =
        {:unless_player_acts, :each_opponent, %{option: :lose_life, kind: :lose_life, amount: 3},
         [%{option: :sacrifice, kind: :sacrifice, filter: :nonland_permanent, count: 1}]}

      # 1. Bob is prompted first and chooses :sacrifice -> bob_bear.
      assert {:awaiting_input, :bob, %Prompt{kind: :choose_option} = p1, st1, _} =
               VM.run(state, eff, %{controller_id: :alice}, {__MODULE__, :on_vm_done, %{}})

      assert {:awaiting_input, :bob, %Prompt{kind: :sacrifice_objects} = p2, st2, _} =
               Engine.handle_action(st1, :bob, {:respond, p1.id, :sacrifice})

      # 2. Now Carol is prompted. While Carol is deciding, Bob concedes!
      assert {:awaiting_input, :carol, %Prompt{kind: :choose_option} = p3, st3, _} =
               Engine.handle_action(st2, :bob, {:respond, p2.id, [bob_bear]})

      assert {:awaiting_input, :carol, %Prompt{kind: :choose_option}, st4, _} =
               Engine.handle_action(st3, :bob, :concede)

      assert st4.status == :in_progress
      assert st4.players[:bob].lost?

      # 3. Carol chooses :sacrifice -> carol_bear. Batch executes.
      assert {:awaiting_input, :carol, %Prompt{kind: :sacrifice_objects} = p4, st5, _} =
               Engine.handle_action(st4, :carol, {:respond, p3.id, :sacrifice})

      assert {:ok, st6, evs} = Engine.handle_action(st5, :carol, {:respond, p4.id, [carol_bear]})

      # Carol's bear was sacrificed; Bob's bear left the game on concession (CR 800.4a) and was NOT sacrificed.
      refute Enum.any?(
               evs,
               &match?(%Events.MoveZone{object_id: ^bob_bear, reason: :sacrifice}, &1)
             )

      assert Enum.any?(
               evs,
               &match?(%Events.MoveZone{object_id: ^carol_bear, reason: :sacrifice}, &1)
             )

      refute Map.has_key?(st6.objects, bob_bear)
    end

    test "handle_choose_opponent_for_control rejects an opponent who conceded while prompt was pending" do
      state =
        base_state(
          turn_order: [:alice, :bob, :carol],
          players: %{
            alice: %{name: "Alice", life: 20},
            bob: %{name: "Bob", life: 20},
            carol: %{name: "Carol", life: 20}
          }
        )

      {talisman, state} =
        put_custom_obj(state, :alice, :alice, "Test Artifact",
          types: [:artifact],
          power: nil,
          toughness: nil
        )

      eff =
        {:register_effect, :continuous,
         %{
           duration: :permanent,
           target: :self,
           modifications: [{:layer2, {:set_controller, :chosen_opponent}}]
         }}

      assert {:awaiting_input, :alice, %Prompt{kind: :choose_player} = pr, st1, _} =
               VM.run(
                 state,
                 eff,
                 %{controller_id: :alice, source_object_id: talisman},
                 {__MODULE__, :on_vm_done, %{}}
               )

      # Bob concedes while Alice's prompt is pending.
      assert {:awaiting_input, :alice, %Prompt{kind: :choose_player}, st2, _} =
               Engine.handle_action(st1, :bob, :concede)

      assert st2.status == :in_progress

      # Choosing conceded Bob MUST be rejected.
      assert {:error, :invalid_player_choice} =
               Engine.handle_action(st2, :alice, {:respond, pr.id, :bob})

      # Choosing live Carol succeeds and transfers control to Carol.
      assert {:ok, st3, _} = Engine.handle_action(st2, :alice, {:respond, pr.id, :carol})
      assert Characteristics.get!(st3, talisman).controller_id == :carol
    end

    test "gather_sacrifice_choices skips permanent of a player who conceded before batch execution" do
      state =
        base_state(
          turn_order: [:alice, :bob, :carol],
          players: %{
            alice: %{name: "Alice", life: 20},
            bob: %{name: "Bob", life: 20},
            carol: %{name: "Carol", life: 20}
          }
        )

      {bob_bear, state} = put_custom_obj(state, :bob, :bob, "Bob Bear")
      {carol_bear, state} = put_custom_obj(state, :carol, :carol, "Carol Bear")

      eff = {:choose_and_sacrifice, :each_opponent, {:and, [:permanent, {:type, :creature}]}, 1}

      assert {:awaiting_input, :bob, %Prompt{kind: :sacrifice_objects} = p1, st1, _} =
               VM.run(state, eff, %{controller_id: :alice}, {__MODULE__, :on_vm_done, %{}})

      assert {:awaiting_input, :carol, %Prompt{kind: :sacrifice_objects} = p2, st2, _} =
               Engine.handle_action(st1, :bob, {:respond, p1.id, [bob_bear]})

      assert {:awaiting_input, :carol, %Prompt{kind: :sacrifice_objects}, st3, _} =
               Engine.handle_action(st2, :bob, :concede)

      assert {:ok, st4, evs} = Engine.handle_action(st3, :carol, {:respond, p2.id, [carol_bear]})

      refute Enum.any?(
               evs,
               &match?(%Events.MoveZone{object_id: ^bob_bear, reason: :sacrifice}, &1)
             )

      assert Enum.any?(
               evs,
               &match?(%Events.MoveZone{object_id: ^carol_bear, reason: :sacrifice}, &1)
             )

      refute Map.has_key?(st4.objects, bob_bear)
    end
  end

  # --- D6: Mana abilities referencing :sacrificed_cost_object ---

  describe "D6: activated mana abilities pass sacrificed_cost_objects into vm_ctx" do
    test "mana ability adds mana equal to sacrificed creature's mana value (both at priority and during :pay_mana)" do
      mana_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [{:sacrifice, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, 1}],
        targets: [],
        effect: {:add_mana, :B, {:object_stat, :mana_value, :sacrificed_cost_object}},
        source_zones: [:battlefield]
      }

      assert :ok == Validator.validate_ability(mana_ab)
      assert Characteristics.mana_ability?(mana_ab)

      state = base_state()

      {altar_oid, state} =
        put_custom_obj(state, :alice, :alice, "Sacrifice Mana Engine",
          types: [:artifact],
          power: nil,
          toughness: nil,
          abilities: [mana_ab]
        )

      {beast_oid, state} =
        put_custom_obj(state, :alice, :alice, "Four-Drop Beast",
          mana_cost: %{generic: 3, B: 1},
          mana_value: 4,
          power: 4,
          toughness: 4
        )

      # 1. Activate at priority
      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects} = pr, st1, _} =
               Engine.handle_action(state, :alice, {:activate_ability, altar_oid, {:line, 1}})

      assert {:ok, st2, _} = Engine.handle_action(st1, :alice, {:respond, pr.id, [beast_oid]})
      assert ManaPool.non_zero_map(st2.players[:alice].mana_pool) == %{B: 4}

      # 2. Activate during a :pay_mana prompt (CR 605.3a)
      {spell_oid, state_pay} =
        put_custom_obj(state, :alice, :alice, "Black Spell",
          types: [:sorcery],
          mana_cost: %{generic: 2, B: 2},
          mana_value: 4,
          power: nil,
          toughness: nil,
          zone: {:hand, :alice},
          abilities: [
            %{
              id: {:line, 1},
              line: 1,
              kind: :spell,
              targets: [],
              effect: {:change_life, :gain, :controller, 1}
            }
          ]
        )

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, st_p1, _} =
               Engine.handle_action(state_pay, :alice, {:cast_spell, spell_oid})

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_cost_objects} = pr_cost, st_p2, _} =
               Engine.handle_action(st_p1, :alice, {:activate_ability, altar_oid, {:line, 1}})

      assert {:awaiting_input, :alice, %Prompt{kind: :pay_mana, options: %{pool: %{B: 4}}}, st_p3,
              _} =
               Engine.handle_action(st_p2, :alice, {:respond, pr_cost.id, [beast_oid]})

      assert {:ok, _st_p4, _} = Engine.handle_action(st_p3, :alice, {:respond, :auto_pay})
    end
  end

  # --- D7: match_may_pay_mana_if_you_do rejects trailing sentences ---

  describe "D7: match_may_pay_mana_if_you_do rejects multi-sentence 'If you do' bodies" do
    test "single-sentence 'You may pay {cost}. If you do, <S1>.' still matches cleanly",
         %{library: library} do
      [norm] =
        Normalizer.normalize(
          "Whenever a creature you control enters, you may pay {1}. If you do, draw a card.",
          %{name: "Single Sentence Card", supertypes: []}
        )

      assert {:ok, ab, _meta} = Matcher.match(library, norm, spell_card?: false)

      assert {:may_pay_cost, :controller, [{:mana, %{generic: 1}}],
              %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}} == ab.effect
    end

    test "multi-sentence 'You may pay {cost}. If you do, <S1>. <S2>.' fails loudly instead of compiling <S2> unconditionally",
         %{library: library} do
      [norm_continuation] =
        Normalizer.normalize(
          "Whenever a creature you control enters, you may pay {1}. If you do, draw a card. You gain 1 life.",
          %{name: "Multi Sentence Card", supertypes: []}
        )

      assert :nomatch == Matcher.match(library, norm_continuation, spell_card?: false)

      [norm_if_you_dont] =
        Normalizer.normalize(
          "Whenever a creature you control enters, you may pay {1}. If you do, draw a card. If you don't, you gain 1 life.",
          %{name: "If You Dont Card", supertypes: []}
        )

      assert :nomatch == Matcher.match(library, norm_if_you_dont, spell_card?: false)

      # Quoted ability/emblem sentence ending with `." ` followed by another sentence
      # must also be treated as multi-sentence and rejected (CR 118.12 / 608.2c).
      [norm_quoted_trail] =
        Normalizer.normalize(
          ~s(Whenever a creature you control enters, you may pay {1}. If you do, you get an emblem with "Creatures you control get +1/+1." Draw a card.),
          %{name: "Quoted Emblem Trail", supertypes: []}
        )

      assert :nomatch == Matcher.match(library, norm_quoted_trail, spell_card?: false)
    end

    test "post-move inspection trailing sentence tracks body_op in prior_ops for anaphora",
         %{library: library} do
      [norm_self_in_cond] =
        Normalizer.normalize(
          "Whenever another creature you control enters, exile it. If it was a creature card, put a +1/+1 counter on this creature. Untap it.",
          %{name: "Post Move Self", supertypes: []}
        )

      assert :nomatch == Matcher.match(library, norm_self_in_cond, spell_card?: false)

      [norm_token_in_cond] =
        Normalizer.normalize(
          "Whenever another creature you control enters, exile it. If it was a creature card, create a Treasure token. Untap it.",
          %{name: "Post Move Token", supertypes: []}
        )

      assert :nomatch == Matcher.match(library, norm_token_in_cond, spell_card?: false)
    end
  end

  describe "Review fix 3: N-player liveness guards in choose_and_move and owner_library_position" do
    test "gather_choose_and_move_choices skips conceded player before prompting and before executing batch" do
      state =
        base_state(
          turn_order: [:alice, :bob, :carol],
          players: %{
            alice: %{name: "Alice", life: 20},
            bob: %{name: "Bob", life: 20},
            carol: %{name: "Carol", life: 20}
          }
        )

      {bob_card, state} = put_custom_obj(state, :bob, :bob, "Bob Card", zone: {:graveyard, :bob})

      {carol_card, state} =
        put_custom_obj(state, :carol, :carol, "Carol Card", zone: {:graveyard, :carol})

      eff =
        {:choose_and_move, :each_opponent, :your_graveyard, {:and, [:card, {:type, :creature}]},
         :hand, %{min: 1, max: 1, prompt_reason: :return}}

      assert {:awaiting_input, :bob, %Prompt{kind: :choose_objects} = p1, st1, _} =
               VM.run(state, eff, %{controller_id: :alice}, {__MODULE__, :on_vm_done, %{}})

      assert {:awaiting_input, :carol, %Prompt{kind: :choose_objects} = p2, st2, _} =
               Engine.handle_action(st1, :bob, {:respond, p1.id, [bob_card]})

      assert {:awaiting_input, :carol, %Prompt{kind: :choose_objects}, st3, _} =
               Engine.handle_action(st2, :bob, :concede)

      assert {:ok, st4, evs} = Engine.handle_action(st3, :carol, {:respond, p2.id, [carol_card]})

      refute Enum.any?(evs, &match?(%Events.MoveZone{object_id: ^bob_card}, &1))
      assert Enum.any?(evs, &match?(%Events.MoveZone{object_id: ^carol_card}, &1))
      refute Map.has_key?(st4.objects, bob_card)
    end

    test "gather_owner_library_position_choices skips conceded owner before prompting and before executing batch" do
      state =
        base_state(
          turn_order: [:alice, :bob, :carol],
          players: %{
            alice: %{name: "Alice", life: 20},
            bob: %{name: "Bob", life: 20},
            carol: %{name: "Carol", life: 20}
          }
        )

      {bob_bear, state} = put_custom_obj(state, :bob, :bob, "Bob Bear")
      {carol_bear, state} = put_custom_obj(state, :carol, :carol, "Carol Bear")

      eff =
        {:move_zone, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}]}},
         :library, %{position: :owner_choice}}

      assert {:awaiting_input, :bob, %Prompt{kind: :choose_option} = p1, st1, _} =
               VM.run(state, eff, %{controller_id: :alice}, {__MODULE__, :on_vm_done, %{}})

      assert {:awaiting_input, :carol, %Prompt{kind: :choose_option} = p2, st2, _} =
               Engine.handle_action(st1, :bob, {:respond, p1.id, :top})

      assert {:awaiting_input, :carol, %Prompt{kind: :choose_option}, st3, _} =
               Engine.handle_action(st2, :bob, :concede)

      assert {:ok, st4, evs} = Engine.handle_action(st3, :carol, {:respond, p2.id, :bottom})

      refute Enum.any?(evs, &match?(%Events.MoveZone{object_id: ^bob_bear}, &1))
      assert Enum.any?(evs, &match?(%Events.MoveZone{object_id: ^carol_bear}, &1))
      refute Map.has_key?(st4.objects, bob_bear)
    end
  end
end
