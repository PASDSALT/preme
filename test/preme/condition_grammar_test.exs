defmodule Preme.ConditionGrammarTest do
  @moduledoc """
  Contract, referent, ambiguity, overlap-exclusion, and Sedge Sliver end-to-end
  regression tests for `Preme.Templates.ConditionGrammar`.
  """

  use ExUnit.Case, async: true

  import Preme.Test.Vintage, only: [entry: 1]

  alias Preme.Characteristics
  alias Preme.Engine
  alias Preme.IR.Validator
  alias Preme.Templates
  alias Preme.Templates.ConditionGrammar
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Slots

  setup_all do
    lib = Templates.load!()
    %{lib: lib}
  end

  describe "Sedge Sliver end-to-end regression" do
    test "compiles uniquely through static_singular_pt_as_long_as_control_basic_land_type with exact IR and runtime P/T",
         %{lib: lib} do
      sedge_info = %{name: "Sedge Sliver", types: [:creature], subtypes: ["Sliver"]}

      oracle_text =
        """
        All Sliver creatures have "This creature gets +1/+1 as long as you control a Swamp."
        All Slivers have "{B}: Regenerate this permanent."
        """
        |> String.trim()

      [line1, line2] = Normalizer.normalize(oracle_text, sedge_info)

      assert [{ab1, meta1}] = Matcher.all_matches(lib, line1, spell_card?: false)
      assert meta1.template_ids == ["static_plural_have_ability"]

      assert meta1.nested_template_ids == [
               "static_singular_pt_as_long_as_control_basic_land_type"
             ]

      assert %{
               kind: :static,
               filter: {:and, [:permanent, {:type, :creature}, {:subtype, "Sliver"}]},
               modifications: [
                 {:layer6,
                  {:grant_ability,
                   %{
                     kind: :static,
                     filter: :self,
                     condition:
                       {:exists,
                        {:objects_in, :battlefield,
                         {:and, [:permanent, {:subtype, "Swamp"}, {:controller, :you}]}}},
                     modifications: [{:layer7c, {:modify_pt, {1, 1}}}],
                     source_zones: [:battlefield]
                   }}}
               ]
             } = ab1

      assert [{_ab2, meta2}] = Matcher.all_matches(lib, line2, spell_card?: false)
      assert meta2.template_ids == ["static_plural_have_ability"]
      assert meta2.nested_template_ids == ["activated_cost_colon", "regenerate_object"]

      # Inner granted ability alone must also match uniquely (never competing with static_pt_as_long_as).
      inner = %Normalizer.NormalizedAbility{
        line: 1,
        text: "{SELF} gets +1/+1 as long as you control a Swamp.",
        raw: "This creature gets +1/+1 as long as you control a Swamp.",
        bullets: nil
      }

      assert [{_inner_ab, inner_meta}] = Matcher.all_matches(lib, inner, spell_card?: false)
      assert inner_meta.template_ids == ["static_singular_pt_as_long_as_control_basic_land_type"]

      # Direct :static_condition parse rejects Swamp because basic-land subtype checks are
      # explicitly excluded to protect static_singular_pt_as_long_as_control_basic_land_type.
      assert {:error, {:unknown_creature_type_in_condition, "Swamp"}} =
               ConditionGrammar.parse(:static_condition, "you control a Swamp")

      static_contract = ConditionGrammar.contract_for_position!(:static_condition)
      excl = Map.fetch!(static_contract.overlap_exclusions, :control_permanent_subtype)
      assert "static_singular_pt_as_long_as_control_basic_land_type" in excl.templates

      # Runtime end-to-end verification: 2/2 without a Swamp, 3/3 with a Swamp.
      {:ok, no_swamp, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b],
          step: :precombat_main,
          players: %{
            a: %{battlefield: [entry("Sedge Sliver")], library: [entry("Mountain")]},
            b: %{battlefield: [entry("Swamp")], library: [entry("Swamp")]}
          }
        })

      sliver_id =
        Enum.find(no_swamp.zones.battlefield, &(no_swamp.objects[&1].base.name == "Sedge Sliver"))

      {:ok, chars_no_swamp} = Characteristics.get(no_swamp, sliver_id)
      assert {chars_no_swamp.power, chars_no_swamp.toughness} == {2, 2}

      {:ok, with_swamp, _} =
        Engine.from_setup(%{
          turn_order: [:a, :b],
          step: :precombat_main,
          players: %{
            a: %{
              battlefield: [entry("Sedge Sliver"), entry("Swamp")],
              library: [entry("Mountain")]
            },
            b: %{battlefield: [], library: [entry("Swamp")]}
          }
        })

      sliver_id2 =
        Enum.find(
          with_swamp.zones.battlefield,
          &(with_swamp.objects[&1].base.name == "Sedge Sliver")
        )

      {:ok, chars_with_swamp} = Characteristics.get(with_swamp, sliver_id2)
      assert {chars_with_swamp.power, chars_with_swamp.toughness} == {3, 3}
    end
  end

  describe "contract and rule invariants" do
    test "every rule category and referent satisfies every position contract where it is enabled" do
      for pos <- ConditionGrammar.positions() do
        contract = ConditionGrammar.contract_for_position!(pos)
        enabled = ConditionGrammar.rules_for_position(pos)
        assert enabled != [], "Position :#{pos} has no enabled condition rules"

        for {rule, _pos_opts} <- enabled do
          assert rule.category in contract.allowed_categories,
                 "Rule :#{rule.id} category :#{rule.category} not in :#{pos}.allowed_categories"

          disallowed = rule.referents -- contract.allowed_referents

          assert disallowed == [],
                 "Rule :#{rule.id} declares referents #{inspect(disallowed)} forbidden by :#{pos}"

          refute Map.has_key?(contract.overlap_exclusions, rule.id),
                 "Rule :#{rule.id} is both enabled and in :#{pos}.overlap_exclusions"
        end
      end
    end

    test "non-trigger positions forbid trigger-only referents in their contracts and rules" do
      trigger_only_refs = [:triggering_player, :triggering_object, :self_lki]

      non_trigger_positions = [
        :static_condition,
        :self_condition,
        :self_as_long_as_condition,
        :activation_condition,
        :unless_condition,
        :sentence_if_condition
      ]

      for pos <- non_trigger_positions do
        contract = ConditionGrammar.contract_for_position!(pos)
        leaked = Enum.filter(trigger_only_refs, &(&1 in contract.allowed_referents))

        assert leaked == [],
               "Non-trigger position :#{pos} permits trigger-only referents: #{inspect(leaked)}"
      end
    end

    test "every enabled rule sample passes both regex capture and unambiguous parse in every enabled position" do
      for pos <- ConditionGrammar.positions() do
        contract = ConditionGrammar.contract_for_position!(pos)
        rx = Regex.compile!("\\A" <> ConditionGrammar.regex_fragment(pos) <> "\\z", "su")

        for {rule, pos_opts} <- ConditionGrammar.rules_for_position(pos) do
          body = sample_body_for(rule, pos_opts)
          raw = contract.prefix <> body

          assert Regex.match?(rx, raw),
                 "regex_fragment(:#{pos}) failed to capture sample #{inspect(raw)} for rule :#{rule.id}"

          assert {:ok, ir} = ConditionGrammar.parse(pos, raw),
                 "parse(:#{pos}, #{inspect(raw)}) failed for rule :#{rule.id}"

          assert :ok == Validator.validate_cond_expr(ir)

          # Verify actual IR referents are permitted by the position contract.
          ir_refs = ConditionGrammar.extract_referents(ir)
          assert ir_refs -- contract.allowed_referents == []

          # Verify Validator accepts static/activation abilities built from every rule enabled there.
          if pos == :static_condition do
            ab = %{
              id: {:line, 1},
              line: 1,
              kind: :static,
              filter: :self,
              condition: ir,
              modifications: [{:layer7c, {:modify_pt, {1, 1}}}],
              source_zones: [:battlefield]
            }

            assert :ok == Validator.validate_ability(ab),
                   "Validator rejected static ability with rule :#{rule.id} IR #{inspect(ir)}"
          end
        end
      end
    end

    test "every documented overlap exclusion names existing templates and preserves unique whole-line matches",
         %{lib: lib} do
      all_template_ids =
        MapSet.new(
          Enum.map(lib.abilities, & &1.id) ++
            Enum.map(lib.prefixes, & &1.id) ++
            Enum.map(lib.clauses, & &1.id)
        )

      for pos <- ConditionGrammar.positions(),
          {rule_id, excl} <- ConditionGrammar.contract_for_position!(pos).overlap_exclusions do
        assert is_binary(excl.reason) and byte_size(excl.reason) > 0
        assert excl.templates != []

        for tid <- excl.templates, not String.ends_with?(tid, ":*") do
          assert MapSet.member?(all_template_ids, tid),
                 "Overlap exclusion :#{rule_id} in :#{pos} names unknown template #{inspect(tid)}"
        end
      end

      # Spot-check every protected competing sentence matches uniquely with zero ambiguity.
      protected_sentences = [
        {"{SELF} gets +1/+1 as long as an opponent controls a red permanent.",
         "static_singular_pt_as_long_as_opponent_color_perm", false},
        {"{SELF} gets +1/+1 as long as you control a Swamp.",
         "static_singular_pt_as_long_as_control_basic_land_type", false},
        {"As long as you control an artifact, {SELF} gets +1/+1 and has flying.",
         "static_as_long_as_control_artifact_pt_keywords", false},
        {"{SELF} gets +1/+1 as long as you control two or more lands.",
         "static_singular_pt_as_long_as_n_lands", false},
        {"{SELF} gets +1/+1 as long as you control three or more artifacts.",
         "static_singular_pt_as_long_as_n_artifacts", false},
        {"{SELF} has flying as long as you control three or more artifacts.",
         "static_singular_keywords_as_long_as_n_artifacts", false},
        {"When {SELF} enters, if you control an artifact, draw a card.",
         "trigger_self_enters_if_control_artifact", false},
        {"{SELF} enters tapped unless you control a Swamp.", "self_enters_tapped_unless_subtype",
         false},
        {"If {SELF} was kicked, draw a card.", "if_kicked:draw_card_singular", true}
      ]

      for {line, expected_owner, spell?} <- protected_sentences do
        ab = %Normalizer.NormalizedAbility{line: 1, text: line, raw: line, bullets: nil}
        matches = Matcher.all_matches(lib, ab, spell_card?: spell?)

        assert [{_compiled, meta}] = matches,
               "Expected unique match for protected line #{inspect(line)}, got #{length(matches)} matches: #{inspect(Enum.map(matches, &elem(&1, 1).template_ids))}"

        assert expected_owner in meta.template_ids
      end
    end

    test "positive number words stay in exact parity with Slots" do
      slots_pos = Slots.manifest_tables().pos_number_words

      for {word, n} <- slots_pos do
        assert {:ok, {:cmp, :gte, {:count, {:objects_in, :your_graveyard, :card}}, ^n}} =
                 ConditionGrammar.parse(
                   :static_condition,
                   "there are #{word} or more cards in your graveyard"
                 )
      end
    end
  end

  describe "explicit ambiguity and referent enforcement" do
    test "overlapping rules fail loudly with :ambiguous_condition instead of silently choosing by order" do
      contract = ConditionGrammar.contract_for_position!(:static_condition)

      r1 = %{
        id: :rule_one,
        kind: :literal,
        text: "you have no cards in hand",
        category: :hand_exile,
        referents: [],
        ir: {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 0}
      }

      r2 = %{
        id: :rule_two,
        kind: :literal,
        text: "you have no cards in hand",
        category: :hand_exile,
        referents: [],
        ir: :any_opponent_has_no_cards_in_hand
      }

      assert {:error, {:ambiguous_condition, :static_condition, [:rule_one, :rule_two], _}} =
               err =
               ConditionGrammar.parse_with_rules(
                 :static_condition,
                 "you have no cards in hand",
                 [{r1, %{}}, {r2, %{}}],
                 contract
               )

      {:error, reason} = err
      assert Slots.ambiguity_error?(reason)
    end

    test "parse_with_rules fails closed if a rule produces a referent forbidden by the position contract" do
      static_contract = ConditionGrammar.contract_for_position!(:static_condition)

      leaked_rule = %{
        id: :leaked_triggering_player,
        kind: :literal,
        text: "that player has no cards in hand",
        category: :triggering_player,
        referents: [:triggering_player],
        ir: {:cmp, :eq, {:count, {:objects_in, {:hand_of, :triggering_player}, :card}}, 0}
      }

      assert {:error,
              {:forbidden_condition_referent, :static_condition, [:triggering_player],
               "that player has no cards in hand"}} =
               ConditionGrammar.parse_with_rules(
                 :static_condition,
                 "that player has no cards in hand",
                 [{leaked_rule, %{}}],
                 static_contract
               )
    end

    test "referent bindings stay distinct across controller, opponent, self, LKI self, enchanted object, and triggering player" do
      assert {:ok, {:exists, {:objects_in, :exile, {:and, [:card, {:owner, :you}]}}}} =
               ConditionGrammar.parse(:static_condition, "you own a card in exile")

      assert {:ok, {:exists, {:objects_in, :exile, {:and, [:card, {:owner, :opponent}]}}}} =
               ConditionGrammar.parse(:static_condition, "an opponent owns a card in exile")

      assert {:ok, {:cmp, :gte, {:object_stat, :power, :self}, 4}} =
               ConditionGrammar.parse(:activation_condition, "{SELF}'s power is 4 or greater")

      assert {:ok, {:matches, :enchanted_object, {:not, :tapped}}} =
               ConditionGrammar.parse(:activation_condition, "enchanted creature is untapped")

      assert {:ok, {:not, {:lki_matches, :self, {:subtype, "Demon"}}}} =
               ConditionGrammar.parse(:self_dies_condition, "if it wasn't a Demon")

      assert {:ok, {:cmp, :eq, {:count, {:objects_in, {:hand_of, :triggering_player}, :card}}, 0}} =
               ConditionGrammar.parse(
                 :opponent_hand_condition,
                 "if that player has no cards in hand"
               )
    end
  end

  defp sample_body_for(%{kind: :literal, text: text}, _pos_opts), do: text

  defp sample_body_for(%{id: :life_above_starting}, %{form: :more_than_starting}),
    do: "you have at least 7 life more than your starting life total"

  defp sample_body_for(%{id: :self_counters_plural}, %{form: :bare_has}),
    do: "has three or more +1/+1 counters on it"

  defp sample_body_for(%{id: :self_counters_plural}, %{form: :it_has}),
    do: "it has three or more +1/+1 counters on it"

  defp sample_body_for(%{id: :self_counter_singular}, %{form: :it_has}),
    do: "it has a divinity counter on it"

  defp sample_body_for(%{sample_phrase: phrase}, _pos_opts), do: phrase
end
