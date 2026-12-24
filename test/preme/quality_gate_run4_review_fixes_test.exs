defmodule Preme.QualityGateRun4ReviewFixesTest do
  use ExUnit.Case, async: true

  alias Preme.Effects.VM
  alias Preme.EventPipeline
  alias Preme.Events
  alias Preme.GameState
  alias Preme.Oracle.Setup
  alias Preme.Player
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.Targeting
  alias Preme.Templates
  alias Preme.Templates.Loader
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Slots
  alias Preme.TestCardStore

  setup_all do
    {:ok, store: TestCardStore.default!(), lib: Templates.load!()}
  end

  defp base_state(store, setup_overrides \\ %{}) do
    setup =
      Map.merge(
        %{
          "alice" => %{"battlefield" => [], "hand" => [], "library" => ["Forest", "Forest"]},
          "bob" => %{"battlefield" => [], "hand" => [], "library" => ["Forest", "Forest"]}
        },
        setup_overrides
      )

    {:ok, state, labels} =
      Setup.build(%{"id" => "run4-fix-test", "setup" => setup, "steps" => []}, store)

    {state, labels}
  end

  defp mark_lost(%GameState{} = state, pid) do
    update_in(state.players[pid], fn %Player{} = p -> %{p | lost?: true} end)
  end

  defp labeled_oid(%GameState{} = state, labels, name) do
    view = Projection.omniscient(state)
    Map.fetch!(view.entity_to_object, Map.fetch!(labels, name))
  end

  describe "Finding 1: optional {X} payment with X=0 and life source_id" do
    test "paying {:pay_x, 0, %{pay: %{}}} succeeds without CaseClauseError or empty SpendMana",
         %{store: store} do
      {state, _} = base_state(store)

      op =
        {:may_pay_cost, :controller, [{:mana, %{X: 1}}],
         {:reflexive_trigger, %{effect: {:change_life, :gain, :controller, 1}, targets: []}}}

      ctx = %{controller_id: :alice, source_object_id: 42}

      {:awaiting_input, :alice, %Prompt{continuation: {VM, fun, cont}} = prompt, state, []} =
        VM.run(state, op, ctx)

      assert {:ok, state2, events} =
               apply(VM, fun, [state, prompt, {:pay_x, 0, %{pay: %{}}}, cont])

      refute Enum.any?(events, &match?(%Events.SpendMana{}, &1))

      assert [%Preme.PendingTrigger{controller_id: :alice, source_object_id: 42}] =
               state2.pending_triggers
    end

    test "optional life cost payment populates source_id on LifeChange event", %{store: store} do
      {state, _} = base_state(store)

      op =
        {:may_pay_cost, :controller, [{:pay_life, 2}],
         %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}}

      ctx = %{controller_id: :alice, source_object_id: 77}

      {:awaiting_input, :alice, %Prompt{continuation: {VM, fun, cont}} = prompt, state, []} =
        VM.run(state, op, ctx)

      assert {:ok, _state2, events} = apply(VM, fun, [state, prompt, true, cont])

      assert Enum.any?(events, fn
               %Events.LifeChange{player_id: :alice, delta: -2, source_id: 77} -> true
               _ -> false
             end)
    end
  end

  describe "Finding 2: :counter_unless_pays treats absent or lost players as not paying (CR 800.4f)" do
    test "counters spell when spell controller has left the game", %{store: store} do
      {state, labels} =
        base_state(store, %{
          "alice" => %{},
          "bob" => %{"hand" => [%{"spell" => "Bear Cub"}]}
        })

      spell_oid = labeled_oid(state, labels, "spell")
      # Move Bob's card onto stack as a spell, then mark Bob lost.
      {state, _} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: spell_oid,
          from: :hand,
          to: :stack,
          controller_id: :bob
        })

      state = mark_lost(state, :bob)
      stack_oid = hd(state.zones.stack)

      op =
        {:counter_unless_pays, {:controller_of, {:slot, :t1}}, [{:mana, %{generic: 2}}],
         {:slot, :t1}}

      ctx = %{controller_id: :alice, source_object_id: 1, targets: %{t1: [{:object, stack_oid}]}}

      assert {:ok, state2, _events} = VM.run(state, op, ctx)
      assert state2.zones.stack == []
    end
  end

  describe "Finding 3: lost player cannot gain control or receive battlefield entries (CR 800.4b)" do
    test "layer 2 control change to a lost player does not register", %{store: store} do
      {state, labels} =
        base_state(store, %{
          "alice" => %{"battlefield" => [%{"bear" => "Bear Cub"}]},
          "bob" => %{}
        })

      bear_oid = labeled_oid(state, labels, "bear")
      state = mark_lost(state, :bob)

      op =
        {:register_effect, :continuous,
         %{
           duration: :until_end_of_turn,
           target: {:slot, :t1},
           modifications: [{:layer2, {:set_controller, {:player, :bob}}}]
         }}

      ctx = %{controller_id: :alice, source_object_id: 1, targets: %{t1: [{:object, bear_oid}]}}

      assert {:ok, state2, _} = VM.run(state, op, ctx)
      assert state2.continuous_effects == []
    end

    test "EventPipeline keeps permanent in current zone if entering under lost player's control",
         %{store: store} do
      {state, labels} =
        base_state(store, %{
          "alice" => %{"graveyard" => [%{"bear" => "Bear Cub"}]},
          "bob" => %{}
        })

      bear_oid = labeled_oid(state, labels, "bear")
      state = mark_lost(state, :bob)

      {state2, events} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: bear_oid,
          from: :graveyard,
          to: :battlefield,
          controller_id: :bob
        })

      assert events == []
      assert state2.objects[bear_oid].zone == {:graveyard, :alice}
    end
  end

  describe "Finding 4: create_spell_copies skips lost controller (CR 800.4d)" do
    test "does not put spell copies on the stack when controller is lost", %{store: store} do
      {state, labels} =
        base_state(store, %{
          "alice" => %{"hand" => [%{"bolt" => "Shock"}]},
          "bob" => %{}
        })

      bolt_oid = labeled_oid(state, labels, "bolt")

      {state, _} =
        EventPipeline.apply_event(state, %Events.MoveZone{
          object_id: bolt_oid,
          from: :hand,
          to: :stack,
          controller_id: :alice,
          stack_data: %{kind: :spell, targets: %{}, modes: [], x_value: nil, kicked?: false}
        })

      stack_oid = hd(state.zones.stack)
      state = mark_lost(state, :alice)

      op = {:copy_spell, {:slot, :t1}, %{count: 1, new_targets?: false}}
      ctx = %{controller_id: :alice, source_object_id: 1, targets: %{t1: [{:object, stack_oid}]}}

      assert {:ok, state2, _} = VM.run(state, op, ctx)
      assert length(state2.zones.stack) == 1
    end
  end

  describe "Finding 5: damageable_recipient? filters non-damageable permanents (CR 120.1a)" do
    test "deal_damage to a land emits no DealDamage event", %{store: store} do
      {state, labels} =
        base_state(store, %{
          "alice" => %{"battlefield" => [%{"land" => "Forest"}]},
          "bob" => %{}
        })

      land_oid = labeled_oid(state, labels, "land")
      op = {:deal_damage, {:slot, :t1}, 3}
      ctx = %{controller_id: :alice, source_object_id: 1, targets: %{t1: [{:object, land_oid}]}}

      assert {:ok, _state2, events} = VM.run(state, op, ctx)
      refute Enum.any?(events, &match?(%Events.DealDamage{}, &1))
    end
  end

  describe "Finding 6: may_option_legal? handles :choose_and_sacrifice and preserves CR 109.5" do
    test "skips prompting :choose_and_sacrifice when prompted opponent has no matching creature",
         %{store: store} do
      {state, _} =
        base_state(store, %{
          "alice" => %{"battlefield" => ["Bear Cub"]},
          "bob" => %{"battlefield" => []}
        })

      op =
        {:may, :each_opponent,
         {:choose_and_sacrifice, :may_player, {:and, [:permanent, {:type, :creature}]}, 1}}

      ctx = %{controller_id: :alice, source_object_id: 1}

      assert {:ok, ^state,
              [
                %Preme.Events.OptionalActionDeclined{
                  player_id: :bob,
                  action: :choose_and_sacrifice
                }
              ]} =
               VM.run(state, op, ctx)
    end

    test "evaluates count_expr 'you' against effect controller (CR 109.5), not prompted opponent",
         %{store: store} do
      {state, _} =
        base_state(store, %{
          "alice" => %{"battlefield" => ["Bear Cub", "Bear Cub"]},
          "bob" => %{"battlefield" => ["Bear Cub"]}
        })

      count_expr =
        {:count,
         {:objects_in, :battlefield,
          {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}

      op =
        {:may, :each_opponent,
         {:choose_and_sacrifice, :may_player, {:and, [:permanent, {:type, :creature}]},
          count_expr}}

      ctx = %{controller_id: :alice, source_object_id: 1}

      # Alice controls 2 creatures, Bob controls only 1 -> Bob cannot legally sacrifice 2 -> skipped.
      assert {:ok, ^state,
              [
                %Preme.Events.OptionalActionDeclined{
                  player_id: :bob,
                  action: :choose_and_sacrifice
                }
              ]} =
               VM.run(state, op, ctx)
    end
  end

  describe "Finding 7: :choose_and_move to battlefield accepts string player IDs" do
    test "moves card to battlefield under string player id without dropping it", %{store: store} do
      {state, labels} =
        base_state(store, %{
          "alice" => %{"graveyard" => [%{"bear" => "Bear Cub"}]},
          "bob" => %{}
        })

      bear_oid = labeled_oid(state, labels, "bear")
      alice = %{state.players[:alice] | id: "alice"}

      bear = %{
        state.objects[bear_oid]
        | owner_id: "alice",
          controller_id: "alice",
          zone: {:graveyard, "alice"}
      }

      zones = Map.put(state.zones, {:graveyard, "alice"}, [bear_oid])

      state = %{
        state
        | players: Map.put(state.players, "alice", alice),
          objects: Map.put(state.objects, bear_oid, bear),
          zones: zones,
          turn_order: ["alice", :bob]
      }

      op =
        {:choose_and_move, :controller, :your_graveyard, {:type, :creature}, :battlefield,
         %{min: 1, max: 1}}

      ctx = %{controller_id: "alice", source_object_id: 1}

      {:awaiting_input, "alice", %Prompt{continuation: {mod, fun, cont}} = prompt, state, []} =
        VM.run(state, op, ctx)

      assert {:ok, state2, events} = apply(mod, fun, [state, prompt, [bear_oid], cont])
      assert Enum.any?(events, &match?(%Events.MoveZone{to: :battlefield}, &1))
      assert length(state2.zones.battlefield) == 1
    end
  end

  describe "Finding 10: improper retarget answer lists are rejected cleanly" do
    test "Targeting.validate_retarget rejects improper list", %{store: store} do
      {state, _} = base_state(store)
      spec = %Preme.TargetSpec{id: :t1, filter: :player, count: {:exact, 1}}

      assert {:error, :invalid_retarget_answer} =
               Targeting.validate_retarget(state, [{:player, :bob} | :junk], %{
                 specs: [spec],
                 controller_id: :alice,
                 source_object_id: 1
               })
    end
  end

  describe "Finding 13: {:copy_of, subj, exc} creates copies for every resolved object" do
    test "creates two copy tokens when subject resolves to two creatures", %{store: store} do
      {state, labels} =
        base_state(store, %{
          "alice" => %{"battlefield" => [%{"b1" => "Bear Cub"}, %{"b2" => "Bear Cub"}]},
          "bob" => %{}
        })

      op =
        {:create_token, :controller,
         {:copy_of, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}]}}, %{}},
         1, %{}}

      ctx = %{controller_id: :alice, source_object_id: labeled_oid(state, labels, "b1")}

      assert {:ok, state2, events} = VM.run(state, op, ctx)
      token_events = Enum.filter(events, &match?(%Events.CreateToken{}, &1))
      assert length(token_events) == 2

      creatures =
        state2.zones.battlefield
        |> Enum.filter(fn oid -> :creature in state2.objects[oid].base.types end)

      assert length(creatures) == 4
    end
  end

  describe "Finding 14: :that_player resolves across prior object-introducing clauses" do
    test "Target opponent discards a card. That player loses 2 life.", %{lib: lib} do
      [norm_ab] =
        Normalizer.normalize(
          "Target opponent discards a card. That player loses 2 life.",
          %{name: "Test Discard", supertypes: []}
        )

      assert {:ok, ab, _meta} = Matcher.match(lib, norm_ab, spell_card?: true)
      assert ab.kind == :spell

      assert {:seq,
              [
                {:discard_cards, {:slot, :t1}, 1},
                {:change_life, :lose, {:slot, :t1}, 2}
              ]} = ab.effect
    end
  end

  describe "Finding 15: ability-kind and grantor filtering in recursive slots" do
    test ":quoted_ability rejects spell effects and keywords", %{lib: lib} do
      assert {:error, {:unsupported_quoted_ability, _}} =
               Slots.parse_value(:quoted_ability, "Draw a card.", %{library: lib})

      assert {:error, {:unsupported_quoted_ability, _}} =
               Slots.parse_value(:quoted_ability, "Flying", %{library: lib})
    end

    test ":granted_ability rejects spell effects", %{lib: lib} do
      assert {:error, {:unsupported_granted_ability, _}} =
               Slots.parse_value(:granted_ability, "Draw a card.", %{library: lib})
    end

    test ":copy_exceptions rejects {GRANTOR} abilities", %{lib: lib} do
      assert {:error, {:invalid_copy_exception_ability, _}} =
               Slots.parse_value(
                 :copy_exceptions,
                 ~s(it has haste and "{1}, {T}, Tap {GRANTOR}: Put a bait counter on {GRANTOR}"),
                 %{library: lib}
               )
    end
  end

  describe "Finding 17: Slots.extract_slots rejects fused, unclosed, and malformed braces" do
    test "rejects fused placeholders, unclosed braces, stray closing braces, and bad mana tokens" do
      assert {:error, {:malformed_slot_placeholder, _}} =
               Slots.extract_slots("Draw {a{SELF}:number} cards.")

      assert {:error, {:malformed_slot_placeholder, _}} =
               Slots.extract_slots("Draw {n:number cards.")

      assert {:error, {:malformed_slot_placeholder, _}} =
               Slots.extract_slots("Draw } cards.")

      assert {:error, {:malformed_slot_placeholder, _}} =
               Slots.extract_slots("Pay {00}.")

      assert {:error, {:malformed_slot_placeholder, _}} =
               Slots.extract_slots("Pay {//}.")

      assert {:error, {:malformed_slot_placeholder, _}} =
               Slots.extract_slots("Pay {W/W}.")

      assert {:ok, [{"n", :number}]} =
               Slots.extract_slots("{SELF} deals {n:number} damage and costs {1}{W/U}.")
    end
  end

  describe "Finding 18: Normalizer preserves self-granting context across multi-quote lists" do
    test "rewrites owning card name to {SELF} in both quotes of a self-granting list" do
      text =
        ~s(Test Beast gains "Test Beast gets +1/+0 until end of turn." and "Test Beast has vigilance.")

      [ab] = Normalizer.normalize(text, %{name: "Test Beast", supertypes: []})

      assert ab.text ==
               ~s({SELF} gains "{SELF} gets +1/+0 until end of turn." and "{SELF} has vigilance.")
    end
  end

  describe "Findings 16 & 19: Loader decoding validation" do
    defp with_temp_templates(overrides, fun) do
      tmp =
        Path.join(System.tmp_dir!(), "preme_loader_test_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp)

      defaults = %{
        "manifest.yaml" => "schema_version: 1\nlibrary_version: \"0.0.1\"\n",
        "keywords.yaml" => "keywords: []\n",
        "subjects.yaml" => "subjects: []\n",
        "prefixes.yaml" => "prefixes: []\n",
        "clauses.yaml" => "clauses: []\n",
        "abilities.yaml" => "abilities: []\n"
      }

      try do
        for {file, content} <- Map.merge(defaults, overrides) do
          File.write!(Path.join(tmp, file), content)
        end

        fun.(tmp)
      after
        File.rm_rf!(tmp)
      end
    end

    test "Finding 16: up_to: false sets min to max (or 1 when max omitted)" do
      yaml = """
      clauses:
        - id: test_cam
          pattern: "Return two creatures."
          ir: ["choose_and_move", "controller", "your_graveyard", ["type", "creature"], "hand", {"max": 2, "up_to": false}]
      """

      with_temp_templates(%{"clauses.yaml" => yaml}, fn dir ->
        assert {:ok, lib} = Loader.load(dir)
        [clause] = lib.clauses

        assert {:choose_and_move, :controller, :your_graveyard, _, :hand, %{max: 2, min: 2}} =
                 clause.ir
      end)
    end

    test "Finding 19.1: non-map clause entry returns error tuple instead of raising BadMapError" do
      yaml = """
      clauses:
        - "not_a_map"
      """

      with_temp_templates(%{"clauses.yaml" => yaml}, fn dir ->
        assert {:error, _} = Loader.load(dir)
      end)
    end

    test "Finding 19.2: flashback grant_ability rejects extra unknown keys" do
      yaml = """
      clauses:
        - id: test_fb
          pattern: "Target card gains flashback."
          ir:
            - "register_effect"
            - "continuous"
            - duration: "until_end_of_turn"
              target: "self"
              modifications:
                - ["layer6", ["grant_ability", {"kind": "flashback", "cost": "card_mana_cost", "extra": 1}]]
      """

      with_temp_templates(%{"clauses.yaml" => yaml}, fn dir ->
        assert {:error, _} = Loader.load(dir)
      end)
    end

    test "Finding 19.3: explicit source_or_recipient: null is rejected" do
      yaml = """
      clauses:
        - id: test_rep
          pattern: "Prevent damage."
          ir:
            - "register_effect"
            - "replacement"
            - duration: "until_end_of_turn"
              affected: "self"
              kind: "prevention"
              pattern: ["damage", {"source_or_recipient": null}]
              modification: "prevent"
      """

      with_temp_templates(%{"clauses.yaml" => yaml}, fn dir ->
        assert {:error, _} = Loader.load(dir)
      end)
    end

    test "Finding 19.4: add_mana and add_mana_choice reject opts that decode to empty map" do
      yaml1 = """
      clauses:
        - id: test_am
          pattern: "Add {G}."
          ir: ["add_mana", "G", 1, {"persist_until_eot": false}]
      """

      yaml2 = """
      clauses:
        - id: test_amc
          pattern: "Add mana."
          ir: ["add_mana_choice", ["G", "U"], 1, {"persist_until_eot": false}]
      """

      with_temp_templates(%{"clauses.yaml" => yaml1}, fn dir ->
        assert {:error, {:empty_add_mana_opts, _}} = Loader.load(dir)
      end)

      with_temp_templates(%{"clauses.yaml" => yaml2}, fn dir ->
        assert {:error, {:empty_add_mana_opts, _}} = Loader.load(dir)
      end)
    end

    test "Finding 19.5: required condition positions reject null" do
      yaml = """
      clauses:
        - id: test_if_nil
          pattern: "Draw a card."
          ir: ["if", null, ["draw_cards", "controller", 1], null]
      """

      with_temp_templates(%{"clauses.yaml" => yaml}, fn dir ->
        assert {:error, {:invalid_cond_ir, nil}} = Loader.load(dir)
      end)
    end

    test "Finding 19.6: continuous register_effect player filter supports all" do
      yaml = """
      clauses:
        - id: test_all_players
          pattern: "Players can't gain life."
          ir:
            - "register_effect"
            - "continuous"
            - duration: "until_end_of_turn"
              filter: ["player", "all"]
              modifications:
                - ["rule", "cant_gain_life"]
      """

      with_temp_templates(%{"clauses.yaml" => yaml}, fn dir ->
        assert {:ok, lib} = Loader.load(dir)
        [clause] = lib.clauses

        assert {:register_effect, :continuous, %{filter: {:player, :all}}} = clause.ir
      end)
    end
  end

  describe "Finding 20: Slots validation fixes" do
    test "rejects duplicate subtypes in :spell_cost_filter" do
      assert {:error, {:invalid_spell_cost_filter, _}} =
               Slots.parse_value(:spell_cost_filter, "Elf spells and Elf spells", %{})

      assert {:ok, {:or, [{:subtype, "Elf"}, {:subtype, "Goblin"}]}} =
               Slots.parse_value(:spell_cost_filter, "Elf spells and Goblin spells", %{})
    end

    test "rejects leading zeros in numeric slots while allowing 0" do
      assert {:error, {:invalid_pt_mod, _}} = Slots.parse_value(:pt_mod, "+01/+0", %{})
      assert {:ok, {0, 1}} = Slots.parse_value(:pt_mod, "+0/+1", %{})

      assert {:error, {:invalid_pt_set, _}} = Slots.parse_value(:pt_set, "01/02", %{})
      assert {:ok, {0, 2}} = Slots.parse_value(:pt_set, "0/2", %{})

      assert {:error, {:invalid_type_phrase, _}} =
               Slots.parse_value(:type_phrase, "a 01/01 creature", %{})

      assert {:ok, %{pt: {0, 1}}} = Slots.parse_value(:type_phrase, "a 0/1 creature", %{})

      assert {:error, {:invalid_creature_token_spec, _}} =
               Slots.parse_value(:creature_token_spec, "01/1 white Soldier", %{})

      assert {:ok, %{power: 0, toughness: 1}} =
               Slots.parse_value(:creature_token_spec, "0/1 white Soldier", %{})

      assert {:error, {:invalid_permanent_trigger_filter, _}} =
               Slots.parse_value(
                 :permanent_trigger_filter,
                 "a creature you control with power 02 or greater",
                 %{}
               )

      assert {:ok, _} =
               Slots.parse_value(
                 :permanent_trigger_filter,
                 "a creature you control with power 0 or greater",
                 %{}
               )
    end

    test "requires comma after nontoken only before non-subtype" do
      assert {:error, {:invalid_permanent_trigger_filter, _}} =
               Slots.parse_value(
                 :permanent_trigger_filter,
                 "a nontoken, creature you control",
                 %{}
               )

      assert {:ok, _} =
               Slots.parse_value(
                 :permanent_trigger_filter,
                 "a nontoken, non-Elf creature you control",
                 %{}
               )
    end

    test "extract_slot_ctx handles %{subjects: subs} without :keywords key", %{lib: lib} do
      assert {:ok, _} =
               Slots.parse_value(:player_subject, "you", %{subjects: lib.subjects_by_domain})
    end
  end
end
