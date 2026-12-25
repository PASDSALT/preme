defmodule Preme.SentenceModifierGridTest do
  @moduledoc """
  Independent P17 baseline grid committed on `fc9d73e` before production edits.

  Exercises sentence modifiers purely through public compiler APIs
  (`Preme.Templates.Matcher`, `Preme.Templates.Normalizer`, `Preme.IR.EffectScope`,
  `Preme.IR.Validator`) across:

    1. Bare vs wrapped bodies (`you may`, `If {SELF} was kicked, `, trailing
       ` if <cond>.`, `Then `, leading `If <sentence_if_condition>, `).
    2. Explicit targets and target timing (outer targets on `you may`, trailing
       ` if`, and `You may <cost>. If you do, `; refused targets on `if_kicked`;
       refused static YAML `targets:` on `you may`; nested inner targets on
       reflexive `When you do, `).
    3. Scope delimiting, punctuation, compound connectors, consumed suffixes,
       and adjacent sentences (ensuring prefixes never steal a following sentence
       or compound body).
    4. Nested modifier boundaries (ordinary atomic refusals, optional-cost inner
       composition, and baseline parity quirks).
    5. Pronouns / anaphora and context binding across modifier boundaries.
    6. Specialized payment, post-move inspection, and `... instead` controls
       (distinct IR and `EffectScope` boundaries).
    7. All readings (`all_matches/3`), winning IR, template-ID trace /
       `normalize_template_id/1`, and diagnostic refusal / ambiguity checks
       (`match_with_reason/3`, `diagnose_ambiguities/3`).
  """
  use ExUnit.Case, async: true

  alias Preme.IR.EffectScope
  alias Preme.TargetSpec
  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer.NormalizedAbility

  setup_all do
    lib = Templates.load!()
    %{lib: lib}
  end

  defp norm(text, line \\ 1) do
    %NormalizedAbility{line: line, text: text, raw: text, bullets: nil}
  end

  defp assert_unique_match(lib, text, opts, expected_tids, expected_effect, expected_target_count) do
    ab_norm = norm(text)
    matches = Matcher.all_matches(lib, ab_norm, opts)

    assert [{compiled, meta}] = matches,
           "Expected unique match for #{inspect(text)}, got #{length(matches)}: #{inspect(Enum.map(matches, &elem(&1, 1).template_ids))}"

    assert meta.template_ids == expected_tids
    assert compiled.effect == expected_effect
    assert length(Map.get(compiled, :targets, [])) == expected_target_count
    assert [] == Matcher.diagnose_ambiguities(lib, ab_norm, opts)
    {compiled, meta}
  end

  defp assert_refused(lib, text, opts) do
    ab_norm = norm(text)
    matches = Matcher.all_matches(lib, ab_norm, opts)

    assert matches == [],
           "Expected refusal for #{inspect(text)}, got #{inspect(Enum.map(matches, &elem(&1, 1).template_ids))}"

    assert :nomatch == Matcher.match(lib, ab_norm, opts)
    assert :nomatch == Matcher.match_with_reason(lib, ab_norm, opts)
    assert [] == Matcher.diagnose_ambiguities(lib, ab_norm, opts)
  end

  describe "1. Bare vs ordinary wrapped bodies, precedence, and CR 118.12a unless inversion" do
    test "bare targetless and targeting bodies compile uniquely as controls", %{lib: lib} do
      assert_unique_match(
        lib,
        "Draw a card.",
        [spell_card?: true],
        ["draw_card_singular"],
        {:draw_cards, :controller, 1},
        0
      )

      assert_unique_match(
        lib,
        "Destroy target artifact or enchantment.",
        [spell_card?: true],
        ["destroy_permanent"],
        {:destroy, {:slot, :t1}},
        1
      )

      assert_unique_match(
        lib,
        "Exile target player's graveyard.",
        [spell_card?: true],
        ["exile_target_players_graveyard"],
        {:move_zone, {:objects_in, {:graveyard_of, {:slot, :t1}}, :any}, :exile,
         %{from: :graveyard}},
        1
      )
    end

    test "ordinary 'You may ' / 'you may ' wraps atomic bodies and respects case and explicit may_ precedence",
         %{lib: lib} do
      assert_unique_match(
        lib,
        "You may draw a card.",
        [spell_card?: true],
        ["may:draw_card_singular"],
        {:may, :controller, {:draw_cards, :controller, 1}},
        0
      )

      assert_unique_match(
        lib,
        "When {SELF} enters, you may draw a card.",
        [spell_card?: false],
        ["trigger_self_enters", "may:draw_card_singular"],
        {:may, :controller, {:draw_cards, :controller, 1}},
        0
      )

      # Explicit `may_<id>` clauses suppress generic `may:<id>` to avoid competing readings.
      assert_unique_match(
        lib,
        "When {SELF} enters, you may gain 2 life.",
        [spell_card?: false],
        ["trigger_self_enters", "may_gain_life"],
        {:may, :controller, {:change_life, :gain, :controller, 2}},
        0
      )

      assert_unique_match(
        lib,
        "Whenever you cast an Adventure spell, you may copy it. You may choose new targets for the copy.",
        [spell_card?: false],
        ["trigger_cast_spell", "may_copy_it_new_targets"],
        {:may, :controller, {:copy_spell, :triggering_object, %{new_targets?: true}}},
        0
      )

      # Non-standard casing refused.
      assert_refused(lib, "YOU MAY draw a card.", spell_card?: true)
      assert_refused(lib, "You May draw a card.", spell_card?: true)
    end

    test "CR 118.12a: 'you may <clause> unless <pays>' pushes :may into if_not_paid with bind_players?: false",
         %{lib: lib} do
      assert_unique_match(
        lib,
        "When {SELF} enters, you may counter target spell unless its controller pays {2}.",
        [spell_card?: false],
        ["trigger_self_enters", "may:counter_spell_unless_controller_pays"],
        {:may_pay_cost, {:controller_of, {:slot, :t1}}, [mana: %{generic: 2}],
         %{
           if_paid: nil,
           if_not_paid: {:may, :controller, {:counter_stack_object, {:slot, :t1}}},
           bind_players?: false
         }},
        1
      )

      assert_unique_match(
        lib,
        "When {SELF} enters, you may tap {SELF} unless you pay 2 life.",
        [spell_card?: false],
        ["trigger_self_enters", "may:tap_self_unless_pay_life"],
        {:may_pay_cost, :controller, [pay_life: 2],
         %{
           if_paid: nil,
           if_not_paid: {:may, :controller, {:tap, :self}},
           bind_players?: false
         }},
        0
      )
    end

    test "ordinary 'If {SELF} was kicked, ' wraps targetless atomic clauses at sentence start only",
         %{lib: lib} do
      assert_unique_match(
        lib,
        "If {SELF} was kicked, draw a card.",
        [spell_card?: true],
        ["if_kicked:draw_card_singular"],
        {:if, {:paid_cost?, :kicker}, {:draw_cards, :controller, 1}, nil},
        0
      )

      assert_unique_match(
        lib,
        "Return target creature to its owner's hand. If {SELF} was kicked, draw a card.",
        [spell_card?: true],
        ["return_to_hand", "if_kicked:draw_card_singular"],
        {:seq,
         [
           {:move_zone, {:slot, :t1}, :hand, %{}},
           {:if, {:paid_cost?, :kicker}, {:draw_cards, :controller, 1}, nil}
         ]},
        1
      )

      # Warhost's Frenzy: delayed trigger clause wrapped by if_kicked.
      {compiled, meta} =
        assert_unique_match(
          lib,
          "Creatures you control get +2/+0 until end of turn. If {SELF} was kicked, whenever a creature you control dies this turn, draw a card.",
          [spell_card?: true],
          ["modify_pt_plural_duration", "if_kicked:delayed_whenever_creature_dies_this_turn"],
          {:seq,
           [
             {:register_effect, :continuous,
              %{
                target:
                  {:objects_in, :battlefield,
                   {:and, [:permanent, {:type, :creature}, {:controller, :you}]}},
                modifications: [layer7c: {:modify_pt, {2, 0}}],
                duration: :until_end_of_turn
              }},
             {:if, {:paid_cost?, :kicker},
              {:create_delayed_trigger,
               %{
                 event: :dies,
                 filter: {:and, [:permanent, {:type, :creature}, {:controller, :you}]},
                 body: %{
                   text: "draw a card.",
                   effect: {:draw_cards, :controller, 1},
                   targets: []
                 },
                 expires: :end_of_turn,
                 once?: false
               }}, nil}
           ]},
          0
        )

      assert meta.nested_template_ids == ["draw_card_singular"]
      assert compiled.targets == []

      # Lowercase 'if {SELF} was kicked, ' after trigger prefix is refused.
      assert_refused(lib, "When {SELF} enters, if {SELF} was kicked, draw a card.",
        spell_card?: false
      )
    end

    test "trailing ' if <cond>.' wraps single sentence-initial clauses via :if_condition",
         %{lib: lib} do
      assert_unique_match(
        lib,
        "Draw a card if you attacked this turn.",
        [spell_card?: true],
        ["draw_card_singular:if"],
        {:if, {:attacked_this_turn, :controller}, {:draw_cards, :controller, 1}, nil},
        0
      )

      assert_unique_match(
        lib,
        "Draw a card if it was kicked.",
        [spell_card?: true],
        ["draw_card_singular:if"],
        {:if, {:paid_cost?, :kicker}, {:draw_cards, :controller, 1}, nil},
        0
      )

      assert_unique_match(
        lib,
        "Exile target player's graveyard if you attacked this turn.",
        [spell_card?: true],
        ["exile_target_players_graveyard:if"],
        {:if, {:attacked_this_turn, :controller},
         {:move_zone, {:objects_in, {:graveyard_of, {:slot, :t1}}, :any}, :exile,
          %{from: :graveyard}}, nil},
        1
      )
    end

    test "'Then ' continuation prefix is allowed only after a sentence and refuses 'Then you may' / 'Then if'",
         %{lib: lib} do
      assert_unique_match(
        lib,
        "Draw a card. Then scry 1.",
        [spell_card?: true],
        ["draw_card_singular", "scry"],
        {:seq, [{:draw_cards, :controller, 1}, {:scry, :controller, 1}]},
        0
      )

      assert_refused(lib, "Then draw a card.", spell_card?: true)
      assert_refused(lib, "Draw a card. Then you may scry 1.", spell_card?: true)

      assert_refused(lib, "Draw a card. Then if you attacked this turn, scry 1.",
        spell_card?: true
      )
    end
  end

  describe "2. Explicit targets and target timing boundaries" do
    test "'you may' accepts slot targets in outer scope but refuses static YAML targets",
         %{lib: lib} do
      {compiled, _meta} =
        assert_unique_match(
          lib,
          "When {SELF} enters, you may destroy target artifact or enchantment.",
          [spell_card?: false],
          ["trigger_self_enters", "may:destroy_permanent"],
          {:may, :controller, {:destroy, {:slot, :t1}}},
          1
        )

      assert [%TargetSpec{id: :t1, count: 1}] = compiled.targets

      # Static YAML `targets:` (exile_target_players_graveyard) is excluded from atomic may.
      assert_refused(
        lib,
        "When {SELF} enters, you may exile target player's graveyard.",
        spell_card?: false
      )
    end

    test "'If {SELF} was kicked, ' refuses new targets but permits anaphora to prior sentence targets",
         %{lib: lib} do
      assert_refused(lib, "If {SELF} was kicked, destroy target creature.", spell_card?: true)
      assert_refused(lib, "If {SELF} was kicked, counter target spell.", spell_card?: true)

      assert_refused(
        lib,
        "If {SELF} was kicked, exile target player's graveyard.",
        spell_card?: true
      )

      # Vampire's Bite: target chosen unconditionally in sentence 1; sentence 2 reuses :t1.
      {compiled, _meta} =
        assert_unique_match(
          lib,
          "Target creature gets +3/+0 until end of turn. If {SELF} was kicked, that creature gains lifelink until end of turn.",
          [spell_card?: true],
          ["modify_pt_duration", "if_kicked:grant_keywords_singular_duration"],
          {:seq,
           [
             {:register_effect, :continuous,
              %{
                target: {:slot, :t1},
                modifications: [layer7c: {:modify_pt, {3, 0}}],
                duration: :until_end_of_turn
              }},
             {:if, {:paid_cost?, :kicker},
              {:register_effect, :continuous,
               %{
                 target: {:slot, :t1},
                 modifications: [layer6: {:grant_keyword, :lifelink}],
                 duration: :until_end_of_turn
               }}, nil}
           ]},
          1
        )

      assert [%TargetSpec{id: :t1, count: 1}] = compiled.targets
    end

    test "trailing ' if it was kicked.' enforces kickable singular target binding", %{lib: lib} do
      assert_unique_match(
        lib,
        "Counter target spell if it was kicked.",
        [spell_card?: true],
        ["counter_stack_object:if"],
        {:if, {:paid_cost?, :kicker, {:slot, :t1}}, {:counter_stack_object, {:slot, :t1}}, nil},
        1
      )

      assert_unique_match(
        lib,
        "Destroy target creature if it was kicked.",
        [spell_card?: true],
        ["destroy_permanent:if"],
        {:if, {:paid_cost?, :kicker, {:slot, :t1}}, {:destroy, {:slot, :t1}}, nil},
        1
      )

      # Player target, multi-target, and non-self non-target object ref are refused.
      assert_refused(lib, "Target player draws a card if it was kicked.", spell_card?: true)

      assert_refused(
        lib,
        "Destroy up to two target creatures if it was kicked.",
        spell_card?: true
      )

      assert_refused(
        lib,
        "Whenever a creature enters, tap that creature if it was kicked.",
        spell_card?: false
      )
    end

    test "optional-cost 'If you do' keeps targets in outer scope while reflexive 'When you do' nests them",
         %{lib: lib} do
      # CR 118.12 / 608.2c: Aetherstorm Roc chooses target in outer ability scope.
      {if_do_compiled, _} =
        assert_unique_match(
          lib,
          "Whenever {SELF} attacks, you may pay {E}{E}. If you do, put a +1/+1 counter on it and tap up to one target creature defending player controls.",
          [spell_card?: false],
          ["trigger_self_attacks", "may_pay_energy", "put_counter_singular", "tap_object"],
          {:may_pay_cost, :controller, [pay_energy: 2],
           %{
             if_paid:
               {:seq,
                [
                  {:modify_counters, :add, :self, "+1/+1", 1},
                  {:tap, {:slot, :t1}}
                ]},
             if_not_paid: nil
           }},
          1
        )

      assert [%TargetSpec{id: :t1}] = if_do_compiled.targets
      assert :transparent == EffectScope.classify(if_do_compiled.effect)

      # CR 603.12: Reflexive 'When you do' isolates target inside :nested_ability.
      {when_do_compiled, _} =
        assert_unique_match(
          lib,
          "When {SELF} enters, you may pay {1}. When you do, destroy target creature.",
          [spell_card?: false],
          ["trigger_self_enters", "may_pay_mana_when_you_do"],
          {:may_pay_cost, :controller, [mana: %{generic: 1}],
           {:reflexive_trigger,
            %{
              text: "destroy target creature.",
              effect: {:destroy, {:slot, :t1}},
              targets: [
                %TargetSpec{
                  id: :t1,
                  filter: {:and, [:permanent, {:type, :creature}]},
                  count: 1,
                  constraint: nil,
                  divide: nil
                }
              ]
            }}},
          0
        )

      assert {:nested_ability, _} = EffectScope.classify(when_do_compiled.effect)
    end
  end

  describe "3. Scope delimiting, punctuation, connectors, consumed suffixes, and adjacent sentences" do
    test "atomic 'you may' never steals a following sentence or compound connector", %{lib: lib} do
      assert_unique_match(
        lib,
        "When {SELF} enters, you may draw a card. Scry 1.",
        [spell_card?: false],
        ["trigger_self_enters", "may:draw_card_singular", "scry"],
        {:seq, [{:may, :controller, {:draw_cards, :controller, 1}}, {:scry, :controller, 1}]},
        0
      )

      assert_refused(lib, "When {SELF} enters, you may draw a card and scry 1.",
        spell_card?: false
      )

      assert_refused(lib, "When {SELF} enters, you may draw a card, then scry 1.",
        spell_card?: false
      )

      # Missing space after period or unmatched suffix refused.
      assert_refused(lib, "You may draw a card.Scry 1.", spell_card?: true)
      assert_refused(lib, "You may draw a card. Unmatched trailing sentence.", spell_card?: true)
    end

    test "'you may' continuation-mode admission after 'and' vs ', then'", %{lib: lib} do
      assert_unique_match(
        lib,
        "When {SELF} enters, draw a card, then you may scry 1.",
        [spell_card?: false],
        ["trigger_self_enters", "draw_card_singular", "may:scry"],
        {:seq, [{:draw_cards, :controller, 1}, {:may, :controller, {:scry, :controller, 1}}]},
        0
      )

      assert_unique_match(
        lib,
        "When {SELF} enters, draw a card and you may scry 1.",
        [spell_card?: false],
        ["trigger_self_enters", "draw_card_singular", "may:scry"],
        {:seq, [{:draw_cards, :controller, 1}, {:may, :controller, {:scry, :controller, 1}}]},
        0
      )

      assert_unique_match(
        lib,
        "When {SELF} enters, tap {SELF} and you may draw a card.",
        [spell_card?: false],
        ["trigger_self_enters", "tap_object", "may:draw_card_singular"],
        {:seq, [{:tap, :self}, {:may, :controller, {:draw_cards, :controller, 1}}]},
        0
      )

      assert_unique_match(
        lib,
        "When {SELF} enters, target opponent discards a card, then you may draw a card.",
        [spell_card?: false],
        ["trigger_self_enters", "player_discard_card_singular", "may:draw_card_singular"],
        {:seq,
         [
           {:discard_cards, {:slot, :t1}, 1},
           {:may, :controller, {:draw_cards, :controller, 1}}
         ]},
        1
      )

      # Refused after non-controller or singular-player " and ".
      assert_refused(
        lib,
        "When {SELF} enters, each opponent discards a card and you may draw a card.",
        spell_card?: false
      )

      assert_refused(
        lib,
        "When {SELF} enters, target opponent discards a card and you may draw a card.",
        spell_card?: false
      )
    end

    test "'If {SELF} was kicked, ' never steals following sentences or compound connectors",
         %{lib: lib} do
      assert_unique_match(
        lib,
        "If {SELF} was kicked, draw a card. Scry 1.",
        [spell_card?: true],
        ["if_kicked:draw_card_singular", "scry"],
        {:seq,
         [
           {:if, {:paid_cost?, :kicker}, {:draw_cards, :controller, 1}, nil},
           {:scry, :controller, 1}
         ]},
        0
      )

      assert_refused(lib, "If {SELF} was kicked, draw a card and scry 1.", spell_card?: true)
      assert_refused(lib, "If {SELF} was kicked, draw a card, then scry 1.", spell_card?: true)
      assert_refused(lib, "Draw a card and If {SELF} was kicked, scry 1.", spell_card?: true)
      assert_refused(lib, "Draw a card, then If {SELF} was kicked, scry 1.", spell_card?: true)
      assert_refused(lib, "If {SELF} was kicked draw a card.", spell_card?: true)
      assert_refused(lib, "If {SELF} was kicked, draw a card.Scry 1.", spell_card?: true)

      assert_refused(
        lib,
        "If {SELF} was kicked, draw a card. Unmatched trailing sentence.",
        spell_card?: true
      )
    end

    test "trailing ' if <cond>.' preserves exact sentence boundaries and punctuation",
         %{lib: lib} do
      # Plan the Heist: trailing condition scopes only sentence 1, not "Then draw three cards."
      assert_unique_match(
        lib,
        "Surveil 3 if you have no cards in hand. Then draw three cards.",
        [spell_card?: true],
        ["surveil:if", "draw_cards_plural"],
        {:seq,
         [
           {:if, {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 0},
            {:surveil, :controller, 3}, nil},
           {:draw_cards, :controller, 3}
         ]},
        0
      )

      # Beza, the Bounding Spring: four adjacent trailing-if sentences each keep independent scope.
      {beza, beza_meta} =
        assert_unique_match(
          lib,
          "When {SELF} enters, create a Treasure token if an opponent controls more lands than you. You gain 4 life if an opponent has more life than you. Create two 1/1 blue Fish creature tokens if an opponent controls more creatures than you. Draw a card if an opponent has more cards in hand than you.",
          [spell_card?: false],
          [
            "trigger_self_enters",
            "create_predefined_token_singular:if",
            "gain_life:if",
            "create_creature_token_plural:if",
            "draw_card_singular:if"
          ],
          {:seq,
           [
             {:if,
              {:any_player_satisfies, :opponent,
               {:controls_more_than_controller, {:and, [:permanent, {:type, :land}]}}},
              {:create_token, :controller, {:predefined, :treasure}, 1}, nil},
             {:if, {:any_player_satisfies, :opponent, :more_life_than_controller},
              {:change_life, :gain, :controller, 4}, nil},
             {:if,
              {:any_player_satisfies, :opponent,
               {:controls_more_than_controller, {:and, [:permanent, {:type, :creature}]}}},
              {:create_token, :controller,
               {:custom,
                %{
                  colors: [:blue],
                  power: 1,
                  toughness: 1,
                  subtypes: ["Fish"],
                  types: [:creature]
                }, []}, 2}, nil},
             {:if, {:any_player_satisfies, :opponent, :more_cards_in_hand_than_controller},
              {:draw_cards, :controller, 1}, nil}
           ]},
          0
        )

      assert beza.targets == []
      assert length(beza_meta.template_ids) == 5

      # Refused compound / post-then / double-if / bad punctuation.
      assert_refused(lib, "Draw a card and scry 1 if you attacked this turn.", spell_card?: true)

      assert_refused(lib, "Draw a card, then scry 1 if you attacked this turn.",
        spell_card?: true
      )

      assert_refused(
        lib,
        "Draw a card if you attacked this turn if you control an artifact.",
        spell_card?: true
      )

      assert_refused(lib, "Draw a card if you attacked this turn", spell_card?: true)
      assert_refused(lib, "Draw a card, if you attacked this turn.", spell_card?: true)
      assert_refused(lib, "Draw a card if you attacked this turn.Scry 1.", spell_card?: true)
    end

    test "optional-cost 'You may <cost>. If you do, <S>.' enforces strict single quote-aware sentence",
         %{lib: lib} do
      # Minion Reflector: quoted sentence ending in `."` stays inside the single sentence.
      assert [{compiled, meta}] =
               Matcher.all_matches(
                 lib,
                 norm(
                   ~s(Whenever a nontoken creature you control enters, you may pay {2}. If you do, create a token that's a copy of that creature, except it has haste and "At the beginning of the end step, sacrifice this permanent.")
                 ),
                 spell_card?: false
               )

      assert meta.template_ids == [
               "trigger_permanent_enters",
               "may_pay_mana",
               "create_token_copy_except"
             ]

      assert {:may_pay_cost, :controller, [mana: %{generic: 2}], %{if_paid: _, if_not_paid: nil}} =
               compiled.effect

      # Multi-sentence, quoted trailing sentence, and post-and refused.
      assert_refused(
        lib,
        "When {SELF} enters, you may pay {1}. If you do, draw a card. Scry 1.",
        spell_card?: false
      )

      assert_refused(
        lib,
        ~s(Whenever a creature you control enters, you may pay {1}. If you do, you get an emblem with "Creatures you control get +1/+1." Draw a card.),
        spell_card?: false
      )

      assert_refused(
        lib,
        "When {SELF} enters, draw a card and you may pay {1}. If you do, scry 1.",
        spell_card?: false
      )
    end
  end

  describe "4. Nested modifier boundaries" do
    test "ordinary atomic modifiers do not recursively nest arbitrary wrappers", %{lib: lib} do
      assert_refused(lib, "You may you may draw a card.", spell_card?: true)
      assert_refused(lib, "If {SELF} was kicked, you may draw a card.", spell_card?: true)
      assert_refused(lib, "You may draw a card if you attacked this turn.", spell_card?: true)
      assert_refused(lib, "You may gain 2 life if you attacked this turn.", spell_card?: true)

      assert_refused(
        lib,
        "If {SELF} was kicked, draw a card if you attacked this turn.",
        spell_card?: true
      )

      assert_refused(
        lib,
        "If {SELF} was kicked, If {SELF} was kicked, draw a card.",
        spell_card?: true
      )

      assert_refused(
        lib,
        "When {SELF} enters, you may pay {1}. If you do, you may pay {2}. If you do, draw a card.",
        spell_card?: false
      )
    end

    test "optional-cost 'If you do' body composes ordinary single-sentence wrappers", %{lib: lib} do
      assert_unique_match(
        lib,
        "When {SELF} enters, you may pay {1}. If you do, you may draw a card.",
        [spell_card?: false],
        ["trigger_self_enters", "may_pay_mana", "may:draw_card_singular"],
        {:may_pay_cost, :controller, [mana: %{generic: 1}],
         %{if_paid: {:may, :controller, {:draw_cards, :controller, 1}}, if_not_paid: nil}},
        0
      )

      assert_unique_match(
        lib,
        "When {SELF} enters, you may pay {1}. If you do, draw a card if you attacked this turn.",
        [spell_card?: false],
        ["trigger_self_enters", "may_pay_mana", "draw_card_singular:if"],
        {:may_pay_cost, :controller, [mana: %{generic: 1}],
         %{
           if_paid: {:if, {:attacked_this_turn, :controller}, {:draw_cards, :controller, 1}, nil},
           if_not_paid: nil
         }},
        0
      )

      assert_unique_match(
        lib,
        "You may pay {1}. If you do, If {SELF} was kicked, draw a card.",
        [spell_card?: true],
        ["may_pay_mana", "if_kicked:draw_card_singular"],
        {:may_pay_cost, :controller, [mana: %{generic: 1}],
         %{
           if_paid: {:if, {:paid_cost?, :kicker}, {:draw_cards, :controller, 1}, nil},
           if_not_paid: nil
         }},
        0
      )
    end

    test "pins baseline quirks where explicit YAML clauses sit inside atomic wrappers",
         %{lib: lib} do
      # Explicit YAML clauses (`may_gain_life`, `if_cond_draw_card_singular`) have
      # targets: [] and continuation_mode: :any, so atomic wrappers match them on fc9d73e.
      assert_unique_match(
        lib,
        "You may you may gain 2 life.",
        [spell_card?: true],
        ["may:may_gain_life"],
        {:may, :controller, {:may, :controller, {:change_life, :gain, :controller, 2}}},
        0
      )

      assert_unique_match(
        lib,
        "If {SELF} was kicked, you may gain 2 life.",
        [spell_card?: true],
        ["if_kicked:may_gain_life"],
        {:if, {:paid_cost?, :kicker}, {:may, :controller, {:change_life, :gain, :controller, 2}},
         nil},
        0
      )

      assert_unique_match(
        lib,
        "If {SELF} was kicked, If you control an artifact, draw a card.",
        [spell_card?: true],
        ["if_kicked:if_cond_draw_card_singular"],
        {:if, {:paid_cost?, :kicker},
         {:if,
          {:exists,
           {:objects_in, :battlefield,
            {:and, [:permanent, {:type, :artifact}, {:controller, :you}]}}},
          {:draw_cards, :controller, 1}, nil}, nil},
        0
      )
    end
  end

  describe "5. Pronouns, anaphora, and context binding across modifiers" do
    test "anaphora preserves prior targets into trailing ' if' and respects cost_introduces_object?",
         %{lib: lib} do
      # Protocol Knight: prior target :t1 referenced in trailing-if sentence.
      assert_unique_match(
        lib,
        "When {SELF} enters, tap target creature an opponent controls. Put a stun counter on that creature if you control another Knight.",
        [spell_card?: false],
        ["trigger_self_enters", "tap_object", "put_counter_singular:if"],
        {:seq,
         [
           {:tap, {:slot, :t1}},
           {:if,
            {:exists,
             {:objects_in, :battlefield,
              {:and, [:other, {:subtype, "Knight"}, {:controller, :you}]}}},
            {:modify_counters, :add, {:slot, :t1}, "stun", 1}, nil}
         ]},
        1
      )

      # Sacrifice 'it' resolves to :self when trigger context names :self.
      assert_unique_match(
        lib,
        "When {SELF} enters, you may sacrifice it. If you do, draw a card.",
        [spell_card?: false],
        ["trigger_self_enters", "may_sacrifice", "draw_card_singular"],
        {:may_pay_cost, :controller, [{:sacrifice, :self, 1}],
         %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}},
        0
      )

      # Mana payment does NOT introduce an object, so 'it' still resolves to :self.
      assert_unique_match(
        lib,
        "When {SELF} enters, you may pay {1}. If you do, untap it.",
        [spell_card?: false],
        ["trigger_self_enters", "may_pay_mana", "untap_object"],
        {:may_pay_cost, :controller, [mana: %{generic: 1}],
         %{if_paid: {:untap, :self}, if_not_paid: nil}},
        0
      )

      # Discard / non-self sacrifice introduce an object, blocking 'it' -> :self misbinding.
      assert_refused(
        lib,
        "When {SELF} enters, you may discard a card. If you do, untap it.",
        spell_card?: false
      )

      assert_refused(
        lib,
        "When {SELF} enters, you may sacrifice another creature. If you do, untap it.",
        spell_card?: false
      )
    end
  end

  describe "6. Specialized payment, post-move inspection, and '... instead' controls" do
    test "self-replacement and replacement '... instead' templates stay explicit and never collide with if_kicked",
         %{lib: lib} do
      # Roil Eruption: self-replacement damage value.
      assert_unique_match(
        lib,
        "{SELF} deals 3 damage to any target. If {SELF} was kicked, it deals 5 damage instead.",
        [spell_card?: true],
        ["deal_damage_kicked"],
        {:deal_damage, {:slot, :t1}, {:if, {:paid_cost?, :kicker}, 5, 3}},
        1
      )

      # Divine Resilience: conditional target count {:if_kicked, {:range, 0, :infinity}, 1}.
      {divine, _} =
        assert_unique_match(
          lib,
          "Target creature you control gains indestructible until end of turn. If {SELF} was kicked, instead any number of target creatures you control gain indestructible until end of turn.",
          [spell_card?: true],
          ["grant_keywords_kicked_any_number"],
          {:if, {:paid_cost?, :kicker},
           {:register_effect, :continuous,
            %{
              target: {:slot, :t1},
              modifications: [layer6: {:grant_keyword, :indestructible}],
              duration: :until_end_of_turn
            }},
           {:register_effect, :continuous,
            %{
              target: {:slot, :t1},
              modifications: [layer6: {:grant_keyword, :indestructible}],
              duration: :until_end_of_turn
            }}},
          1
        )

      assert [%TargetSpec{id: :t1, count: {:if_kicked, {:range, 0, :infinity}, 1}}] =
               divine.targets

      # Desolation Angel: explicit kicked mass replacement.
      assert_unique_match(
        lib,
        "When {SELF} enters, destroy all lands you control. If it was kicked, destroy all lands instead.",
        [spell_card?: false],
        ["trigger_self_enters", "destroy_mass_if_kicked_instead"],
        {:if, {:paid_cost?, :kicker},
         {:destroy, {:objects_in, :battlefield, {:and, [:permanent, {:type, :land}]}}},
         {:destroy,
          {:objects_in, :battlefield, {:and, [:permanent, {:type, :land}, {:controller, :you}]}}}},
        0
      )

      # Puncturing Blow: floating replacement effect (isolated EffectScope).
      {puncturing, _} =
        assert_unique_match(
          lib,
          "{SELF} deals 5 damage to target creature. If that creature would die this turn, exile it instead.",
          [spell_card?: true],
          ["deal_damage", "dies_exile_instead"],
          {:seq,
           [
             {:deal_damage, {:slot, :t1}, 5},
             {:register_effect, :replacement,
              %{
                affected: {:slot, :t1},
                duration: :until_end_of_turn,
                kind: :replacement,
                modification: {:redirect, :exile},
                pattern: {:zone_move, %{from: :battlefield, object: :affected, to: :graveyard}}
              }}
           ]},
          1
        )

      {:seq, [_, repl_op]} = puncturing.effect
      assert {:isolated, _} = EffectScope.classify(repl_op)

      # Ordinary if_kicked wrapper explicitly refuses "instead " / " instead." anywhere in rest.
      assert_refused(lib, "If {SELF} was kicked, instead draw a card.", spell_card?: true)
      assert_refused(lib, "If {SELF} was kicked, draw a card instead.", spell_card?: true)

      assert_refused(
        lib,
        "If {SELF} was kicked, draw a card. If that creature would die this turn, exile it instead.",
        spell_card?: true
      )
    end

    test "specialized payment templates (life, bound X, multi-sentence) and post-move inspection stay explicit",
         %{lib: lib} do
      assert_unique_match(
        lib,
        "Whenever a Vampire you control dies, you may pay 2 life. If you do, draw a card.",
        [spell_card?: false],
        ["trigger_permanent_dies", "may_pay_life_draw_card"],
        {:may_pay_cost, :controller, [pay_life: 2],
         %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}},
        0
      )

      assert_unique_match(
        lib,
        "When you cycle {SELF}, you may pay {X}. If you do, create X 1/1 white Soldier creature tokens.",
        [spell_card?: false],
        ["trigger_self_cycled", "may_pay_x_create_creature_tokens"],
        {:may_pay_cost, :controller, [mana: %{X: 1}],
         %{
           bind_x?: true,
           if_paid:
             {:create_token, :controller,
              {:custom,
               %{
                 colors: [:white],
                 power: 1,
                 toughness: 1,
                 subtypes: ["Soldier"],
                 types: [:creature]
               }, []}, :x},
           if_not_paid: nil
         }},
        0
      )

      # Post-move inspection wraps ONLY the immediate conditional sentence, leaving trailing sentence unconditional.
      assert_unique_match(
        lib,
        "Return target creature card from your graveyard to your hand. If it's a Zombie card, draw a card. Scry 1.",
        [spell_card?: true],
        ["return_from_gy", "if_moved", "draw_card_singular", "scry"],
        {:seq,
         [
           {:let, :moved, {:move_zone, {:slot, :t1}, :hand, %{from: :graveyard}},
            {:if,
             {:moved_matches?, {:var, :moved}, {:and, [:card, {:subtype, "Zombie"}]}, :after},
             {:draw_cards, :controller, 1}, nil}},
           {:scry, :controller, 1}
         ]},
        1
      )
    end
  end

  describe "7. Trace normalization and diagnostic refusal / ambiguity parity" do
    test "normalize_template_id strips wrapper prefixes and :if suffixes consistently", %{
      lib: lib
    } do
      assert Matcher.normalize_template_id("may:draw_card_singular") == "draw_card_singular"
      assert Matcher.normalize_template_id("if_kicked:draw_card_singular") == "draw_card_singular"
      assert Matcher.normalize_template_id("draw_card_singular:if") == "draw_card_singular"
      assert Matcher.normalize_template_id("if_kicked:may:deal_damage:if") == "deal_damage"
      assert Matcher.normalize_template_id("may_pay_mana") == "may_pay_mana"
      assert Matcher.normalize_template_id("if_moved") == "if_moved"

      {_compiled, meta} =
        assert_unique_match(
          lib,
          "When {SELF} enters, you may draw a card. Scry 1.",
          [spell_card?: false],
          ["trigger_self_enters", "may:draw_card_singular", "scry"],
          {:seq, [{:may, :controller, {:draw_cards, :controller, 1}}, {:scry, :controller, 1}]},
          0
        )

      assert meta.line_template_ids == %{
               1 => ["trigger_self_enters", "draw_card_singular", "scry"]
             }
    end

    test "diagnose_ambiguities detects competing clauses inside admissible modifiers and stays silent on refused neighbors",
         %{lib: lib} do
      dup_draw =
        Enum.find(lib.clauses, &(&1.id == "draw_card_singular"))
        |> Map.put(:id, "draw_card_singular_dup")

      dup_destroy =
        Enum.find(lib.clauses, &(&1.id == "destroy_permanent"))
        |> Map.put(:id, "destroy_permanent_dup")

      dup_lib = %{lib | clauses: lib.clauses ++ [dup_draw, dup_destroy]}

      assert [{:ambiguous_match, [_, _]}] =
               Matcher.diagnose_ambiguities(
                 dup_lib,
                 norm("When {SELF} enters, you may draw a card."),
                 spell_card?: false
               )

      assert [{:ambiguous_match, [_, _]}] =
               Matcher.diagnose_ambiguities(
                 dup_lib,
                 norm("If {SELF} was kicked, draw a card."),
                 spell_card?: true
               )

      assert [{:ambiguous_match, [_, _]}] =
               Matcher.diagnose_ambiguities(
                 dup_lib,
                 norm("Draw a card if you attacked this turn."),
                 spell_card?: true
               )

      assert [{:ambiguous_match, [_, _]}] =
               Matcher.diagnose_ambiguities(
                 dup_lib,
                 norm("When {SELF} enters, you may pay {1}. If you do, draw a card."),
                 spell_card?: false
               )

      # Refused neighbors stay silent (no spurious ambiguity reported).
      for {text, spell?} <- [
            {"If {SELF} was kicked, destroy target creature.", true},
            {"If {SELF} was kicked, instead draw a card.", true},
            {"When {SELF} enters, you may pay {1}. If you do, draw a card. Scry 1.", false},
            {"When {SELF} enters, each opponent discards a card and you may draw a card.", false},
            {"Draw a card. Then you may draw a card.", true}
          ] do
        assert [] == Matcher.diagnose_ambiguities(dup_lib, norm(text), spell_card?: spell?),
               "Expected empty diagnostics for refused neighbor #{inspect(text)}"
      end
    end
  end
end
