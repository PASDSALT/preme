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

    assert SentenceModifiers.decorate_template_id(:then_sentence, "draw_card_singular") ==
             "draw_card_singular"

    assert {:ok, "draw_card_singular"} ==
             SentenceModifiers.strip_prefix_decoration("may:draw_card_singular")

    assert {:ok, "draw_card_singular"} ==
             SentenceModifiers.strip_prefix_decoration("if_kicked:draw_card_singular")

    assert :none == SentenceModifiers.strip_prefix_decoration("modal:trigger_self_enters")

    assert {:ok, "draw_card_singular"} ==
             SentenceModifiers.strip_suffix_decoration("draw_card_singular:if")

    assert :none == SentenceModifiers.strip_suffix_decoration("draw_card_singular")

    assert "deal_damage" ==
             SentenceModifiers.strip_wrapper_decorations("if_kicked:may:deal_damage:if")

    # Repeated and interleaved modal: + ordinary modifier normalization stays intact.
    assert "deal_damage" ==
             Matcher.normalize_template_id("modal:if_kicked:modal:may:may:deal_damage:if:if")
  end

  test "reported modifier specs agree with live execution across every modifier", %{lib: lib} do
    tables = SentenceModifiers.manifest_tables()

    # Independent expected values pinned directly (never tautologically derived).
    assert tables.prefix_decorations == %{may: "may:", if_kicked: "if_kicked:"}
    assert tables.suffix_decorations == %{trailing_if: ":if"}

    all_modes = [
      :start,
      :sentence,
      :after_then,
      :after_and_controller,
      :after_and_self,
      :after_and_non_controller,
      {:after_and_singular_player, {:slot, :t1}},
      {:after_then_singular_player, {:slot, :t1}}
    ]

    spec_slot = %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
    static_target_clause = Enum.find(lib.clauses, &(&1.id == "exile_target_players_graveyard"))
    gain_life_clause = Enum.find(lib.clauses, &(&1.id == "gain_life"))

    for kind <- SentenceModifiers.modifiers() do
      spec = SentenceModifiers.spec_for(kind)
      assert spec == Map.fetch!(tables.modifier_specs, kind)

      # 1. Mode policy agrees with mode_allowed?/2 on every continuation mode.
      for mode <- all_modes do
        expected_allowed =
          case spec.allowed_modes do
            :except_non_controller_and_singular_player_and ->
              mode != :after_and_non_controller and
                not match?({:after_and_singular_player, _}, mode)

            :sentence_initial ->
              mode in [:start, :sentence]

            :after_sentence_only ->
              mode == :sentence
          end

        assert SentenceModifiers.mode_allowed?(kind, mode) == expected_allowed,
               "mode_allowed?(#{inspect(kind)}, #{inspect(mode)}) disagreed with declared spec"
      end

      # 2. Target policy agrees with admit_targets/2.
      assert SentenceModifiers.admit_targets(kind, []) == :ok

      assert SentenceModifiers.admit_targets(kind, [spec_slot]) ==
               if(spec.allow_slot_targets?, do: :ok, else: :error)

      # 3. Atomic clause static-target refusal & explicit-suppression policy agree.
      if kind in [:may, :if_kicked] do
        assert SentenceModifiers.admit_atomic_clause(kind, static_target_clause, lib) == :error

        expected_gain_life =
          if spec.suppress_explicit_prefix &&
               Enum.any?(lib.clauses, &(&1.id == spec.suppress_explicit_prefix <> "gain_life")) do
            :error
          else
            :ok
          end

        assert SentenceModifiers.admit_atomic_clause(kind, gain_life_clause, lib) ==
                 expected_gain_life
      end

      # 4. Decoration policy agrees with manifest lookup, generation, stripping, and Matcher.
      case spec.decoration do
        {:prefix, prefix} ->
          assert Map.fetch!(tables.prefix_decorations, kind) == prefix
          decorated = SentenceModifiers.decorate_template_id(kind, "sample_clause")
          assert decorated == prefix <> "sample_clause"
          assert SentenceModifiers.strip_prefix_decoration(decorated) == {:ok, "sample_clause"}
          assert SentenceModifiers.strip_wrapper_decorations(decorated) == "sample_clause"
          assert Matcher.normalize_template_id("modal:" <> decorated) == "sample_clause"

        {:suffix, suffix} ->
          assert Map.fetch!(tables.suffix_decorations, kind) == suffix
          decorated = SentenceModifiers.decorate_template_id(kind, "sample_clause")
          assert decorated == "sample_clause" <> suffix
          assert SentenceModifiers.strip_suffix_decoration(decorated) == {:ok, "sample_clause"}
          assert SentenceModifiers.strip_wrapper_decorations(decorated) == "sample_clause"
          assert Matcher.normalize_template_id("modal:" <> decorated) == "sample_clause"

        :none ->
          refute Map.has_key?(tables.prefix_decorations, kind)
          refute Map.has_key?(tables.suffix_decorations, kind)
          assert SentenceModifiers.decorate_template_id(kind, "sample_clause") == "sample_clause"
      end
    end
  end

  test "changing declared @modifier_specs (including different-length decorations) drives both manifest and execution",
       %{lib: lib} do
    src = File.read!(Path.expand("../../lib/preme/templates/sentence_modifiers.ex", __DIR__))
    probe_mod = Preme.Templates.SentenceModifiersSingleOwnerProbe

    mutated =
      src
      |> String.replace(
        "defmodule Preme.Templates.SentenceModifiers do",
        "defmodule #{inspect(probe_mod)} do",
        global: false
      )
      |> String.replace(
        "may: %{\n      allowed_modes: :except_non_controller_and_singular_player_and,\n      allow_slot_targets?: true,\n      suppress_explicit_prefix: \"may_\",\n      decoration: {:prefix, \"may:\"}\n    },",
        "may: %{\n      allowed_modes: :sentence_initial,\n      allow_slot_targets?: false,\n      suppress_explicit_prefix: nil,\n      decoration: {:prefix, \"opt_may:\"}\n    },",
        global: false
      )
      |> String.replace(
        "if_kicked: %{\n      allowed_modes: :sentence_initial,\n      allow_slot_targets?: false,\n      suppress_explicit_prefix: nil,\n      decoration: {:prefix, \"if_kicked:\"}\n    },",
        "if_kicked: %{\n      allowed_modes: :except_non_controller_and_singular_player_and,\n      allow_slot_targets?: true,\n      suppress_explicit_prefix: \"may_\",\n      decoration: {:prefix, \"if_kicked:\"}\n    },",
        global: false
      )
      |> String.replace(
        "decoration: {:suffix, \":if\"}",
        "decoration: {:suffix, \":when_cond\"}",
        global: false
      )

    refute mutated == src

    try do
      [{^probe_mod, _}] = Code.compile_string(mutated, "sentence_modifiers_single_owner_probe.ex")

      # Different-length prefix ("opt_may:", 8 B) and suffix (":when_cond", 10 B) drive
      # manifest_tables, decorate_template_id, strip_prefix_decoration, strip_suffix_decoration,
      # and strip_wrapper_decorations together, with old literals no longer matched.
      tables = apply(probe_mod, :manifest_tables, [])
      assert tables.prefix_decorations[:may] == "opt_may:"
      assert tables.suffix_decorations[:trailing_if] == ":when_cond"

      assert apply(probe_mod, :decorate_template_id, [:may, "draw_card_singular"]) ==
               "opt_may:draw_card_singular"

      assert apply(probe_mod, :decorate_template_id, [:trailing_if, "draw_card_singular"]) ==
               "draw_card_singular:when_cond"

      assert apply(probe_mod, :strip_prefix_decoration, ["opt_may:draw_card_singular"]) ==
               {:ok, "draw_card_singular"}

      assert apply(probe_mod, :strip_prefix_decoration, ["may:draw_card_singular"]) == :none

      assert apply(probe_mod, :strip_suffix_decoration, ["draw_card_singular:when_cond"]) ==
               {:ok, "draw_card_singular"}

      assert apply(probe_mod, :strip_suffix_decoration, ["draw_card_singular:if"]) == :none

      assert apply(probe_mod, :strip_wrapper_decorations, [
               "if_kicked:opt_may:opt_may:deal_damage:when_cond:when_cond"
             ]) == "deal_damage"

      # Declared mode, target, and suppression fields drive live admission directly.
      refute apply(probe_mod, :mode_allowed?, [:may, :after_then])
      assert apply(probe_mod, :mode_allowed?, [:may, :start])
      assert apply(probe_mod, :mode_allowed?, [:if_kicked, :after_then])

      spec_slot = %TargetSpec{id: :t1, filter: {:and, [:permanent, {:type, :creature}]}, count: 1}
      gain_life_clause = Enum.find(lib.clauses, &(&1.id == "gain_life"))
      assert apply(probe_mod, :admit_targets, [:may, [spec_slot]]) == :error
      assert apply(probe_mod, :admit_targets, [:if_kicked, [spec_slot]]) == :ok
      assert apply(probe_mod, :admit_atomic_clause, [:may, gain_life_clause, lib]) == :ok
      assert apply(probe_mod, :admit_atomic_clause, [:if_kicked, gain_life_clause, lib]) == :error
    after
      :code.purge(probe_mod)
      :code.delete(probe_mod)
    end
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

    # Documented diagnostic traversal corrections (separate from compiled card parity):
    # Using a synthetic duplicate flat object subject ("{SELF}"):
    #   1. Ambiguous sentence following a trailing-if sentence is now reached.
    #   2. Refused "Then you may ..." and "Then if ..." are no longer traversed.
    #   (Note: `Matcher.connector_continuations(" and " <> rest)` explores both
    #   `:after_and_controller` and `:after_and_non_controller` without instantiating
    #   the preceding op, while `diagnostic_prefix_continuations/2` itself refuses
    #   `:after_and_non_controller` as asserted above.)
    dup_subj =
      lib.subjects_by_domain.object
      |> Enum.find(&(&1.id == "self"))

    assert dup_subj != nil

    dup_lib = %{
      lib
      | subjects_by_domain:
          Map.update!(lib.subjects_by_domain, :object, &(&1 ++ [%{dup_subj | id: "dup_self"}]))
    }

    trailing_if_ab = %NormalizedAbility{
      line: 1,
      raw: "Draw a card if you attacked this turn. Destroy {SELF}.",
      text: "Draw a card if you attacked this turn. Destroy {SELF}.",
      bullets: nil
    }

    diags = Matcher.diagnose_ambiguities(dup_lib, trailing_if_ab, spell_card?: true)
    assert Enum.any?(diags, &match?({:ambiguous_subject, "{SELF}", _}, &1))

    then_you_may_ab = %NormalizedAbility{
      line: 1,
      raw: "Draw a card. Then you may destroy {SELF}.",
      text: "Draw a card. Then you may destroy {SELF}.",
      bullets: nil
    }

    assert [] == Matcher.diagnose_ambiguities(dup_lib, then_you_may_ab, spell_card?: true)

    then_if_ab = %NormalizedAbility{
      line: 1,
      raw: "Draw a card. Then if you attacked this turn, destroy {SELF}.",
      text: "Draw a card. Then if you attacked this turn, destroy {SELF}.",
      bullets: nil
    }

    assert [] == Matcher.diagnose_ambiguities(dup_lib, then_if_ab, spell_card?: true)
  end
end
