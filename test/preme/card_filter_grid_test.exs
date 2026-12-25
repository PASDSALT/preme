defmodule Preme.CardFilterGridTest do
  @moduledoc """
  Independent P10 comparison grid crossing shared card-filter vocabulary and
  position-specific forms across the five card-filter slots and representative
  real sentences in `Preme.Templates.Slots` and `Preme.Templates.Matcher`.

  Exercises:
    * dynamic discovery of every `*card_filter` slot in `Slots.slot_types/0` and
      all 18 template consumers (19 slot uses) across `prefixes.yaml`,
      `abilities.yaml`, and `clauses.yaml`,
    * full slot-position grid (phrases x 5 slots): slot regex capture
      (`Slots.compile_pattern/2`), direct parser (`Slots.parse_value/3`), exact
      decoded IR (including operand order, `:card` wrappers, negations,
      disjunction vs conjunction, basic land vs basic Plains, and mana-value
      equality vs `>=`), and exact error tags,
    * refusal stage recording (`:slot_regex` vs `:slot_parser`) distinguishing
      deliberate exclusions (`:wrong_surface`, `:deliberate_exclusion`) from
      possible gaps (`:possible_gap`),
    * end-to-end `Preme.Templates.Matcher.all_matches/3` sentence grid checking
      template IDs, matcher multiplicity (always 1 when accepted), exact decoded
      IR (including where article, `"card"`, `:card`, zone, and controller come
      from), and competing-template isolation,
    * case sensitivity (regex vs direct downcasing parser), leading/trailing
      whitespace, invalid punctuation, wrong articles, and mana value boundaries
      (including zero, leading zeros, word numbers, and swapped comparisons),
    * end-to-end verification of all remaining `:card_filter` templates.
  """

  use ExUnit.Case, async: true

  alias Preme.QualityPredicates
  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Slots

  @covered_slots [
    :card_filter,
    :hand_cycling_card_filter,
    :hand_card_filter,
    :search_card_filter,
    :look_reveal_card_filter
  ]

  @expected_templates %{
    card_filter: [
      "look_top_and_pick",
      "replace_to_graveyard_exile",
      "return_from_gy_non_targeting",
      "return_from_gy_non_targeting_a",
      "return_gy_card_random_to_hand",
      "search_card_exile_linked_shuffle",
      "search_library_battlefield_kicked_plural",
      "search_library_battlefield_tapped_it",
      "search_library_battlefield_tapped_that_card",
      "search_library_battlefield_tapped_up_to_plural",
      "search_library_battlefield_untapped_that_card",
      "search_library_hand_reveal",
      "search_library_top_reveal",
      "search_library_type_or_keyword_hand_reveal"
    ],
    hand_cycling_card_filter: ["static_hand_cards_have_cycling"],
    hand_card_filter: ["reveal_hand_choose_discard"],
    search_card_filter: ["search_library_singular_filter_reveal_hand"],
    look_reveal_card_filter: ["look_top_reveal_pick_rest_bottom_any"]
  }

  @error_tags %{
    card_filter: :invalid_card_filter,
    hand_cycling_card_filter: :invalid_hand_cycling_card_filter,
    hand_card_filter: :invalid_hand_card_filter,
    search_card_filter: :invalid_search_card_filter,
    look_reveal_card_filter: :invalid_look_reveal_card_filter
  }

  @colored_pred QualityPredicates.colored()

  @bare_basic_land_ir {:and, [{:supertype, :basic}, {:type, :land}]}
  @creature_or_land_ir {:or, [{:type, :creature}, {:type, :land}]}
  @instant_or_sorcery_ir {:or, [{:type, :instant}, {:type, :sorcery}]}
  @nonland_ir {:not, {:type, :land}}
  @nonland_card_ir {:and, [:card, {:not, {:type, :land}}]}
  @noncreature_nonland_card_ir {:and, [:card, {:not, {:type, :creature}}, {:not, {:type, :land}}]}

  # Each row defines a test phrase and the exact expectation for every one of
  # the 5 focus card-filter slots:
  #   * {:ok, ir} — both slot regex and direct parser accept with exact `ir`
  #   * {:refuse, stage, reason} — refused at `stage` (`:slot_regex` or
  #     `:slot_parser`) with classification (`:wrong_surface`,
  #     `:deliberate_exclusion`, or `:possible_gap`)
  #   * {:refuse_regex_only, :slot_regex, reason, direct_ir} — slot regex
  #     refuses (case-sensitive) while direct `Slots.parse_value/3` downcases
  #     and returns `{:ok, direct_ir}`
  defp slot_grid_rows do
    [
      # --- A. Bare phrases (no article, no "card") ---
      row(
        "basic land",
        :bare,
        card_filter: {:ok, @bare_basic_land_ir},
        hand_cycling_card_filter: {:ok, @bare_basic_land_ir},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "basic Plains",
        :bare,
        card_filter: {:ok, {:and, [{:supertype, :basic}, {:subtype, "Plains"}]}},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "basic Island",
        :bare,
        card_filter: {:ok, {:and, [{:supertype, :basic}, {:subtype, "Island"}]}},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "basic Swamp",
        :bare,
        card_filter: {:ok, {:and, [{:supertype, :basic}, {:subtype, "Swamp"}]}},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "basic Mountain",
        :bare,
        card_filter: {:ok, {:and, [{:supertype, :basic}, {:subtype, "Mountain"}]}},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "basic Forest",
        :bare,
        card_filter: {:ok, {:and, [{:supertype, :basic}, {:subtype, "Forest"}]}},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "creature or land",
        :bare,
        card_filter: {:ok, @creature_or_land_ir},
        hand_cycling_card_filter: {:ok, @creature_or_land_ir},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "instant or sorcery",
        :bare,
        card_filter: {:ok, @instant_or_sorcery_ir},
        hand_cycling_card_filter: {:ok, @instant_or_sorcery_ir},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "creature",
        :bare,
        card_filter: {:ok, {:type, :creature}},
        hand_cycling_card_filter: {:ok, {:type, :creature}},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "instant",
        :bare,
        card_filter: {:ok, {:type, :instant}},
        hand_cycling_card_filter: {:ok, {:type, :instant}},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "artifact",
        :bare,
        card_filter: {:ok, {:type, :artifact}},
        hand_cycling_card_filter: {:ok, {:type, :artifact}},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "land",
        :bare,
        card_filter: {:ok, {:type, :land}},
        hand_cycling_card_filter: {:ok, {:type, :land}},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "enchantment",
        :bare,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:ok, {:type, :enchantment}},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "sorcery",
        :bare,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:ok, {:type, :sorcery}},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "nonland",
        :bare,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:ok, @nonland_ir},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "noncreature",
        :bare,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "noncreature, nonland",
        :bare,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "instant and sorcery",
        :bare,
        card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_cycling_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "creature and land",
        :bare,
        card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_cycling_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "permanent",
        :bare,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "colorless",
        :bare,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "Plains",
        :bare,
        card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),

      # --- B. Article-only phrases (article, no "card") ---
      row(
        "an artifact",
        :article,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:ok, {:type, :artifact}}
      ),
      row(
        "a creature",
        :article,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:ok, {:type, :creature}}
      ),
      row(
        "a creature or land",
        :article,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:ok, @creature_or_land_ir}
      ),
      row(
        "an instant or sorcery",
        :article,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:ok, @instant_or_sorcery_ir}
      ),
      row(
        "a permanent",
        :article,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:ok, :permanent_card}
      ),
      row(
        "a colorless",
        :article,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:ok, {:not, @colored_pred}}
      ),
      row(
        "a Goblin or land",
        :article,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:ok, {:or, [{:subtype, "Goblin"}, {:type, :land}]}}
      ),
      row(
        "an Elf or land",
        :article,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:ok, {:or, [{:subtype, "Elf"}, {:type, :land}]}}
      ),
      row(
        "a Elf or land",
        :article,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        # Parameterized subtype-or-land accepts either article ("a" or "an").
        look_reveal_card_filter: {:ok, {:or, [{:subtype, "Elf"}, {:type, :land}]}}
      ),
      row(
        "a Time Lord or land",
        :article,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:ok, {:or, [{:subtype, "Time Lord"}, {:type, :land}]}}
      ),
      row(
        "a Foo or land",
        :article,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        # Regex matches capitalized token; parser enforces CreatureTypes.member?/1.
        look_reveal_card_filter: {:refuse, :slot_parser, :deliberate_exclusion}
      ),
      row(
        "a artifact",
        :article,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "an creature",
        :article,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "a sorcery",
        :article,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "a nonland",
        :article,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "an instant and sorcery",
        :article,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),

      # --- C. Article + "card" phrases ---
      row(
        "a nonland card",
        :article_card,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:ok, @nonland_card_ir},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a noncreature, nonland card",
        :article_card,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:ok, @noncreature_nonland_card_ir},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a nonland, noncreature card",
        :article_card,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a noncreature or nonland card",
        :article_card,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a noncreature and nonland card",
        :article_card,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a noncreature card",
        :article_card,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :possible_gap},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a creature card",
        :article_card,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :possible_gap},
        # Deliberately excluded from :search_card_filter: search_library_hand_reveal owns it.
        search_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "an instant or sorcery card",
        :article_card,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :possible_gap},
        # Deliberately excluded from :search_card_filter: search_library_hand_reveal owns it.
        search_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a basic land card",
        :article_card,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :possible_gap},
        search_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a basic Plains card",
        :article_card,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :possible_gap},
        search_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a Plains card",
        :article_card,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :possible_gap},
        search_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a sorcery card",
        :article_card,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :possible_gap},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "an nonland card",
        :article_card,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),

      # --- D. Article + "card" + mana-value constraint ---
      row(
        "an instant or sorcery card with mana value 1",
        :search_mv,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:ok, {:and, [:card, @instant_or_sorcery_ir, {:mana_value_eq, 1}]}},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "an instant or sorcery card with mana value 12",
        :search_mv,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:ok, {:and, [:card, @instant_or_sorcery_ir, {:mana_value_eq, 12}]}},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a creature card with mana value 1 or greater",
        :search_mv,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter:
          {:ok, {:and, [:card, {:type, :creature}, {:mana_value_cmp, :gte, 1}]}},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a creature card with mana value 6 or greater",
        :search_mv,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter:
          {:ok, {:and, [:card, {:type, :creature}, {:mana_value_cmp, :gte, 6}]}},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "an instant or sorcery card with mana value 0",
        :search_mv,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a creature card with mana value 0 or greater",
        :search_mv,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "an instant or sorcery card with mana value 01",
        :search_mv,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a creature card with mana value 06 or greater",
        :search_mv,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "an instant or sorcery card with mana value 2 or greater",
        :search_mv,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :possible_gap},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a creature card with mana value 2",
        :search_mv,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :possible_gap},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a sorcery card with mana value 2",
        :search_mv,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :possible_gap},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "an instant and sorcery card with mana value 2",
        :search_mv,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a instant or sorcery card with mana value 2",
        :search_mv,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "an creature card with mana value 2 or greater",
        :search_mv,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "an instant or sorcery card with mana value 2 or less",
        :search_mv,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :possible_gap},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "an instant or sorcery card with mana value two",
        :search_mv,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),

      # --- E. Case & invalid punctuation boundaries ---
      row(
        "basic plains",
        :case_punct,
        # Regex requires capitalized basic land subtype; direct parser downcases.
        card_filter:
          {:refuse_regex_only, :slot_regex, :deliberate_exclusion,
           {:and, [{:supertype, :basic}, {:subtype, "Plains"}]}},
        hand_cycling_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "Basic land",
        :case_punct,
        card_filter:
          {:refuse_regex_only, :slot_regex, :deliberate_exclusion, @bare_basic_land_ir},
        hand_cycling_card_filter:
          {:refuse_regex_only, :slot_regex, :deliberate_exclusion, @bare_basic_land_ir},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "Creature",
        :case_punct,
        card_filter: {:refuse_regex_only, :slot_regex, :deliberate_exclusion, {:type, :creature}},
        hand_cycling_card_filter:
          {:refuse_regex_only, :slot_regex, :deliberate_exclusion, {:type, :creature}},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "A nonland card",
        :case_punct,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter:
          {:refuse_regex_only, :slot_regex, :deliberate_exclusion, @nonland_card_ir},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "An instant or sorcery card with mana value 2",
        :case_punct,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "A creature",
        :case_punct,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "a goblin or land",
        :case_punct,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "a Goblin or Land",
        :case_punct,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "a nonland card.",
        :case_punct,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a noncreature nonland card",
        :case_punct,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a noncreature; nonland card",
        :case_punct,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "creature.",
        :case_punct,
        card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_cycling_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "instant, or sorcery",
        :case_punct,
        card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_cycling_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_card_filter: {:refuse, :slot_regex, :wrong_surface},
        search_card_filter: {:refuse, :slot_regex, :wrong_surface},
        look_reveal_card_filter: {:refuse, :slot_regex, :wrong_surface}
      )
    ]
  end

  defp row(phrase, surface, expectations) do
    %{phrase: phrase, surface: surface, expect: Map.new(expectations)}
  end

  defp sentence_contexts do
    [
      %{
        id: :search_hand_full,
        slots: [:card_filter, :search_card_filter],
        spell?: true,
        carrier: fn phrase ->
          "Search your library for #{phrase}, reveal it, put it into your hand, then shuffle."
        end,
        extract_pred: fn %{effect: {:search_library, :controller, pred, opts}} ->
          assert opts == %{
                   max: 1,
                   destination: :hand,
                   reveal?: true,
                   shuffle?: true,
                   tapped?: false,
                   up_to?: false
                 }

          pred
        end
      },
      %{
        id: :search_hand_bare,
        slots: [:card_filter],
        spell?: true,
        carrier: fn phrase ->
          "Search your library for a #{phrase} card, reveal it, put it into your hand, then shuffle."
        end,
        extract_pred: fn %{effect: {:search_library, :controller, pred, opts}} ->
          assert opts.destination == :hand and opts.reveal? == true and opts.max == 1
          pred
        end
      },
      %{
        id: :search_bf_tapped_bare,
        slots: [:card_filter],
        spell?: true,
        carrier: fn phrase ->
          "Search your library for a #{phrase} card, put it onto the battlefield tapped, then shuffle."
        end,
        extract_pred: fn %{effect: {:search_library, :controller, pred, opts}} ->
          assert opts.destination == :battlefield and opts.tapped? == true and opts.max == 1
          pred
        end
      },
      %{
        id: :return_gy_a_bare,
        slots: [:card_filter],
        spell?: true,
        carrier: fn phrase ->
          "Return a #{phrase} card from your graveyard to your hand."
        end,
        extract_pred: fn %{
                           effect:
                             {:choose_and_move, :controller, :your_graveyard, pred, :hand,
                              %{max: 1, min: 1, prompt_reason: :return}}
                         } ->
          pred
        end
      },
      %{
        id: :return_gy_an_bare,
        slots: [:card_filter],
        spell?: true,
        carrier: fn phrase ->
          "Return an #{phrase} card from your graveyard to your hand."
        end,
        extract_pred: fn %{
                           effect:
                             {:choose_and_move, :controller, :your_graveyard, pred, :hand,
                              %{max: 1, min: 1, prompt_reason: :return}}
                         } ->
          pred
        end
      },
      %{
        id: :replace_gy_exile_bare,
        slots: [:card_filter],
        spell?: false,
        carrier: fn phrase ->
          "If an #{phrase} card would be put into a graveyard from anywhere, exile it instead."
        end,
        extract_pred: fn %{
                           kind: :replacement,
                           pattern: {:zone_move, %{to: :graveyard, from: :any, object: pred}},
                           modification: {:redirect, :exile}
                         } ->
          pred
        end
      },
      %{
        id: :look_top_random_bare,
        slots: [:card_filter],
        spell?: true,
        carrier: fn phrase ->
          "Look at the top four cards of your library. You may reveal a #{phrase} card from among them and put it into your hand. Put the rest on the bottom of your library in a random order."
        end,
        extract_pred: fn %{
                           effect:
                             {:look_top_and_pick, :controller, 4, pred,
                              %{
                                max: 1,
                                destination: :hand,
                                reveal?: true,
                                rest_destination: :bottom_random
                              }}
                         } ->
          pred
        end
      },
      %{
        id: :hand_cycling_bare,
        slots: [:hand_cycling_card_filter],
        spell?: false,
        carrier: fn phrase ->
          "Each #{phrase} card in your hand has cycling {2}."
        end,
        extract_pred: fn %{
                           kind: :static,
                           filter: pred,
                           modifications: [
                             layer6: {:grant_ability, %{cycling?: true, source_zones: [:hand]}}
                           ]
                         } ->
          pred
        end
      },
      %{
        id: :reveal_hand_discard_full,
        slots: [:hand_card_filter],
        spell?: true,
        carrier: fn phrase ->
          "Target opponent reveals their hand. You choose #{phrase} from it. That player discards that card."
        end,
        extract_pred: fn %{
                           effect:
                             {:reveal_hand_and_choose_discard, :controller, {:slot, :t1}, pred}
                         } ->
          pred
        end
      },
      %{
        id: :look_top_any_order_art,
        slots: [:look_reveal_card_filter],
        spell?: true,
        carrier: fn phrase ->
          "Look at the top four cards of your library. You may reveal #{phrase} card from among them and put it into your hand. Put the rest on the bottom of your library in any order."
        end,
        extract_pred: fn %{
                           effect:
                             {:look_top_and_pick, :controller, 4, pred,
                              %{
                                max: 1,
                                destination: :hand,
                                reveal?: true,
                                rest_destination: :bottom_any_order
                              }}
                         } ->
          pred
        end
      },
      %{
        id: :search_gy_unsupported,
        slots: [],
        spell?: true,
        carrier: fn phrase ->
          "Search your library for a #{phrase} card, put it into your graveyard, then shuffle."
        end,
        extract_pred: fn _ -> flunk("unsupported sentence must never match") end
      }
    ]
  end

  defp expected_sentence_outcome(ctx, row) do
    case {ctx.id, row.phrase} do
      # Competing subtype search templates accept bare "Plains" in search_hand_bare / search_bf_tapped_bare
      # and "a Plains card" in search_hand_full.
      {:search_hand_full, "a basic land card"} ->
        {:ok, ["search_library_hand_reveal"], @bare_basic_land_ir}

      {:search_hand_full, "a basic Plains card"} ->
        {:ok, ["search_library_hand_reveal"],
         {:and, [{:supertype, :basic}, {:subtype, "Plains"}]}}

      {:search_hand_full, "a creature card"} ->
        {:ok, ["search_library_hand_reveal"], {:type, :creature}}

      {:search_hand_full, "an instant or sorcery card"} ->
        {:ok, ["search_library_hand_reveal"], @instant_or_sorcery_ir}

      {:search_hand_full, "a Plains card"} ->
        {:competing, ["search_library_subtype_hand_reveal"],
         {:and, [:card, {:subtype, "Plains"}]}}

      {:search_hand_full, _} ->
        case Map.fetch!(row.expect, :search_card_filter) do
          {:ok, ir} -> {:ok, ["search_library_singular_filter_reveal_hand"], ir}
          _ -> :refuse
        end

      {:search_hand_bare, "Plains"} ->
        {:competing, ["search_library_subtype_hand_reveal"],
         {:and, [:card, {:subtype, "Plains"}]}}

      {:search_hand_bare, _} ->
        case Map.fetch!(row.expect, :card_filter) do
          {:ok, ir} -> {:ok, ["search_library_hand_reveal"], ir}
          _ -> :refuse
        end

      {:search_bf_tapped_bare, "Plains"} ->
        {:competing, ["search_library_basic_land_subtype_bf_tapped"],
         {:and, [:card, {:subtype, "Plains"}]}}

      {:search_bf_tapped_bare, _} ->
        case Map.fetch!(row.expect, :card_filter) do
          {:ok, ir} -> {:ok, ["search_library_battlefield_tapped_it"], ir}
          _ -> :refuse
        end

      {:return_gy_a_bare, _} ->
        case Map.fetch!(row.expect, :card_filter) do
          {:ok, ir} -> {:ok, ["return_from_gy_non_targeting_a"], {:and, [:card, ir]}}
          _ -> :refuse
        end

      {:return_gy_an_bare, _} ->
        case Map.fetch!(row.expect, :card_filter) do
          {:ok, ir} -> {:ok, ["return_from_gy_non_targeting"], {:and, [:card, ir]}}
          _ -> :refuse
        end

      {:replace_gy_exile_bare, _} ->
        case Map.fetch!(row.expect, :card_filter) do
          {:ok, ir} -> {:ok, ["replace_to_graveyard_exile"], {:and, [:card, ir]}}
          _ -> :refuse
        end

      {:look_top_random_bare, _} ->
        case Map.fetch!(row.expect, :card_filter) do
          {:ok, ir} -> {:ok, ["look_top_and_pick"], ir}
          _ -> :refuse
        end

      {:hand_cycling_bare, _} ->
        case Map.fetch!(row.expect, :hand_cycling_card_filter) do
          {:ok, ir} ->
            {:ok, ["static_hand_cards_have_cycling"], {:and, [{:in_zone, :your_hand}, :card, ir]}}

          _ ->
            :refuse
        end

      {:reveal_hand_discard_full, _} ->
        case Map.fetch!(row.expect, :hand_card_filter) do
          {:ok, ir} -> {:ok, ["reveal_hand_choose_discard"], ir}
          _ -> :refuse
        end

      {:look_top_any_order_art, _} ->
        case Map.fetch!(row.expect, :look_reveal_card_filter) do
          {:ok, ir} -> {:ok, ["look_top_reveal_pick_rest_bottom_any"], ir}
          _ -> :refuse
        end

      {:search_gy_unsupported, _} ->
        :refuse
    end
  end

  defp sentence_refusal_stage(%{slots: []}, _row, _compiled_by_slot) do
    {:sentence_template, :unsupported_sentence}
  end

  defp sentence_refusal_stage(%{slots: [slot]}, row, compiled_by_slot) do
    rx = Map.fetch!(compiled_by_slot, slot)

    case Map.fetch!(row.expect, slot) do
      {:refuse, stage, reason} ->
        if stage == :slot_parser do
          assert Regex.match?(rx, row.phrase)
          assert match?({:error, _}, Slots.parse_value(slot, row.phrase, %{}))
        else
          refute Regex.match?(rx, row.phrase)
        end

        {stage, reason}

      {:refuse_regex_only, :slot_regex, reason, _direct_ir} ->
        refute Regex.match?(rx, row.phrase)
        {:slot_regex, reason}
    end
  end

  defp sentence_refusal_stage(%{id: :search_hand_full}, row, compiled_by_slot) do
    sc_rx = Map.fetch!(compiled_by_slot, :search_card_filter)
    refute Regex.match?(sc_rx, row.phrase)
    {:slot_regex, refusal_reason(Map.fetch!(row.expect, :search_card_filter))}
  end

  defp refusal_reason({:refuse, _stage, reason}), do: reason
  defp refusal_reason({:refuse_regex_only, _stage, reason, _}), do: reason

  setup_all do
    {:ok, library: Templates.load!()}
  end

  describe "dynamic discovery of card-filter slots and template consumers" do
    test "every *card_filter slot in Slots.slot_types/0 is covered by this grid", %{
      library: library
    } do
      discovered =
        Slots.slot_types()
        |> Enum.filter(fn slot ->
          s = Atom.to_string(slot)
          s == "card_filter" or String.ends_with?(s, "_card_filter")
        end)

      assert MapSet.new(discovered) == MapSet.new(@covered_slots),
             "Card-filter slots drifted from grid coverage: #{inspect(discovered)}"

      all_entries = library.prefixes ++ library.abilities ++ library.clauses

      discovered_templates =
        for slot <- @covered_slots, into: %{} do
          ids =
            for entry <- all_entries,
                Enum.any?(Map.get(entry, :slots, []), fn {_name, t} -> t == slot end) do
              entry.id
            end
            |> Enum.uniq()
            |> Enum.sort()

          {slot, ids}
        end

      assert discovered_templates == @expected_templates

      # Verify sample values and manifest closed tables remain exact.
      assert Slots.sample_value(:card_filter, 0) == @bare_basic_land_ir
      assert Slots.sample_value(:hand_cycling_card_filter, 0) == {:type, :creature}
      assert Slots.sample_value(:hand_card_filter, 0) == @nonland_card_ir

      assert Slots.sample_value(:search_card_filter, 0) ==
               {:and, [:card, @instant_or_sorcery_ir, {:mana_value_eq, 1}]}

      assert Slots.sample_value(:look_reveal_card_filter, 0) == {:type, :creature}

      tables = Slots.manifest_tables()
      assert map_size(tables.card_filter) == 12
      assert map_size(tables.hand_cycling_card_filter) == 10
      assert map_size(tables.hand_card_filter) == 2
    end
  end

  describe "slot position grid (80 phrases x 5 slots = 400 cells)" do
    test "regex capture, direct parser, exact IR, and refusal stages match across all cells" do
      rows = slot_grid_rows()
      assert length(rows) == 80

      compiled_by_slot =
        Map.new(@covered_slots, fn slot ->
          {:ok, pat} = Slots.compile_pattern("{v:#{slot}}")
          {slot, pat.regex}
        end)

      for row <- rows, slot <- @covered_slots do
        rx = Map.fetch!(compiled_by_slot, slot)
        regex_ok? = Regex.match?(rx, row.phrase)
        parse_res = Slots.parse_value(slot, row.phrase, %{})
        expected = Map.fetch!(row.expect, slot)
        err_tag = Map.fetch!(@error_tags, slot)

        case expected do
          {:ok, expected_ir} ->
            assert regex_ok?,
                   "slot :#{slot} regex unexpectedly refused #{inspect(row.phrase)}"

            assert parse_res == {:ok, expected_ir},
                   "slot :#{slot} parse_value(#{inspect(row.phrase)}) returned #{inspect(parse_res)}, expected {:ok, #{inspect(expected_ir)}}"

          {:refuse, :slot_regex, _reason} ->
            refute regex_ok?,
                   "slot :#{slot} regex unexpectedly accepted #{inspect(row.phrase)}"

            assert parse_res == {:error, {err_tag, row.phrase}},
                   "slot :#{slot} parse_value(#{inspect(row.phrase)}) returned #{inspect(parse_res)}, expected {:error, {#{inspect(err_tag)}, #{inspect(row.phrase)}}}"

          {:refuse, :slot_parser, _reason} ->
            assert regex_ok?,
                   "slot :#{slot} regex expected to capture #{inspect(row.phrase)} before parser rejection"

            assert parse_res == {:error, {err_tag, row.phrase}},
                   "slot :#{slot} parse_value(#{inspect(row.phrase)}) returned #{inspect(parse_res)}, expected {:error, {#{inspect(err_tag)}, #{inspect(row.phrase)}}}"

          {:refuse_regex_only, :slot_regex, _reason, direct_ir} ->
            refute regex_ok?,
                   "slot :#{slot} regex expected to reject case variant #{inspect(row.phrase)}"

            assert parse_res == {:ok, direct_ir},
                   "slot :#{slot} direct parse_value(#{inspect(row.phrase)}) expected to downcase to {:ok, #{inspect(direct_ir)}}, got #{inspect(parse_res)}"
        end
      end
    end

    test "direct parse_value trims surrounding whitespace while preserving exact IR" do
      for {slot, raw, expected_ir} <- [
            {:card_filter, "  basic Plains  ",
             {:and, [{:supertype, :basic}, {:subtype, "Plains"}]}},
            {:card_filter, "\tinstant or sorcery\n", @instant_or_sorcery_ir},
            {:hand_cycling_card_filter, " sorcery ", {:type, :sorcery}},
            {:hand_cycling_card_filter, " nonland ", @nonland_ir},
            {:hand_card_filter, " a noncreature, nonland card ", @noncreature_nonland_card_ir},
            {:search_card_filter, " an instant or sorcery card with mana value 3 ",
             {:and, [:card, @instant_or_sorcery_ir, {:mana_value_eq, 3}]}},
            {:search_card_filter, " a creature card with mana value 6 or greater ",
             {:and, [:card, {:type, :creature}, {:mana_value_cmp, :gte, 6}]}},
            {:look_reveal_card_filter, " a Goblin or land ",
             {:or, [{:subtype, "Goblin"}, {:type, :land}]}},
            {:look_reveal_card_filter, " a permanent ", :permanent_card}
          ] do
        assert Slots.parse_value(slot, raw, %{}) == {:ok, expected_ir}
      end
    end

    test "distinguishes basic land vs basic Plains, noncreature/nonland conjunction, and mana value comparisons" do
      {:ok, basic_land} = Slots.parse_value(:card_filter, "basic land", %{})
      {:ok, basic_plains} = Slots.parse_value(:card_filter, "basic Plains", %{})
      assert basic_land == {:and, [{:supertype, :basic}, {:type, :land}]}
      assert basic_plains == {:and, [{:supertype, :basic}, {:subtype, "Plains"}]}
      assert basic_land != basic_plains

      # Shared "instant or sorcery" disjunction across 4 positions, preserving exact operand order & wrappers.
      {:ok, cf_is} = Slots.parse_value(:card_filter, "instant or sorcery", %{})
      {:ok, hc_is} = Slots.parse_value(:hand_cycling_card_filter, "instant or sorcery", %{})
      {:ok, lr_is} = Slots.parse_value(:look_reveal_card_filter, "an instant or sorcery", %{})

      {:ok, sc_is} =
        Slots.parse_value(
          :search_card_filter,
          "an instant or sorcery card with mana value 2",
          %{}
        )

      assert cf_is == @instant_or_sorcery_ir
      assert hc_is == @instant_or_sorcery_ir
      assert lr_is == @instant_or_sorcery_ir
      assert sc_is == {:and, [:card, @instant_or_sorcery_ir, {:mana_value_eq, 2}]}

      # Standalone "sorcery" accepted in cycling, excluded from card_filter.
      assert Slots.parse_value(:hand_cycling_card_filter, "sorcery", %{}) ==
               {:ok, {:type, :sorcery}}

      assert {:error, {:invalid_card_filter, "sorcery"}} =
               Slots.parse_value(:card_filter, "sorcery", %{})

      # Negation and conjunction operand order in :hand_card_filter.
      assert Slots.parse_value(:hand_card_filter, "a nonland card", %{}) ==
               {:ok, @nonland_card_ir}

      assert Slots.parse_value(:hand_card_filter, "a noncreature, nonland card", %{}) ==
               {:ok, @noncreature_nonland_card_ir}

      # Mana value equality vs >= and zero / leading-zero exclusions.
      assert {:ok, {:and, [:card, {:type, :creature}, {:mana_value_cmp, :gte, 4}]}} =
               Slots.parse_value(
                 :search_card_filter,
                 "a creature card with mana value 4 or greater",
                 %{}
               )

      for bad <- [
            "an instant or sorcery card with mana value 0",
            "an instant or sorcery card with mana value 00",
            "an instant or sorcery card with mana value 02",
            "an instant or sorcery card with mana value -1",
            "a creature card with mana value 0 or greater",
            "a creature card with mana value 01 or greater",
            "a creature card with mana value -2 or greater"
          ] do
        assert {:error, {:invalid_search_card_filter, ^bad}} =
                 Slots.parse_value(:search_card_filter, bad, %{})
      end
    end
  end

  describe "representative real sentence grid (80 phrases x 11 sentences = 880 cells)" do
    test "Matcher.all_matches/3 preserves exact template IDs, multiplicity 1, refusal stages, and decoded IR",
         %{library: library} do
      rows = slot_grid_rows()
      contexts = sentence_contexts()
      assert length(contexts) == 11

      compiled_by_slot =
        Map.new(@covered_slots, fn slot ->
          {:ok, pat} = Slots.compile_pattern("{v:#{slot}}")
          {slot, pat.regex}
        end)

      for ctx <- contexts, row <- rows do
        text = ctx.carrier.(row.phrase)

        norm = %Normalizer.NormalizedAbility{
          line: 1,
          text: text,
          raw: text,
          bullets: nil
        }

        matches = Matcher.all_matches(library, norm, spell_card?: ctx.spell?)

        case expected_sentence_outcome(ctx, row) do
          {kind, expected_tids, expected_pred} when kind in [:ok, :competing] ->
            assert length(matches) == 1,
                   "#{ctx.id} with #{inspect(row.phrase)} expected 1 match, got #{length(matches)}: #{inspect(Enum.map(matches, fn {_ir, m} -> m.template_ids end))}"

            [{ir, meta}] = matches

            assert meta.template_ids == expected_tids,
                   "#{ctx.id} with #{inspect(row.phrase)} matched #{inspect(meta.template_ids)}, expected #{inspect(expected_tids)}"

            actual_pred = ctx.extract_pred.(ir)

            assert actual_pred == expected_pred,
                   "#{ctx.id} with #{inspect(row.phrase)} decoded #{inspect(actual_pred)}, expected #{inspect(expected_pred)}"

          :refuse ->
            assert matches == [],
                   "#{ctx.id} with #{inspect(row.phrase)} unexpectedly matched: #{inspect(Enum.map(matches, fn {_ir, m} -> m.template_ids end))}"

            {stage, reason} = sentence_refusal_stage(ctx, row, compiled_by_slot)
            assert stage in [:sentence_template, :slot_regex, :slot_parser]

            assert reason in [
                     :unsupported_sentence,
                     :wrong_surface,
                     :deliberate_exclusion,
                     :possible_gap
                   ]
        end
      end
    end

    test "remaining 8 :card_filter clause templates match uniquely with exact IR", %{
      library: library
    } do
      cases = [
        {
          "Search your library for a basic land card, put it onto the battlefield, then shuffle. If {SELF} was kicked, instead search your library for two basic land cards, put them onto the battlefield, then shuffle.",
          ["search_library_battlefield_kicked_plural"],
          fn %{
               effect:
                 {:if, {:paid_cost?, :kicker},
                  {:search_library, :controller, p2, %{max: 2, destination: :battlefield}},
                  {:search_library, :controller, p1, %{max: 1, destination: :battlefield}}}
             } ->
            assert p1 == @bare_basic_land_ir
            assert p2 == @bare_basic_land_ir
          end
        },
        {
          "Search your library for an artifact card or a card with flying, reveal it, put it into your hand, then shuffle.",
          ["search_library_type_or_keyword_hand_reveal"],
          fn %{effect: {:search_library, :controller, pred, %{destination: :hand, reveal?: true}}} ->
            assert pred == {:or, [{:type, :artifact}, {:keyword, :flying}]}
          end
        },
        {
          "Search your library for up to two basic land cards, put them onto the battlefield tapped, then shuffle.",
          ["search_library_battlefield_tapped_up_to_plural"],
          fn %{
               effect:
                 {:search_library, :controller, pred,
                  %{max: 2, destination: :battlefield, tapped?: true, up_to?: true}}
             } ->
            assert pred == @bare_basic_land_ir
          end
        },
        {
          "Search your library for a basic Plains card, put that card onto the battlefield tapped, then shuffle.",
          ["search_library_battlefield_tapped_that_card"],
          fn %{
               effect:
                 {:search_library, :controller, pred,
                  %{max: 1, destination: :battlefield, tapped?: true, up_to?: false}}
             } ->
            assert pred == {:and, [{:supertype, :basic}, {:subtype, "Plains"}]}
          end
        },
        {
          "Search your library for a land card, put that card onto the battlefield, then shuffle.",
          ["search_library_battlefield_untapped_that_card"],
          fn %{
               effect:
                 {:search_library, :controller, pred,
                  %{max: 1, destination: :battlefield, tapped?: false}}
             } ->
            assert pred == {:type, :land}
          end
        },
        {
          "Search your library for a creature card, reveal it, then shuffle and put that card on top.",
          ["search_library_top_reveal"],
          fn %{
               effect:
                 {:search_library, :controller, pred,
                  %{max: 1, destination: :library_top, reveal?: true}}
             } ->
            assert pred == {:type, :creature}
          end
        },
        {
          "Return an instant or sorcery card at random from your graveyard to your hand.",
          ["return_gy_card_random_to_hand"],
          fn %{effect: {:move_random_card, :your_graveyard, pred, :hand, 1}} ->
            assert pred == {:and, [:card, @instant_or_sorcery_ir]}
          end
        },
        {
          "Search your library for an instant card, exile it, then shuffle.",
          ["search_card_exile_linked_shuffle"],
          fn %{
               effect:
                 {:search_library, :controller, pred,
                  %{max: 1, destination: :exile, link_to_source?: true}}
             } ->
            assert pred == {:type, :instant}
          end
        }
      ]

      for {text, expected_tids, check_fn} <- cases do
        norm = %Normalizer.NormalizedAbility{line: 1, text: text, raw: text, bullets: nil}
        matches = Matcher.all_matches(library, norm, spell_card?: true)

        assert [{ir, meta}] = matches,
               "expected unique match for #{inspect(text)}, got #{length(matches)}"

        assert meta.template_ids == expected_tids
        check_fn.(ir)
      end
    end
  end
end
