defmodule Preme.Batch12AuditFixesTest do
  @moduledoc """
  Regression tests for every finding from the Batch 12 audit (D1–D6).
  Each test fails without its corresponding fix.
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.Effects.VM
  alias Preme.Engine
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.ManaPool
  alias Preme.ModeSpec
  alias Preme.Oracle.Preflight
  alias Preme.Oracle.Setup
  alias Preme.Oracle.StepExecutor
  alias Preme.Prompt
  alias Preme.TargetSpec
  alias Preme.TestCardStore
  alias Preme.Turn
  alias Preme.Zones

  @doc false
  def on_vm_done(state, _ctx, events), do: {:ok, state, events}

  setup_all do
    store = TestCardStore.default!()
    %{store: store}
  end

  defp base_state(opts \\ []) do
    {:ok, state, _labels} =
      Engine.from_setup(%{
        turn_order: [:alice, :bob],
        players: %{alice: %{name: "Alice", life: 20}, bob: %{name: "Bob", life: 20}},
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
      oracle_id: "b12-audit-#{oid}",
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

  # --- D1: copy_target_slots/3 & new_targets_from_answer/5 ---

  describe "D1: copy_target_slots and new_targets_from_answer cross-slot & triggering_player handling" do
    test "choosing new targets for a copy preserves triggering_player_id in target_ctx" do
      state = base_state()

      {art_a, state} =
        put_custom_obj(state, :bob, :bob, "Bob Relic A",
          types: [:artifact],
          power: nil,
          toughness: nil
        )

      {art_b, state} =
        put_custom_obj(state, :bob, :bob, "Bob Relic B",
          types: [:artifact],
          power: nil,
          toughness: nil
        )

      {art_alice, state} =
        put_custom_obj(state, :alice, :alice, "Alice Relic",
          types: [:artifact],
          power: nil,
          toughness: nil
        )

      spec = %TargetSpec{
        id: :t1,
        filter: {:and, [:permanent, {:type, :artifact}, {:controller, :triggering_player}]},
        count: 1
      }

      {orig_spell, state} =
        put_custom_obj(state, :alice, :alice, "Copied Trigger Spell",
          zone: :stack,
          types: [:instant],
          power: nil,
          toughness: nil,
          stack_data: %{
            caster_id: :alice,
            controller_id: :alice,
            target_specs: [spec],
            targets: %{t1: [{:object, art_a}]},
            triggering_player_id: :bob,
            effect: {:destroy, {:slot, :t1}}
          }
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_new_targets} = prompt, paused, _} =
        VM.run(
          state,
          {:copy_spell, {:slot, :t1}, %{new_targets?: true}},
          %{
            controller_id: :alice,
            source_object_id: orig_spell,
            targets: %{t1: [{:object, orig_spell}]}
          },
          {__MODULE__, :on_vm_done, %{}}
        )

      [slot] = prompt.options.slots
      assert Enum.sort(slot.legal_targets) == Enum.sort([{:object, art_a}, {:object, art_b}])

      # Choosing art_alice (not controlled by triggering_player :bob) must fail.
      assert {:error, {:illegal_new_target, [{:object, ^art_alice}]}} =
               Engine.handle_action(paused, :alice, {:respond, [{:object, art_alice}]})

      # Choosing art_b (controlled by triggering_player :bob) must succeed!
      assert {:ok, done, _} = Engine.handle_action(paused, :alice, {:respond, [{:object, art_b}]})
      [copy_oid | _] = Zones.ids(done, :stack)
      assert done.objects[copy_oid].stack_data.targets == %{t1: [{:object, art_b}]}
    end

    test "copy_target_slots relaxes {:attached_to_slot, :t1} to advertise Equipment on all legal creatures" do
      state = base_state()
      {c1, state} = put_custom_obj(state, :bob, :bob, "Bear One")
      {c2, state} = put_custom_obj(state, :bob, :bob, "Bear Two")

      {eq1, state} =
        put_custom_obj(state, :bob, :bob, "Sword One",
          types: [:artifact],
          subtypes: ["Equipment"],
          power: nil,
          toughness: nil,
          attached_to: c1
        )

      {eq2, state} =
        put_custom_obj(state, :bob, :bob, "Sword Two",
          types: [:artifact],
          subtypes: ["Equipment"],
          power: nil,
          toughness: nil,
          attached_to: c2
        )

      spec1 = %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}

      spec2 = %TargetSpec{
        id: :t2,
        filter: {:and, [:permanent, {:subtype, "Equipment"}, {:attached_to_slot, :t1}]},
        count: 1
      }

      {orig_spell, state} =
        put_custom_obj(state, :alice, :alice, "Attached Pair Spell",
          zone: :stack,
          types: [:instant],
          power: nil,
          toughness: nil,
          stack_data: %{
            caster_id: :alice,
            controller_id: :alice,
            target_specs: [spec1, spec2],
            targets: %{t1: [{:object, c1}], t2: [{:object, eq1}]},
            effect: {:seq, [{:deal_damage, {:slot, :t1}, 5}, {:exile, {:slot, :t2}}]}
          }
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_new_targets} = prompt, paused, _} =
        VM.run(
          state,
          {:copy_spell, {:slot, :t1}, %{new_targets?: true}},
          %{
            controller_id: :alice,
            source_object_id: orig_spell,
            targets: %{t1: [{:object, orig_spell}]}
          },
          {__MODULE__, :on_vm_done, %{}}
        )

      [slot1, slot2] = prompt.options.slots
      assert Enum.sort(slot1.legal_targets) == Enum.sort([{:object, c1}, {:object, c2}])

      # eq2 (attached to c2, another legal target of :t1) MUST be advertised in slot2.legal_targets.
      assert Enum.sort(slot2.legal_targets) == Enum.sort([{:object, eq1}, {:object, eq2}])

      # Choosing [c2, eq2] succeeds.
      assert {:ok, done, _} =
               Engine.handle_action(paused, :alice, {:respond, [{:object, c2}, {:object, eq2}]})

      [copy_oid | _] = Zones.ids(done, :stack)

      assert done.objects[copy_oid].stack_data.targets == %{
               t1: [{:object, c2}],
               t2: [{:object, eq2}]
             }
    end

    test "copy_target_slots relaxes {:not_in_slot, :t1} so CR 115.7e swaps are advertised and legal" do
      state = base_state()
      {c1, state} = put_custom_obj(state, :bob, :bob, "Dragon Target 1")
      {c2, state} = put_custom_obj(state, :bob, :bob, "Dragon Target 2")

      spec1 = %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}

      spec2 = %TargetSpec{
        id: :t2,
        filter: {:and, [:permanent, {:type, :creature}, {:not_in_slot, :t1}]},
        count: 1
      }

      {orig_spell, state} =
        put_custom_obj(state, :alice, :alice, "Swap Spell",
          zone: :stack,
          types: [:instant],
          power: nil,
          toughness: nil,
          stack_data: %{
            caster_id: :alice,
            controller_id: :alice,
            target_specs: [spec1, spec2],
            targets: %{t1: [{:object, c1}], t2: [{:object, c2}]},
            effect: {:seq, [{:deal_damage, {:slot, :t1}, 4}, {:deal_damage, {:slot, :t2}, 3}]}
          }
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_new_targets} = prompt, paused, _} =
        VM.run(
          state,
          {:copy_spell, {:slot, :t1}, %{new_targets?: true}},
          %{
            controller_id: :alice,
            source_object_id: orig_spell,
            targets: %{t1: [{:object, orig_spell}]}
          },
          {__MODULE__, :on_vm_done, %{}}
        )

      [_slot1, slot2] = prompt.options.slots

      # c1 (slot 1's original target) MUST be advertised in slot2.legal_targets for a CR 115.7e swap.
      assert Enum.sort(slot2.legal_targets) == Enum.sort([{:object, c1}, {:object, c2}])

      # Swapping [c2, c1] succeeds under CR 115.7e.
      assert {:ok, done, _} =
               Engine.handle_action(paused, :alice, {:respond, [{:object, c2}, {:object, c1}]})

      [copy_oid | _] = Zones.ids(done, :stack)

      assert done.objects[copy_oid].stack_data.targets == %{
               t1: [{:object, c2}],
               t2: [{:object, c1}]
             }
    end
  end

  # --- D2: Cross-slot predicate remapping in Stack and ModeSpec ---

  describe "D2: cross-slot predicates remapped across multi-paragraph spells and modal spells" do
    test "Stack.cast_spell remaps {:not_in_slot, :t1} and {:attached_to_slot, :t1} in later spell paragraphs" do
      state = base_state()
      {c1, state} = put_custom_obj(state, :bob, :bob, "Bear A")
      {c2, state} = put_custom_obj(state, :bob, :bob, "Bear B")

      {eq2, state} =
        put_custom_obj(state, :bob, :bob, "Axe B",
          types: [:artifact],
          subtypes: ["Equipment"],
          power: nil,
          toughness: nil,
          attached_to: c2
        )

      # Paragraph 1 uses :t1; Paragraph 2 uses :t1 (remapped to :t2), :t2 ({:not_in_slot, :t1} -> {:not_in_slot, :t2}),
      # and :t3 ({:attached_to_slot, :t1} -> {:attached_to_slot, :t2}).
      para1 = %{
        id: {:line, 1},
        line: 1,
        kind: :spell,
        targets: [
          %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
        ],
        effect: {:deal_damage, {:slot, :t1}, 1}
      }

      para2 = %{
        id: {:line, 2},
        line: 2,
        kind: :spell,
        targets: [
          %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1},
          %TargetSpec{
            id: :t2,
            filter: {:and, [:permanent, {:type, :creature}, {:not_in_slot, :t1}]},
            count: 1
          },
          %TargetSpec{
            id: :t3,
            filter: {:and, [:permanent, {:subtype, "Equipment"}, {:attached_to_slot, :t1}]},
            count: 1
          }
        ],
        effect:
          {:seq,
           [
             {:deal_damage, {:slot, :t1}, 2},
             {:deal_damage, {:slot, :t2}, 1},
             {:exile, {:slot, :t3}}
           ]}
      }

      {spell_oid, state} =
        put_custom_obj(state, :alice, :alice, "Multi-Para Cross-Slot",
          zone: {:hand, :alice},
          types: [:sorcery],
          mana_cost: %{},
          power: nil,
          toughness: nil,
          abilities: [para1, para2]
        )

      # Start casting: slot :t1 (para 1) picks c1.
      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = p1, state, _} =
        Engine.handle_action(state, :alice, {:cast_spell, spell_oid})

      assert p1.options.slot_id == :t1

      # Slot :t2 (para 2's first target) picks c2 (which has eq2 attached!).
      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = p2, state, _} =
        Engine.handle_action(state, :alice, {:respond, [{:object, c1}]})

      assert p2.options.slot_id == :t2

      # Slot :t3 (para 2's {:not_in_slot, :t1} remapped to {:not_in_slot, :t2}) must EXCLUDE c2
      # and ALLOW c1! (Before fix, it stayed {:not_in_slot, :t1} and excluded c1 instead of c2.)
      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = p3, state, _} =
        Engine.handle_action(state, :alice, {:respond, [{:object, c2}]})

      assert p3.options.slot_id == :t3
      assert p3.options.legal_targets == [{:object, c1}]

      # Slot :t4 (para 2's {:attached_to_slot, :t1} remapped to {:attached_to_slot, :t2}) must
      # see eq2 attached to c2! (Before fix, it stayed {:attached_to_slot, :t1} and had no targets.)
      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = p4, state, _} =
        Engine.handle_action(state, :alice, {:respond, [{:object, c1}]})

      assert p4.options.slot_id == :t4
      assert p4.options.legal_targets == [{:object, eq2}]

      assert {:ok, done, _} = Engine.handle_action(state, :alice, {:respond, [{:object, eq2}]})
      assert Zones.count(done, :stack) == 1
    end

    test "ModeSpec.compile_chosen/2 remaps {:not_in_slot, id} and {:attached_to_slot, id} in TargetSpec.filter" do
      m1 = %ModeSpec{
        id: 1,
        label: "Mode 1",
        targets: [
          %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
        ],
        effect: {:deal_damage, {:slot, :t1}, 2}
      }

      m2 = %ModeSpec{
        id: 2,
        label: "Mode 2",
        targets: [
          %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1},
          %TargetSpec{
            id: :t2,
            filter: {:and, [:permanent, {:type, :creature}, {:not_in_slot, :t1}]},
            count: 1
          },
          %TargetSpec{
            id: :t3,
            filter: {:and, [:permanent, {:subtype, "Equipment"}, {:attached_to_slot, :t1}]},
            count: 1
          }
        ],
        effect:
          {:seq, [{:destroy, {:slot, :t1}}, {:destroy, {:slot, :t2}}, {:exile, {:slot, :t3}}]}
      }

      compiled = ModeSpec.compile_chosen([m1, m2], [1, 2])
      [s1, s2, s3, s4] = compiled.targets

      assert s1.id == :t1
      assert s2.id == :t2
      assert s3.id == :t3
      assert s3.filter == {:and, [:permanent, {:type, :creature}, {:not_in_slot, :t2}]}
      assert s4.id == :t4
      assert s4.filter == {:and, [:permanent, {:subtype, "Equipment"}, {:attached_to_slot, :t2}]}
    end
  end

  # --- D3: Pregame opening-hand triggers & pausable CR 614.12 ETB choice replacements ---

  describe "D3: opening-hand pregame triggers and CR 614.12 choice replacements" do
    test "opening-hand permanent with CR 614.12 choice replacement pauses and resumes cleanly" do
      state = base_state(step: :pregame)
      opening_ab = %{id: {:line, 1}, line: 1, kind: :opening_hand, action: :begin_on_battlefield}

      etb_choice_ab = %{
        id: {:line, 2},
        line: 2,
        kind: :replacement,
        event: :enters_battlefield,
        applies_to: :self,
        replace_with: [{:choose, :color}],
        condition: nil
      }

      {card_a, state} =
        put_custom_obj(state, :alice, :alice, "Opening Banner",
          zone: {:hand, :alice},
          types: [:artifact],
          power: nil,
          toughness: nil,
          abilities: [opening_ab, etb_choice_ab]
        )

      {card_b, state} =
        put_custom_obj(state, :bob, :bob, "Bob Opening Card",
          zone: {:hand, :bob},
          types: [:artifact],
          power: nil,
          toughness: nil,
          abilities: [opening_ab]
        )

      {:awaiting_input, :alice, %Prompt{kind: :opening_hand}, state, _} = Turn.begin_game(state)

      # Alice selects card_a -> pauses for CR 614.12 :choose_color replacement (instead of raising ArgumentError!).
      {:awaiting_input, :alice, %Prompt{kind: :choose_color}, state, _} =
        Engine.handle_action(state, :alice, {:respond, [card_a]})

      # Alice chooses :blue -> card_a enters with chosen_color: :blue, then Bob gets :opening_hand prompt.
      {:awaiting_input, :bob, %Prompt{kind: :opening_hand} = pb, state, _} =
        Engine.handle_action(state, :alice, {:respond, :blue})

      assert pb.options.candidates == [card_b]

      # Bob declines -> Turn 1 starts with Alice's permanent on the battlefield remembering :blue.
      {:ok, state, _} = Engine.handle_action(state, :bob, {:respond, []})
      assert state.status == :in_progress
      assert state.turn_number == 1
      [bf_oid] = Zones.ids(state, :battlefield)
      assert state.objects[bf_oid].choices[:color] == :blue
    end

    test "opening-hand permanent with CR 603.8 state trigger triggers during pregame and stacks in Turn 1 upkeep" do
      state = base_state(step: :pregame)
      opening_ab = %{id: {:line, 1}, line: 1, kind: :opening_hand, action: :begin_on_battlefield}

      state_trig_ab = %{
        id: {:line, 2},
        line: 2,
        kind: :triggered,
        event: :state_trigger,
        trigger_condition: {:cmp, :gte, {:life_total, :controller}, 20},
        condition: nil,
        targets: [],
        effect: {:change_life, :gain, :controller, 3},
        source_zones: [:battlefield]
      }

      {card_a, state} =
        put_custom_obj(state, :alice, :alice, "Pregame State Relic",
          zone: {:hand, :alice},
          types: [:artifact],
          power: nil,
          toughness: nil,
          abilities: [opening_ab, state_trig_ab]
        )

      {card_b, state} =
        put_custom_obj(state, :bob, :bob, "Bob Opening Card",
          zone: {:hand, :bob},
          types: [:artifact],
          power: nil,
          toughness: nil,
          abilities: [opening_ab]
        )

      {:awaiting_input, :alice, %Prompt{kind: :opening_hand}, state, _} = Turn.begin_game(state)

      # Bob also has an opening-hand card so the game pauses in :pregame after Alice's move,
      # proving collect_state_triggers/1 fired during :pregame (not only later in Turn 1 SBA).
      {:awaiting_input, :bob, %Prompt{kind: :opening_hand} = pb, state, _} =
        Engine.handle_action(state, :alice, {:respond, [card_a]})

      assert pb.options.candidates == [card_b]
      assert state.status == :pregame
      assert length(state.pending_triggers) == 1
      assert Zones.count(state, :stack) == 0

      {:ok, state, _} = Engine.handle_action(state, :bob, {:respond, []})

      assert state.status == :in_progress
      assert state.turn_number == 1
      assert state.step == :upkeep
      # State trigger fired in pregame and was placed onto the stack in Turn 1 upkeep.
      assert state.pending_triggers == []
      assert Zones.count(state, :stack) == 1
    end
  end

  # --- D4: Payer choice between plain mana and on_spend_effect mana ---

  describe "D4: CR 106.6 / CR 601.2h payer choice for on_spend_effect mana" do
    test "ManaPool.spend_tracked_with_effects lets payer avoid or select on_spend_effect mana" do
      dragon_filter = {:and, [:spell, {:type, :creature}, {:subtype, "Dragon"}]}

      eff = %{
        filter: dragon_filter,
        duration: :until_end_of_turn,
        modifications: [{:layer6, {:grant_keyword, :haste}}]
      }

      dragon_ctx = %{
        kind: :spell,
        chars: %Characteristics{types: [:creature], subtypes: ["Dragon"], controller_id: :alice}
      }

      pool =
        ManaPool.new()
        |> ManaPool.add(:R, 1)
        |> ManaPool.add_on_spend_effect(:R, eff, 1)

      # Default (prefer_tags: nil) spends matching on_spend_effect unit first.
      assert {:ok, rem_nil, [], [^eff]} =
               ManaPool.spend_tracked_with_effects(pool, %{R: 1}, nil, dragon_ctx)

      assert ManaPool.count(rem_nil, :R) == 1
      assert rem_nil.units == []

      # Explicit prefer_tags: [] spends plain {R} first and preserves the on_spend_effect unit!
      assert {:ok, rem_keep, [], []} =
               ManaPool.spend_tracked_with_effects(pool, %{R: 1}, [], dragon_ctx)

      assert ManaPool.count(rem_keep, :R) == 1
      assert [%{on_spend_effect: ^eff}] = rem_keep.units

      # Explicit prefer_tags: [:on_spend_effect] opts back into the on_spend_effect unit.
      assert {:ok, rem_opt_in, [], [^eff]} =
               ManaPool.spend_tracked_with_effects(pool, %{R: 1}, [:on_spend_effect], dragon_ctx)

      assert rem_opt_in.units == []

      # If no plain mana remains, prefer_tags: [] must still spend the only remaining on_spend_effect {R}.
      assert {:ok, rem_empty, [], [^eff]} =
               ManaPool.spend_tracked_with_effects(rem_keep, %{R: 1}, [], dragon_ctx)

      assert ManaPool.empty?(rem_empty)
    end

    test "end-to-end: player saves Orb {R} for second Dragon spell by passing tags: [] on first Dragon" do
      state = base_state()
      dragon_filter = {:and, [:spell, {:type, :creature}, {:subtype, "Dragon"}]}

      orb_eff = %{
        filter: dragon_filter,
        duration: :until_end_of_turn,
        modifications: [{:layer6, {:grant_keyword, :haste}}]
      }

      orb_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [:tap],
        targets: [],
        effect: {:add_mana, :R, 1, %{on_spend_effect: orb_eff}},
        source_zones: [:battlefield]
      }

      plain_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [:tap],
        targets: [],
        effect: {:add_mana, :R, 1},
        source_zones: [:battlefield]
      }

      {orb_oid, state} =
        put_custom_obj(state, :alice, :alice, "Dragon Orb",
          types: [:artifact],
          power: nil,
          toughness: nil,
          abilities: [orb_ab]
        )

      {land_oid, state} =
        put_custom_obj(state, :alice, :alice, "Red Land",
          types: [:land],
          power: nil,
          toughness: nil,
          abilities: [plain_ab]
        )

      {d1_hand, state} =
        put_custom_obj(state, :alice, :alice, "First Dragon",
          zone: {:hand, :alice},
          types: [:creature],
          subtypes: ["Dragon"],
          mana_cost: %{R: 1},
          mana_value: 1,
          power: 2,
          toughness: 2
        )

      {d2_hand, state} =
        put_custom_obj(state, :alice, :alice, "Second Dragon",
          zone: {:hand, :alice},
          types: [:creature],
          subtypes: ["Dragon"],
          mana_cost: %{R: 1},
          mana_value: 1,
          power: 2,
          toughness: 2
        )

      # Tap both mana sources: Alice holds 1 plain {R} and 1 tagged on_spend_effect {R}.
      {:ok, state, _} =
        Engine.handle_action(state, :alice, {:activate_mana_ability, orb_oid, {:line, 1}})

      {:ok, state, _} =
        Engine.handle_action(state, :alice, {:activate_mana_ability, land_oid, {:line, 1}})

      assert [orb_tag] = ManaPool.tags(state.players[:alice].mana_pool)

      # Cast First Dragon, explicitly avoiding Orb {R} via tags: [].
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, paying1, _} =
        Engine.handle_action(state, :alice, {:cast_spell, d1_hand})

      {:ok, state, _} =
        Engine.handle_action(paying1, :alice, {:respond, %{pay: %{R: 1}, tags: []}})

      # Orb's tagged {R} is still in Alice's mana pool!
      assert ManaPool.tags(state.players[:alice].mana_pool) == [orb_tag]

      # Resolve First Dragon -> no haste!
      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)
      {:ok, state, _} = Engine.handle_action(state, :bob, :pass_priority)

      d1_bf =
        state
        |> Zones.ids(:battlefield)
        |> Enum.find(&(state.objects[&1].base.name == "First Dragon"))

      refute MapSet.member?(Characteristics.get!(state, d1_bf).keywords, :haste)

      # Cast Second Dragon, spending the saved Orb {R} via tags: [orb_tag].
      {:awaiting_input, :alice, %Prompt{kind: :pay_mana}, paying2, _} =
        Engine.handle_action(state, :alice, {:cast_spell, d2_hand})

      {:ok, state, _} =
        Engine.handle_action(paying2, :alice, {:respond, %{pay: %{R: 1}, tags: [orb_tag]}})

      assert ManaPool.tags(state.players[:alice].mana_pool) == []

      # Resolve Second Dragon -> has haste!
      {:ok, state, _} = Engine.handle_action(state, :alice, :pass_priority)
      {:ok, state, _} = Engine.handle_action(state, :bob, :pass_priority)

      d2_bf =
        state
        |> Zones.ids(:battlefield)
        |> Enum.find(&(state.objects[&1].base.name == "Second Dragon"))

      assert MapSet.member?(Characteristics.get!(state, d2_bf).keywords, :haste)
    end
  end

  # --- D5: Strict piles choice validation ---

  describe "D5: piles choice rejects missing face_down or face_up keys" do
    test "Preflight rejects piles choice missing face_down or face_up", %{store: store} do
      mk_scenario = fn piles_map ->
        %{
          "id" => "piles-missing-key",
          "setup" => %{
            "alice" => %{
              "hand" => [%{"cur" => "Curator of Destinies"}],
              "battlefield" => [%{"card" => "Island", "count" => 6}],
              "library" => [%{"c1" => "Plains"}, %{"c2" => "Island"}]
            },
            "bob" => %{}
          },
          "steps" => [
            %{"cast" => %{"card" => "cur"}},
            %{
              "pass_until" => "stack_empty",
              "choices" => %{
                "alice" => %{"piles" => piles_map},
                "bob" => %{"option" => "face_up"}
              }
            }
          ]
        }
      end

      assert {:blocked, msg1} = Preflight.check(mk_scenario.(%{"face_up" => ["c1", "c2"]}), store)
      assert msg1 =~ "missing piles choice key"

      assert {:blocked, msg2} =
               Preflight.check(mk_scenario.(%{"face_down" => ["c1", "c2"]}), store)

      assert msg2 =~ "missing piles choice key"

      assert :ok =
               Preflight.check(
                 mk_scenario.(%{"face_up" => ["c1", "c2"], "face_down" => []}),
                 store
               )
    end

    test "StepExecutor fails when piles choice omits face_down or face_up", %{store: store} do
      scenario = %{
        "id" => "piles-exec-missing-key",
        "setup" => %{
          "alice" => %{
            "hand" => [%{"cur" => "Curator of Destinies"}],
            "battlefield" => [%{"card" => "Island", "count" => 6}],
            "library" => [
              %{"c1" => "Plains"},
              %{"c2" => "Island"},
              %{"c3" => "Swamp"},
              %{"c4" => "Mountain"},
              %{"c5" => "Forest"}
            ]
          },
          "bob" => %{}
        },
        "steps" => [
          %{"cast" => %{"card" => "cur"}},
          %{
            "pass_until" => "stack_empty",
            "choices" => %{
              "alice" => %{"piles" => %{"face_up" => ["c1", "c2", "c3", "c4", "c5"]}},
              "bob" => %{"option" => "face_up"}
            }
          }
        ]
      }

      {:ok, state, labels} = Setup.build(scenario, store)

      assert {:fail, reason} =
               StepExecutor.run_steps(state, scenario["steps"], labels, card_store: store)

      assert reason =~ "missing piles keys"
    end
  end

  # --- D6: Typespec/struct alignment in Preme.IR.Op and Preme.GameState ---

  describe "D6: Preme.IR.Op and Preme.GameState typespecs match runtime structs and IR" do
    test "Preme.IR.Op.ability types :deck_rule through the deck_rule() copy-limit type" do
      {:ok, types} = Code.Typespec.fetch_types(Preme.IR.Op)

      ability_type =
        Enum.find_value(types, fn
          {:type, {:ability, ast, []}} -> ast
          _ -> nil
        end)

      deck_rule_type =
        Enum.find_value(types, fn
          {:type, {:deck_rule, ast, []}} -> ast
          _ -> nil
        end)

      assert ability_type != nil
      assert deck_rule_type != nil
      rendered = inspect(ability_type, limit: :infinity)
      assert rendered =~ ":deck_rule"
      # The copy limit itself lives in the named `deck_rule()` type, so the ability typespec
      # refers to it rather than inlining either variant.
      rendered_rule = inspect(deck_rule_type, limit: :infinity)
      assert rendered_rule =~ ":any_number_in_deck"
      assert rendered_rule =~ ":max_in_deck"
      refute rendered_rule =~ ":any_number_of_copies"
    end

    test "Preme.GameState.@type t includes in_flight_state_triggers and matches defstruct keys" do
      {:ok, types} = Code.Typespec.fetch_types(Preme.GameState)

      {:type, {:t, {:type, _, :map, field_specs}, []}} =
        Enum.find(types, fn
          {:type, {:t, _, []}} -> true
          _ -> false
        end)

      spec_keys =
        field_specs
        |> Enum.flat_map(fn
          {:type, _, :map_field_exact, [{:atom, _, :__struct__}, _]} -> []
          {:type, _, :map_field_exact, [{:atom, _, key}, _]} -> [key]
          _ -> []
        end)
        |> MapSet.new()

      struct_keys =
        Preme.GameState.__struct__()
        |> Map.keys()
        |> Enum.reject(&(&1 == :__struct__))
        |> MapSet.new()

      assert MapSet.member?(spec_keys, :in_flight_state_triggers)
      assert spec_keys == struct_keys
    end
  end

  # --- Code review fixes (Findings 1, 2, 5) ---

  describe "Code review fixes: cross-slot lookahead, remap_slots scope isolation, pregame concede" do
    test "Finding 1: mandatory trigger and cast/activate reject :t1 choices that leave required :t2 unsatisfiable" do
      state = base_state()
      {c_bare, state} = put_custom_obj(state, :bob, :bob, "Bare Bear")
      {c_equipped, state} = put_custom_obj(state, :bob, :bob, "Armed Bear")

      {eq, state} =
        put_custom_obj(state, :bob, :bob, "Relic Blade",
          types: [:artifact],
          subtypes: ["Equipment"],
          power: nil,
          toughness: nil,
          attached_to: c_equipped
        )

      spec1 = %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}

      spec2 = %TargetSpec{
        id: :t2,
        filter: {:and, [:permanent, {:subtype, "Equipment"}, {:attached_to_slot, :t1}]},
        count: 1
      }

      # 1) Mandatory ETB trigger: picking c_bare for :t1 must be rejected so the trigger does not deadlock.
      trig_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        event: :enters_battlefield,
        filter: :self,
        targets: [spec1, spec2],
        effect: {:seq, [{:deal_damage, {:slot, :t1}, 3}, {:exile, {:slot, :t2}}]},
        source_zones: [:battlefield]
      }

      {trig_card, state_t} =
        put_custom_obj(state, :alice, :alice, "Equipped Hunter",
          zone: {:hand, :alice},
          types: [:creature],
          abilities: [trig_ab]
        )

      {state_t, _} =
        Preme.EventPipeline.apply_all(state_t, [
          %Preme.Events.MoveZone{
            object_id: trig_card,
            from: {:hand, :alice},
            to: :battlefield,
            controller_id: :alice,
            reason: :effect
          }
        ])

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = p_t1, paused_t, _} =
        Turn.grant_priority_with_sba(state_t, :alice)

      assert p_t1.options.slot_id == :t1

      assert {:error, :no_legal_targets} =
               Engine.handle_action(paused_t, :alice, {:respond, [{:object, c_bare}]})

      # Prompt remains pending at :t1 and accepts c_equipped -> then :t2 accepts eq.
      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = p_t2, paused_t2, _} =
        Engine.handle_action(paused_t, :alice, {:respond, [{:object, c_equipped}]})

      assert p_t2.options.slot_id == :t2
      assert p_t2.options.legal_targets == [{:object, eq}]

      assert {:ok, done_t, _} =
               Engine.handle_action(paused_t2, :alice, {:respond, [{:object, eq}]})

      assert Zones.count(done_t, :stack) == 1

      # 2) Spell cast: picking c_bare for :t1 must also be rejected without advancing to an empty :t2.
      spell_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :spell,
        targets: [spec1, spec2],
        effect: {:seq, [{:deal_damage, {:slot, :t1}, 3}, {:exile, {:slot, :t2}}]}
      }

      {spell_oid, state_s} =
        put_custom_obj(state, :alice, :alice, "Targeted Disarm",
          zone: {:hand, :alice},
          types: [:sorcery],
          mana_cost: %{},
          power: nil,
          toughness: nil,
          abilities: [spell_ab]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = p_s1, paused_s, _} =
        Engine.handle_action(state_s, :alice, {:cast_spell, spell_oid})

      assert p_s1.options.slot_id == :t1

      assert {:error, :no_legal_targets} =
               Engine.handle_action(paused_s, :alice, {:respond, [{:object, c_bare}]})

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = p_s2, paused_s2, _} =
        Engine.handle_action(paused_s, :alice, {:respond, [{:object, c_equipped}]})

      assert p_s2.options.slot_id == :t2

      assert {:ok, done_s, _} =
               Engine.handle_action(paused_s2, :alice, {:respond, [{:object, eq}]})

      assert Zones.count(done_s, :stack) == 1

      # 3) Activated ability: picking c_bare for :t1 must also be rejected.
      act_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [],
        targets: [spec1, spec2],
        effect: {:seq, [{:deal_damage, {:slot, :t1}, 3}, {:exile, {:slot, :t2}}]},
        source_zones: [:battlefield]
      }

      {act_oid, state_a} =
        put_custom_obj(state, :alice, :alice, "Disarm Turret",
          types: [:artifact],
          power: nil,
          toughness: nil,
          abilities: [act_ab]
        )

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = p_a1, paused_a, _} =
        Engine.handle_action(state_a, :alice, {:activate_ability, act_oid, {:line, 1}})

      assert p_a1.options.slot_id == :t1

      assert {:error, :no_legal_targets} =
               Engine.handle_action(paused_a, :alice, {:respond, [{:object, c_bare}]})

      {:awaiting_input, :alice, %Prompt{kind: :choose_targets} = p_a2, paused_a2, _} =
        Engine.handle_action(paused_a, :alice, {:respond, [{:object, c_equipped}]})

      assert p_a2.options.slot_id == :t2

      assert {:ok, done_a, _} =
               Engine.handle_action(paused_a2, :alice, {:respond, [{:object, eq}]})

      assert Zones.count(done_a, :stack) == 1
    end

    test "Finding 2: TargetSpec.remap_slots/2 stops at nested ability boundaries while remapping outer args" do
      remap = %{t1: :t2}

      inner_spec = %TargetSpec{
        id: :t1,
        filter: {:and, [:permanent, {:type, :creature}]},
        count: 1
      }

      inner_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :triggered,
        targets: [inner_spec],
        effect: {:destroy, {:slot, :t1}}
      }

      delayed =
        {:create_delayed_trigger,
         %{event: :cast_spell, body: %{targets: [inner_spec], effect: {:destroy, {:slot, :t1}}}}}

      assert TargetSpec.remap_slots(delayed, remap) == delayed

      grant = {:layer6, {:grant_ability, inner_ab}}
      assert TargetSpec.remap_slots(grant, remap) == grant

      copy_of = {:copy_of, {:slot, :t1}, %{abilities: [inner_ab]}}

      assert TargetSpec.remap_slots(copy_of, remap) ==
               {:copy_of, {:slot, :t2}, %{abilities: [inner_ab]}}

      emblem = {:create_emblem, {:slot, :t1}, inner_ab}
      assert TargetSpec.remap_slots(emblem, remap) == {:create_emblem, {:slot, :t2}, inner_ab}

      tracked =
        {:add_mana_tracked, :R, {:object_stat, :power, {:slot, :t1}},
         %{body: %{targets: [inner_spec], effect: {:destroy, {:slot, :t1}}}}}

      assert TargetSpec.remap_slots(tracked, remap) ==
               {:add_mana_tracked, :R, {:object_stat, :power, {:slot, :t2}},
                %{body: %{targets: [inner_spec], effect: {:destroy, {:slot, :t1}}}}}

      reflexive =
        {:may_pay_cost, {:slot, :t1}, [{:sacrifice, {:slot, :t1}}],
         {:reflexive_trigger, %{targets: [inner_spec], effect: {:destroy, {:slot, :t1}}}}}

      assert TargetSpec.remap_slots(reflexive, remap) ==
               {:may_pay_cost, {:slot, :t2}, [{:sacrifice, {:slot, :t2}}],
                {:reflexive_trigger, %{targets: [inner_spec], effect: {:destroy, {:slot, :t1}}}}}

      custom_tok = {:custom, %{name: "Token", abilities: [inner_ab]}, [:flying]}
      assert TargetSpec.remap_slots(custom_tok, remap) == custom_tok
    end

    test "Finding 5: Turn.process_opening_hand_players/3 skips players who conceded during pregame" do
      {:ok, state, _labels} =
        Engine.from_setup(%{
          turn_order: [:alice, :bob, :charlie],
          players: %{
            alice: %{name: "Alice", life: 20},
            bob: %{name: "Bob", life: 20},
            charlie: %{name: "Charlie", life: 20}
          },
          active_player_id: :alice,
          step: :pregame,
          seed: 42
        })

      opening_ab = %{id: {:line, 1}, line: 1, kind: :opening_hand, action: :begin_on_battlefield}

      {card_a, state} =
        put_custom_obj(state, :alice, :alice, "Alice Opener",
          zone: {:hand, :alice},
          types: [:artifact],
          power: nil,
          toughness: nil,
          abilities: [opening_ab]
        )

      {_card_b, state} =
        put_custom_obj(state, :bob, :bob, "Bob Opener",
          zone: {:hand, :bob},
          types: [:artifact],
          power: nil,
          toughness: nil,
          abilities: [opening_ab]
        )

      {card_c, state} =
        put_custom_obj(state, :charlie, :charlie, "Charlie Opener",
          zone: {:hand, :charlie},
          types: [:artifact],
          power: nil,
          toughness: nil,
          abilities: [opening_ab]
        )

      {:awaiting_input, :alice, %Prompt{kind: :opening_hand}, state, _} = Turn.begin_game(state)

      # Bob concedes during pregame while Alice's prompt is pending.
      {:awaiting_input, :alice, %Prompt{kind: :opening_hand}, state, _} =
        Engine.handle_action(state, :bob, :concede)

      assert state.status == :pregame
      assert state.players[:bob].lost? == true

      # When Alice answers, Bob is skipped and Charlie gets the next :opening_hand prompt.
      {:awaiting_input, :charlie, %Prompt{kind: :opening_hand} = pc, state, _} =
        Engine.handle_action(state, :alice, {:respond, [card_a]})

      assert pc.options.candidates == [card_c]

      {:ok, state, _} = Engine.handle_action(state, :charlie, {:respond, []})
      assert state.status == :in_progress
      assert state.turn_number == 1
      assert state.active_player_id == :alice
    end
  end
end
