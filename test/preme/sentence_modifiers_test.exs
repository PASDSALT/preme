defmodule Preme.SentenceModifiersTest do
  @moduledoc """
  Direct unit tests for `Preme.Templates.SentenceModifiers`, verifying single
  ownership of ordinary modifier recognition, mode admissibility, body/sentence
  delimiting, clause/target admission, IR assembly, template-ID decoration,
  and diagnostic continuation parity.
  """
  use ExUnit.Case, async: true

  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer.NormalizedAbility
  alias Preme.Templates.SentenceModifiers

  setup_all do
    lib = Templates.load!()

    slot_ctx = %{
      subjects: lib.subjects_by_domain,
      keywords: lib.keywords,
      subject_parts: lib.subject_parts,
      library: lib
    }

    %{lib: lib, slot_ctx: slot_ctx}
  end

  test "closed modifier list, specs, and manifest tables are consistent" do
    assert SentenceModifiers.modifiers() == [:may, :if_kicked, :trailing_if, :then_sentence]

    for kind <- SentenceModifiers.modifiers() do
      assert SentenceModifiers.modifier?(kind)
      assert is_map(SentenceModifiers.spec_for(kind))
    end

    refute SentenceModifiers.modifier?(:may_pay_cost)
    refute SentenceModifiers.modifier?(:instead)
    assert is_nil(SentenceModifiers.spec_for(:unknown))

    tables = SentenceModifiers.manifest_tables()
    assert tables.modifiers == SentenceModifiers.modifiers()
    assert Map.keys(tables.modifier_specs) |> Enum.sort() == Enum.sort(tables.modifiers)
    assert tables.prefix_decorations == %{may: "may:", if_kicked: "if_kicked:"}
    assert tables.suffix_decorations == %{trailing_if: ":if"}
  end

  test "mode_allowed? and recognize_prefixes enforce exact mode and prefix boundaries" do
    assert SentenceModifiers.sentence_initial_mode?(:start)
    assert SentenceModifiers.sentence_initial_mode?(:sentence)
    refute SentenceModifiers.sentence_initial_mode?(:after_then)
    refute SentenceModifiers.sentence_initial_mode?(:after_and_controller)

    # :may allowed except after non-controller / singular-player " and "
    assert [{:atomic, :may, "draw a card."}] =
             SentenceModifiers.recognize_prefixes("You may draw a card.", :start)

    assert [{:atomic, :may, "draw a card."}] =
             SentenceModifiers.recognize_prefixes("you may draw a card.", :after_then)

    assert [{:atomic, :may, "draw a card."}] =
             SentenceModifiers.recognize_prefixes("you may draw a card.", :after_and_controller)

    assert [] ==
             SentenceModifiers.recognize_prefixes(
               "you may draw a card.",
               :after_and_non_controller
             )

    assert [] ==
             SentenceModifiers.recognize_prefixes(
               "you may draw a card.",
               {:after_and_singular_player, {:slot, :t1}}
             )

    # :if_kicked requires sentence-initial mode and excludes "instead " / " instead."
    assert [{:atomic, :if_kicked, "draw a card."}] =
             SentenceModifiers.recognize_prefixes("If {SELF} was kicked, draw a card.", :start)

    assert [{:atomic, :if_kicked, "draw a card."}] =
             SentenceModifiers.recognize_prefixes("If {SELF} was kicked, draw a card.", :sentence)

    assert [] ==
             SentenceModifiers.recognize_prefixes(
               "If {SELF} was kicked, draw a card.",
               :after_then
             )

    assert [] ==
             SentenceModifiers.recognize_prefixes(
               "If {SELF} was kicked, instead draw a card.",
               :start
             )

    assert [] ==
             SentenceModifiers.recognize_prefixes(
               "If {SELF} was kicked, draw a card instead.",
               :start
             )

    # :then_sentence requires :sentence and excludes "if " / "you may "
    assert [{:mode_transition, :then_sentence, "draw a card.", :after_then}] =
             SentenceModifiers.recognize_prefixes("Then draw a card.", :sentence)

    assert [] == SentenceModifiers.recognize_prefixes("Then draw a card.", :start)
    assert [] == SentenceModifiers.recognize_prefixes("Then you may draw a card.", :sentence)

    assert [] ==
             SentenceModifiers.recognize_prefixes("Then if you attacked, draw a card.", :sentence)
  end

  test "quote-aware split_first_sentence and delimit_single_sentence handle quoted periods" do
    quoted_single =
      ~s(create a token with "At the beginning of the end step, sacrifice this permanent.")

    assert {quoted_single, ""} == SentenceModifiers.split_first_sentence(quoted_single)
    assert {:ok, quoted_single} == SentenceModifiers.delimit_single_sentence(quoted_single)

    quoted_multi = ~s(you get an emblem with "Creatures you control get +1/+1." Draw a card.)

    assert {~s(you get an emblem with "Creatures you control get +1/+1."), "Draw a card."} ==
             SentenceModifiers.split_first_sentence(quoted_multi)

    assert :nomatch == SentenceModifiers.delimit_single_sentence(quoted_multi)

    assert {"Draw a card.", "Scry 1."} ==
             SentenceModifiers.split_first_sentence("Draw a card. Scry 1.")

    assert :nomatch == SentenceModifiers.delimit_single_sentence("Draw a card. Scry 1.")
  end

  test "admit_atomic_clause and admit_targets enforce single-clause, precedence, and target contracts",
       %{lib: lib} do
    draw_clause = Enum.find(lib.clauses, &(&1.id == "draw_card_singular"))
    gain_life_clause = Enum.find(lib.clauses, &(&1.id == "gain_life"))
    static_target_clause = Enum.find(lib.clauses, &(&1.id == "exile_target_players_graveyard"))
    cont_clause = Enum.find(lib.clauses, &(&1.continuation_mode != :any))

    assert :ok == SentenceModifiers.admit_atomic_clause(:may, draw_clause, lib)
    assert :ok == SentenceModifiers.admit_atomic_clause(:if_kicked, draw_clause, lib)

    # Explicit may_gain_life suppresses generic :may on gain_life, but NOT :if_kicked.
    assert :error == SentenceModifiers.admit_atomic_clause(:may, gain_life_clause, lib)
    assert :ok == SentenceModifiers.admit_atomic_clause(:if_kicked, gain_life_clause, lib)

    # Static YAML targets and non-:any continuation modes are refused for both atomic wrappers.
    assert :error == SentenceModifiers.admit_atomic_clause(:may, static_target_clause, lib)
    assert :error == SentenceModifiers.admit_atomic_clause(:if_kicked, static_target_clause, lib)

    if cont_clause do
      assert :error == SentenceModifiers.admit_atomic_clause(:may, cont_clause, lib)
      assert :error == SentenceModifiers.admit_atomic_clause(:if_kicked, cont_clause, lib)
    end

    # Target slot admission: :may allows outer slot targets; :if_kicked requires [].
    spec = %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
    assert :ok == SentenceModifiers.admit_targets(:may, [])
    assert :ok == SentenceModifiers.admit_targets(:may, [spec])
    assert :ok == SentenceModifiers.admit_targets(:if_kicked, [])
    assert :error == SentenceModifiers.admit_targets(:if_kicked, [spec])
  end

  test "recognize_trailing_if reuses :if_condition and enforces kickable target binding", %{
    slot_ctx: slot_ctx
  } do
    spell_spec = %TargetSpec{id: :t1, filter: :spell, count: 1}
    player_spec = %TargetSpec{id: :t1, filter: :player, count: 1}

    multi_spec = %TargetSpec{
      id: :t1,
      filter: {:and, [:permanent, {:type, :creature}]},
      count: {:up_to, 2}
    }

    assert {:ok, {:attacked_this_turn, :controller}, " Scry 1."} ==
             SentenceModifiers.recognize_trailing_if(
               " if you attacked this turn. Scry 1.",
               :start,
               {:draw_cards, :controller, 1},
               [],
               slot_ctx
             )

    assert {:ok, {:paid_cost?, :kicker, {:slot, :t1}}, ""} ==
             SentenceModifiers.recognize_trailing_if(
               " if it was kicked.",
               :start,
               {:counter_stack_object, {:slot, :t1}},
               [spell_spec],
               slot_ctx
             )

    assert {:ok, {:paid_cost?, :kicker}, ""} ==
             SentenceModifiers.recognize_trailing_if(
               " if it was kicked.",
               :sentence,
               {:draw_cards, :controller, 1},
               [],
               slot_ctx
             )

    assert :nomatch ==
             SentenceModifiers.recognize_trailing_if(
               " if it was kicked.",
               :start,
               {:draw_cards, {:slot, :t1}, 1},
               [player_spec],
               slot_ctx
             )

    assert :nomatch ==
             SentenceModifiers.recognize_trailing_if(
               " if it was kicked.",
               :start,
               {:destroy, {:slot, :t1}},
               [multi_spec],
               slot_ctx
             )

    assert :nomatch ==
             SentenceModifiers.recognize_trailing_if(
               " if it was kicked.",
               :start,
               {:tap, :triggering_object},
               [],
               slot_ctx
             )

    # Non-sentence-initial mode refused.
    assert :nomatch ==
             SentenceModifiers.recognize_trailing_if(
               " if you attacked this turn.",
               :after_and_controller,
               {:draw_cards, :controller, 1},
               [],
               slot_ctx
             )
  end

  test "assemble_ir, wrap_and_validate, and template-ID decorations stay canonical" do
    assert {:may, :controller, {:draw_cards, :controller, 1}} ==
             SentenceModifiers.assemble_ir(:may, {:draw_cards, :controller, 1}, nil)

    assert {:may_pay_cost, {:controller_of, {:slot, :t1}}, [mana: %{generic: 2}],
            %{
              if_paid: nil,
              if_not_paid: {:may, :controller, {:counter_stack_object, {:slot, :t1}}},
              bind_players?: false
            }} ==
             SentenceModifiers.assemble_ir(
               :may,
               {:counter_unless_pays, {:controller_of, {:slot, :t1}}, [mana: %{generic: 2}],
                {:slot, :t1}},
               nil
             )

    assert {:ok, {:if, {:paid_cost?, :kicker}, {:draw_cards, :controller, 1}, nil}} ==
             SentenceModifiers.wrap_and_validate(
               :if_kicked,
               {:draw_cards, :controller, 1},
               nil,
               MapSet.new()
             )

    # Validation failure on dangling target slot is caught by wrap_and_validate.
    assert {:error, _} =
             SentenceModifiers.wrap_and_validate(
               :may,
               {:destroy, {:slot, :t1}},
               nil,
               MapSet.new()
             )

    assert SentenceModifiers.decorate_template_id(:may, "draw_card_singular") ==
             "may:draw_card_singular"

    assert SentenceModifiers.decorate_template_id(:if_kicked, "draw_card_singular") ==
             "if_kicked:draw_card_singular"

    assert SentenceModifiers.decorate_template_id(:trailing_if, "draw_card_singular") ==
             "draw_card_singular:if"

    assert {:ok, "draw_card_singular"} ==
             SentenceModifiers.strip_prefix_decoration("may:draw_card_singular")

    assert {:ok, "draw_card_singular"} ==
             SentenceModifiers.strip_prefix_decoration("if_kicked:draw_card_singular")

    assert :none == SentenceModifiers.strip_prefix_decoration("modal:trigger_self_enters")

    assert "deal_damage" ==
             SentenceModifiers.strip_wrapper_decorations("if_kicked:may:deal_damage:if")
  end

  test "diagnostic continuations mirror ordinary admissibility and inspect sentences after trailing if",
       %{lib: lib, slot_ctx: slot_ctx} do
    # Prefix diagnostic continuations derive directly from recognize_prefixes/2.
    assert [] ==
             SentenceModifiers.diagnostic_prefix_continuations(
               "you may draw a card.",
               :after_and_non_controller
             )

    assert [] ==
             SentenceModifiers.diagnostic_prefix_continuations(
               "Then you may draw a card.",
               :sentence
             )

    assert [{"draw a card.", :start}] ==
             SentenceModifiers.diagnostic_prefix_continuations(
               "you may draw a card.",
               :after_then
             )

    assert {[], [{"Scry 1.", :sentence}]} ==
             SentenceModifiers.diagnostic_trailing_if_continuations(
               " if you attacked this turn. Scry 1.",
               :start,
               slot_ctx
             )

    assert {[], []} ==
             SentenceModifiers.diagnostic_trailing_if_continuations(
               " if you attacked this turn. Scry 1.",
               :after_and_controller,
               slot_ctx
             )

    # End-to-end check: a duplicate subject in a sentence following a trailing-if sentence
    # is now reached by Matcher.diagnose_ambiguities/3.
    dup_subj =
      lib.subjects_by_domain.object
      |> Enum.find(&(&1.id == "target_creature"))

    # Add a synthetic flat subject colliding with target creature to verify slot ambiguity propagation.
    if dup_subj do
      dup_lib = %{
        lib
        | subjects_by_domain:
            Map.update!(lib.subjects_by_domain, :object, &(&1 ++ [%{dup_subj | id: "dup_tc"}]))
      }

      ab = %NormalizedAbility{
        line: 1,
        raw: "Draw a card if you attacked this turn. Destroy target creature.",
        text: "Draw a card if you attacked this turn. Destroy target creature.",
        bullets: nil
      }

      diags = Matcher.diagnose_ambiguities(dup_lib, ab, spell_card?: true)
      assert Enum.any?(diags, &match?({:ambiguous_subject, :object, _}, &1))
    end
  end
end
