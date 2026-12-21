defmodule Preme.BatchQMechanicsTest do
  @moduledoc """
  Fresh unit tests covering Batch Q (Mechanics Wave 2): fear, shadow
  (including as_shadow vs ignore semantics), blocker-side predicate
  restrictions, exalted, bushido, soulshift, bestow SBA/layers/unbestow,
  cascade unclaimed next-spell effects & descriptions, storm, choose-and-move
  from battlefield/hand, delayed triggers & CR 704.5q +1/+1/-1/-1 annihilation,
  finite prevention shields (CR 615.6, 615.7, 615.12), ScenarioGate coverage,
  and GameState serialization.
  """
  use ExUnit.Case, async: true

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.ContinuousEffect
  alias Preme.DelayedTrigger
  alias Preme.Engine
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.IR.Validator
  alias Preme.Oracle.PlainDataCheck
  alias Preme.Projection
  alias Preme.Projection.Descriptions
  alias Preme.Prompt
  alias Preme.ReplacementEffect
  alias Preme.Replacements
  alias Preme.Targeting
  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer.NormalizedAbility
  alias Preme.Templates.ScenarioGate
  alias Preme.Templates.Slots

  setup_all do
    {:ok, library} = Templates.load()
    %{library: library}
  end

  defp base_state(alice_opts, bob_opts \\ [], extra \\ %{}) do
    setup =
      Map.merge(
        %{
          turn_order: [:alice, :bob],
          active_player_id: :alice,
          step: :precombat_main,
          players: %{
            alice: Map.merge(%{name: "Alice", life: 20}, Map.new(alice_opts)),
            bob: Map.merge(%{name: "Bob", life: 20}, Map.new(bob_opts))
          }
        },
        extra
      )

    {:ok, state, labels} = Engine.from_setup(setup)
    {state, labels}
  end

  defp oid_for(state, labels, lbl) do
    Projection.omniscient(state).entity_to_object[labels[lbl]]
  end

  defp synthetic_creature(name, opts \\ []) do
    %CardDefinition{
      oracle_id: "batch-q-#{name}",
      name: name,
      layout: "normal",
      mana_cost: Keyword.get(opts, :mana_cost, %{generic: 2}),
      mana_value: Keyword.get(opts, :mana_value, 2),
      colors: Keyword.get(opts, :colors, []),
      supertypes: Keyword.get(opts, :supertypes, []),
      types: Keyword.get(opts, :types, [:creature]),
      subtypes: Keyword.get(opts, :subtypes, ["Bear"]),
      power: Keyword.get(opts, :power, 2),
      toughness: Keyword.get(opts, :toughness, 2),
      abilities: Keyword.get(opts, :abilities, []),
      supported?: true
    }
  end

  describe "Blocks 1-3: Fear, shadow, and blocker-side predicate restrictions" do
    test "blocker_attacker_filter parses all planned blocker-side attacker predicates" do
      assert {:ok, {:and, [{:type, :creature}, {:keyword, :flying}]}} =
               Slots.parse_value(:blocker_attacker_filter, "creatures with flying", %{})

      assert {:ok, {:and, [{:type, :creature}, {:controller, :you}]}} =
               Slots.parse_value(:blocker_attacker_filter, "creatures you control", %{})

      assert {:ok, {:and, [{:type, :creature}, {:stat_cmp, :power, :gte, 2}]}} =
               Slots.parse_value(
                 :blocker_attacker_filter,
                 "creatures with power 2 or greater",
                 %{}
               )

      assert {:ok, {:and, [{:type, :creature}, {:color, :black}]}} =
               Slots.parse_value(:blocker_attacker_filter, "black creatures", %{})

      assert {:ok, {:and, [{:type, :artifact}, {:type, :creature}]}} =
               Slots.parse_value(:blocker_attacker_filter, "artifact creatures", %{})

      assert {:ok, {:subtype, "Warrior"}} =
               Slots.parse_value(:blocker_attacker_filter, "Warriors", %{})
    end

    test "shadow as_shadow vs ignore rules are distinct in RuleEffects and Layers" do
      as_shadow_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :static,
        filter: :self,
        modifications: [{:rule, :can_block_shadow_as_shadow}]
      }

      ignore_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :static,
        filter: :self,
        modifications: [{:rule, :can_block_shadow_ignore}]
      }

      wall_a = synthetic_creature("AsShadowWall", abilities: [as_shadow_ab])
      wall_b = synthetic_creature("IgnoreWall", abilities: [ignore_ab])

      {state, labels} =
        base_state(
          battlefield: [%{card_def: wall_a, label: "wa"}, %{card_def: wall_b, label: "wb"}]
        )

      rules = Characteristics.rule_effects(state)
      wa_oid = oid_for(state, labels, "wa")
      wb_oid = oid_for(state, labels, "wb")

      assert MapSet.member?(rules.can_block_shadow_as_shadow, wa_oid)
      refute MapSet.member?(rules.can_block_shadow_ignore, wa_oid)
      assert MapSet.member?(rules.can_block_shadow_ignore, wb_oid)
      refute MapSet.member?(rules.can_block_shadow_as_shadow, wb_oid)
    end
  end

  describe "Blocks 4-6: Exalted, bushido, and soulshift synthesis & matching" do
    test "Matcher parses Bushido N and Soulshift N keywords", %{library: lib} do
      for {text, expected_kw} <- [
            {"Bushido 2", {:bushido, 2}},
            {"Soulshift 4", {:soulshift, 4}}
          ] do
        ab = %NormalizedAbility{line: 1, text: text, raw: text}
        assert {:ok, compiled, _meta} = Matcher.match(lib, ab, spell_card?: false)
        assert compiled.kind == :keyword
        assert compiled.keywords == [expected_kw]
      end
    end

    test "Characteristics synthesizes triggered abilities for exalted, bushido, and soulshift" do
      for {kw, expected_event} <- [
            {:exalted, :attacks_alone},
            {{:bushido, 3}, {:any_of, [:blocks, :becomes_blocked]}},
            {{:soulshift, 2}, :dies}
          ] do
        c =
          synthetic_creature("KwTester",
            abilities: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [kw]}]
          )

        {state, labels} = base_state(battlefield: [%{card_def: c, label: "c"}])
        {:ok, chars} = Characteristics.get(state, oid_for(state, labels, "c"))
        assert Enum.any?(chars.abilities, &(&1.kind == :triggered and &1.event == expected_event))
      end
    end
  end

  describe "Block 7: Bestow layers, unattach/unbestow, and SBA loop safety" do
    test "bestowed permanent bypasses fast-path, loses creature type/P/T in Layer 4, and unbestows cleanly even when attached_to is nil" do
      bestow_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :bestow,
        cost: [{:mana, %{generic: 4, B: 1}}]
      }

      eidolon =
        synthetic_creature("TestBestow",
          types: [:enchantment, :creature],
          subtypes: ["Spirit"],
          power: 1,
          toughness: 1,
          abilities: [bestow_ab]
        )

      {state, labels} = base_state(battlefield: [%{card_def: eidolon, label: "e"}])
      e_oid = oid_for(state, labels, "e")

      bestowed_state = %{
        state
        | objects: Map.update!(state.objects, e_oid, &%{&1 | bestowed?: true, attached_to: nil})
      }

      {:ok, bestowed_chars} = Characteristics.get(bestowed_state, e_oid)
      refute :creature in bestowed_chars.types
      assert :enchantment in bestowed_chars.types
      assert "Aura" in bestowed_chars.subtypes
      assert bestowed_chars.power == nil
      assert bestowed_chars.toughness == nil

      # CR 702.103f SBA must unbestow in place without sending to graveyard and without looping
      assert {:ok, after_sba, _events} =
               Engine.handle_action(bestowed_state, :alice, :pass_priority)

      obj = Map.fetch!(after_sba.objects, e_oid)
      assert obj.zone == :battlefield
      assert obj.bestowed? == false
      {:ok, creature_chars} = Characteristics.get(after_sba, e_oid)
      assert :creature in creature_chars.types
      assert creature_chars.power == 1
      assert creature_chars.toughness == 1
    end
  end

  describe "Blocks 8-9: Cascade unclaimed next-spell effects, Descriptions, and GameState" do
    test "Layers skips unclaimed next-spell continuous effects until claimed" do
      unclaimed = %ContinuousEffect{
        id: 1,
        controller_id: :alice,
        timestamp: 1,
        duration: :until_end_of_turn,
        affected_object_ids: nil,
        unclaimed_next_spell_filter: {:and, [:spell, {:type, :creature}]},
        modifications: [{:layer6, {:grant_keyword, :cascade}}]
      }

      cub = synthetic_creature("StackCub")
      {state, labels} = base_state(battlefield: [%{card_def: cub, label: "cub"}])
      state = %{state | continuous_effects: [unclaimed]}

      {:ok, chars} = Characteristics.get(state, oid_for(state, labels, "cub"))
      refute MapSet.member?(chars.keywords, :cascade)
    end

    test "Descriptions formats cast_spell, cast_from_own_hand, and first_spell_cast_this_turn predicates" do
      for pred <- [
            {:and, [:cast_spell, {:controller, :you}, {:type, :creature}]},
            {:and, [:cast_from_own_hand, {:controller, :you}, {:type, :enchantment}]},
            {:and, [:cast_spell, {:controller, :you}, {:first_spell_cast_this_turn, :any}]},
            {:and, [:cast_spell, {:controller, :you}, {:first_spell_cast_this_turn, :exile}]}
          ] do
        assert {:ok, text} = Descriptions.format_predicate(pred)
        assert is_binary(text) and text != ""
      end
    end

    test "GameState serialization round-trips bestowed?, min_turn, unclaimed_next_spell_filter, and remaining" do
      {state, labels} =
        base_state(battlefield: [%{card_def: synthetic_creature("Cub"), label: "c"}])

      c_oid = oid_for(state, labels, "c")

      dt = %DelayedTrigger{
        id: 1,
        controller_id: :alice,
        event: {:step_begins, :upkeep},
        filter: :any,
        effect: {:draw_cards, :controller, 1},
        min_turn: 2
      }

      ce = %ContinuousEffect{
        id: 2,
        controller_id: :alice,
        timestamp: 2,
        duration: :until_end_of_turn,
        unclaimed_next_spell_filter: :spell,
        modifications: [{:layer6, {:grant_keyword, :storm}}]
      }

      re = %ReplacementEffect{
        id: 3,
        controller_id: :alice,
        kind: :prevention,
        timestamp: 3,
        duration: :until_end_of_turn,
        pattern: {:damage, %{combat: :any, recipient: {:player, :alice}}},
        modification: {:prevent_up_to, 3},
        remaining: 3
      }

      state = %{
        state
        | objects: Map.update!(state.objects, c_oid, &%{&1 | bestowed?: true}),
          delayed_triggers: [dt],
          continuous_effects: [ce],
          replacement_effects: [re]
      }

      assert state.format_version == 10
      bin = GameState.to_binary(state)
      assert {:ok, decoded} = GameState.from_binary(bin)
      assert Map.fetch!(decoded.objects, c_oid).bestowed? == true
      assert hd(decoded.delayed_triggers).min_turn == 2
      assert hd(decoded.continuous_effects).unclaimed_next_spell_filter == :spell
      assert hd(decoded.replacement_effects).remaining == 3
    end
  end

  describe "Block 10: Choose-and-move slots and validator" do
    test "new choose-and-move slots parse battlefield and hand filters cleanly" do
      assert {:ok, {:and, [:permanent, {:type, :land}]}} =
               Slots.parse_value(:choose_own_permanent, "a land", %{})

      assert {:ok, {:and, [:permanent, :other, {:type, :creature}]}} =
               Slots.parse_value(:choose_own_permanent, "another creature", %{})

      assert {:ok, {:and, [:card, {:type, :creature}]}} =
               Slots.parse_value(:choose_hand_card, "a creature card", %{})

      assert {:ok, {:and, [:card, {:type, :land}]}} =
               Slots.parse_value(:choose_hand_cards_plural, "land cards", %{})

      assert :ok =
               Validator.validate_effect(
                 {:choose_and_move, :controller, :your_hand, {:and, [:card, {:type, :land}]},
                  :battlefield, %{min: 0, max: :any_number, prompt_reason: :choose}}
               )
    end
  end

  describe "Block 11: CR 704.5q counter annihilation and flash_source projection sanitization" do
    test "CR 704.5q removes min(+1/+1, -1/-1) pairs simultaneously as a state-based action" do
      cub = synthetic_creature("CounterCub")
      {state, labels} = base_state(battlefield: [%{card_def: cub, label: "c"}])
      c_oid = oid_for(state, labels, "c")

      state = %{
        state
        | objects:
            Map.update!(state.objects, c_oid, fn o ->
              %{o | counters: %{"+1/+1" => 3, "-1/-1" => 2}}
            end)
      }

      assert {:ok, after_sba, _events} = Engine.handle_action(state, :alice, :pass_priority)

      counters = Map.fetch!(after_sba.objects, c_oid).counters
      assert Map.get(counters, "+1/+1", 0) == 1
      assert Map.get(counters, "-1/-1", 0) == 0
    end

    test "Projection strips internal :entity_id from flash_source on :choose_cast_plan prompts" do
      cub = synthetic_creature("FlashHost")
      {state, labels} = base_state(battlefield: [%{card_def: cub, label: "h"}])
      h_oid = oid_for(state, labels, "h")
      h_obj = Map.fetch!(state.objects, h_oid)

      prompt = %Prompt{
        id: 1,
        player_id: :alice,
        kind: :choose_cast_plan,
        message: "Choose how to cast.",
        options: %{
          spell_id: h_oid,
          source_entity_id: h_obj.entity_id,
          spell_name: "FlashHost",
          plans: [
            %{
              id: 0,
              using: :normal,
              base_mana: %{G: 1},
              additional_mana: %{},
              non_mana: [],
              mana_of_any_type?: false,
              permission_source: nil,
              flash_source: %{object_id: h_oid, entity_id: h_obj.entity_id, name: "FlashHost"},
              cast_with_self_flash_sac?: false
            }
          ]
        },
        continuation: {:noop, nil}
      }

      paused = %{state | pending_prompt: prompt}
      proj = Projection.for_player(paused, :alice)
      assert :ok = PlainDataCheck.check_projection(proj, :alice)
      [plan] = proj.pending_prompt.options.plans
      refute Map.has_key?(plan.flash_source, :entity_id)
      assert plan.flash_source.object_id == h_oid
    end
  end

  describe "Block 12: Finite prevention shields (CR 615.6, 615.7, 615.12) & ScenarioGate" do
    test "CR 615.12 / 615.12a: unpreventable damage bypasses finite shield without reducing capacity" do
      src = synthetic_creature("UnprevSource", power: 4, toughness: 4)
      {state, labels} = base_state(battlefield: [%{card_def: src, label: "s"}])
      s_oid = oid_for(state, labels, "s")

      shield = %ReplacementEffect{
        id: 10,
        controller_id: :bob,
        source_object_id: nil,
        source_name: "Shield",
        text: "Test shield with capacity 2",
        kind: :prevention,
        timestamp: 1,
        duration: :until_end_of_turn,
        pattern: {:damage, %{combat: :any, recipient: {:player, :bob}}},
        modification: {:prevent_up_to, 2},
        remaining: 2
      }

      state = %{state | replacement_effects: [shield]}

      unprev_dmg = %Events.DealDamage{
        source_id: s_oid,
        target: {:player, :bob},
        amount: 4,
        combat?: false,
        unpreventable?: true
      }

      assert {:done, [%Events.DealDamage{amount: 4, unpreventable?: true}]} =
               Replacements.plan_batch(state, [unprev_dmg])

      # Shield capacity is completely untouched and prevents subsequent preventable damage
      prev_dmg = %Events.DealDamage{
        source_id: s_oid,
        target: {:player, :bob},
        amount: 2,
        combat?: false,
        unpreventable?: false
      }

      assert {:done, [%Events.UpdatePreventionShield{effect_id: 10, remaining: 0}]} =
               Replacements.plan_batch(state, [prev_dmg])
    end

    test "CR 615.6 / 615.7: simultaneous batch decrements finite shield across events and preserves UpdatePreventionShield when damage drops to 0" do
      src_a = synthetic_creature("AttackerA")
      src_b = synthetic_creature("AttackerB")

      {state, labels} =
        base_state(battlefield: [%{card_def: src_a, label: "a"}, %{card_def: src_b, label: "b"}])

      shield = %ReplacementEffect{
        id: 20,
        controller_id: :bob,
        source_name: "Shield",
        text: "Test shield with capacity 3",
        kind: :prevention,
        timestamp: 1,
        duration: :until_end_of_turn,
        pattern: {:damage, %{combat: :any, recipient: {:player, :bob}}},
        modification: {:prevent_up_to, 3},
        remaining: 3
      }

      state = %{state | replacement_effects: [shield]}

      batch = [
        %Events.DealDamage{
          source_id: oid_for(state, labels, "a"),
          target: {:player, :bob},
          amount: 2
        },
        %Events.DealDamage{
          source_id: oid_for(state, labels, "b"),
          target: {:player, :bob},
          amount: 2
        }
      ]

      assert {:done, planned} = Replacements.plan_batch(state, batch)

      assert [
               %Events.DealDamage{target: {:player, :bob}, amount: 1},
               %Events.UpdatePreventionShield{effect_id: 20, remaining: 0}
             ] = planned

      {after_exec, _} = EventPipeline.apply_all(state, batch)
      assert after_exec.replacement_effects == []
      assert after_exec.players.bob.life == 19
    end

    test "prevention_target rejects mass objects while accepting {SELF}, it, and singular damage subjects",
         %{library: lib} do
      slot_ctx = %{subjects: lib.subjects_by_domain, subject_parts: lib.subject_parts}

      assert {:ok, :self} = Slots.parse_value(:prevention_target, "{SELF}", slot_ctx)
      assert {:ok, {:anaphoric, :it}} = Slots.parse_value(:prevention_target, "it", slot_ctx)

      assert {:ok, {:target_spec, :any_target}} =
               Slots.parse_value(:prevention_target, "any target", slot_ctx)

      assert {:error, _} =
               Slots.parse_value(:prevention_target, "each creature you control", slot_ctx)
    end

    test "Targeting.effective_count_bounds preserves zero lower bound for divided any-number-of-targets specs" do
      spec = %TargetSpec{id: :t1, filter: :any_target, count: {:range, 0, :infinity}, divide: 4}
      assert {0, 4} == Targeting.effective_count_bounds(spec, %{})

      spec_min1 = %TargetSpec{
        id: :t1,
        filter: :any_target,
        count: {:range, 1, :infinity},
        divide: 8
      }

      assert {1, 8} == Targeting.effective_count_bounds(spec_min1, %{})
    end

    test "ScenarioGate tracks all Batch Q keywords and templates", %{
      library: lib
    } do
      assert lib.library_version == "0.65.0"
      assert "keyword:bushido" in Matcher.parameterized_keyword_ids()
      assert "keyword:soulshift" in Matcher.parameterized_keyword_ids()

      assert {:error, errors} = ScenarioGate.check(lib, %{}, [], [])
      missing_ids = for {:missing_template_scenario, tid} <- errors, do: tid

      for tid <- [
            "keyword:fear",
            "keyword:shadow",
            "keyword:exalted",
            "keyword:bushido",
            "keyword:soulshift",
            "keyword:cascade",
            "keyword:storm",
            "bestow_ability",
            "flash_or_sacrifice_cleanup",
            "prevent_next_n_damage_divided",
            "prevent_next_n_damage_mass"
          ] do
        assert tid in missing_ids
      end
    end
  end
end
