defmodule Preme.NounPositionBoundariesTest do
  @moduledoc """
  Independent before-edit P16 baseline suite pinned on `76755a2` covering the
  six-position hand and permanent noun family:

    * Hand positions: `:choose_hand_card`, `:choose_hand_cards_plural`,
      `:hand_reveal_card`
    * Permanent positions: `:choose_own_permanent`, `:copy_permanent_filter`,
      `:permanent_trigger_filter`

  Verifies direct `Slots.compile_pattern/4` captures and suffixes, zero leaked
  inner capture groups, `Slots.parse_value_with_trace/3` results and trace IDs,
  whole-sentence candidate sets via `Matcher.all_matches/3`, ordinary vs
  diagnostic matching (`Matcher.match_with_reason/3` and
  `Matcher.diagnose_ambiguities/3`), full-sentence vs prefix/compound matches,
  competing readings, widening-capture counterexamples, P15 boundary controls
  (`"exile two cards from your graveyard"` and
  `"Discard a noncreature, nonland card"`), and long near-miss matching cost.

  All expected IR terms, captures, suffixes, and error tags are written as
  independent literals without importing production grammar tables.
  """

  use ExUnit.Case, async: true

  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Slots

  @family_slots [
    :choose_hand_card,
    :choose_hand_cards_plural,
    :hand_reveal_card,
    :choose_own_permanent,
    :copy_permanent_filter,
    :permanent_trigger_filter
  ]

  @expected_templates %{
    choose_hand_card: ["put_hand_card_onto_bf", "put_hand_card_onto_bf_tapped"],
    choose_hand_cards_plural: ["put_any_number_hand_cards_onto_bf"],
    hand_reveal_card: ["as_enters_reveal_card_or_tapped"],
    choose_own_permanent: [
      "as_enters_return_perm_with_counter",
      "player_returns_own_permanent_to_hand",
      "return_own_permanent_to_hand"
    ],
    copy_permanent_filter: ["enter_as_copy", "enter_as_copy_except", "if_enter_as_copy"],
    permanent_trigger_filter: [
      "trigger_counters_put_on_other",
      "trigger_permanent_attacks",
      "trigger_permanent_combat_damage_player",
      "trigger_permanent_deals_combat_damage_during",
      "trigger_permanent_dies",
      "trigger_permanent_enters",
      "trigger_when_permanent_enters"
    ]
  }

  setup_all do
    library = Templates.load!()

    slot_ctx = %{
      subjects: library.subjects_by_domain,
      keywords: library.keywords,
      subject_parts: library.subject_parts,
      library: library
    }

    compiled_anchored =
      Map.new(@family_slots, fn slot ->
        {:ok, pat} = Slots.compile_pattern("{v:#{slot}}", slot_ctx, true)
        {slot, pat}
      end)

    compiled_prefix =
      Map.new(@family_slots, fn slot ->
        {:ok, pat} = Slots.compile_pattern("{v:#{slot}} END", slot_ctx, false)
        {slot, pat}
      end)

    %{
      library: library,
      slot_ctx: slot_ctx,
      compiled_anchored: compiled_anchored,
      compiled_prefix: compiled_prefix
    }
  end

  describe "1. Family discovery and zero-inner-capture boundary invariant" do
    test "discovers all 6 family slots and all 17 template consumers", %{library: lib} do
      all_slots = Slots.slot_types()

      for slot <- @family_slots do
        assert slot in all_slots
      end

      entries = lib.prefixes ++ lib.abilities ++ lib.clauses

      discovered =
        Map.new(@family_slots, fn slot ->
          ids =
            for entry <- entries,
                {_name, type} <- Map.get(entry, :slots, []),
                type == slot do
              entry.id
            end
            |> Enum.uniq()
            |> Enum.sort()

          {slot, ids}
        end)

      assert discovered == @expected_templates
    end

    test "compiled fragments emit zero inner capture groups (capture order and prefix rest stay intact)",
         %{compiled_anchored: anchored, compiled_prefix: prefix} do
      samples = %{
        choose_hand_card: "a Time Lord permanent card",
        choose_hand_cards_plural: "basic land cards",
        hand_reveal_card: "a Plains or Island",
        choose_own_permanent: "another white or blue creature",
        copy_permanent_filter: "an artifact or creature you control",
        permanent_trigger_filter: "a nontoken, non-Time Lord creature you control"
      }

      for slot <- @family_slots do
        sample = Map.fetch!(samples, slot)
        pat_full = Map.fetch!(anchored, slot)
        pat_pref = Map.fetch!(prefix, slot)

        assert [^sample] = Regex.run(pat_full.regex, sample, capture: :all_but_first)

        assert [^sample, " trailing text."] =
                 Regex.run(pat_pref.regex, sample <> " END trailing text.",
                   capture: :all_but_first
                 )
      end
    end
  end

  describe "2. Required three traces across compile_pattern, capture, parse_value_with_trace, and Matcher" do
    test "Trace A: valid subtype permanent (Goblin, Time Lord, Equipment) across hand and permanent positions",
         %{library: lib, slot_ctx: slot_ctx, compiled_anchored: anchored} do
      # 1. Singular hand choice (:choose_hand_card) accepts CreatureType permanent card
      for sub <- ["Goblin", "Time Lord"] do
        phrase = "a #{sub} permanent card"

        assert [^phrase] =
                 Regex.run(anchored[:choose_hand_card].regex, phrase, capture: :all_but_first)

        assert {:ok, {:and, [:permanent_card, {:subtype, ^sub}]},
                %{subject_ids: [], nested_ids: [], breakdowns: []}} =
                 Slots.parse_value_with_trace(:choose_hand_card, phrase, slot_ctx)

        assert_unique_match(
          lib,
          "Put #{phrase} from your hand onto the battlefield.",
          true,
          ["put_hand_card_onto_bf"],
          fn ir ->
            ir.effect ==
              {:choose_and_move, :controller, :your_hand,
               {:and, [:permanent_card, {:subtype, sub}]}, :battlefield,
               %{max: 1, min: 1, prompt_reason: :choose}}
          end
        )

        assert_unique_match(
          lib,
          "Put #{phrase} from your hand onto the battlefield tapped.",
          true,
          ["put_hand_card_onto_bf_tapped"],
          fn ir ->
            ir.effect ==
              {:choose_and_move, :controller, :your_hand,
               {:and, [:permanent_card, {:subtype, sub}]}, :battlefield,
               %{max: 1, min: 1, prompt_reason: :choose, tapped?: true}}
          end
        )

        # Plural hand choice refuses subtype permanent cards at :slot_regex and :slot_parser
        plural_phrase = "#{sub} permanent cards"
        refute Regex.match?(anchored[:choose_hand_cards_plural].regex, plural_phrase)

        assert {:error, {:invalid_choose_hand_cards_plural, ^plural_phrase}} =
                 Slots.parse_value_with_trace(:choose_hand_cards_plural, plural_phrase, slot_ctx)
      end

      # 2. Hand reveal (:hand_reveal_card) accepts permanent subtypes including Equipment & Time Lord
      for {art, sub} <- [{"a", "Goblin"}, {"a", "Time Lord"}, {"an", "Equipment"}] do
        phrase = "#{art} #{sub}"

        assert [^phrase] =
                 Regex.run(anchored[:hand_reveal_card].regex, phrase, capture: :all_but_first)

        assert {:ok, {:subtype, ^sub}, %{subject_ids: [], nested_ids: [], breakdowns: []}} =
                 Slots.parse_value_with_trace(:hand_reveal_card, phrase, slot_ctx)

        assert_unique_match(
          lib,
          "As {SELF} enters, you may reveal #{phrase} card from your hand. If you don't, {SELF} enters tapped.",
          false,
          ["as_enters_reveal_card_or_tapped"],
          fn ir ->
            ir.kind == :replacement and
              ir.replace_with == {:optional, {:reveal, {:subtype, sub}, nil}, [], [:tapped]}
          end
        )
      end

      # 3. Permanent trigger filter (:permanent_trigger_filter) accepts permanent subtypes (incl. Time Lord & Equipment)
      for {phrase, expected_ir} <- [
            {"a Goblin you control",
             {:predicate, {:and, [:permanent, {:subtype, "Goblin"}, {:controller, :you}]}}},
            {"a Time Lord you control",
             {:predicate, {:and, [:permanent, {:subtype, "Time Lord"}, {:controller, :you}]}}},
            {"an Equipment you control",
             {:predicate, {:and, [:permanent, {:subtype, "Equipment"}, {:controller, :you}]}}},
            {"another nontoken Time Lord you control",
             {:predicate,
              {:and,
               [:other, :permanent, :nontoken, {:subtype, "Time Lord"}, {:controller, :you}]}}},
            {"{SELF} or another Time Lord you control",
             {:predicate,
              {:or,
               [:self, {:and, [:other, :permanent, {:subtype, "Time Lord"}, {:controller, :you}]}]}}}
          ] do
        assert [^phrase] =
                 Regex.run(anchored[:permanent_trigger_filter].regex, phrase,
                   capture: :all_but_first
                 )

        assert {:ok, ^expected_ir, %{subject_ids: [], nested_ids: [], breakdowns: []}} =
                 Slots.parse_value_with_trace(:permanent_trigger_filter, phrase, slot_ctx)

        assert_unique_match(
          lib,
          "Whenever #{phrase} enters, draw a card.",
          false,
          ["trigger_permanent_enters", "draw_card_singular"],
          fn ir -> ir.filter == expected_ir end
        )
      end

      # 4. Copy permanent filter (:copy_permanent_filter) accepts permanent subtypes & CreatureType creatures
      for {phrase, expected_ir} <- [
            {"any Goblin on the battlefield", {:and, [:permanent, {:subtype, "Goblin"}]}},
            {"any Time Lord on the battlefield", {:and, [:permanent, {:subtype, "Time Lord"}]}},
            {"any Equipment on the battlefield", {:and, [:permanent, {:subtype, "Equipment"}]}},
            {"any Time Lord creature on the battlefield",
             {:and, [:permanent, {:type, :creature}, {:subtype, "Time Lord"}]}}
          ] do
        assert [^phrase] =
                 Regex.run(anchored[:copy_permanent_filter].regex, phrase,
                   capture: :all_but_first
                 )

        assert {:ok, ^expected_ir, %{subject_ids: [], nested_ids: [], breakdowns: []}} =
                 Slots.parse_value_with_trace(:copy_permanent_filter, phrase, slot_ctx)

        assert_unique_match(
          lib,
          "You may have {SELF} enter as a copy of #{phrase}.",
          false,
          ["enter_as_copy"],
          fn ir -> ir.replace_with == {:enter_as_copy, expected_ir, %{}, nil} end
        )
      end
    end

    test "Trace B: 'a nonland permanent card' (regex-capture vs parser-refusal) and permanent counterparts",
         %{library: lib, slot_ctx: slot_ctx, compiled_anchored: anchored} do
      phrase = "a nonland permanent card"

      # 1. :choose_hand_card — regex CAPTURES because (?i:...) lets [A-Z] match lowercase "nonland",
      #    then parser refuses at :slot_parser (pre-existing drift pinned for P16).
      assert [^phrase] =
               Regex.run(anchored[:choose_hand_card].regex, phrase, capture: :all_but_first)

      assert {:error, {:invalid_choose_hand_card, ^phrase}} =
               Slots.parse_value_with_trace(:choose_hand_card, phrase, slot_ctx)

      hand_line = "Put #{phrase} from your hand onto the battlefield."

      hand_ab = %Normalizer.NormalizedAbility{
        line: 1,
        text: hand_line,
        raw: hand_line,
        bullets: nil
      }

      assert [] = Matcher.all_matches(lib, hand_ab, spell_card?: true)
      assert :nomatch = Matcher.match_with_reason(lib, hand_ab, spell_card?: true)
      assert [] = Matcher.diagnose_ambiguities(lib, hand_ab, spell_card?: true)

      # 2. :choose_hand_cards_plural — "nonland permanent cards" refused at :slot_regex and :slot_parser
      plur = "nonland permanent cards"
      refute Regex.match?(anchored[:choose_hand_cards_plural].regex, plur)

      assert {:error, {:invalid_choose_hand_cards_plural, ^plur}} =
               Slots.parse_value_with_trace(:choose_hand_cards_plural, plur, slot_ctx)

      # 3. :choose_own_permanent — accepts "a nonland permanent" (without "card"), refuses with "card"
      own_phrase = "a nonland permanent"

      assert [^own_phrase] =
               Regex.run(anchored[:choose_own_permanent].regex, own_phrase,
                 capture: :all_but_first
               )

      assert {:ok, {:and, [:permanent, {:not, {:type, :land}}]},
              %{subject_ids: [], nested_ids: [], breakdowns: []}} =
               Slots.parse_value_with_trace(:choose_own_permanent, own_phrase, slot_ctx)

      refute Regex.match?(anchored[:choose_own_permanent].regex, phrase)

      assert {:error, {:invalid_choose_own_permanent, ^phrase}} =
               Slots.parse_value_with_trace(:choose_own_permanent, phrase, slot_ctx)

      assert_unique_match(
        lib,
        "Return a nonland permanent you control to its owner's hand.",
        true,
        ["return_own_permanent_to_hand"],
        fn ir ->
          ir.effect ==
            {:choose_and_move, :controller, :battlefield,
             {:and, [:permanent, {:not, {:type, :land}}]}, :hand,
             %{max: 1, min: 1, prompt_reason: :return}}
        end
      )

      # 4. :copy_permanent_filter — accepts "any nonland permanent on the battlefield", refuses "a nonland permanent card"
      copy_phrase = "any nonland permanent on the battlefield"

      assert [^copy_phrase] =
               Regex.run(anchored[:copy_permanent_filter].regex, copy_phrase,
                 capture: :all_but_first
               )

      assert {:ok, {:and, [:permanent, {:not, {:type, :land}}]},
              %{subject_ids: [], nested_ids: [], breakdowns: []}} =
               Slots.parse_value_with_trace(:copy_permanent_filter, copy_phrase, slot_ctx)

      refute Regex.match?(anchored[:copy_permanent_filter].regex, phrase)
    end

    test "Trace C: 'an artifact or creature you control' across copy, trigger, and choose_own_permanent",
         %{library: lib, slot_ctx: slot_ctx, compiled_anchored: anchored} do
      phrase = "an artifact or creature you control"

      expected_copy_ir =
        {:and, [:permanent, {:or, [{:type, :artifact}, {:type, :creature}]}, {:controller, :you}]}

      # 1. :copy_permanent_filter — accepted in enter_as_copy, enter_as_copy_except, and if_enter_as_copy
      assert [^phrase] =
               Regex.run(anchored[:copy_permanent_filter].regex, phrase, capture: :all_but_first)

      assert {:ok, ^expected_copy_ir, %{subject_ids: [], nested_ids: [], breakdowns: []}} =
               Slots.parse_value_with_trace(:copy_permanent_filter, phrase, slot_ctx)

      assert_unique_match(
        lib,
        "You may have {SELF} enter as a copy of #{phrase}.",
        false,
        ["enter_as_copy"],
        fn ir -> ir.replace_with == {:enter_as_copy, expected_copy_ir, %{}, nil} end
      )

      # Neighboring slot capture + earlier binding checks on enter_as_copy_except and if_enter_as_copy
      except_tmpl = Enum.find(lib.abilities, &(&1.id == "enter_as_copy_except"))

      except_text =
        "You may have {SELF} enter as a copy of #{phrase}, except it's an artifact in addition to its other types."

      assert [^phrase, "it's an artifact in addition to its other types."] =
               Regex.run(except_tmpl.compiled.regex, except_text, capture: :all_but_first)

      assert_unique_match(lib, except_text, false, ["enter_as_copy_except"], fn ir ->
        ir.replace_with == {:enter_as_copy, expected_copy_ir, %{add_types: [:artifact]}, nil}
      end)

      if_tmpl = Enum.find(lib.abilities, &(&1.id == "if_enter_as_copy"))
      if_text = "If you attacked this turn, you may have {SELF} enter as a copy of #{phrase}."

      assert ["If you attacked this turn", ^phrase] =
               Regex.run(if_tmpl.compiled.regex, if_text, capture: :all_but_first)

      assert_unique_match(lib, if_text, false, ["if_enter_as_copy"], fn ir ->
        ir.replace_with ==
          {:enter_as_copy, expected_copy_ir, %{}, {:attacked_this_turn, :controller}}
      end)

      # 2. :permanent_trigger_filter — refused at :slot_regex and :slot_parser
      refute Regex.match?(anchored[:permanent_trigger_filter].regex, phrase)

      assert {:error, {:invalid_permanent_trigger_filter, ^phrase}} =
               Slots.parse_value_with_trace(:permanent_trigger_filter, phrase, slot_ctx)

      trig_ab = %Normalizer.NormalizedAbility{
        line: 1,
        text: "Whenever #{phrase} enters, draw a card.",
        raw: "Whenever #{phrase} enters, draw a card.",
        bullets: nil
      }

      assert [] = Matcher.all_matches(lib, trig_ab, spell_card?: false)

      # 3. :choose_own_permanent — refused because template owns "you control"
      refute Regex.match?(anchored[:choose_own_permanent].regex, phrase)

      assert {:error, {:invalid_choose_own_permanent, ^phrase}} =
               Slots.parse_value_with_trace(:choose_own_permanent, phrase, slot_ctx)
    end
  end

  describe "3. Prefix vs full captures, suffixes, trace IDs, earlier bindings, and competing readings" do
    test "prefix templates split exact captures and trailing suffixes without stealing commas or clauses",
         %{library: lib, slot_ctx: slot_ctx} do
      # Comma inside :permanent_trigger_filter + multi-clause trailing text
      enters_pref = Enum.find(lib.prefixes, &(&1.id == "trigger_permanent_enters"))

      line1 =
        "Whenever a nontoken, non-Elf creature you control enters, draw a card, then discard a card."

      assert ["a nontoken, non-Elf creature you control", "draw a card, then discard a card."] =
               Regex.run(enters_pref.compiled.regex, line1, capture: :all_but_first)

      # Multi-slot prefix: {k:counter_kind} followed by {who:permanent_trigger_filter}
      counters_pref = Enum.find(lib.prefixes, &(&1.id == "trigger_counters_put_on_other"))

      line2 =
        "Whenever one or more +1/+1 counters are put on a creature you control with flying, draw a card. You gain 2 life."

      assert ["+1/+1", "a creature you control with flying", "draw a card. You gain 2 life."] =
               Regex.run(counters_pref.compiled.regex, line2, capture: :all_but_first)

      # Trace ID propagation for keyword creature in :permanent_trigger_filter
      assert {:ok,
              {:predicate,
               {:and, [:permanent, {:type, :creature}, {:controller, :you}, {:keyword, :flying}]}},
              %{subject_ids: [], nested_ids: ["keyword:flying"], breakdowns: []}} =
               Slots.parse_value_with_trace(
                 :permanent_trigger_filter,
                 "a creature you control with flying",
                 slot_ctx
               )

      ab2 = %Normalizer.NormalizedAbility{line: 1, text: line2, raw: line2, bullets: nil}
      assert [{ir2, meta2}] = Matcher.all_matches(lib, ab2, spell_card?: false)

      assert meta2.template_ids == [
               "trigger_counters_put_on_other",
               "draw_card_singular",
               "gain_life"
             ]

      assert "keyword:flying" in meta2.nested_template_ids
      assert "keyword:flying" in meta2.line_template_ids[1]
      assert ir2.event == :counters_put

      # Multi-slot prefix: {who:permanent_trigger_filter} followed by {turn:turn_timing}
      combat_pref =
        Enum.find(lib.prefixes, &(&1.id == "trigger_permanent_deals_combat_damage_during"))

      line3 =
        "Whenever a Time Lord you control deals combat damage during your turn, draw a card."

      assert ["a Time Lord you control", "during your turn", "draw a card."] =
               Regex.run(combat_pref.compiled.regex, line3, capture: :all_but_first)

      # Clause prefix vs compiled_no_dot compound vs tapped sibling
      put_clause = Enum.find(lib.clauses, &(&1.id == "put_hand_card_onto_bf"))
      put_tapped_clause = Enum.find(lib.clauses, &(&1.id == "put_hand_card_onto_bf_tapped"))

      assert ["a creature card", " Draw a card."] =
               Regex.run(
                 put_clause.compiled.regex,
                 "Put a creature card from your hand onto the battlefield. Draw a card.",
                 capture: :all_but_first
               )

      assert ["a creature card", " and draw a card."] =
               Regex.run(
                 put_clause.compiled_no_dot.regex,
                 "Put a creature card from your hand onto the battlefield and draw a card.",
                 capture: :all_but_first
               )

      # put_hand_card_onto_bf's compiled_no_dot captures " tapped." as rest, which connector rejects,
      # leaving put_hand_card_onto_bf_tapped as the unique winner.
      tapped_text = "Put a creature card from your hand onto the battlefield tapped."

      assert ["a creature card", " tapped."] =
               Regex.run(put_clause.compiled_no_dot.regex, tapped_text, capture: :all_but_first)

      assert ["a creature card", ""] =
               Regex.run(put_tapped_clause.compiled.regex, tapped_text, capture: :all_but_first)

      assert_unique_match(lib, tapped_text, true, ["put_hand_card_onto_bf_tapped"], fn ir ->
        match?(
          {:choose_and_move, :controller, :your_hand, _, :battlefield, %{tapped?: true}},
          ir.effect
        )
      end)

      # Compound sentence via compiled_no_dot
      assert_unique_match(
        lib,
        "Put a creature card from your hand onto the battlefield and draw a card.",
        true,
        ["put_hand_card_onto_bf", "draw_card_singular"],
        fn ir ->
          match?({:seq, [{:choose_and_move, _, _, _, _, _}, {:draw_cards, _, 1}]}, ir.effect)
        end
      )

      # Plural hand choice with trailing sentence
      assert_unique_match(
        lib,
        "Put any number of basic land cards from your hand onto the battlefield. Draw a card.",
        true,
        ["put_any_number_hand_cards_onto_bf", "draw_card_singular"],
        fn ir ->
          match?(
            {:seq,
             [
               {:choose_and_move, :controller, :your_hand,
                {:and, [:card, {:type, :land}, {:supertype, :basic}]}, :battlefield,
                %{max: :any_number, min: 0, prompt_reason: :choose}},
               {:draw_cards, :controller, 1}
             ]},
            ir.effect
          )
        end
      )

      # Multi-slot ability with adjacent amounts: {filter:choose_own_permanent}, {count:singular_one}, {k:counter_kind}
      as_enters_tmpl = Enum.find(lib.abilities, &(&1.id == "as_enters_return_perm_with_counter"))

      as_enters_text =
        "As {SELF} enters, you may return another white or blue creature you control to its owner's hand. If you do, {SELF} enters with a +1/+1 counter on it."

      assert ["another white or blue creature", "a", "+1/+1"] =
               Regex.run(as_enters_tmpl.compiled.regex, as_enters_text, capture: :all_but_first)

      assert_unique_match(
        lib,
        as_enters_text,
        false,
        ["as_enters_return_perm_with_counter"],
        fn ir ->
          ir.replace_with ==
            {:optional,
             {:return,
              {:and,
               [
                 :permanent,
                 :other,
                 {:or, [{:color, :white}, {:color, :blue}]},
                 {:type, :creature}
               ]}}, [{:counters, "+1/+1", 1}], []}
        end
      )
    end

    test "competing permanent trigger prefixes resolve uniquely and diagnose_ambiguities catches overlap",
         %{library: lib} do
      competing_cases = [
        {"Whenever another creature enters, draw a card.", "trigger_another_creature_enters"},
        {"Whenever a Goblin creature enters, draw a card.", "trigger_subtype_creature_enters"},
        {"Whenever another Elf enters, draw a card.", "trigger_another_subtype_enters"},
        {"Whenever a legendary creature you control enters, draw a card.",
         "trigger_legendary_permanent_you_control_enters"},
        {"Whenever another white creature you control enters, draw a card.",
         "trigger_another_color_creature_you_control_enters"},
        {"Whenever {SELF} or another enchantment you control enters, draw a card.",
         "trigger_self_or_another_enchantment_you_control_enters"},
        {"Whenever a creature dies, draw a card.", "trigger_any_creature_dies"},
        {"Whenever another creature dies, draw a card.", "trigger_another_creature_dies"}
      ]

      for {text, expected_prefix_id} <- competing_cases do
        ab = %Normalizer.NormalizedAbility{line: 1, text: text, raw: text, bullets: nil}
        assert [{_ir, meta}] = Matcher.all_matches(lib, ab, spell_card?: false)
        assert meta.template_ids == [expected_prefix_id, "draw_card_singular"]
        assert [] = Matcher.diagnose_ambiguities(lib, ab, spell_card?: false)
      end

      # Ordinary vs diagnostic matching when a duplicate competing prefix is present
      orig_pref = Enum.find(lib.prefixes, &(&1.id == "trigger_another_creature_enters"))
      dup_pref = %{orig_pref | id: "synthetic_dup_another_creature_enters"}
      dup_lib = %{lib | prefixes: lib.prefixes ++ [dup_pref]}

      ab = %Normalizer.NormalizedAbility{
        line: 1,
        text: "Whenever another creature enters, draw a card.",
        raw: "Whenever another creature enters, draw a card.",
        bullets: nil
      }

      matches = Matcher.all_matches(dup_lib, ab, spell_card?: false)
      assert length(matches) == 2

      assert [
               {:ambiguous_match,
                [
                  ["trigger_another_creature_enters", "draw_card_singular"],
                  ["synthetic_dup_another_creature_enters", "draw_card_singular"]
                ]}
             ] = Matcher.diagnose_ambiguities(dup_lib, ab, spell_card?: false)
    end
  end

  describe "4. Case, whitespace, articles, invalid subtypes, disjunctions, controllers, and adjacent amounts" do
    test "exact regex vs direct parser boundaries across all six family positions", %{
      slot_ctx: slot_ctx,
      compiled_anchored: anchored
    } do
      # Case & whitespace: regex requires exact single spaces & no padding; direct parser trims and
      # (for choose_hand* / choose_own_permanent) allows \s+ internally.
      regex_refuse_direct_accept = [
        {:choose_hand_card, "  a creature card  ", {:and, [:card, {:type, :creature}]}},
        {:choose_hand_card, "a  creature card", {:and, [:card, {:type, :creature}]}},
        {:choose_hand_cards_plural, "basic  land cards",
         {:and, [:card, {:type, :land}, {:supertype, :basic}]}},
        {:choose_own_permanent, "a  creature", {:and, [:permanent, {:type, :creature}]}},
        {:hand_reveal_card, " a Goblin ", {:subtype, "Goblin"}},
        {:copy_permanent_filter, " any Goblin on the battlefield ",
         {:and, [:permanent, {:subtype, "Goblin"}]}},
        {:permanent_trigger_filter, " a Goblin you control ",
         {:predicate, {:and, [:permanent, {:subtype, "Goblin"}, {:controller, :you}]}}}
      ]

      for {slot, raw, expected_ir} <- regex_refuse_direct_accept do
        refute Regex.match?(anchored[slot].regex, raw),
               "Expected :#{slot} regex to reject #{inspect(raw)}"

        assert {:ok, ^expected_ir} = Slots.parse_value(slot, raw, slot_ctx)
      end

      # Regex captures, parser refuses (exact error tags preserved)
      regex_capture_parser_refuse = [
        {:choose_hand_card, "a Foo permanent card", :invalid_choose_hand_card},
        {:choose_hand_card, "A Goblin Permanent Card", :invalid_choose_hand_card},
        {:choose_hand_card, "a nonland permanent card", :invalid_choose_hand_card},
        {:hand_reveal_card, "a Foo", :invalid_hand_reveal_card},
        {:hand_reveal_card, "an Arcane", :invalid_hand_reveal_card},
        {:hand_reveal_card, "a Plains or Plains", :duplicate_subtype_in_hand_reveal_card},
        {:choose_own_permanent, "a white or white creature", :invalid_choose_own_permanent},
        {:copy_permanent_filter, "a creature you control with power zero or greater",
         :invalid_pos_number},
        {:copy_permanent_filter, "a creature you control with power foo or greater",
         :invalid_pos_number},
        {:copy_permanent_filter, "any Equipment creature on the battlefield",
         :invalid_copy_permanent_filter},
        {:copy_permanent_filter, "any Foo on the battlefield", :invalid_copy_permanent_filter},
        {:permanent_trigger_filter, "a creature you control with toxic",
         :invalid_permanent_trigger_filter},
        {:permanent_trigger_filter, "a non-Gizmo creature you control", :invalid_subtype},
        {:permanent_trigger_filter, "a non-Equipment creature you control", :invalid_subtype},
        {:permanent_trigger_filter, "an Arcane you control", :invalid_permanent_subtype},
        {:permanent_trigger_filter, "a Foo you control", :invalid_permanent_subtype}
      ]

      for {slot, raw, expected_err_tag} <- regex_capture_parser_refuse do
        assert Regex.match?(anchored[slot].regex, raw),
               "Expected :#{slot} regex to capture #{inspect(raw)}"

        assert {:error, err} = Slots.parse_value(slot, raw, slot_ctx)
        assert elem(err, 0) == expected_err_tag
      end

      # Pre-existing permissiveness pinned explicitly (articles & duplicate hand color disjunction)
      assert {:ok,
              {:and, [:card, {:type, :creature}, {:or, [{:color, :white}, {:color, :white}]}]}} =
               Slots.parse_value(:choose_hand_card, "a white or white creature card", slot_ctx)

      assert {:ok, {:and, [:card, {:type, :artifact}]}} =
               Slots.parse_value(:choose_hand_card, "a artifact card", slot_ctx)

      assert {:ok, {:and, [:permanent, {:type, :land}]}} =
               Slots.parse_value(:choose_own_permanent, "an land", slot_ctx)

      # Adjacent amounts: word numbers accepted in copy_permanent_filter vs digits-only in permanent_trigger_filter
      assert {:ok,
              {:and,
               [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, 2}]}} =
               Slots.parse_value(
                 :copy_permanent_filter,
                 "a creature you control with power two or greater",
                 slot_ctx
               )

      refute Regex.match?(
               anchored[:permanent_trigger_filter].regex,
               "a creature you control with power two or greater"
             )

      assert {:ok,
              {:predicate,
               {:and,
                [
                  :permanent,
                  {:type, :creature},
                  {:controller, :you},
                  {:stat_cmp, :power, :lte, 0}
                ]}}} =
               Slots.parse_value(
                 :permanent_trigger_filter,
                 "a creature you control with power 0 or less",
                 slot_ctx
               )
    end

    test "permanent_trigger_filter keyword rule preserves direct/traced lexical capture and template boundary suffixes",
         %{library: lib, slot_ctx: slot_ctx, compiled_anchored: anchored} do
      # Direction 1: Double space after "with" fails slot regex / template boundary,
      # succeeds in direct parse_value & parse_value_with_trace with exact keyword trace ID.
      for {kw, atom, trace_id} <- [
            {"flying", :flying, "keyword:flying"},
            {"first strike", :first_strike, "keyword:first_strike"}
          ] do
        phrase = "a creature you control with  " <> kw

        expected_ir =
          {:predicate,
           {:and, [:permanent, {:type, :creature}, {:controller, :you}, {:keyword, atom}]}}

        refute Regex.match?(anchored[:permanent_trigger_filter].regex, phrase)

        assert {:ok, ^expected_ir} =
                 Slots.parse_value(:permanent_trigger_filter, phrase, slot_ctx)

        assert {:ok, ^expected_ir, %{subject_ids: [], nested_ids: [^trace_id], breakdowns: []}} =
                 Slots.parse_value_with_trace(:permanent_trigger_filter, phrase, slot_ctx)

        line = "Whenever #{phrase} enters, draw a card."
        ab = %Normalizer.NormalizedAbility{line: 1, text: line, raw: line, bullets: nil}
        assert [] = Matcher.all_matches(lib, ab, spell_card?: false)
      end

      # Direction 2: Synthetic hyphenated keyword in ctx.keywords captures in compiled template
      # regex (preserving suffix) but is rejected by direct & traced parser's [A-Za-z ]+ capture.
      synth_ctx = %{keywords: %{"trial-ward" => %{atom: :trial_ward}}}
      synth_phrase = "a creature you control with trial-ward"

      {:ok, synth_pref} =
        Slots.compile_pattern(
          "Whenever {filter:permanent_trigger_filter} enters, ",
          synth_ctx,
          false
        )

      assert [^synth_phrase, "draw a card."] =
               Regex.run(
                 synth_pref.regex,
                 "Whenever #{synth_phrase} enters, draw a card.",
                 capture: :all_but_first
               )

      assert {:error, {:invalid_permanent_trigger_filter, ^synth_phrase}} =
               Slots.parse_value(:permanent_trigger_filter, synth_phrase, synth_ctx)

      assert {:error, {:invalid_permanent_trigger_filter, ^synth_phrase}} =
               Slots.parse_value_with_trace(:permanent_trigger_filter, synth_phrase, synth_ctx)

      # Unchanged template capture, suffix, and keyword trace identity for valid multi-word keyword
      enters_pref = Enum.find(lib.prefixes, &(&1.id == "trigger_permanent_enters"))
      valid_line = "Whenever a creature you control with first strike enters, draw a card."

      assert ["a creature you control with first strike", "draw a card."] =
               Regex.run(enters_pref.compiled.regex, valid_line, capture: :all_but_first)

      ab_valid = %Normalizer.NormalizedAbility{
        line: 1,
        text: valid_line,
        raw: valid_line,
        bullets: nil
      }

      assert [{ir, meta}] = Matcher.all_matches(lib, ab_valid, spell_card?: false)
      assert meta.template_ids == ["trigger_permanent_enters", "draw_card_singular"]
      assert meta.nested_template_ids == ["keyword:first_strike"]
      assert "keyword:first_strike" in meta.line_template_ids[1]

      assert ir.filter ==
               {:predicate,
                {:and,
                 [:permanent, {:type, :creature}, {:controller, :you}, {:keyword, :first_strike}]}}
    end
  end

  describe "5. Widening-capture counterexamples" do
    test "demonstrates concrete slot stealing and template competition if slot boundaries are naively widened",
         %{library: lib} do
      # Counterexample 1: Greedy [^.\n]+ for :copy_permanent_filter in enter_as_copy steals the ", except ..." tail
      wide_copy_rx =
        Regex.compile!(
          "\\AYou may have \\{SELF\\} enter as a copy of (?<slot_what>[^.\\n]+)\\.\\z",
          "su"
        )

      except_line =
        "You may have {SELF} enter as a copy of an artifact or creature you control, except it's an artifact in addition to its other types."

      assert [
               "an artifact or creature you control, except it's an artifact in addition to its other types"
             ] = Regex.run(wide_copy_rx, except_line, capture: :all_but_first)

      real_copy_tmpl = Enum.find(lib.abilities, &(&1.id == "enter_as_copy"))
      assert nil == Regex.run(real_copy_tmpl.compiled.regex, except_line)

      # Counterexample 2: Non-greedy [^,\n]+? fails on internal comma ("a nontoken, non-Elf ..."),
      # while greedy [^\n]+ steals across ", draw a card, then discard a card."
      narrow_no_comma_rx =
        Regex.compile!("\\AWhenever (?<slot_filter>[^,\\n]+?) enters, (.*)\\z", "su")

      comma_line = "Whenever a nontoken, non-Elf creature you control enters, draw a card."
      assert nil == Regex.run(narrow_no_comma_rx, comma_line)

      wide_greedy_counters_rx =
        Regex.compile!(
          "\\AWhenever one or more \\+1/\\+1 counters are put on (?<slot_who>[^\\n]+), (.*)\\z",
          "su"
        )

      multi_comma_line =
        "Whenever one or more +1/+1 counters are put on a creature you control, draw a card, then discard a card."

      assert ["a creature you control, draw a card", "then discard a card."] =
               Regex.run(wide_greedy_counters_rx, multi_comma_line, capture: :all_but_first)

      # Counterexample 3: Non-greedy [^.\n]+? in additional_cost_choice splits at noun-internal " or "
      wide_choice_rx =
        Regex.compile!(
          "\\AAs an additional cost to cast \\{SELF\\}, (?<slot_a>[^.\\n]+?) or (?<slot_b>[^.\\n]+)\\.\\z",
          "su"
        )

      choice_line =
        "As an additional cost to cast {SELF}, sacrifice an artifact or creature or pay {1}{W}."

      assert ["sacrifice an artifact", "creature or pay {1}{W}"] =
               Regex.run(wide_choice_rx, choice_line, capture: :all_but_first)

      real_choice_tmpl = Enum.find(lib.abilities, &(&1.id == "additional_cost_choice"))

      assert ["sacrifice an artifact or creature", "pay {1}{W}"] =
               Regex.run(real_choice_tmpl.compiled.regex, choice_line, capture: :all_but_first)
    end
  end

  describe "6. P15 boundary controls (pre-existing defects pinned separately)" do
    test "Control 1: 'exile two cards from your graveyard' captures in :additional_cost regex but fails parser due to omitted trailing optional capture",
         %{library: lib, slot_ctx: slot_ctx} do
      {:ok, pat} = Slots.compile_pattern("{c:additional_cost}", slot_ctx, true)

      missing_cap = "exile two cards from your graveyard"
      with_creature = "exile two creature cards from your graveyard"

      # Regex accepts both
      assert [^missing_cap] = Regex.run(pat.regex, missing_cap, capture: :all_but_first)
      assert [^with_creature] = Regex.run(pat.regex, with_creature, capture: :all_but_first)

      # Root cause: Erlang/Elixir Regex.run omits trailing unmatched optional group (creature )?
      assert [^missing_cap, "two"] =
               Regex.run(
                 ~r/^exile ([a-z]+|[1-9][0-9]*) (creature )?cards from your graveyard$/,
                 missing_cap
               )

      assert [^with_creature, "two", "creature "] =
               Regex.run(
                 ~r/^exile ([a-z]+|[1-9][0-9]*) (creature )?cards from your graveyard$/,
                 with_creature
               )

      # Current behavior preserved (proposed correction parked separately)
      assert {:error, {:invalid_additional_cost, ^missing_cap}} =
               Slots.parse_value(:additional_cost, missing_cap, slot_ctx)

      assert {:ok,
              %{
                id: :exile,
                cost: [{:exile_from_graveyard, {:and, [:card, {:type, :creature}]}, 2}]
              }} =
               Slots.parse_value(:additional_cost, with_creature, slot_ctx)

      ab_missing = %Normalizer.NormalizedAbility{
        line: 1,
        text:
          "As an additional cost to cast {SELF}, exile two cards from your graveyard or pay {1}{W}.",
        raw:
          "As an additional cost to cast {SELF}, exile two cards from your graveyard or pay {1}{W}.",
        bullets: nil
      }

      assert [] = Matcher.all_matches(lib, ab_missing, spell_card?: true)
    end

    test "Control 2: 'Discard a noncreature, nonland card' captures in :cost_list regex but breaks at comma cost-list splitter",
         %{library: lib, slot_ctx: slot_ctx} do
      {:ok, pat} = Slots.compile_pattern("{costs:cost_list}: ", slot_ctx, false)
      line = "Discard a noncreature, nonland card: Draw a card."

      assert ["Discard a noncreature, nonland card", "Draw a card."] =
               Regex.run(pat.regex, line, capture: :all_but_first)

      # Cost-list splitter breaks on ", " before discard noun parsing runs
      assert {:error, {:unknown_cost_element, "Discard a noncreature"}} =
               Slots.parse_value(:cost_list, "Discard a noncreature, nonland card", slot_ctx)

      ab = %Normalizer.NormalizedAbility{line: 1, text: line, raw: line, bullets: nil}
      assert [] = Matcher.all_matches(lib, ab, spell_card?: false)

      # Contrast: :hand_card_filter owns the exact same noun phrase without a comma cost splitter
      assert {:ok, {:and, [:card, {:not, {:type, :creature}}, {:not, {:type, :land}}]}} =
               Slots.parse_value(:hand_card_filter, "a noncreature, nonland card", slot_ctx)
    end
  end

  describe "7. Long near-miss matching cost (no catastrophic backtracking)" do
    test "long near-miss phrases fail quickly across all six family regexes and Matcher", %{
      library: lib,
      compiled_anchored: anchored
    } do
      long_inputs = [
        {:choose_hand_card, "a " <> String.duplicate("white or ", 120) <> "permanent card"},
        {:choose_hand_card, "a " <> String.duplicate("nonland ", 150) <> "permanent card"},
        {:choose_hand_cards_plural, String.duplicate("basic ", 150) <> "land cards"},
        {:hand_reveal_card, "a " <> String.duplicate("Plains or ", 120) <> "Swamp"},
        {:choose_own_permanent, "another " <> String.duplicate("white or ", 120) <> "creature"},
        {:copy_permanent_filter,
         "a creature you control with power " <> String.duplicate("nine ", 150) <> "or greater"},
        {:permanent_trigger_filter,
         "a nontoken, non-Elf creature you control with " <>
           String.duplicate("flying ", 150) <> "enters"}
      ]

      {us_regex, _} =
        :timer.tc(fn ->
          for {slot, text} <- long_inputs do
            refute Regex.match?(anchored[slot].regex, text)
          end
        end)

      assert us_regex < 50_000,
             "Expected long near-miss slot regex checks under 50ms, took #{us_regex}us"

      long_lines = [
        "Whenever a nontoken, non-Elf creature you control with " <>
          String.duplicate("first strike ", 80) <> "enters, draw a card.",
        "Put a " <>
          String.duplicate("nonland ", 100) <>
          "permanent card from your hand onto the battlefield.",
        "You may have {SELF} enter as a copy of " <>
          String.duplicate("an artifact or creature ", 60) <> "you control.",
        "Return another " <>
          String.duplicate("white or blue ", 80) <> "creature you control to its owner's hand."
      ]

      {us_matcher, _} =
        :timer.tc(fn ->
          for text <- long_lines do
            ab = %Normalizer.NormalizedAbility{line: 1, text: text, raw: text, bullets: nil}
            assert [] = Matcher.all_matches(lib, ab, spell_card?: false)
          end
        end)

      assert us_matcher < 200_000,
             "Expected long near-miss Matcher checks under 200ms, took #{us_matcher}us"
    end
  end

  # --- Helpers ---

  defp assert_unique_match(lib, text, spell?, expected_tids, ir_check) do
    ab = %Normalizer.NormalizedAbility{line: 1, text: text, raw: text, bullets: nil}
    matches = Matcher.all_matches(lib, ab, spell_card?: spell?)

    assert [{ir, meta}] = matches,
           "Expected unique match #{inspect(expected_tids)} for #{inspect(text)}, got #{length(matches)}: #{inspect(Enum.map(matches, &elem(&1, 1).template_ids))}"

    assert meta.template_ids == expected_tids
    assert ir_check.(ir), "IR mismatch for #{inspect(text)}: #{inspect(ir)}"
  end
end
