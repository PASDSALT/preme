defmodule Preme.AmountGrammarTest do
  @moduledoc """
  Contract, referent, ambiguity, overlap-exclusion, and shared-meaning
  regression tests for `Preme.Templates.AmountGrammar`.
  """

  use ExUnit.Case, async: true

  alias Preme.IR.Validator
  alias Preme.Templates
  alias Preme.Templates.AmountGrammar
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Slots

  setup_all do
    lib = Templates.load!()
    %{lib: lib}
  end

  describe "contract and rule invariants" do
    test "every enabled rule satisfies its position contract, regex capture, parser, referent, and Validator invariants" do
      for pos <- AmountGrammar.positions() do
        contract = AmountGrammar.contract_for_position!(pos)
        enabled = AmountGrammar.rules_for_position(pos)
        assert enabled != [], "Position :#{pos} has no enabled amount rules"

        rx = Regex.compile!("\\A" <> AmountGrammar.regex_fragment(pos) <> "\\z", "su")

        for {rule, surface} <- enabled do
          assert rule.category in contract.allowed_categories,
                 "Rule :#{rule.id} category :#{rule.category} not in :#{pos}.allowed_categories"

          disallowed_declared = rule.referents -- contract.allowed_referents

          assert disallowed_declared == [],
                 "Rule :#{rule.id} declares referents #{inspect(disallowed_declared)} forbidden by :#{pos}"

          refute Map.has_key?(contract.overlap_exclusions, rule.id),
                 "Rule :#{rule.id} is both enabled and in :#{pos}.overlap_exclusions"

          sample = sample_phrase_for(surface)

          assert Regex.match?(rx, sample),
                 "regex_fragment(:#{pos}) failed to capture sample #{inspect(sample)} for rule :#{rule.id}"

          assert {:ok, ir} = AmountGrammar.parse(pos, sample),
                 "parse(:#{pos}, #{inspect(sample)}) failed for rule :#{rule.id}"

          ir_refs = AmountGrammar.extract_referents(ir)

          assert ir_refs == Enum.sort(rule.referents),
                 "Rule :#{rule.id} IR referents #{inspect(ir_refs)} differ from declared #{inspect(rule.referents)}"

          assert ir_refs -- contract.allowed_referents == []

          validate_ir =
            case ir do
              {:count, {:objects_in, {:hand_of, {:anaphoric, :that_player}}, :card}} ->
                {:count, {:objects_in, {:hand_of, {:slot, :t1}}, :card}}

              other ->
                other
            end

          assert :ok == Validator.validate_value_expr(validate_ir, nil, MapSet.new([:t1])),
                 "Validator rejected IR for rule :#{rule.id}: #{inspect(validate_ir)}"
        end
      end
    end

    test "every documented overlap exclusion names existing templates and preserves unique competing matches",
         %{lib: lib} do
      all_template_ids =
        MapSet.new(
          Enum.map(lib.abilities, & &1.id) ++
            Enum.map(lib.prefixes, & &1.id) ++
            Enum.map(lib.clauses, & &1.id)
        )

      for pos <- AmountGrammar.positions(),
          {excl_id, excl} <- AmountGrammar.contract_for_position!(pos).overlap_exclusions do
        assert is_binary(excl.reason) and byte_size(excl.reason) > 0
        assert excl.templates != []

        for tid <- excl.templates do
          assert MapSet.member?(all_template_ids, tid),
                 "Overlap exclusion :#{excl_id} in :#{pos} names unknown template #{inspect(tid)}"
        end
      end

      protected_sentences = [
        {"{SELF}'s power and toughness are each equal to the number of lands you control.",
         "cda_pt_lands_you_control", false},
        {"{SELF} deals damage to target player equal to the number of lands you control.",
         "deal_damage_to_target_equal_to_lands", true},
        {"{SELF}'s power and toughness are each equal to the number of creature cards in your graveyard.",
         "cda_pt_creature_cards_your_gy", false},
        {"{SELF}'s power is equal to the number of instant and sorcery cards in your graveyard.",
         "static_power_cda_gy_instant_sorcery", false},
        {"{SELF} costs {1} less to cast for each creature on the battlefield.",
         "self_cost_reduction_for_each_creature_bf", false},
        {"You gain 1 life for each Elf you control.", "gain_n_life_per_subtype", true},
        {"You gain 1 life for each other creature you control.",
         "gain_n_life_per_other_creature_you_control", true}
      ]

      for {line, expected_owner, spell?} <- protected_sentences do
        ab = %Normalizer.NormalizedAbility{line: 1, text: line, raw: line, bullets: nil}
        matches = Matcher.all_matches(lib, ab, spell_card?: spell?)

        assert [{_compiled, meta}] = matches,
               "Expected unique match for protected line #{inspect(line)}, got #{length(matches)}: #{inspect(Enum.map(matches, &elem(&1, 1).template_ids))}"

        assert expected_owner in meta.template_ids
      end
    end

    test "vocabulary and closed literal tables stay in exact parity with Slots" do
      tables = Slots.manifest_tables()

      assert AmountGrammar.permanent_nouns() == tables.permanent_noun
      assert AmountGrammar.closed_literals(:dynamic_value) == tables.dynamic_value
      assert AmountGrammar.closed_literals(:for_each_value) == tables.for_each_value
      assert map_size(tables.dynamic_value) == 11
      assert map_size(tables.for_each_value) == 5

      {:ok, proper_pat} = Slots.compile_pattern("{n:proper_name}")

      assert Regex.source(proper_pat.regex) ==
               "\\A(?<slot_n>" <> AmountGrammar.proper_name_fragment() <> ")\\z"
    end

    test "unknown position queries fail explicitly" do
      assert {:error, {:unknown_amount_position, :unknown_value}} =
               AmountGrammar.contract_for_position(:unknown_value)

      assert_raise ArgumentError, ~r/unknown amount position/, fn ->
        AmountGrammar.contract_for_position!(:unknown_value)
      end

      refute AmountGrammar.position?(:unknown_value)
      assert AmountGrammar.position?(:dynamic_value)
      assert AmountGrammar.position?(:for_each_value)
    end
  end

  describe "shared meaning with distinct surfaces" do
    test "shared canonical rules produce identical IR across distinct surfaces while refusing swapped surfaces" do
      shared_pairs = [
        {:attacking_creatures, "the number of attacking creatures", "each attacking creature"},
        {:controlled_permanent_type, "the number of creatures you control",
         "each creature you control"},
        {:your_hand_cards, "the number of cards in your hand", "each card in your hand"}
      ]

      for {rule_id, dyn_text, fe_text} <- shared_pairs do
        assert Enum.any?(AmountGrammar.rules_for_position(:dynamic_value), fn {r, _} ->
                 r.id == rule_id
               end)

        assert Enum.any?(AmountGrammar.rules_for_position(:for_each_value), fn {r, _} ->
                 r.id == rule_id
               end)

        assert {:ok, ir_dyn} = AmountGrammar.parse(:dynamic_value, dyn_text)
        assert {:ok, ir_fe} = AmountGrammar.parse(:for_each_value, fe_text)
        assert ir_dyn == ir_fe

        assert {:error, {:invalid_dynamic_value, ^fe_text}} =
                 AmountGrammar.parse(:dynamic_value, fe_text)

        assert {:error, {:invalid_for_each_value, ^dyn_text}} =
                 AmountGrammar.parse(:for_each_value, dyn_text)
      end
    end

    test "preserves P9 subtype vs closed-literal diagnostic on mixed-case 'the number of Creatures you control'" do
      assert {:error, {:invalid_plural_subtype, "Creatures"}} =
               AmountGrammar.parse(:dynamic_value, "the number of Creatures you control")

      assert {:ok,
              {:count,
               {:objects_in, :battlefield,
                {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}} =
               AmountGrammar.parse(:dynamic_value, "The number of creatures you control")
    end
  end

  describe "explicit ambiguity and referent enforcement" do
    test "overlapping rules fail loudly with :ambiguous_amount instead of silently choosing by order" do
      contract = AmountGrammar.contract_for_position!(:dynamic_value)

      r1 =
        {%{id: :rule_one, category: :hand_count, referents: []},
         %{
           kind: :literal,
           text: "the number of cards in your hand",
           case_insensitive?: true,
           ir: {:count, {:objects_in, :your_hand, :card}}
         }}

      r2 =
        {%{id: :rule_two, category: :hand_count, referents: []},
         %{
           kind: :literal,
           text: "the number of cards in your hand",
           case_insensitive?: true,
           ir: {:mul, 2, {:count, {:objects_in, :your_hand, :card}}}
         }}

      assert {:error, {:ambiguous_amount, :dynamic_value, [:rule_one, :rule_two], _}} =
               err =
               AmountGrammar.parse_with_rules(
                 :dynamic_value,
                 "the number of cards in your hand",
                 [r1, r2],
                 contract
               )

      {:error, reason} = err
      assert Slots.ambiguity_error?(reason)
    end

    test "parse_with_rules fails closed if a rule produces a referent forbidden by the position contract" do
      fe_contract = AmountGrammar.contract_for_position!(:for_each_value)

      for {ref, ir, text} <- [
            {:self, {:object_stat, :power, :self}, "{SELF}'s power"},
            {:other,
             {:count,
              {:objects_in, :battlefield,
               {:and, [:other, :permanent, {:type, :creature}, {:controller, :you}]}}},
             "each other creature you control"},
            {:that_player, {:count, {:objects_in, {:hand_of, {:anaphoric, :that_player}}, :card}},
             "each card in that player's hand"},
            {:snow_mana_spent, :snow_mana_spent, "each {S} spent to cast {SELF}"}
          ] do
        leaked =
          {%{id: :leaked_rule, category: :battlefield_count, referents: [ref]},
           %{kind: :literal, text: text, case_insensitive?: false, ir: ir}}

        assert {:error, {:forbidden_amount_referent, :for_each_value, [^ref], ^text}} =
                 AmountGrammar.parse_with_rules(:for_each_value, text, [leaked], fe_contract)
      end
    end
  end

  defp sample_phrase_for(%{kind: :literal, text: text}), do: text
  defp sample_phrase_for(%{kind: :parameterized, sample_phrase: text}), do: text
end
