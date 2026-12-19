defmodule Preme.BatchJPlumbingTest do
  use ExUnit.Case, async: true

  alias Preme.CardLoader
  alias Preme.CardPool
  alias Preme.IR.Validator
  alias Preme.ModeSpec
  alias Preme.Subtypes
  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.Templates.DryRun
  alias Preme.Templates.Loader
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Slots

  setup_all do
    {:ok, lib} = Templates.load()
    %{lib: lib}
  end

  defp with_fixture_lib(yaml_str, fun) do
    path =
      Path.join(
        System.tmp_dir!(),
        "preme_batch_j_fixture_#{System.unique_integer([:positive])}.yaml"
      )

    File.write!(path, yaml_str)

    try do
      {:ok, loaded} = Loader.load_with_additions(Templates.default_dir(), path)
      fun.(loaded.merged)
    after
      File.rm(path)
    end
  end

  defp compile_text(
         lib,
         text,
         card_meta \\ %{name: "Test Card", supertypes: [], types: [:creature]}
       ) do
    spell? = :instant in card_meta.types or :sorcery in card_meta.types
    [norm] = Normalizer.normalize(text, card_meta)
    Matcher.match(lib, norm, spell_card?: spell?)
  end

  describe "Slots plumbing (#3, #6, #15, #17, #24, #29, #31, #38, #39)" do
    test "Block #3: creature_token_spec supports extra types with CR 205.3d subtype correlation" do
      assert {:ok, spec} =
               Slots.parse_value(
                 :creature_token_spec,
                 "1/1 colorless Thopter artifact",
                 %{}
               )

      assert spec == %{
               power: 1,
               toughness: 1,
               colors: [],
               types: [:artifact, :creature],
               subtypes: ["Thopter"]
             }

      assert {:ok, land_spec} =
               Slots.parse_value(
                 :creature_token_spec,
                 "3/3 green Forest Tentacle land",
                 %{}
               )

      assert land_spec.types == [:land, :creature]
      assert land_spec.subtypes == ["Forest", "Tentacle"]

      assert {:ok, ench_spec} =
               Slots.parse_value(
                 :creature_token_spec,
                 "2/2 blue Bird enchantment",
                 %{}
               )

      assert ench_spec.types == [:enchantment, :creature]
      assert ench_spec.subtypes == ["Bird"]

      # Uncorrelated subtype rejected (CR 205.3d): Forest without land type
      assert {:error, _} =
               Slots.parse_value(
                 :creature_token_spec,
                 "2/2 green Forest",
                 %{}
               )
    end

    test "Blocks #6 and #29: general sacrifice, tap_objects, and 'Sacrifice {SELF} and ...' costs" do
      assert {:ok,
              [{:sacrifice, {:and, [:permanent, {:type, :artifact}, {:controller, :you}]}, 1}]} =
               Slots.parse_value(:cost_list, "Sacrifice an artifact", %{})

      # Leading "another" applies across "creature or artifact":
      assert {:ok,
              [
                {:sacrifice,
                 {:and,
                  [
                    :permanent,
                    {:or, [{:type, :creature}, {:type, :artifact}]},
                    :other,
                    {:controller, :you}
                  ]}, 1}
              ]} = Slots.parse_value(:cost_list, "Sacrifice another creature or artifact", %{})

      assert {:ok,
              [
                {:sacrifice, :self},
                {:sacrifice, {:and, [:permanent, {:type, :land}, {:controller, :you}]}, 1}
              ]} =
               Slots.parse_value(:cost_list, "Sacrifice {SELF} and a land", %{})

      assert {:ok,
              [
                {:tap_objects,
                 {:and, [:permanent, {:subtype, "Rogue"}, :other, {:controller, :you}]}, 1}
              ]} =
               Slots.parse_value(:cost_list, "Tap another untapped Rogue you control", %{})

      assert {:ok,
              [{:tap_objects, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, 4}]} =
               Slots.parse_value(:cost_list, "Tap four untapped creatures you control", %{})
    end

    test "Block #15: :planeswalker_subtype slot accepts all 87 CR 205.3j types and rejects others" do
      assert length(Subtypes.all_planeswalker_subtypes()) == 87
      assert {:ok, "Ajani"} = Slots.parse_value(:planeswalker_subtype, "Ajani", %{})
      assert {:ok, "Teferi"} = Slots.parse_value(:planeswalker_subtype, "Teferi", %{})
      assert {:error, _} = Slots.parse_value(:planeswalker_subtype, "Goblin", %{})
      assert {:error, _} = Slots.parse_value(:planeswalker_subtype, "NotAPW", %{})
    end

    test "Block #17: nonstandard P/T counters require matching signs and reject zero & mixed signs (Reviewer Finding #6 & Review Finding #1)" do
      assert {:ok, "+1/+0"} = Slots.parse_value(:counter_kind, "+1/+0", %{})
      assert {:ok, "+0/+1"} = Slots.parse_value(:counter_kind, "+0/+1", %{})
      assert {:ok, "-0/-1"} = Slots.parse_value(:counter_kind, "-0/-1", %{})
      assert {:ok, "+2/+2"} = Slots.parse_value(:counter_kind, "+2/+2", %{})
      assert {:ok, "-2/-2"} = Slots.parse_value(:counter_kind, "-2/-2", %{})
      assert {:ok, "-1/-1"} = Slots.parse_value(:counter_kind, "-1/-1", %{})

      for bad <- ["+0/+0", "-0/-0", "+0/-1", "-0/+1", "+1/-1", "-1/+1"] do
        assert {:error, _} = Slots.parse_value(:counter_kind, bad, %{}),
               "expected #{inspect(bad)} to be rejected"
      end

      # Verify compiled {c:counter_kind} slot regex + Matcher end-to-end (Review Finding #1):
      assert {:ok, compiled} =
               Slots.compile_pattern("Put a {c:counter_kind} counter on {SELF}.", %{})

      assert Regex.run(compiled.regex, "Put a +1/+0 counter on {SELF}.") != nil
      assert Regex.run(compiled.regex, "Put a -0/-1 counter on {SELF}.") != nil

      yaml = """
      clauses:
        - id: test_put_pt_counter_self
          pattern: "Put a {c:counter_kind} counter on {SELF} for test."
          ir: ["modify_counters", "add", "self", "$c", 1]
      """

      with_fixture_lib(yaml, fn lib ->
        assert {:ok, %{effect: {:modify_counters, :add, :self, "+1/+0", 1}}, _} =
                 compile_text(lib, "Put a +1/+0 counter on {SELF} for test.", %{
                   name: "Test",
                   supertypes: [],
                   types: [:sorcery]
                 })

        assert {:ok, %{effect: {:modify_counters, :add, :self, "-0/-1", 1}}, _} =
                 compile_text(lib, "Put a -0/-1 counter on {SELF} for test.", %{
                   name: "Test",
                   supertypes: [],
                   types: [:sorcery]
                 })

        assert {:ok, %{effect: {:modify_counters, :add, :self, "-1/-1", 1}}, _} =
                 compile_text(lib, "Put a -1/-1 counter on {SELF} for test.", %{
                   name: "Test",
                   supertypes: [],
                   types: [:sorcery]
                 })

        assert :nomatch =
                 compile_text(lib, "Put a +0/-1 counter on {SELF} for test.", %{
                   name: "Test",
                   supertypes: [],
                   types: [:sorcery]
                 })
      end)
    end

    test "Block #24: bounded comma in proper token name" do
      assert {:ok, "Sami, Ship's Engineer"} =
               Slots.parse_value(:proper_name, "Sami, Ship's Engineer", %{})

      # Rejects unbounded double comma:
      assert {:error, _} = Slots.parse_value(:proper_name, "A, B, C", %{})
    end

    test "Block #31: extended :unless_action slot parses plural discard & sacrifice actions" do
      assert {:ok, %{option: :sacrifice, kind: :sacrifice, count: 2}} =
               Slots.parse_value(:unless_action, "sacrifices two creatures of their choice", %{})

      assert {:ok, %{option: :discard, kind: :discard, count: 2}} =
               Slots.parse_value(:unless_action, "discards two cards", %{})
    end

    test "Blocks #38 and #39: granted loyalty abilities (incl. bracketed) and token CDA/Equip abilities",
         %{lib: lib} do
      ctx = %{library: lib}

      assert {:ok, %{kind: :activated, cost: [loyalty: 1]}} =
               Slots.parse_value(:granted_ability, "[+1]: You gain 1 life.", ctx)

      assert {:ok, %{kind: :activated, cost: [loyalty: -2]}} =
               Slots.parse_value(:granted_ability, "[-2]: Draw a card.", ctx)

      assert {:ok, [%{kind: :activated, equip?: true}]} =
               Slots.parse_value(:token_ability, "Equip {2}", ctx)

      assert {:ok, [%{kind: :static, modifications: [{:layer7a, {:set_pt_cda, _}}]}]} =
               Slots.parse_value(
                 :token_ability,
                 "{SELF}'s power and toughness are each equal to the number of creatures you control.",
                 ctx
               )
    end
  end

  describe "Matcher plumbing (#5, #11, #21, #28, #32, #33, #35, #44, #45, #46)" do
    test "Blocks #5 and #21: multi-sentence activation restrictions and 'no more than N times each turn'",
         %{lib: lib} do
      assert {:ok, ab, _} =
               compile_text(
                 lib,
                 "{R}: {SELF} gets +1/+0 until end of turn. Activate no more than twice each turn."
               )

      assert ab.max_per_turn == 2

      assert {:ok, ab2, _} =
               compile_text(
                 lib,
                 "{T}: Draw a card. Activate only as a sorcery and only once each turn."
               )

      assert ab2.timing == :sorcery
      assert ab2.max_per_turn == 1

      assert {:ok, ab3, _} =
               compile_text(
                 lib,
                 "{T}: Add {G}. Activate only if you control a Swamp or a Mountain."
               )

      assert {:or, _} = ab3.activation_condition
    end

    test "Block #11: typed single-object anaphora resolves unambiguous noun" do
      yaml = """
      subjects:
        - id: test_subj_that_artifact
          domain: object
          pattern: "that artifact"
          ir: ["anaphoric", "that_artifact"]
      """

      with_fixture_lib(yaml, fn lib ->
        assert {:ok, ab, _} =
                 compile_text(lib, "Destroy target artifact. Tap that artifact.", %{
                   name: "Test Spell",
                   supertypes: [],
                   types: [:sorcery]
                 })

        assert {:seq, [{:destroy, {:slot, :t1}}, {:tap, {:slot, :t1}}]} = ab.effect
      end)
    end

    test "Block #28: semicolon-separated keyword lines split cleanly", %{lib: lib} do
      assert {:ok, %{kind: :keyword, keywords: [:flying, :trample]}, _} =
               compile_text(lib, "Flying; trample")
    end

    test "Block #32: self-reference intervening-if condition enables 'it' -> :self anaphora" do
      yaml = """
      prefixes:
        - id: test_upkeep_if_self_tapped
          kind: "triggered"
          pattern: "At the beginning of your upkeep, if {SELF} is tapped, "
          envelope:
            kind: "triggered"
            event: ["step_begins", "upkeep"]
            filter: "controller"
            condition: ["matches", "self", "tapped"]
      """

      with_fixture_lib(yaml, fn lib ->
        assert {:ok, ab, _} =
                 compile_text(
                   lib,
                   "At the beginning of your upkeep, if {SELF} is tapped, untap it."
                 )

        assert ab.condition == {:matches, :self, :tapped}
        assert ab.effect == {:untap, :self}
      end)
    end

    test "Block #33: anaphoric attached_to_slot in objects_in battlefield filter" do
      yaml = """
      subjects:
        - id: test_subj_all_auras_attached_to_it
          domain: mass_object
          pattern: "all Auras attached to it"
          ir: ["objects_in", "battlefield", ["and", ["permanent", ["subtype", "Aura"], ["attached_to_anaphoric", "it"]]]]
      clauses:
        - id: test_attached_anaphora
          pattern: "Destroy {t:object_subject} and {auras:mass_object_subject}."
          ir: ["seq", [["destroy", "$t"], ["destroy", "$auras"]]]
      """

      with_fixture_lib(yaml, fn lib ->
        assert {:ok, ab, _} =
                 compile_text(lib, "Destroy target creature and all Auras attached to it.", %{
                   name: "Test Spell",
                   supertypes: [],
                   types: [:sorcery]
                 })

        assert {:seq,
                [
                  {:destroy, {:slot, :t1}},
                  {:destroy,
                   {:objects_in, :battlefield,
                    {:and, [:permanent, {:subtype, "Aura"}, {:attached_to_slot, :t1}]}}}
                ]} = ab.effect
      end)
    end

    test "Block #35: 'you may sacrifice {SELF}. If you do,' header", %{lib: lib} do
      assert {:ok, ab, _} =
               compile_text(
                 lib,
                 "At the beginning of your upkeep, you may sacrifice {SELF}. If you do, draw a card."
               )

      assert {:may_pay_cost, :controller, [{:sacrifice, :self, 1}],
              %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}} = ab.effect
    end

    test "Block #44: 'Whenever {SELF} or another creature you control enters' trigger filter",
         %{lib: lib} do
      assert {:ok, ab, _} =
               compile_text(
                 lib,
                 "Whenever {SELF} or another creature you control enters, that creature fights target creature an opponent controls."
               )

      assert {:predicate,
              {:or,
               [:self, {:and, [:other, :permanent, {:type, :creature}, {:controller, :you}]}]}} =
               ab.filter
    end

    test "Block #45: hexproof from monocolored/multicolored/colorless/colored", %{lib: lib} do
      for phrase <- [
            "Hexproof from monocolored",
            "Hexproof from multicolored",
            "Hexproof from colorless",
            "Hexproof from colored"
          ] do
        assert {:ok, %{kind: :keyword, keywords: [{:hexproof_from, pred}]}, _} =
                 compile_text(lib, phrase)

        assert :ok = Validator.validate_keyword({:hexproof_from, pred})
      end
    end

    test "Block #46: repeat-mode headers",
         %{lib: lib} do
      text = """
      Choose two. You may choose the same mode more than once.
      • Draw a card.
      • You gain 2 life.
      • Destroy target artifact.
      """

      assert {:ok, ab, _} =
               compile_text(lib, text, %{
                 name: "Test Confluence",
                 supertypes: [],
                 types: [:sorcery]
               })

      assert ab.mode_count == 2
      assert ab.allow_repeat_modes? == true
    end
  end

  describe "Loader & Validator plumbing" do
    test "fixture YAML templates compile and validate all Loader/Validator Batch J blocks" do
      yaml = """
      prefixes:
        - id: test_prefix_leaves_bf
          kind: "triggered"
          pattern: "When {SELF} leaves the battlefield, "
          envelope:
            kind: "triggered"
            event: "leaves_battlefield"
            filter: "self"
        - id: test_prefix_source_ctrl
          kind: "triggered"
          pattern: "Whenever {SELF} becomes the target of a spell or ability an opponent controls for test, "
          envelope:
            kind: "triggered"
            event: "becomes_targeted"
            filter: "self"
            source_controller: "opponent"
        - id: test_prefix_tap_literal
          kind: "activated"
          pattern: "{T}, Tap an untapped {p:permanent_subtype} you control for test: "
          envelope:
            kind: "activated"
            cost: ["tap", ["tap_objects", ["and", ["permanent", ["subtype", "$p"], ["controller", "you"]]], 1]]
        - id: test_prefix_nth_draw_opp
          kind: "triggered"
          pattern: "Whenever an opponent draws their second card each turn, "
          envelope:
            kind: "triggered"
            event: ["nth_card_drawn", 2]
            filter: "opponent"
      abilities:
        - id: test_add_cost_direct
          kind: "additional_cost"
          pattern: "As an additional cost to cast {SELF}, sacrifice a creature for test."
          ir:
            kind: "additional_cost"
            cost: [["sacrifice", ["and", ["permanent", ["type", "creature"]]], 1]]
        - id: test_add_cost_choice
          kind: "additional_cost"
          pattern: "As an additional cost to cast {SELF}, sacrifice an artifact or discard a card for test."
          ir:
            kind: "additional_cost"
            choice:
              - cost: [["sacrifice", ["and", ["permanent", ["type", "artifact"]]], 1]]
                id: "sacrifice"
              - cost: [["discard", "card", 1]]
                id: "discard"
        - id: test_static_layer4_5_6_7b
          kind: "static"
          pattern: "Enchanted creature is a colorless 1/1 Coward with ward {w:cost_list} and loses all abilities."
          ir:
            kind: "static"
            filter: ["and", ["attached", ["type", "creature"]]]
            modifications:
              - ["layer4", ["type_change", {"card_types": "keep", "subtypes": ["set", ["Coward"]]}]]
              - ["layer5", ["set_colors", []]]
              - ["layer6", "lose_all_abilities"]
              - ["layer6", ["grant_keyword", ["ward", "$w"]]]
              - ["layer7b", ["set_base_pt", [1, 1]]]
        - id: test_move_from_hand
          kind: "activated"
          pattern: "{c:cost_list}: Put {SELF} from your hand onto the battlefield."
          ir:
            kind: "activated"
            cost: "$c"
            effect: ["move_zone", "self", "battlefield", {"from": "hand"}]
      clauses:
        - id: test_look_top_mandatory
          pattern: "Look at the top three cards of your library, reveal them, put them into your hand."
          ir: ["look_top_and_pick", "controller", 3, "any", {"max": 3, "up_to": false, "reveal_all": true, "destination": "hand", "rest_destination": "bottom_random"}]
        - id: test_copy_literal_exc
          pattern: "Create a token that's a copy of {SELF}, except it's a Spirit with flying."
          ir: ["create_token", "controller", ["copy_of", "self", {"add_subtypes": ["Spirit"], "add_keywords": ["flying"]}], 1]
        - id: test_noncreature_token
          pattern: 'Create Blade, a legendary colorless Equipment artifact token with "{ab:token_ability}".'
          ir:
            - "create_token"
            - "controller"
            - - "custom_named_with_abilities"
              - "Blade"
              - ["legendary"]
              - {"colors": [], "types": ["artifact"], "subtypes": ["Equipment"]}
              - []
              - "$ab"
            - 1
        - id: test_layer2_subj
          pattern: "{who:player_singular_subject} gains control of {SELF} permanently."
          ir: ["register_effect", "continuous", {"duration": "permanent", "target": "self", "modifications": [["layer2", ["set_controller", "$who"]]]}]
        - id: test_repeatable_delayed
          pattern: "Whenever you cast a spell this turn for test, {body:delayed_body}"
          ir: ["create_delayed_trigger", {"event": "cast_spell", "filter": "spell", "expires": "end_of_turn", "once": false, "body": "$body"}]
        - id: test_sum_neg_count_opp
          pattern: "You lose life equal to your opponents and {SELF} gets -X/+0 where X is total creature power."
          ir:
            - "seq"
            - - ["change_life", "lose", "controller", ["count", "each_opponent"]]
              - ["register_effect", "continuous", {"duration": "until_end_of_turn", "target": "self", "modifications": [["layer7c", ["modify_pt", [["neg", ["sum_stat", "power", ["objects_in", "battlefield", ["and", ["permanent", ["type", "creature"], ["controller", "you"]]]]]], 0]]]]}]
        - id: test_sacrifice_by_clause
          pattern: "Its controller sacrifices {SELF}."
          ir: ["sacrifice_by", ["controller_of", "self"], "self"]
        - id: test_same_name_exile
          pattern: "Exile all permanents with the same name as that permanent."
          ir: ["move_zone", ["objects_in", "battlefield", ["and", ["permanent", ["same_name_as", "triggering_object"]]]], "exile", {}]
      """

      with_fixture_lib(yaml, fn lib ->
        # #4 leaves_battlefield + #47 sacrifice_by (controller of source, not ability controller)
        assert {:ok, ab, _} =
                 compile_text(
                   lib,
                   "When {SELF} leaves the battlefield, its controller sacrifices {SELF}."
                 )

        assert ab.event == :leaves_battlefield
        assert ab.effect == {:sacrifice_by, {:controller_of, :self}, :self}

        # #14 source_controller: :opponent on :becomes_targeted
        assert {:ok, ab_sc, _} =
                 compile_text(
                   lib,
                   "Whenever {SELF} becomes the target of a spell or ability an opponent controls for test, draw a card."
                 )

        assert ab_sc.event == :becomes_targeted
        assert ab_sc.filter == :self
        assert ab_sc.source_controller == :opponent
        assert :ok = Validator.validate_ability(ab_sc)

        # #7 look_top_and_pick up_to: false
        assert {:ok, ab_look, _} =
                 compile_text(
                   lib,
                   "Look at the top three cards of your library, reveal them, put them into your hand.",
                   %{name: "Test", supertypes: [], types: [:sorcery]}
                 )

        assert {:look_top_and_pick, :controller, 3, :any, %{up_to?: false, reveal_all?: true}} =
                 ab_look.effect

        # #10 additional_cost direct & choice
        assert {:ok, %{kind: :additional_cost, cost: [{:sacrifice, _, 1}]}, _} =
                 compile_text(
                   lib,
                   "As an additional cost to cast {SELF}, sacrifice a creature for test.",
                   %{
                     name: "Test",
                     supertypes: [],
                     types: [:sorcery]
                   }
                 )

        assert {:ok, %{kind: :additional_cost, choice: [%{id: :sacrifice}, %{id: :discard}]}, _} =
                 compile_text(
                   lib,
                   "As an additional cost to cast {SELF}, sacrifice an artifact or discard a card for test.",
                   %{name: "Test", supertypes: [], types: [:sorcery]}
                 )

        # #9 {T} literal brace paired with non-cost_list slot, with full matching cost IR
        assert {:ok,
                %{
                  kind: :activated,
                  cost: [
                    :tap,
                    {:tap_objects, {:and, [:permanent, {:subtype, "Elf"}, {:controller, :you}]},
                     1}
                  ]
                } = ab_tap_lit, _} =
                 compile_text(lib, "{T}, Tap an untapped Elf you control for test: Draw a card.")

        assert :ok = Validator.validate_ability(ab_tap_lit)

        # #13, #19, #22, #25, #36, #37 (layer4/5/6 param keyword/7b + :attached)
        assert {:ok, ab_static, _} =
                 compile_text(
                   lib,
                   "Enchanted creature is a colorless 1/1 Coward with ward {2} and loses all abilities.",
                   %{name: "Test Aura", supertypes: [], types: [:enchantment], subtypes: ["Aura"]}
                 )

        assert length(ab_static.modifications) == 5

        # #12 / #23 noncreature custom_named_with_abilities token (power: nil, toughness: nil, equip?: true)
        assert {:ok, ab_tok, _} =
                 compile_text(
                   lib,
                   "Create Blade, a legendary colorless Equipment artifact token with \"Equip {2}\".",
                   %{name: "Test", supertypes: [], types: [:sorcery]}
                 )

        assert {:create_token, :controller,
                {:custom,
                 %{
                   name: "Blade",
                   supertypes: [:legendary],
                   power: nil,
                   toughness: nil,
                   types: [:artifact],
                   subtypes: ["Equipment"],
                   abilities: [%{equip?: true}]
                 }, []}, 1} = ab_tok.effect

        # #14 copy_of literal exceptions
        assert {:ok, ab_copy, _} =
                 compile_text(
                   lib,
                   "Create a token that's a copy of {SELF}, except it's a Spirit with flying.",
                   %{name: "Test", supertypes: [], types: [:sorcery]}
                 )

        assert {:create_token, :controller,
                {:copy_of, :self, %{add_subtypes: ["Spirit"], add_keywords: [:flying]}}, 1} =
                 ab_copy.effect

        # #18 layer2 set_controller subject
        assert {:ok, ab_ctrl, _} =
                 compile_text(lib, "Target opponent gains control of {SELF} permanently.", %{
                   name: "Test",
                   supertypes: [],
                   types: [:sorcery]
                 })

        assert {:register_effect, :continuous,
                %{modifications: [{:layer2, {:set_controller, {:slot, :t1}}}]}} = ab_ctrl.effect

        # #19 repeatable delayed trigger once?: false
        assert {:ok, ab_del, _} =
                 compile_text(
                   lib,
                   "Whenever you cast a spell this turn for test, draw a card.",
                   %{
                     name: "Test",
                     supertypes: [],
                     types: [:sorcery]
                   }
                 )

        assert {:create_delayed_trigger, %{once?: false}} = ab_del.effect

        # #22, #26, #36 count(each_opponent) + neg + sum_stat
        assert {:ok, ab_vals, _} =
                 compile_text(
                   lib,
                   "You lose life equal to your opponents and {SELF} gets -X/+0 where X is total creature power.",
                   %{name: "Test", supertypes: [], types: [:sorcery]}
                 )

        assert {:seq, [{:change_life, :lose, :controller, {:count, :each_opponent}}, _]} =
                 ab_vals.effect

        # #43 nth_card_drawn opponent
        assert {:ok, ab_nth, _} =
                 compile_text(
                   lib,
                   "Whenever an opponent draws their second card each turn, draw a card."
                 )

        assert ab_nth.event == {:nth_card_drawn, 2}
        assert ab_nth.filter == :opponent

        # #48 move_zone from: :hand
        assert {:ok, ab_hand, _} =
                 compile_text(lib, "{4}: Put {SELF} from your hand onto the battlefield.")

        assert {:move_zone, :self, :battlefield, %{from: :hand}} = ab_hand.effect

        # #49 same_name_as triggering_object
        assert {:ok, ab_same, _} =
                 compile_text(
                   lib,
                   "When {SELF} leaves the battlefield, exile all permanents with the same name as that permanent."
                 )

        assert {:move_zone,
                {:objects_in, :battlefield,
                 {:and, [:permanent, {:same_name_as, :triggering_object}]}}, :exile, %{}} =
                 ab_same.effect
      end)
    end

    test "Bounded rejections: Validator enforces CR guards across Blocks #7, #12/#23, #17, #30, #34, #41, #48" do
      # #7: hidden-filtered look_top_and_pick with up_to?: false rejected
      assert {:error, {:invalid_mandatory_hidden_look_pick, _, _}} =
               Validator.validate_ability(%{
                 kind: :spell,
                 targets: [],
                 effect:
                   {:look_top_and_pick, :controller, 3, {:type, :creature},
                    %{
                      max: 1,
                      up_to?: false,
                      reveal?: true,
                      reveal_all?: false,
                      destination: :hand,
                      rest_destination: :bottom_random
                    }}
               })

      # #12/#23: creature or Vehicle token with nil power/toughness rejected (CR 208.3)
      assert {:error, {:invalid_token_pt, {nil, nil}, _}} =
               Validator.validate_ability(%{
                 kind: :spell,
                 targets: [],
                 effect:
                   {:create_token, :controller,
                    {:custom,
                     %{
                       power: nil,
                       toughness: nil,
                       colors: [],
                       types: [:creature],
                       subtypes: ["Goblin"]
                     }, []}, 1}
               })

      assert {:error, {:invalid_token_pt, {nil, nil}, _}} =
               Validator.validate_ability(%{
                 kind: :spell,
                 targets: [],
                 effect:
                   {:create_token, :controller,
                    {:custom,
                     %{
                       power: nil,
                       toughness: nil,
                       colors: [],
                       types: [:artifact],
                       subtypes: ["Vehicle"]
                     }, []}, 1}
               })

      # #17: nonstandard P/T counter rejected on player counters
      assert {:error, {:unsupported_counter_kind, "+1/+0", _}} =
               Validator.validate_ability(%{
                 kind: :spell,
                 targets: [],
                 effect: {:modify_player_counters, :add, :controller, "+1/+0", 1}
               })

      # #30: :sacrificed_cost_object allowed in spell effect, rejected in non-sacrifice abilities and spell targets
      assert :ok =
               Validator.validate_ability(%{
                 kind: :spell,
                 targets: [],
                 effect:
                   {:draw_cards, :controller, {:object_stat, :power, :sacrificed_cost_object}}
               })

      assert {:error, {:sacrificed_cost_object_without_sacrifice_cost, _}} =
               Validator.validate_ability(%{
                 kind: :activated,
                 cost: [:tap],
                 targets: [],
                 effect:
                   {:draw_cards, :controller, {:object_stat, :power, :sacrificed_cost_object}},
                 source_zones: [:battlefield]
               })

      assert {:error, {:sacrificed_cost_object_without_sacrifice_cost, _}} =
               Validator.validate_ability(%{
                 kind: :triggered,
                 event: :enters_battlefield,
                 filter: :self,
                 condition: nil,
                 targets: [],
                 effect:
                   {:draw_cards, :controller, {:object_stat, :power, :sacrificed_cost_object}},
                 source_zones: [:battlefield]
               })

      assert {:error, {:unsupported_predicate, {:same_object, :sacrificed_cost_object}, _}} =
               Validator.validate_ability(%{
                 kind: :spell,
                 targets: [
                   %TargetSpec{
                     id: :t1,
                     filter: {:same_object, :sacrificed_cost_object},
                     count: 1
                   }
                 ],
                 effect: {:destroy, {:slot, :t1}}
               })

      # #41: :triggering_object with object target slot rejected when trigger filter is :self
      assert {:error, {:invalid_triggering_object_context, _}} =
               Validator.validate_ability(%{
                 kind: :triggered,
                 event: :enters_battlefield,
                 filter: :self,
                 condition: nil,
                 targets: [%TargetSpec{id: :t1, filter: {:type, :creature}, count: 1}],
                 effect: {:fight, :triggering_object, {:slot, :t1}},
                 source_zones: [:battlefield]
               })

      # #48: move_zone from: :library rejected (only :graveyard, :exile, :hand, :battlefield)
      assert {:error, {:invalid_move_zone_from, :library, _}} =
               Validator.validate_ability(%{
                 kind: :activated,
                 cost: [:tap],
                 targets: [],
                 effect: {:move_zone, :self, :battlefield, %{from: :library}},
                 source_zones: [:battlefield]
               })

      # Review Finding #4: tracked_var delayed trigger rejects non-boolean once?
      assert {:error, {:invalid_delayed_trigger_once, :yes, _}} =
               Validator.validate_ability(%{
                 kind: :spell,
                 targets: [],
                 effect:
                   {:let, :moved, {:move_zone, :self, :exile, %{}},
                    {:create_delayed_trigger,
                     %{
                       event: {:step_begins, :end_step},
                       tracked_var: :moved,
                       expires: :end_of_turn,
                       once?: :yes,
                       body: %{targets: [], effect: {:draw_cards, :controller, 1}}
                     }}}
               })
    end

    test "CardLoader.sacrificed_cost_object_covered?/1 ignores nested abilities and checks :flashback & :cast_permission (Review Finding #5)" do
      nested_token_ab = %{
        kind: :activated,
        cost: [{:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1}],
        targets: [],
        effect: {:draw_cards, :controller, {:object_stat, :power, :sacrificed_cost_object}},
        source_zones: [:battlefield]
      }

      spell_creating_token = %{
        kind: :spell,
        targets: [],
        effect:
          {:create_token, :controller,
           {:custom,
            %{
              power: 1,
              toughness: 1,
              colors: [],
              types: [:creature],
              subtypes: ["Servo"],
              abilities: [nested_token_ab]
            }, []}, 1}
      }

      # Nested token ability's own :sacrificed_cost_object must not reject the enclosing spell:
      assert CardLoader.sacrificed_cost_object_covered?([spell_creating_token])

      spell_using_sac_obj = %{
        kind: :spell,
        targets: [],
        effect: {:draw_cards, :controller, {:object_stat, :power, :sacrificed_cost_object}}
      }

      # Uncovered spell directly referencing :sacrificed_cost_object is rejected:
      refute CardLoader.sacrificed_cost_object_covered?([spell_using_sac_obj])

      # Covered by :flashback sacrifice cost:
      flashback_sac = %{
        kind: :flashback,
        cost: [{:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1}]
      }

      assert CardLoader.sacrificed_cost_object_covered?([spell_using_sac_obj, flashback_sac])

      # Covered by :cast_permission additional_cost sacrifice:
      cast_perm_sac = %{
        kind: :cast_permission,
        from: :your_graveyard,
        additional_cost: [{:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1}]
      }

      assert CardLoader.sacrificed_cost_object_covered?([spell_using_sac_obj, cast_perm_sac])
    end
  end

  describe "Audit F2: modal & card-level target slot budget" do
    test "validate_ability rejects phantom modal target fields and enforces TargetSpec.slot_ids/0 for repeated modes" do
      max_slots = length(TargetSpec.slot_ids())
      t1 = %TargetSpec{id: :t1, filter: {:type, :creature}, count: 1}
      t2 = %TargetSpec{id: :t2, filter: {:type, :creature}, count: 1}

      one_target_mode = %ModeSpec{
        id: 1,
        label: "Destroy target creature.",
        targets: [t1],
        effect: {:destroy, {:slot, :t1}}
      }

      two_target_mode = %ModeSpec{
        id: 2,
        label: "Fight.",
        targets: [t1, t2],
        effect: {:fight, {:slot, :t1}, {:slot, :t2}}
      }

      # Phantom target/aura fields that Stack does not execute must be rejected.
      assert {:error, {:unsupported_modal_target_fields, [:prefix_targets], _}} =
               Validator.validate_ability(%{
                 kind: :spell,
                 prefix_targets: [t1],
                 modes: [one_target_mode, %{one_target_mode | id: 2}],
                 mode_count: 2,
                 allow_repeat_modes?: true
               })

      assert {:error, {:unsupported_modal_target_fields, [:suffix_targets], _}} =
               Validator.validate_ability(%{
                 kind: :spell,
                 suffix_targets: [t1],
                 modes: [one_target_mode, two_target_mode],
                 mode_count: 1
               })

      assert {:error, {:unsupported_modal_target_fields, [:targets], _}} =
               Validator.validate_ability(%{
                 kind: :spell,
                 targets: [t1],
                 modes: [one_target_mode, two_target_mode],
                 mode_count: 1
               })

      assert {:error, {:unsupported_modal_target_fields, [:aura?], _}} =
               Validator.validate_ability(%{
                 kind: :spell,
                 aura?: true,
                 modes: [one_target_mode, two_target_mode],
                 mode_count: 1
               })

      # Real repeated-mode target budget against TargetSpec.slot_ids/0:
      # 5 * 1 repeated mode targets = 5 > max_slots
      assert {:error, {:too_many_modal_targets, 5, _}} =
               Validator.validate_ability(%{
                 kind: :spell,
                 modes: [one_target_mode, %{one_target_mode | id: 2}],
                 mode_count: max_slots + 1,
                 allow_repeat_modes?: true
               })

      # 3 * 2 repeated mode targets = 6 > max_slots
      assert {:error, {:too_many_modal_targets, 6, _}} =
               Validator.validate_ability(%{
                 kind: :spell,
                 modes: [one_target_mode, two_target_mode],
                 mode_count: 3,
                 allow_repeat_modes?: true
               })

      # Within budget (max_slots * 1 = 4 <= max_slots) passes
      assert :ok =
               Validator.validate_ability(%{
                 kind: :spell,
                 modes: [one_target_mode, %{one_target_mode | id: 2}],
                 mode_count: max_slots,
                 allow_repeat_modes?: true
               })
    end

    test "validate_spell_target_budget enforces TargetSpec.slot_ids/0 on multi-paragraph spells without debiting :enchant" do
      t1 = %TargetSpec{id: :t1, filter: {:type, :creature}, count: 1}
      t2 = %TargetSpec{id: :t2, filter: {:type, :creature}, count: 1}
      t3 = %TargetSpec{id: :t3, filter: {:type, :creature}, count: 1}
      t4 = %TargetSpec{id: :t4, filter: {:type, :creature}, count: 1}

      prefix_ab = %{kind: :spell, targets: [t1, t2], effect: {:fight, {:slot, :t1}, {:slot, :t2}}}

      modal_ab = %{
        kind: :spell,
        modes: [
          %ModeSpec{id: 1, label: "Destroy.", targets: [t1], effect: {:destroy, {:slot, :t1}}},
          %ModeSpec{id: 2, label: "Draw.", targets: [], effect: {:draw_cards, :controller, 1}}
        ],
        mode_count: 3,
        allow_repeat_modes?: true
      }

      assert {:error, {:too_many_spell_targets, 5}} =
               Validator.validate_spell_target_budget([prefix_ab, modal_ab])

      # Two non-modal spell paragraphs totaling 5 targets rejected
      three_target_ab = %{
        kind: :spell,
        targets: [t1, t2, t3],
        effect: {:destroy, {:slot, :t1}}
      }

      assert {:error, {:too_many_spell_targets, 5}} =
               Validator.validate_spell_target_budget([prefix_ab, three_target_ab])

      # Two modal spell abilities on one face rejected
      assert {:error, {:multiple_modal_spell_abilities, 2}} =
               Validator.validate_spell_target_budget([modal_ab, modal_ab])

      # Aura :enchant uses its own dedicated :enchant slot and does not debit TargetSpec.slot_ids/0
      enchant_ab = %{kind: :enchant, filter: {:type, :creature}}

      four_target_ab = %{
        kind: :spell,
        targets: [t1, t2, t3, t4],
        effect: {:destroy, {:slot, :t1}}
      }

      assert :ok = Validator.validate_spell_target_budget([enchant_ab, four_target_ab])
    end

    test "validate_cost_list rejects duplicate {:tap_creatures_total_power, n} cost elements" do
      assert :ok = Validator.validate_cost_list([{:tap_creatures_total_power, 3}])

      assert {:error, {:duplicate_tap_creatures_total_power_cost, _}} =
               Validator.validate_cost_list([
                 {:tap_creatures_total_power, 3},
                 {:tap_creatures_total_power, 3}
               ])
    end
  end

  describe "Audit F3: Normalizer protects literal names before self-reference rewrites" do
    test "protects sentence-initial Create <Name>, copy name-overrides, meld names, and follow-up token names" do
      # A new name after Create may begin with the short name of its creator.
      raw = ~s(−5: Create Mira's Ledger, a Book token with "Record the result.")

      [ledger] =
        Normalizer.normalize(raw, %{
          name: "Mira, Test Archivist",
          supertypes: [:legendary],
          types: [:planeswalker]
        })

      assert ledger.text == raw

      # An override stays literal even when it matches the full name.
      [device] =
        Normalizer.normalize(
          "Make a test copy, except its name is Mira's Relay and it has flying.",
          %{name: "Mira, Relay Builder", supertypes: [:legendary], types: [:creature]}
        )

      assert String.contains?(device.text, "except its name is Mira's Relay")

      [pilot] =
        Normalizer.normalize(
          "Nera Vale enters as a copy, except her name is Nera Vale, Test Pilot and she's testing her other types.",
          %{name: "Nera Vale, Test Pilot", supertypes: [:legendary], types: [:creature]}
        )

      assert pilot.text ==
               "{SELF} enters as a copy, except its name is Nera Vale, Test Pilot and it's testing its other types."

      [scout] =
        Normalizer.normalize(
          "Make a copy, except its name is Sample Scout and it has vigilance.",
          %{name: "Sample Scout", supertypes: [], types: [:creature], subtypes: ["Scout"]}
        )

      assert String.contains?(scout.text, "except its name is Sample Scout")

      # A meld result can start with the same name as one of its parts.
      [meld] =
        Normalizer.normalize(
          "{3}: If you control Mira, Test Pilot and a device named Tester, meld them into Mira, Test Navigator.",
          %{name: "Mira, Test Pilot", supertypes: [:legendary], types: [:creature]}
        )

      assert String.contains?(meld.text, "control {SELF}")
      assert String.contains?(meld.text, "meld them into Mira, Test Navigator.")

      # Later references to a named token stay literal, including in quoted text.
      [twin] =
        Normalizer.normalize(
          "When Mira enters, create Mira Twin, a Scout token. Record what is attached to Mira and what is attached to Mira Twin.",
          %{name: "Mira, Test Scout", supertypes: [:legendary], types: [:creature]}
        )

      assert String.contains?(twin.text, "attached to {SELF}")
      assert String.contains?(twin.text, "attached to Mira Twin.")

      [log] =
        Normalizer.normalize(
          ~s(When Mira enters, create Mira's Ledger, a Book token with "Check the value noted for Mira's Ledger."),
          %{name: "Mira, Test Clerk", supertypes: [:legendary], types: [:creature]}
        )

      assert String.contains?(log.text, "noted for Mira's Ledger.")

      # A shorter token name inside a compound name must not hide a self-reference.
      [pair] =
        Normalizer.normalize(
          "When Mira & Pip enters, create Pip, a Scout token.",
          %{name: "Mira & Pip, Test Crew", supertypes: [:legendary], types: [:planeswalker]}
        )

      assert String.starts_with?(pair.text, "When {SELF} enters")
      assert String.contains?(pair.text, "create Pip, a")
    end
  end

  describe "Audit F4 & F5: DryRun CR 607.2a warnings and template-ID attribution" do
    defp run_dry_run_fixture(yaml, cards) do
      path =
        Path.join(
          System.tmp_dir!(),
          "preme_f4_f5_dry_run_#{System.unique_integer([:positive])}.yaml"
        )

      File.write!(path, yaml)

      pool = %CardPool{
        name: :test_pool,
        source_files: [],
        cards: cards,
        stats: %{total_cards: length(cards), layouts: %{"normal" => length(cards)}}
      }

      try do
        DryRun.run(path, pool, fdn: %{"cards" => [], "tokens" => []}, concurrency: 1)
      after
        File.rm(path)
      end
    end

    defp fake_card(id, name, oracle_text, type_line \\ "Creature — Human") do
      %{
        "oracle_id" => id,
        "name" => name,
        "layout" => "normal",
        "mana_cost" => "{1}{U}",
        "type_line" => type_line,
        "power" => if(String.contains?(type_line, "Creature"), do: "2", else: nil),
        "toughness" => if(String.contains?(type_line, "Creature"), do: "2", else: nil),
        "oracle_text" => oracle_text
      }
    end

    test "F4: detects all CR 607.2a unlinked-exile shapes, reverse direction, broader wording, and respects link_to_source?" do
      yaml = """
      abilities:
        - id: f4_static_repl_exile
          kind: "replacement"
          pattern: "If a card would be put into a graveyard from anywhere for f4, exile it instead."
          ir:
            kind: "replacement"
            pattern: ["zone_move", {"to": "graveyard"}]
            modification: ["redirect", "exile"]
        - id: f4_reg_repl_exile
          kind: "activated"
          pattern: "{T}: Redirect graveyard to exile this turn for f4."
          ir:
            kind: "activated"
            cost: ["tap"]
            effect:
              - "register_effect"
              - "replacement"
              - duration: "until_end_of_turn"
                affected: "self"
                kind: "replacement"
                pattern: ["zone_move", {"to": "graveyard"}]
                modification: ["redirect", "exile"]
        - id: f4_exile_until_linked
          kind: "activated"
          pattern: "{T}: Exile self until leave for f4."
          ir:
            kind: "activated"
            cost: ["tap"]
            effect: ["exile_until", "self", ["leaves_battlefield", "self"]]
        - id: f4_ref_newly_matched
          kind: "activated"
          pattern: "{T}: Do something with each exiled card for f4."
          ir:
            kind: "activated"
            cost: ["tap"]
            effect: ["draw_cards", "controller", 1]
      """

      cards = [
        # 1. Static replacement redirect + broader wording ("that exiled card")
        fake_card(
          "f4-1",
          "Card Alpha",
          "If a card would be put into a graveyard from anywhere for f4, exile it instead.\n{3}: You may cast that exiled card."
        ),
        # 2. Effect :register_effect replacement redirect + "an exiled card"
        fake_card(
          "f4-2",
          "Card Beta",
          "{T}: Redirect graveyard to exile this turn for f4.\n{3}: Return an exiled card to its owner's hand."
        ),
        # 3. exile_until is already linked -> MUST NOT warn
        fake_card(
          "f4-3",
          "Card Gamma",
          "{T}: Exile self until leave for f4.\n{3}: Play cards exiled with Card Gamma."
        ),
        # 4. Reverse direction: line 1 already matched in base_lib as unlinked exile,
        # line 2 newly matched referencing it
        fake_card(
          "f4-4",
          "Card Delta",
          "{6}: Exile target card from a graveyard.\n{T}: Do something with each exiled card for f4."
        )
      ]

      assert {:ok, res} = run_dry_run_fixture(yaml, cards)
      assert res.decode_errors == []
      assert res.check_errors == []
      # Warnings are strictly advisory
      assert res.ok?

      warned_cards = res.exile_link_warnings |> Enum.map(& &1.card_name) |> Enum.sort()

      assert warned_cards == [
               "Card Alpha",
               "Card Beta",
               "Card Delta"
             ]

      refute "Card Gamma" in warned_cards

      # Direct detector checks for every additional IR shape:
      # - exile cost in ab.cost
      # - exile cost inside {:may_pay_cost, ...}
      # - look_top_and_pick with rest_destination: :exile (unlinked vs linked)
      # - reveal_until_and_move with rest_dest: :exile (unlinked vs linked)
      # - choose_and_move respecting link_to_source?: true vs false
      make_ab = fn name, line, norm, compiled ->
        %{
          oracle_id: name,
          card_name: name,
          face_index: 0,
          face_name: name,
          line: line,
          normalized: norm,
          matched?: not is_nil(compiled),
          compiled: compiled
        }
      end

      ref_sibling = fn name, text -> make_ab.(name, 2, text, nil) end

      exile_cost_ab =
        make_ab.("Exile Cost Card", 1, "Exile a card from your hand: Draw a card.", %{
          kind: :activated,
          cost: [{:exile_from_hand, :card, 1}],
          effect: {:draw_cards, :controller, 1}
        })

      assert [%{card_name: "Exile Cost Card", line: 1}] =
               DryRun.detect_exile_link_warnings(
                 [exile_cost_ab],
                 [exile_cost_ab, ref_sibling.("Exile Cost Card", "You may cast an exiled card.")]
               )

      may_exile_ab =
        make_ab.("May Pay Exile Card", 1, "You may exile a card from your hand.", %{
          kind: :triggered,
          effect:
            {:may_pay_cost, :controller, [{:exile_from_hand, :card, 1}],
             {:reflexive_trigger, %{targets: [], effect: {:draw_cards, :controller, 1}}}}
        })

      assert [%{card_name: "May Pay Exile Card", line: 1}] =
               DryRun.detect_exile_link_warnings(
                 [may_exile_ab],
                 [may_exile_ab, ref_sibling.("May Pay Exile Card", "Play that exiled card.")]
               )

      look_rest_ab =
        make_ab.("Look Rest Exile", 1, "Look top 3, put one in hand, exile the rest.", %{
          kind: :activated,
          cost: [:tap],
          effect:
            {:look_top_and_pick, :controller, 3, :any,
             %{max: 1, destination: :hand, rest_destination: :exile}}
        })

      assert [%{card_name: "Look Rest Exile", line: 1}] =
               DryRun.detect_exile_link_warnings(
                 [look_rest_ab],
                 [look_rest_ab, ref_sibling.("Look Rest Exile", "Cast each exiled card.")]
               )

      look_rest_linked =
        make_ab.("Look Rest Linked", 1, "Look top 3, put one in hand, exile the rest.", %{
          kind: :activated,
          cost: [:tap],
          effect:
            {:look_top_and_pick, :controller, 3, :any,
             %{max: 1, destination: :hand, rest_destination: :exile, link_to_source?: true}}
        })

      assert [] ==
               DryRun.detect_exile_link_warnings(
                 [look_rest_linked],
                 [look_rest_linked, ref_sibling.("Look Rest Linked", "Cast each exiled card.")]
               )

      reveal_rest_ab =
        make_ab.("Reveal Rest Exile", 1, "Reveal until land, exile the rest.", %{
          kind: :activated,
          cost: [:tap],
          effect:
            {:reveal_until_and_move, :controller, {:type, :land},
             %{match_dest: :hand, rest_dest: :exile}}
        })

      assert [%{card_name: "Reveal Rest Exile", line: 1}] =
               DryRun.detect_exile_link_warnings(
                 [reveal_rest_ab],
                 [reveal_rest_ab, ref_sibling.("Reveal Rest Exile", "Cast each exiled card.")]
               )

      choose_move_linked =
        make_ab.("Choose Move Linked", 1, "Exile a card from your graveyard.", %{
          kind: :activated,
          cost: [:tap],
          effect:
            {:choose_and_move, :controller, :your_graveyard, :card, :exile,
             %{min: 1, max: 1, link_to_source?: true}}
        })

      assert [] ==
               DryRun.detect_exile_link_warnings(
                 [choose_move_linked],
                 [
                   choose_move_linked,
                   ref_sibling.("Choose Move Linked", "Play cards exiled with {SELF}.")
                 ]
               )

      choose_move_unlinked =
        make_ab.("Choose Move Unlinked", 1, "Exile a card from your graveyard.", %{
          kind: :activated,
          cost: [:tap],
          effect:
            {:choose_and_move, :controller, :your_graveyard, :card, :exile, %{min: 1, max: 1}}
        })

      assert [%{card_name: "Choose Move Unlinked", line: 1}] =
               DryRun.detect_exile_link_warnings(
                 [choose_move_unlinked],
                 [
                   choose_move_unlinked,
                   ref_sibling.("Choose Move Unlinked", "Play cards exiled with {SELF}.")
                 ]
               )
    end

    test "F5: strips wrapper decorations (may:, if_kicked:, modal:, :if) and traces keywords in slots and subjects" do
      yaml = """
      keywords:
        - text: "hyperflight"
          atom: "flying"
          cr: "702.9"
      prefixes:
        - id: f5_modal_prefix
          kind: "triggered"
          pattern: "When {SELF} enters for f5, "
          envelope:
            kind: "triggered"
            event: "enters_battlefield"
            filter: "self"
      subjects:
        - id: f5_kw_subject
          domain: "object"
          pattern: "target creature with {kw:keyword} for f5"
          ir: ["target_spec", ["and", ["permanent", ["type", "creature"], ["keyword", "$kw"]]]]
      clauses:
        - id: f5_may_clause
          pattern: "Frobnicate may for f5."
          ir: ["draw_cards", "controller", 1]
        - id: f5_kicked_clause
          pattern: "Frobnicate kicked for f5."
          ir: ["draw_cards", "controller", 1]
        - id: f5_if_clause
          pattern: "Frobnicate if for f5."
          ir: ["draw_cards", "controller", 1]
      """

      cards = [
        # Wrapper: may:
        fake_card(
          "f5-1",
          "F5 May Card",
          "When F5 May Card enters, you may frobnicate may for f5."
        ),
        # Wrapper: if_kicked:
        fake_card(
          "f5-2",
          "F5 Kicked Card",
          "Kicker {1}\nIf F5 Kicked Card was kicked, frobnicate kicked for f5.",
          "Sorcery"
        ),
        # Wrapper: :if suffix
        fake_card(
          "f5-2b",
          "F5 If Card",
          "Frobnicate if for f5 if a creature died this turn.",
          "Sorcery"
        ),
        # Wrapper: modal: prefix
        fake_card(
          "f5-3",
          "F5 Modal Card",
          "When F5 Modal Card enters for f5, choose one —\n• Draw a card.\n• You gain 1 life."
        ),
        # Proposed keyword inside :keyword slot AND inside subject domain
        fake_card(
          "f5-4",
          "F5 Kw Slot Card",
          "Target creature gains hyperflight until end of turn.",
          "Instant"
        ),
        fake_card(
          "f5-5",
          "F5 Kw Subject Card",
          "Destroy target creature with hyperflight for f5.",
          "Instant"
        )
      ]

      assert {:ok, res} = run_dry_run_fixture(yaml, cards)
      assert res.ok?
      assert res.unused_proposed_ids == []

      formatted = DryRun.format(res)
      assert String.contains?(formatted, "### Proposed template `f5_may_clause`")
      assert String.contains?(formatted, "### Proposed template `f5_kicked_clause`")
      assert String.contains?(formatted, "### Proposed template `f5_if_clause`")
      assert String.contains?(formatted, "### Proposed template `f5_modal_prefix`")
      assert String.contains?(formatted, "### Proposed template `keyword:flying`")
      assert String.contains?(formatted, "### Proposed template `f5_kw_subject`")

      # Direct Slots.parse_value_with_trace checks for :keyword, :keyword_list, :copy_exceptions, and subject domains
      {:ok, base_lib} = Templates.load()

      slot_ctx = %{
        subjects: base_lib.subjects_by_domain,
        keywords: base_lib.keywords,
        library: base_lib
      }

      assert {:ok, :flying, %{nested_ids: ["keyword:flying"]}} =
               Slots.parse_value_with_trace(:keyword, "flying", slot_ctx)

      assert {:ok, [:flying, :vigilance], %{nested_ids: ["keyword:flying", "keyword:vigilance"]}} =
               Slots.parse_value_with_trace(:keyword_list, "flying and vigilance", slot_ctx)

      assert {:ok, %{add_keywords: [:haste], add_abilities: [_]}, %{nested_ids: nested}} =
               Slots.parse_value_with_trace(
                 :copy_exceptions,
                 ~s(it has haste and "{T}: Draw a card."),
                 slot_ctx
               )

      assert "keyword:haste" in nested
    end
  end
end
