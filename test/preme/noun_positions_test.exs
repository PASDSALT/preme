defmodule Preme.NounPositionsTest do
  @moduledoc """
  Direct unit tests for `Preme.Templates.NounPositions`, verifying single-source
  position definitions, derived non-capturing boundary regexes, parser/regex
  agreement, trace provenance, and manifest exposure.
  """

  use ExUnit.Case, async: true

  alias Preme.Templates
  alias Preme.Templates.NounPositions
  alias Preme.Templates.Slots

  setup_all do
    lib = Templates.load!()

    slot_ctx = %{
      subjects: lib.subjects_by_domain,
      keywords: lib.keywords,
      subject_parts: lib.subject_parts
    }

    %{library: lib, slot_ctx: slot_ctx}
  end

  test "positions/0, position?/1, and spec_for_position/1 cover the 6-position family" do
    assert NounPositions.positions() == [
             :choose_hand_card,
             :choose_hand_cards_plural,
             :hand_reveal_card,
             :choose_own_permanent,
             :copy_permanent_filter,
             :permanent_trigger_filter
           ]

    for pos <- NounPositions.positions() do
      assert NounPositions.position?(pos)
    end

    refute NounPositions.position?(:sac_permanent_filter)
    refute NounPositions.position?(:unknown_slot)

    assert is_map(NounPositions.spec_for_position(:choose_hand_card))
    assert is_map(NounPositions.spec_for_position(:choose_hand_cards_plural))
    assert is_map(NounPositions.spec_for_position(:choose_own_permanent))
    assert is_nil(NounPositions.spec_for_position(:permanent_trigger_filter))
    assert is_nil(NounPositions.spec_for_position(:copy_permanent_filter))
    assert is_nil(NounPositions.spec_for_position(:hand_reveal_card))
  end

  test "every derived regex_fragment compiles with zero inner capture groups", %{
    slot_ctx: slot_ctx
  } do
    for pos <- NounPositions.positions() do
      {:ok, pat} = Slots.compile_pattern("{v:#{pos}}", slot_ctx, true)

      assert {:ok, _} =
               Regex.compile("\\A(?:" <> NounPositions.regex_fragment(pos, %{}) <> ")\\z", "su")

      assert pat.slots == [{"v", pos}]
      # Count capturing groups via :re.inspect/2 on the compiled pattern: exactly 1 (slot_v)
      assert {:namelist, ["slot_v"]} = :re.inspect(pat.regex.re_pattern, :namelist)
    end
  end

  test "Slots.manifest_tables exposes NounPositions closed tables and noun lists directly" do
    tables = Slots.manifest_tables()
    assert tables.permanent_trigger_filter == NounPositions.permanent_trigger_literals()
    assert tables.copy_permanent_filter == NounPositions.copy_permanent_literals()
    assert tables.choose_own_permanent_nouns == NounPositions.choose_own_permanent_nouns()
    assert tables.choose_hand_card_nouns == NounPositions.choose_hand_card_nouns()
  end

  test "standalone parse/3 and parse_with_trace/3 preserve exact IR and keyword trace provenance" do
    assert {:ok, {:and, [:permanent_card, {:subtype, "Time Lord"}]},
            %{subject_ids: [], nested_ids: [], breakdowns: []}} =
             NounPositions.parse_with_trace(:choose_hand_card, "a Time Lord permanent card")

    assert {:ok,
            {:and,
             [:permanent, {:or, [{:type, :artifact}, {:type, :creature}]}, {:controller, :you}]},
            %{subject_ids: [], nested_ids: [], breakdowns: []}} =
             NounPositions.parse_with_trace(
               :copy_permanent_filter,
               "an artifact or creature you control"
             )

    assert {:ok,
            {:predicate,
             {:and, [:permanent, {:type, :creature}, {:controller, :you}, {:keyword, :flying}]}},
            %{subject_ids: [], nested_ids: ["keyword:flying"], breakdowns: []}} =
             NounPositions.parse_with_trace(
               :permanent_trigger_filter,
               "a creature you control with flying",
               %{keyword_lookup: %{"flying" => :flying}}
             )

    assert {:error, {:invalid_choose_hand_card, "a nonland permanent card"}} =
             NounPositions.parse(:choose_hand_card, "a nonland permanent card")
  end

  test "permanent_trigger_filter keyword rule separates template fragment from direct lexical capture and avoids per-dictionary regex caching" do
    # 1. Extra space after "with" is accepted by direct & traced parsing (trimmed before lookup)
    #    while refused by the finite template regex fragment.
    rx =
      Regex.compile!(
        "\\A" <>
          NounPositions.regex_fragment(:permanent_trigger_filter, %{
            keyword_lookup: %{"flying" => :flying, "first strike" => :first_strike}
          }) <> "\\z",
        "su"
      )

    for {kw_text, kw_atom, trace_id} <- [
          {"flying", :flying, "keyword:flying"},
          {"first strike", :first_strike, "keyword:first_strike"}
        ] do
      double_space = "a creature you control with  " <> kw_text
      refute Regex.match?(rx, double_space)

      expected_ir =
        {:predicate,
         {:and, [:permanent, {:type, :creature}, {:controller, :you}, {:keyword, kw_atom}]}}

      ctx = %{keyword_lookup: %{kw_text => kw_atom}}

      assert {:ok, ^expected_ir} =
               NounPositions.parse(:permanent_trigger_filter, double_space, ctx)

      assert {:ok, ^expected_ir, %{subject_ids: [], nested_ids: [^trace_id], breakdowns: []}} =
               NounPositions.parse_with_trace(:permanent_trigger_filter, double_space, ctx)
    end

    # 2. Synthetic hyphenated keyword context is captured by template fragment but refused
    #    by direct & traced parsing's ASCII-letter/space lexical capture.
    synth_ctx = %{keyword_lookup: %{"trial-ward" => :trial_ward}}
    synth_phrase = "a creature you control with trial-ward"

    synth_rx =
      Regex.compile!(
        "\\A" <> NounPositions.regex_fragment(:permanent_trigger_filter, synth_ctx) <> "\\z",
        "su"
      )

    assert Regex.match?(synth_rx, synth_phrase)

    assert {:error, {:invalid_permanent_trigger_filter, ^synth_phrase}} =
             NounPositions.parse(:permanent_trigger_filter, synth_phrase, synth_ctx)

    assert {:error, {:invalid_permanent_trigger_filter, ^synth_phrase}} =
             NounPositions.parse_with_trace(:permanent_trigger_filter, synth_phrase, synth_ctx)

    # 3. Direct parsing across distinct keyword dictionaries reuses one static compiled regex
    #    without adding a persistent_term entry per dictionary.
    _ =
      NounPositions.parse(
        :permanent_trigger_filter,
        "a creature you control with flying",
        %{keyword_lookup: %{"flying" => :flying}}
      )

    count_cached = fn ->
      :persistent_term.get()
      |> Enum.count(fn
        {{NounPositions, :rx, _, _}, _} -> true
        _ -> false
      end)
    end

    before_count = count_cached.()

    for idx <- 1..5 do
      kw = "synthetic keyword #{idx}"

      _ =
        NounPositions.parse(
          :permanent_trigger_filter,
          "a creature you control with #{kw}",
          %{keyword_lookup: %{kw => :"synth_#{idx}"}}
        )
    end

    assert count_cached.() == before_count
  end
end
