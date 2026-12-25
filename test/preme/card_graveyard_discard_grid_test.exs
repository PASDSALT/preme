defmodule Preme.CardGraveyardDiscardGridTest do
  @moduledoc """
  Independent before-edit comparison grid built on the `65d1872` baseline
  crossing card, graveyard, hand-card, cycling, and discard-cost predicates
  across `Preme.Templates.Slots` and `Preme.Templates.Matcher`.

  All expected predicates, flat vs nested conjunction shapes, operand orders,
  wrappers, error tags, and refusals are written as independent literals
  without importing production lookup tables.

  Exercises:
    * dynamic discovery of every card, graveyard-static, hand-card, cycling,
      cost, and truly independent `SubjectGrammar` graveyard slot and their
      template consumers across `prefixes.yaml`, `abilities.yaml`, and
      `clauses.yaml`,
    * cross-position direct slot grid (phrases x 6 positions: `:card_filter`,
      `:hand_cycling_card_filter`, `:gy_unearth_filter`, `:gy_encore_filter`,
      `:cycling_type`, and `:cost_list` discard) covering exact IR, refusal
      stage (`:slot_regex` vs `:slot_parser`), capitalization, subtype
      fallbacks, near misses, and controller/zone leaks,
    * dedicated discard-cost grid covering flat vs nested conjunctions,
      uncolored-only `"basic land"` and `"permanent"` (explicit 6-type
      disjunction including `:battle`), color prefixes, singular/plural
      quantities, `"another"`/`"other"`, `"at random"`, self/hand forms,
      `:cost_list` comma-splitting & duplicate-cost limits, `:ward_cost_list`
      refusal, and `:additional_cost` discard/graveyard-exile forms,
    * hand-put slots (`:choose_hand_card`, `:choose_hand_cards_plural`) and
      the four-way contrast of `"permanent"` across battlefield permanents
      (P14), hand/library `:permanent_card`, discard 6-type disjunction
      including `:battle`, and `SubjectGrammar` single- vs multi-head GY,
    * whole-sentence `Matcher.all_matches/3` verification of the three handoff
      traces (`"basic land"`, `"instant or sorcery"`, and `"creature"`),
      competing templates, subtype fallbacks, all 7 `{costs:cost_list}`
      carriers, and all 7 truly independent `SubjectGrammar` graveyard slots.
  """

  use ExUnit.Case, async: true

  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Slots

  @p11_card_slots [
    :card_filter,
    :hand_cycling_card_filter,
    :hand_card_filter,
    :search_card_filter,
    :look_reveal_card_filter
  ]

  @gy_static_slots [:gy_unearth_filter, :gy_encore_filter]
  @gy_scope_slots [:gy_card_types_scope]
  @gy_grammar_slots [
    :gy_return_subject,
    :gy_exile_subject,
    :gy_exile_single_subject,
    :gy_exile_multi_subject,
    :gy_cast_subject,
    :gy_flashback_subject,
    :gy_mass_subject
  ]

  @adjacent_card_slots [
    :cycling_type,
    :choose_hand_card,
    :choose_hand_cards_plural,
    :hand_reveal_card
  ]

  @expected_templates %{
    gy_unearth_filter: ["static_gy_cards_have_unearth"],
    gy_encore_filter: ["static_gy_cards_have_encore_mana_cost"],
    gy_card_types_scope: ["cda_power_plus_card_types_gy", "cda_pt_plus_one_card_types_gy"],
    cycling_type: ["typecycling_ability"],
    choose_hand_card: ["put_hand_card_onto_bf", "put_hand_card_onto_bf_tapped"],
    choose_hand_cards_plural: ["put_any_number_hand_cards_onto_bf"],
    hand_reveal_card: ["as_enters_reveal_card_or_tapped"],
    cost_list: [
      "activated_cost_colon",
      "buyback_cost_ability",
      "cumulative_upkeep_cost_ability",
      "cycling_cost_ability",
      "echo_cost_ability",
      "morph_cost_ability",
      "unearth_cost_ability"
    ],
    additional_cost: ["additional_cost_choice", "additional_cost_single"]
  }

  # Independent canonical literal predicates (never imported from production tables)
  @basic_land_pred {:and, [{:supertype, :basic}, {:type, :land}]}
  @instant_or_sorcery_pred {:or, [{:type, :instant}, {:type, :sorcery}]}
  @creature_or_land_pred {:or, [{:type, :creature}, {:type, :land}]}
  @artifact_or_creature_pred {:or, [{:type, :artifact}, {:type, :creature}]}
  @artifact_or_enchantment_pred {:or, [{:type, :artifact}, {:type, :enchantment}]}
  @artifact_creature_pred {:and, [{:type, :artifact}, {:type, :creature}]}
  @nonland_pred {:not, {:type, :land}}
  @noncreature_pred {:not, {:type, :creature}}
  @permanent_card_types_or {:or,
                            [
                              {:type, :artifact},
                              {:type, :battle},
                              {:type, :creature},
                              {:type, :enchantment},
                              {:type, :land},
                              {:type, :planeswalker}
                            ]}

  @default_error_tags %{
    card_filter: :invalid_card_filter,
    hand_cycling_card_filter: :invalid_hand_cycling_card_filter,
    gy_unearth_filter: :invalid_gy_unearth_filter,
    gy_encore_filter: :invalid_gy_encore_filter,
    cycling_type: :invalid_cycling_type,
    discard_cost: :unknown_cost_element
  }

  # Cross-position direct grid: each phrase is tested directly against the 5
  # bare/prefix slots (`:card_filter`, `:hand_cycling_card_filter`,
  # `:gy_unearth_filter`, `:gy_encore_filter`, `:cycling_type`) plus
  # `:cost_list` via `"Discard a <phrase> card"` (discard_cost).
  defp cross_position_rows do
    [
      # --- A. Core shared card predicates ---
      row(
        "basic land",
        :compound,
        card_filter: {:ok, @basic_land_pred},
        hand_cycling_card_filter: {:ok, @basic_land_pred},
        gy_unearth_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_encore_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        cycling_type: {:refuse, :slot_regex, :case_mismatch},
        discard_cost:
          {:ok, [{:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}]}, 1}]}
      ),
      row(
        "instant or sorcery",
        :compound,
        card_filter: {:ok, @instant_or_sorcery_pred},
        hand_cycling_card_filter: {:ok, @instant_or_sorcery_pred},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:ok, [{:discard, {:and, [:card, @instant_or_sorcery_pred]}, 1}]}
      ),
      row(
        "creature or land",
        :compound,
        card_filter: {:ok, @creature_or_land_pred},
        hand_cycling_card_filter: {:ok, @creature_or_land_pred},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:ok, [{:discard, {:and, [:card, @creature_or_land_pred]}, 1}]}
      ),
      row(
        "creature",
        :card_type,
        card_filter: {:ok, {:type, :creature}},
        hand_cycling_card_filter: {:ok, {:type, :creature}},
        gy_unearth_filter: {:ok, {:type, :creature}},
        gy_encore_filter: {:ok, {:type, :creature}},
        cycling_type: {:refuse, :slot_regex, :case_mismatch},
        discard_cost: {:ok, [{:discard, {:and, [:card, {:type, :creature}]}, 1}]}
      ),
      row(
        "artifact",
        :card_type,
        card_filter: {:ok, {:type, :artifact}},
        hand_cycling_card_filter: {:ok, {:type, :artifact}},
        gy_unearth_filter: {:ok, {:type, :artifact}},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :case_mismatch},
        discard_cost: {:ok, [{:discard, {:and, [:card, {:type, :artifact}]}, 1}]}
      ),
      row(
        "land",
        :card_type,
        card_filter: {:ok, {:type, :land}},
        hand_cycling_card_filter: {:ok, {:type, :land}},
        gy_unearth_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_encore_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        cycling_type: {:refuse, :slot_regex, :case_mismatch},
        discard_cost: {:ok, [{:discard, {:and, [:card, {:type, :land}]}, 1}]}
      ),
      row(
        "instant",
        :card_type,
        card_filter: {:ok, {:type, :instant}},
        hand_cycling_card_filter: {:ok, {:type, :instant}},
        gy_unearth_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_encore_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        cycling_type: {:refuse, :slot_regex, :case_mismatch},
        discard_cost: {:ok, [{:discard, {:and, [:card, {:type, :instant}]}, 1}]}
      ),
      row(
        "enchantment",
        :card_type,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:ok, {:type, :enchantment}},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :case_mismatch},
        discard_cost: {:ok, [{:discard, {:and, [:card, {:type, :enchantment}]}, 1}]}
      ),
      row(
        "sorcery",
        :card_type,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:ok, {:type, :sorcery}},
        gy_unearth_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_encore_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        cycling_type: {:refuse, :slot_regex, :case_mismatch},
        discard_cost: {:ok, [{:discard, {:and, [:card, {:type, :sorcery}]}, 1}]}
      ),
      row(
        "planeswalker",
        :card_type,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :case_mismatch},
        discard_cost: {:ok, [{:discard, {:and, [:card, {:type, :planeswalker}]}, 1}]}
      ),
      row(
        "battle",
        :card_type,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :case_mismatch},
        discard_cost: {:ok, [{:discard, {:and, [:card, {:type, :battle}]}, 1}]}
      ),
      row(
        "kindred",
        :card_type,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :case_mismatch},
        discard_cost: {:ok, [{:discard, {:and, [:card, {:type, :kindred}]}, 1}]}
      ),

      # --- B. Negations, compounds, and permanent ---
      row(
        "nonland",
        :negation,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:ok, @nonland_pred},
        gy_unearth_filter: {:ok, @nonland_pred},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:ok, [{:discard, {:and, [:card, @nonland_pred]}, 1}]}
      ),
      row(
        "noncreature",
        :negation,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:ok, [{:discard, {:and, [:card, @noncreature_pred]}, 1}]}
      ),
      row(
        "artifact creature",
        :compound,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:ok, @artifact_creature_pred},
        gy_encore_filter: {:ok, @artifact_creature_pred},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:refuse, :slot_parser, :possible_gap}
      ),
      row(
        "artifact or creature",
        :compound,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:ok, [{:discard, {:and, [:card, @artifact_or_creature_pred]}, 1}]}
      ),
      row(
        "artifact or enchantment",
        :compound,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:ok, [{:discard, {:and, [:card, @artifact_or_enchantment_pred]}, 1}]}
      ),
      row(
        "permanent",
        :permanent_noun,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:ok, [{:discard, {:and, [:card, @permanent_card_types_or]}, 1}]}
      ),
      row(
        "colorless",
        :quality,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:refuse, :slot_parser, :possible_gap}
      ),

      # --- C. Basic land subtypes & subtype fallbacks ---
      row(
        "basic Plains",
        :basic_subtype,
        card_filter: {:ok, {:and, [{:supertype, :basic}, {:subtype, "Plains"}]}},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_encore_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:refuse, :slot_parser, :possible_gap}
      ),
      row(
        "basic Swamp",
        :basic_subtype,
        card_filter: {:ok, {:and, [{:supertype, :basic}, {:subtype, "Swamp"}]}},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_encore_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:refuse, :slot_parser, :possible_gap}
      ),
      row(
        "Plains",
        :subtype,
        card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_encore_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        cycling_type: {:ok, {:and, [:card, {:subtype, "Plains"}]}},
        discard_cost: {:ok, [{:discard, {:and, [:card, {:subtype, "Plains"}]}, 1}]}
      ),
      row(
        "Goblin",
        :subtype,
        card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:ok, {:and, [:card, {:subtype, "Goblin"}]}},
        discard_cost: {:ok, [{:discard, {:and, [:card, {:subtype, "Goblin"}]}, 1}]}
      ),
      row(
        "Time Lord",
        :subtype,
        card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:ok, {:and, [:card, {:subtype, "Time Lord"}]}},
        discard_cost: {:ok, [{:discard, {:and, [:card, {:subtype, "Time Lord"}]}, 1}]}
      ),
      row(
        "Arcane",
        :subtype,
        card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_encore_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        cycling_type: {:ok, {:and, [:card, {:subtype, "Arcane"}]}},
        discard_cost: {:ok, [{:discard, {:and, [:card, {:subtype, "Arcane"}]}, 1}]}
      ),
      row(
        "Adventure",
        :subtype,
        card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_encore_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        cycling_type: {:ok, {:and, [:card, {:subtype, "Adventure"}]}},
        discard_cost: {:ok, [{:discard, {:and, [:card, {:subtype, "Adventure"}]}, 1}]}
      ),
      row(
        "Foo",
        :invalid_subtype,
        card_filter: {:refuse, :slot_regex, :invalid_noun},
        hand_cycling_card_filter: {:refuse, :slot_regex, :invalid_noun},
        gy_unearth_filter: {:refuse, :slot_regex, :invalid_noun},
        gy_encore_filter: {:refuse, :slot_regex, :invalid_noun},
        cycling_type: {:refuse, :slot_parser, :invalid_noun},
        discard_cost: {:refuse, :slot_parser, :invalid_noun}
      ),

      # --- D. Capitalization boundaries ---
      row(
        "Basic land",
        :capitalization,
        card_filter: {:refuse_regex_only, :slot_regex, :case_mismatch, @basic_land_pred},
        hand_cycling_card_filter:
          {:refuse_regex_only, :slot_regex, :case_mismatch, @basic_land_pred},
        gy_unearth_filter: {:refuse, :slot_regex, :case_mismatch},
        gy_encore_filter: {:refuse, :slot_regex, :case_mismatch},
        cycling_type: {:ok, {:and, [:card, {:supertype, :basic}, {:type, :land}]}},
        discard_cost: {:refuse, :slot_parser, :case_mismatch}
      ),
      row(
        "Creature",
        :capitalization,
        card_filter: {:refuse_regex_only, :slot_regex, :case_mismatch, {:type, :creature}},
        hand_cycling_card_filter:
          {:refuse_regex_only, :slot_regex, :case_mismatch, {:type, :creature}},
        gy_unearth_filter: {:refuse, :slot_regex, :case_mismatch},
        gy_encore_filter: {:refuse, :slot_regex, :case_mismatch},
        cycling_type: {:ok, {:and, [:card, {:type, :creature}]}},
        discard_cost: {:refuse, :slot_parser, :case_mismatch}
      ),
      row(
        "Battle",
        :capitalization,
        card_filter: {:refuse, :slot_regex, :case_mismatch},
        hand_cycling_card_filter: {:refuse, :slot_regex, :case_mismatch},
        gy_unearth_filter: {:refuse, :slot_regex, :case_mismatch},
        gy_encore_filter: {:refuse, :slot_regex, :case_mismatch},
        cycling_type: {:ok, {:and, [:card, {:type, :battle}]}},
        discard_cost: {:refuse, :slot_parser, :case_mismatch}
      ),
      row(
        "Kindred",
        :capitalization,
        card_filter: {:refuse, :slot_regex, :case_mismatch},
        hand_cycling_card_filter: {:refuse, :slot_regex, :case_mismatch},
        gy_unearth_filter: {:refuse, :slot_regex, :case_mismatch},
        gy_encore_filter: {:refuse, :slot_regex, :case_mismatch},
        cycling_type: {:ok, {:and, [:card, {:type, :kindred}]}},
        discard_cost: {:refuse, :slot_parser, :case_mismatch}
      ),
      row(
        "Artifact creature",
        :capitalization,
        card_filter: {:refuse, :slot_regex, :case_mismatch},
        hand_cycling_card_filter: {:refuse, :slot_regex, :case_mismatch},
        gy_unearth_filter: {:refuse, :slot_regex, :case_mismatch},
        gy_encore_filter: {:refuse, :slot_regex, :case_mismatch},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:refuse, :slot_parser, :case_mismatch}
      ),
      row(
        "basic plains",
        :capitalization,
        card_filter:
          {:refuse_regex_only, :slot_regex, :case_mismatch,
           {:and, [{:supertype, :basic}, {:subtype, "Plains"}]}},
        hand_cycling_card_filter: {:refuse, :slot_regex, :case_mismatch},
        gy_unearth_filter: {:refuse, :slot_regex, :case_mismatch},
        gy_encore_filter: {:refuse, :slot_regex, :case_mismatch},
        cycling_type: {:refuse, :slot_regex, :case_mismatch},
        discard_cost: {:refuse, :slot_parser, :case_mismatch}
      ),
      row(
        "goblin",
        :capitalization,
        card_filter: {:refuse, :slot_regex, :case_mismatch},
        hand_cycling_card_filter: {:refuse, :slot_regex, :case_mismatch},
        gy_unearth_filter: {:refuse, :slot_regex, :case_mismatch},
        gy_encore_filter: {:refuse, :slot_regex, :case_mismatch},
        cycling_type: {:refuse, :slot_regex, :case_mismatch},
        discard_cost: {:refuse, :slot_parser, :case_mismatch}
      ),

      # --- E. Color-prefixed descriptors (discard-only) ---
      row(
        "red",
        :color,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:ok, [{:discard, {:and, [:card, {:color, :red}]}, 1}]}
      ),
      row(
        "red instant or sorcery",
        :color_compound,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost:
          {:ok, [{:discard, {:and, [:card, {:color, :red}, @instant_or_sorcery_pred]}, 1}]}
      ),
      row(
        "green basic land",
        :color_excluded,
        card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_cycling_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_unearth_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_encore_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:refuse, :slot_parser, :deliberate_exclusion}
      ),
      row(
        "green permanent",
        :color_excluded,
        card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_cycling_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_unearth_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_encore_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:refuse, :slot_parser, :deliberate_exclusion}
      ),
      row(
        "red Goblin",
        :color_subtype,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost:
          {:ok, [{:discard, {:and, [:card, {:color, :red}, {:subtype, "Goblin"}]}, 1}]}
      ),
      row(
        "blue Arcane",
        :color_subtype,
        card_filter: {:refuse, :slot_regex, :possible_gap},
        hand_cycling_card_filter: {:refuse, :slot_regex, :possible_gap},
        gy_unearth_filter: {:refuse, :slot_regex, :possible_gap},
        gy_encore_filter: {:refuse, :slot_regex, :possible_gap},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost:
          {:ok, [{:discard, {:and, [:card, {:color, :blue}, {:subtype, "Arcane"}]}, 1}]}
      ),

      # --- F. Near misses, reversed order, and controller/zone leaks ---
      row(
        "sorcery or instant",
        :near_miss,
        card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_cycling_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_unearth_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_encore_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:refuse, :slot_parser, :deliberate_exclusion}
      ),
      row(
        "creature and land",
        :near_miss,
        card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_cycling_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_unearth_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_encore_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:refuse, :slot_parser, :deliberate_exclusion}
      ),
      row(
        "creature or artifact",
        :near_miss,
        card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        hand_cycling_card_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_unearth_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        gy_encore_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:refuse, :slot_parser, :deliberate_exclusion}
      ),
      row(
        "nonland permanent",
        :near_miss,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        gy_unearth_filter: {:refuse, :slot_regex, :wrong_surface},
        gy_encore_filter: {:refuse, :slot_regex, :wrong_surface},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:refuse, :slot_parser, :wrong_surface}
      ),
      row(
        "nontoken creature",
        :near_miss,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        gy_unearth_filter: {:refuse, :slot_regex, :wrong_surface},
        gy_encore_filter: {:refuse, :slot_regex, :wrong_surface},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:refuse, :slot_parser, :wrong_surface}
      ),
      row(
        "creature you control",
        :scope_leak,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        gy_unearth_filter: {:refuse, :slot_regex, :wrong_surface},
        gy_encore_filter: {:refuse, :slot_regex, :wrong_surface},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:refuse, :slot_parser, :wrong_surface}
      ),
      row(
        "creature in your graveyard",
        :scope_leak,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        gy_unearth_filter: {:refuse, :slot_regex, :wrong_surface},
        gy_encore_filter: {:refuse, :slot_regex, :wrong_surface},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:refuse, :slot_parser, :wrong_surface}
      ),
      row(
        "another creature",
        :scope_leak,
        card_filter: {:refuse, :slot_regex, :wrong_surface},
        hand_cycling_card_filter: {:refuse, :slot_regex, :wrong_surface},
        gy_unearth_filter: {:refuse, :slot_regex, :wrong_surface},
        gy_encore_filter: {:refuse, :slot_regex, :wrong_surface},
        cycling_type: {:refuse, :slot_regex, :wrong_surface},
        discard_cost: {:refuse, :slot_parser, :wrong_surface}
      )
    ]
  end

  defp row(phrase, surface, kw) do
    expect = Map.new(kw)
    keys = Map.keys(expect) |> Enum.sort()

    expected_keys = [
      :card_filter,
      :cycling_type,
      :discard_cost,
      :gy_encore_filter,
      :gy_unearth_filter,
      :hand_cycling_card_filter
    ]

    if keys != expected_keys do
      raise "Row #{inspect(phrase)} keys mismatch: #{inspect(keys)}"
    end

    %{phrase: phrase, surface: surface, expect: expect}
  end

  setup_all do
    library = Templates.load!()

    slot_ctx = %{
      subjects: library.subjects_by_domain,
      keywords: library.keywords,
      subject_parts: library.subject_parts,
      library: library
    }

    {:ok, library: library, slot_ctx: slot_ctx}
  end

  describe "1. Dynamic slot and template consumer discovery" do
    test "every card, graveyard, hand, cycling, and cost slot is accounted for", %{
      library: lib
    } do
      all_slots = Slots.slot_types()

      # Every gy_* slot in Slots.slot_types/0 must belong to one of our 3 explicit sets:
      # non-grammar static filters, scope enum, or truly independent SubjectGrammar domains.
      discovered_gy =
        all_slots
        |> Enum.filter(&(Atom.to_string(&1) |> String.starts_with?("gy_")))
        |> Enum.sort()

      expected_gy = Enum.sort(@gy_static_slots ++ @gy_scope_slots ++ @gy_grammar_slots)
      assert discovered_gy == expected_gy

      for s <- @p11_card_slots ++ @gy_static_slots ++ @adjacent_card_slots ++ [:cost_list] do
        assert s in all_slots, "Expected slot :#{s} in Slots.slot_types/0"
      end

      for {slot, expected_ids} <- @expected_templates do
        actual_ids =
          for {_src, entries} <- [
                prefixes: lib.prefixes,
                abilities: lib.abilities,
                clauses: lib.clauses
              ],
              entry <- entries,
              Enum.any?(Map.get(entry, :slots, []), fn {_name, t} -> t == slot end) do
            entry.id
          end
          |> Enum.uniq()
          |> Enum.sort()

        assert actual_ids == Enum.sort(expected_ids),
               "Template consumer list drifted for :#{slot}\nExpected: #{inspect(Enum.sort(expected_ids))}\nActual:   #{inspect(actual_ids)}"
      end
    end
  end

  describe "2. Direct cross-position comparison grid (48 phrases x 6 positions = 288 cells)" do
    test "exact regex capture, parser result, IR shape, and error tag for every cell", %{
      slot_ctx: slot_ctx
    } do
      rows = cross_position_rows()
      assert length(rows) == 48

      direct_slots = [
        :card_filter,
        :hand_cycling_card_filter,
        :gy_unearth_filter,
        :gy_encore_filter,
        :cycling_type
      ]

      compiled =
        Map.new(direct_slots ++ [:cost_list], fn slot ->
          {:ok, pat} = Slots.compile_pattern("{v:#{slot}}", slot_ctx)
          {slot, pat.regex}
        end)

      for row <- rows do
        for slot <- direct_slots do
          rx = Map.fetch!(compiled, slot)
          regex_ok? = Regex.match?(rx, row.phrase)
          parsed = Slots.parse_value(slot, row.phrase, slot_ctx)
          exp = Map.fetch!(row.expect, slot)
          assert_slot_expectation(slot, row.phrase, regex_ok?, parsed, exp)
        end

        discard_raw = "Discard a " <> row.phrase <> " card"
        discard_rx = Map.fetch!(compiled, :cost_list)
        discard_regex_ok? = Regex.match?(discard_rx, discard_raw)
        discard_parsed = Slots.parse_value(:cost_list, discard_raw, slot_ctx)
        discard_exp = Map.fetch!(row.expect, :discard_cost)

        assert_slot_expectation(
          :discard_cost,
          discard_raw,
          discard_regex_ok?,
          discard_parsed,
          discard_exp
        )
      end
    end
  end

  describe "3. Discard cost, ward, and additional_cost grid" do
    test "discard costs preserve flat basic land, 6-type permanent incl. battle, colors, counts, other, random, and errors",
         %{slot_ctx: slot_ctx} do
      accepted = [
        # Unfiltered self, hand, singular, plural, other, random
        {"Discard {SELF}", [{:discard, :self}]},
        {"Discard your hand", [:discard_hand]},
        {"Discard a card", [{:discard, :card, 1}]},
        {"Discard one card", [{:discard, :card, 1}]},
        {"Discard 1 card", [{:discard, :card, 1}]},
        {"Discard another card", [{:discard, {:and, [:card, :other]}, 1}]},
        {"Discard two cards", [{:discard, :card, 2}]},
        {"Discard 2 cards", [{:discard, :card, 2}]},
        {"Discard 12 cards", [{:discard, :card, 12}]},
        {"Discard two other cards", [{:discard, {:and, [:card, :other]}, 2}]},
        {"Discard 2 other cards", [{:discard, {:and, [:card, :other]}, 2}]},
        {"Discard a card at random", [{:discard_random, :card, 1}]},
        {"Discard another card at random", [{:discard_random, {:and, [:card, :other]}, 1}]},
        {"Discard two cards at random", [{:discard_random, :card, 2}]},
        {"Discard two other cards at random", [{:discard_random, {:and, [:card, :other]}, 2}]},

        # Basic land: FLAT conjunction, uncolored only, with count/other/random
        {"Discard a basic land card",
         [{:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}]}, 1}]},
        {"Discard an basic land card",
         [{:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}]}, 1}]},
        {"Discard one basic land card",
         [{:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}]}, 1}]},
        {"Discard 1 basic land card",
         [{:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}]}, 1}]},
        {"Discard another basic land card",
         [{:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}, :other]}, 1}]},
        {"Discard two basic land cards",
         [{:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}]}, 2}]},
        {"Discard two other basic land cards",
         [{:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}, :other]}, 2}]},
        {"Discard two other basic land cards at random",
         [{:discard_random, {:and, [:card, {:supertype, :basic}, {:type, :land}, :other]}, 2}]},

        # Permanent: explicit 6-type disjunction INCLUDING :battle (NOT :permanent_card)
        {"Discard a permanent card", [{:discard, {:and, [:card, @permanent_card_types_or]}, 1}]},
        {"Discard another permanent card",
         [{:discard, {:and, [:card, @permanent_card_types_or, :other]}, 1}]},
        {"Discard two permanent cards",
         [{:discard, {:and, [:card, @permanent_card_types_or]}, 2}]},
        {"Discard two other permanent cards",
         [{:discard, {:and, [:card, @permanent_card_types_or, :other]}, 2}]},

        # Instant or sorcery + other compounds, uncolored and color-prefixed
        {"Discard an instant or sorcery card",
         [{:discard, {:and, [:card, @instant_or_sorcery_pred]}, 1}]},
        {"Discard a instant or sorcery card",
         [{:discard, {:and, [:card, @instant_or_sorcery_pred]}, 1}]},
        {"Discard another instant or sorcery card",
         [{:discard, {:and, [:card, @instant_or_sorcery_pred, :other]}, 1}]},
        {"Discard a red instant or sorcery card",
         [{:discard, {:and, [:card, {:color, :red}, @instant_or_sorcery_pred]}, 1}]},
        {"Discard two other blue instant or sorcery cards",
         [{:discard, {:and, [:card, {:color, :blue}, @instant_or_sorcery_pred, :other]}, 2}]},
        {"Discard a white nonland card",
         [{:discard, {:and, [:card, {:color, :white}, @nonland_pred]}, 1}]},
        {"Discard a blue noncreature card",
         [{:discard, {:and, [:card, {:color, :blue}, @noncreature_pred]}, 1}]},
        {"Discard a green creature or land card",
         [{:discard, {:and, [:card, {:color, :green}, @creature_or_land_pred]}, 1}]},
        {"Discard a red artifact or creature card",
         [{:discard, {:and, [:card, {:color, :red}, @artifact_or_creature_pred]}, 1}]},
        {"Discard a white artifact or enchantment card",
         [{:discard, {:and, [:card, {:color, :white}, @artifact_or_enchantment_pred]}, 1}]},

        # Bare colors and color + all 9 card types (including battle & kindred) + subtypes
        {"Discard a black card", [{:discard, {:and, [:card, {:color, :black}]}, 1}]},
        {"Discard two green cards", [{:discard, {:and, [:card, {:color, :green}]}, 2}]},
        {"Discard a red battle card",
         [{:discard, {:and, [:card, {:color, :red}, {:type, :battle}]}, 1}]},
        {"Discard a black kindred card",
         [{:discard, {:and, [:card, {:color, :black}, {:type, :kindred}]}, 1}]},
        {"Discard a red creature card at random",
         [{:discard_random, {:and, [:card, {:color, :red}, {:type, :creature}]}, 1}]},
        {"Discard a red Goblin card",
         [{:discard, {:and, [:card, {:color, :red}, {:subtype, "Goblin"}]}, 1}]},
        {"Discard a blue Time Lord card",
         [{:discard, {:and, [:card, {:color, :blue}, {:subtype, "Time Lord"}]}, 1}]},
        {"Discard a white Plains card",
         [{:discard, {:and, [:card, {:color, :white}, {:subtype, "Plains"}]}, 1}]},
        {"Discard a blue Arcane card",
         [{:discard, {:and, [:card, {:color, :blue}, {:subtype, "Arcane"}]}, 1}]},
        {"Discard a green Adventure card",
         [{:discard, {:and, [:card, {:color, :green}, {:subtype, "Adventure"}]}, 1}]},

        # Multi-element cost lists with allowed combinations + interior whitespace after "Discard "
        {"{1}, Discard a basic land card",
         [
           {:mana, %{generic: 1}},
           {:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}]}, 1}
         ]},
        {"Discard a card, Discard a card at random",
         [{:discard, :card, 1}, {:discard_random, :card, 1}]},
        {"Discard {SELF}, Discard a creature card",
         [{:discard, :self}, {:discard, {:and, [:card, {:type, :creature}]}, 1}]},
        {"Discard   a creature card  ", [{:discard, {:and, [:card, {:type, :creature}]}, 1}]}
      ]

      for {raw, expected} <- accepted do
        assert {:ok, ^expected} = Slots.parse_value(:cost_list, raw, slot_ctx),
               "Expected :cost_list to accept #{inspect(raw)} as #{inspect(expected)}"
      end

      rejected = [
        # Exact plural number error shapes
        {"Discard one cards", {:invalid_plural_number, "one"}},
        {"Discard one other cards", {:invalid_plural_number, "one"}},
        {"Discard one creature cards", {:invalid_plural_number, "one"}},
        {"Discard 1 cards", {:invalid_plural_number, "1"}},
        {"Discard 1 other cards", {:invalid_plural_number, "1"}},
        {"Discard foo cards", {:invalid_plural_number, "foo"}},
        {"Discard foo creature cards", {:invalid_plural_number, "foo"}},

        # Unknown cost elements (case, article, zero, excluded combos, scope leaks, leading space)
        {"Discard an card", {:unknown_cost_element, "Discard an card"}},
        {"Discard A card", {:unknown_cost_element, "Discard A card"}},
        {"Discard a Card", {:unknown_cost_element, "Discard a Card"}},
        {"Discard Two cards", {:unknown_cost_element, "Discard Two cards"}},
        {"Discard 0 cards", {:unknown_cost_element, "Discard 0 cards"}},
        {"Discard 02 cards", {:unknown_cost_element, "Discard 02 cards"}},
        {"Discard a Basic land card", {:unknown_cost_element, "Discard a Basic land card"}},
        {"Discard a green basic land card",
         {:unknown_cost_element, "Discard a green basic land card"}},
        {"Discard a green permanent card",
         {:unknown_cost_element, "Discard a green permanent card"}},
        {"Discard a basic Plains card", {:unknown_cost_element, "Discard a basic Plains card"}},
        {"Discard an artifact creature card",
         {:unknown_cost_element, "Discard an artifact creature card"}},
        {"Discard a red artifact creature card",
         {:unknown_cost_element, "Discard a red artifact creature card"}},
        {"Discard a red red card", {:unknown_cost_element, "Discard a red red card"}},
        {"Discard a red blue creature card",
         {:unknown_cost_element, "Discard a red blue creature card"}},
        {"Discard a red Foo card", {:unknown_cost_element, "Discard a red Foo card"}},
        {"Discard a creature card you control",
         {:unknown_cost_element, "Discard a creature card you control"}},
        {"Discard a creature card from your hand",
         {:unknown_cost_element, "Discard a creature card from your hand"}},
        {"Discard a creature card from your graveyard",
         {:unknown_cost_element, "Discard a creature card from your graveyard"}},
        {"  Discard a creature card  ", {:unknown_cost_element, "  Discard a creature card  "}},

        # Comma splitting inside :cost_list breaks "noncreature, nonland" before discard parser
        {"Discard a noncreature, nonland card", {:unknown_cost_element, "Discard a noncreature"}},

        # Empty cost element
        {"Discard a card, ", {:invalid_cost_list, "Discard a card, "}},

        # Duplicate cost limits via CostLimits
        {"Discard a card, Discard a creature card",
         {:duplicate_discard_cost,
          [{:discard, :card, 1}, {:discard, {:and, [:card, {:type, :creature}]}, 1}]}},
        {"Discard a card at random, Discard a land card at random",
         {:duplicate_discard_random_cost,
          [{:discard_random, :card, 1}, {:discard_random, {:and, [:card, {:type, :land}]}, 1}]}},
        {"Discard {SELF}, Discard {SELF}",
         {:duplicate_discard_self_cost, [{:discard, :self}, {:discard, :self}]}},
        {"Discard your hand, Discard your hand",
         {:duplicate_discard_hand_cost, [:discard_hand, :discard_hand]}}
      ]

      for {raw, expected_err} <- rejected do
        assert {:error, ^expected_err} = Slots.parse_value(:cost_list, raw, slot_ctx),
               "Expected :cost_list error #{inspect(expected_err)} on #{inspect(raw)}"
      end

      # :ward_cost_list rejects discard costs with :unsupported_ward_cost_element
      for raw <- ["Discard a card", "Discard a creature card", "Discard a permanent card"] do
        assert {:error, {:unsupported_ward_cost_element, ^raw}} =
                 Slots.parse_value(:ward_cost_list, raw, slot_ctx)
      end
    end

    test "additional_cost discard and graveyard-exile clauses preserve exact IR and exclusions",
         %{
           slot_ctx: slot_ctx
         } do
      {:ok, pat} = Slots.compile_pattern("{v:additional_cost}", slot_ctx)

      accepted = [
        {"discard a card", %{id: :discard, cost: [{:discard, :any, 1}]}},
        {"discard a card at random", %{id: :discard_random, cost: [{:discard_random, :card, 1}]}},
        {"discard a land card",
         %{id: :discard, cost: [{:discard, {:and, [:card, {:type, :land}]}, 1}]}},
        {"discard two cards", %{id: :discard, cost: [{:discard, :any, 2}]}},
        {"exile a card from your graveyard",
         %{id: :exile, cost: [{:exile_from_graveyard, :card, 1}]}},
        {"exile a creature card from your graveyard",
         %{id: :exile, cost: [{:exile_from_graveyard, {:and, [:card, {:type, :creature}]}, 1}]}},
        {"exile two creature cards from your graveyard",
         %{id: :exile, cost: [{:exile_from_graveyard, {:and, [:card, {:type, :creature}]}, 2}]}},
        {"reveal a Goblin card from your hand",
         %{id: :reveal, cost: [{:reveal_from_hand, {:and, [:card, {:subtype, "Goblin"}]}, 1}]}}
      ]

      for {raw, expected} <- accepted do
        assert Regex.match?(pat.regex, raw), "additional_cost regex rejected #{inspect(raw)}"
        assert {:ok, ^expected} = Slots.parse_value(:additional_cost, raw, slot_ctx)
      end

      # Existing P16-parked regex/parser drift: `Regex.run` omits unmatched trailing
      # optional group `(creature )?`, so plural unfiltered GY exile matches regex
      # and fails at :slot_parser.
      assert Regex.match?(pat.regex, "exile two cards from your graveyard")

      assert {:error, {:invalid_additional_cost, "exile two cards from your graveyard"}} =
               Slots.parse_value(
                 :additional_cost,
                 "exile two cards from your graveyard",
                 slot_ctx
               )

      # Deliberate / current exclusions in :additional_cost
      for raw <- [
            "discard a creature card",
            "discard a basic land card",
            "discard a permanent card",
            "exile a land card from your graveyard",
            "exile an artifact creature card from your graveyard",
            "exile two land cards from your graveyard",
            "exile a creature card from a graveyard"
          ] do
        refute Regex.match?(pat.regex, raw), "additional_cost regex unexpectedly matched #{raw}"

        assert {:error, {:invalid_additional_cost, ^raw}} =
                 Slots.parse_value(:additional_cost, raw, slot_ctx)
      end
    end
  end

  describe "4. Hand-put slots and four-way 'permanent' contrast" do
    test ":choose_hand_card and :choose_hand_cards_plural preserve nouns, conjunct order, modifiers, and casing",
         %{slot_ctx: slot_ctx} do
      {:ok, sing_pat} = Slots.compile_pattern("{v:choose_hand_card}", slot_ctx)
      {:ok, plur_pat} = Slots.compile_pattern("{v:choose_hand_cards_plural}", slot_ctx)

      singular_ok = [
        {"a permanent card", :permanent_card},
        {"a land card", {:and, [:card, {:type, :land}]}},
        {"a creature card", {:and, [:card, {:type, :creature}]}},
        {"an artifact card", {:and, [:card, {:type, :artifact}]}},
        {"an enchantment card", {:and, [:card, {:type, :enchantment}]}},
        {"a planeswalker card", {:and, [:card, {:type, :planeswalker}]}},
        {"a Goblin permanent card", {:and, [:permanent_card, {:subtype, "Goblin"}]}},
        {"a Time Lord permanent card", {:and, [:permanent_card, {:subtype, "Time Lord"}]}},
        {"a legendary permanent card", {:and, [:permanent_card, {:supertype, :legendary}]}},
        # Conjunct order is noun_parts ++ mod_parts (type BEFORE basic / artifact)
        {"a basic land card", {:and, [:card, {:type, :land}, {:supertype, :basic}]}},
        {"an artifact creature card", {:and, [:card, {:type, :creature}, {:type, :artifact}]}},
        {"a green creature card", {:and, [:card, {:type, :creature}, {:color, :green}]}},
        {"a nonblack creature card",
         {:and, [:card, {:type, :creature}, {:not, {:color, :black}}]}},
        {"a white or blue creature card",
         {:and, [:card, {:type, :creature}, {:or, [{:color, :white}, {:color, :blue}]}]}},
        # Case-insensitive for standard 6 nouns
        {"A Creature Card", {:and, [:card, {:type, :creature}]}},
        {"A BASIC LAND CARD", {:and, [:card, {:type, :land}, {:supertype, :basic}]}}
      ]

      for {raw, expected} <- singular_ok do
        assert Regex.match?(sing_pat.regex, raw), "choose_hand_card regex rejected #{raw}"
        assert {:ok, ^expected} = Slots.parse_value(:choose_hand_card, raw, slot_ctx)
      end

      # Regex-captures-but-parser-refuses cases in :choose_hand_card (note: `(?i:...)`
      # lets `[A-Z]` match lowercase `"nonland"` in `<Subtype> permanent card`).
      for raw <- [
            "a Foo permanent card",
            "A Goblin Permanent Card",
            "a nonland permanent card"
          ] do
        assert Regex.match?(sing_pat.regex, raw)

        assert {:error, {:invalid_choose_hand_card, ^raw}} =
                 Slots.parse_value(:choose_hand_card, raw, slot_ctx)
      end

      # Regex-and-parser refused in :choose_hand_card (battle/instant/sorcery/kindred/other/tapped)
      for raw <- [
            "a battle card",
            "an instant card",
            "a sorcery card",
            "a kindred card",
            "an instant or sorcery card",
            "another creature card",
            "a tapped creature card"
          ] do
        refute Regex.match?(sing_pat.regex, raw)

        assert {:error, {:invalid_choose_hand_card, ^raw}} =
                 Slots.parse_value(:choose_hand_card, raw, slot_ctx)
      end

      plural_ok = [
        {"permanent cards", :permanent_card},
        {"land cards", {:and, [:card, {:type, :land}]}},
        {"creature cards", {:and, [:card, {:type, :creature}]}},
        {"artifact cards", {:and, [:card, {:type, :artifact}]}},
        {"enchantment cards", {:and, [:card, {:type, :enchantment}]}},
        {"planeswalker cards", {:and, [:card, {:type, :planeswalker}]}},
        {"basic land cards", {:and, [:card, {:type, :land}, {:supertype, :basic}]}},
        {"legendary permanent cards", {:and, [:permanent_card, {:supertype, :legendary}]}},
        {"artifact creature cards", {:and, [:card, {:type, :creature}, {:type, :artifact}]}},
        {"green creature cards", {:and, [:card, {:type, :creature}, {:color, :green}]}},
        {"nonblack creature cards",
         {:and, [:card, {:type, :creature}, {:not, {:color, :black}}]}},
        {"BASIC LAND CARDS", {:and, [:card, {:type, :land}, {:supertype, :basic}]}}
      ]

      for {raw, expected} <- plural_ok do
        assert Regex.match?(plur_pat.regex, raw), "choose_hand_cards_plural regex rejected #{raw}"
        assert {:ok, ^expected} = Slots.parse_value(:choose_hand_cards_plural, raw, slot_ctx)
      end

      for raw <- [
            "battle cards",
            "instant cards",
            "sorcery cards",
            "kindred cards",
            "white or blue creature cards",
            "Goblin permanent cards",
            "tapped creature cards"
          ] do
        refute Regex.match?(plur_pat.regex, raw)

        assert {:error, {:invalid_choose_hand_cards_plural, ^raw}} =
                 Slots.parse_value(:choose_hand_cards_plural, raw, slot_ctx)
      end
    end

    test "four-way permanent contrast: battlefield vs hand/library vs discard incl. battle vs SubjectGrammar GY",
         %{slot_ctx: slot_ctx} do
      # 1. P14 battlefield permanent: unrestricted :permanent (zero card-type conjuncts)
      assert {:ok, :permanent} =
               Slots.parse_value(:choose_own_permanent, "a permanent", slot_ctx)

      assert {:ok, {:predicate, {:and, [:permanent, {:controller, :you}]}}} =
               Slots.parse_value(:permanent_trigger_filter, "a permanent you control", slot_ctx)

      # 2. Hand / library card-zone permanent card: :permanent_card atom (CR 110.4a)
      assert {:ok, :permanent_card} =
               Slots.parse_value(:look_reveal_card_filter, "a permanent", slot_ctx)

      assert {:ok, :permanent_card} =
               Slots.parse_value(:choose_hand_card, "a permanent card", slot_ctx)

      assert {:ok, :permanent_card} =
               Slots.parse_value(:choose_hand_cards_plural, "permanent cards", slot_ctx)

      # 3. Discard cost permanent card: explicit 6-type disjunction INCLUDING :battle under :card
      assert {:ok, [{:discard, {:and, [:card, @permanent_card_types_or]}, 1}]} =
               Slots.parse_value(:cost_list, "Discard a permanent card", slot_ctx)

      assert {:type, :battle} in elem(@permanent_card_types_or, 1)

      # 4. Truly independent SubjectGrammar graveyard: single head -> :permanent_card;
      #    multi-head -> :card + explicit 6-type disjunction including :battle
      assert {:ok, {:target_spec, {:and, [:permanent_card, {:in_zone, :your_graveyard}]}}} =
               Slots.parse_value(
                 :gy_return_subject,
                 "target permanent card from your graveyard",
                 slot_ctx
               )

      assert {:ok,
              {:target_spec,
               {:and,
                [
                  :card,
                  {:or, [{:type, :instant}, @permanent_card_types_or]},
                  {:in_zone, :your_graveyard}
                ]}}} =
               Slots.parse_value(
                 :gy_return_subject,
                 "target instant or permanent card from your graveyard",
                 slot_ctx
               )
    end
  end

  describe "5. Whole-sentence traces and competing templates" do
    test "Trace 1 ('basic land') and Trace 2 ('instant or sorcery') across card, cycling, hand, GY, and discard",
         %{library: lib} do
      cases = [
        # --- Trace 1: "basic land" ---
        # Library search (unwrapped)
        {"Search your library for a basic land card, reveal it, put it into your hand, then shuffle.",
         true, ["search_library_hand_reveal"],
         fn ir ->
           match?({:search_library, :controller, @basic_land_pred, _}, ir.effect)
         end},
        # Graveyard non-targeting return (NESTED {:and, [:card, {:and, ...}]})
        {"Return a basic land card from your graveyard to your hand.", true,
         ["return_from_gy_non_targeting_a"],
         fn ir ->
           match?(
             {:choose_and_move, :controller, :your_graveyard, {:and, [:card, @basic_land_pred]},
              :hand, _},
             ir.effect
           )
         end},
        # Hand cycling static (NESTED {:and, [{:in_zone, :your_hand}, :card, {:and, ...}]})
        {"Each basic land card in your hand has cycling {2}.", false,
         ["static_hand_cards_have_cycling"],
         fn ir ->
           ir.filter == {:and, [{:in_zone, :your_hand}, :card, @basic_land_pred]}
         end},
        # Typecycling (FLAT {:and, [:card, {:supertype, :basic}, {:type, :land}]})
        {"Basic landcycling {2}", false, ["typecycling_ability"],
         fn ir ->
           match?(
             {:search_library, :controller, {:and, [:card, {:supertype, :basic}, {:type, :land}]},
              _},
             ir.effect
           )
         end},
        # Hand-put (FLAT REVERSED {:and, [:card, {:type, :land}, {:supertype, :basic}]})
        {"Put a basic land card from your hand onto the battlefield.", true,
         ["put_hand_card_onto_bf"],
         fn ir ->
           match?(
             {:choose_and_move, :controller, :your_hand,
              {:and, [:card, {:type, :land}, {:supertype, :basic}]}, :battlefield, _},
             ir.effect
           )
         end},
        # Discard cost across all 7 {costs:cost_list} carriers (FLAT {:and, [:card, {:supertype, :basic}, {:type, :land}]})
        {"Discard a basic land card: Draw a card.", false,
         ["activated_cost_colon", "draw_card_singular"],
         fn ir ->
           ir.cost == [{:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}]}, 1}]
         end},
        {"Discard another basic land card: Draw a card.", false,
         ["activated_cost_colon", "draw_card_singular"],
         fn ir ->
           ir.cost ==
             [{:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}, :other]}, 1}]
         end},
        {"Echo—Discard a basic land card.", false, ["echo_cost_ability"],
         fn ir ->
           match?(
             {:may_pay_cost, :controller,
              [{:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}]}, 1}], _},
             ir.effect
           )
         end},
        {"Buyback—Discard a basic land card.", true, ["buyback_cost_ability"],
         fn ir ->
           ir.cost == [{:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}]}, 1}]
         end},
        {"Cycling—Discard a basic land card.", false, ["cycling_cost_ability"],
         fn ir ->
           ir.cost == [
             {:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}]}, 1},
             {:discard, :self}
           ]
         end},
        {"Morph—Discard a basic land card.", false, ["morph_cost_ability"],
         fn ir ->
           ir.cost == [{:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}]}, 1}]
         end},
        {"Unearth—Discard a basic land card.", false, ["unearth_cost_ability"],
         fn ir ->
           ir.cost == [{:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}]}, 1}]
         end},
        {"Cumulative upkeep—Discard a basic land card.", false,
         ["cumulative_upkeep_cost_ability"],
         fn ir ->
           ir.effect ==
             {:cumulative_upkeep, :self,
              [{:discard, {:and, [:card, {:supertype, :basic}, {:type, :land}]}, 1}]}
         end},

        # --- Trace 2: "instant or sorcery" ---
        {"Search your library for an instant or sorcery card, reveal it, put it into your hand, then shuffle.",
         true, ["search_library_hand_reveal"],
         fn ir ->
           match?({:search_library, :controller, @instant_or_sorcery_pred, _}, ir.effect)
         end},
        {"Search your library for an instant or sorcery card with mana value 2, reveal it, put it into your hand, then shuffle.",
         true, ["search_library_singular_filter_reveal_hand"],
         fn ir ->
           match?(
             {:search_library, :controller,
              {:and, [:card, @instant_or_sorcery_pred, {:mana_value_eq, 2}]}, _},
             ir.effect
           )
         end},
        {"Look at the top four cards of your library. You may reveal an instant or sorcery card from among them and put it into your hand. Put the rest on the bottom of your library in any order.",
         true, ["look_top_reveal_pick_rest_bottom_any"],
         fn ir ->
           match?({:look_top_and_pick, :controller, 4, @instant_or_sorcery_pred, _}, ir.effect)
         end},
        {"Each instant or sorcery card in your hand has cycling {2}.", false,
         ["static_hand_cards_have_cycling"],
         fn ir ->
           ir.filter == {:and, [{:in_zone, :your_hand}, :card, @instant_or_sorcery_pred]}
         end},
        {"Return an instant or sorcery card from your graveyard to your hand.", true,
         ["return_from_gy_non_targeting"],
         fn ir ->
           match?(
             {:choose_and_move, :controller, :your_graveyard,
              {:and, [:card, @instant_or_sorcery_pred]}, :hand, _},
             ir.effect
           )
         end},
        {"Discard an instant or sorcery card: Draw a card.", false,
         ["activated_cost_colon", "draw_card_singular"],
         fn ir ->
           ir.cost == [{:discard, {:and, [:card, @instant_or_sorcery_pred]}, 1}]
         end},
        {"Discard a red instant or sorcery card: Draw a card.", false,
         ["activated_cost_colon", "draw_card_singular"],
         fn ir ->
           ir.cost == [{:discard, {:and, [:card, {:color, :red}, @instant_or_sorcery_pred]}, 1}]
         end},
        {"Target instant or sorcery card in your graveyard gains flashback until end of turn. The flashback cost is equal to that card's mana cost.",
         true, ["grant_flashback_until_eot"],
         fn ir ->
           match?(
             [
               %{
                 id: :t1,
                 filter: {:and, [:card, @instant_or_sorcery_pred, {:in_zone, :your_graveyard}]}
               }
             ],
             ir.targets
           )
         end}
      ]

      for {text, spell?, expected_tids, ir_check} <- cases do
        assert_unique_match(lib, text, spell?, expected_tids, ir_check)
      end

      # Negative whole-sentence checks (refused across positions & scope leaks)
      refused_sentences = [
        {"Each basic land card in your graveyard has unearth {2}.", false},
        {"Each instant or sorcery card in your graveyard has unearth {2}.", false},
        {"Each instant or sorcery card in your graveyard has encore. Its encore cost is equal to its mana cost.",
         false},
        {"Discard a green basic land card: Draw a card.", false},
        {"Discard a green permanent card: Draw a card.", false},
        {"Discard an artifact creature card: Draw a card.", false},
        {"When {SELF} enters, you may discard a basic land card. If you do, draw a card.", false},
        {"Target opponent reveals their hand. You choose an instant or sorcery card from it. That player discards that card.",
         true}
      ]

      for {text, spell?} <- refused_sentences do
        norm = %Normalizer.NormalizedAbility{line: 1, text: text, raw: text, bullets: nil}

        assert Matcher.all_matches(lib, norm, spell_card?: spell?) == [],
               "Expected no match: #{text}"
      end
    end

    test "Trace 3 ('creature') through gy_unearth, gy_encore, P11 GY, additional_cost, competing, and SubjectGrammar GY",
         %{library: lib} do
      cases = [
        # :gy_unearth_filter (all 4 accepted phrases)
        {"Each creature card in your graveyard has unearth {2}{B}.", false,
         ["static_gy_cards_have_unearth"],
         fn ir ->
           ir.filter == {:and, [{:in_zone, :your_graveyard}, :card, {:type, :creature}]}
         end},
        {"Each artifact card in your graveyard has unearth {2}.", false,
         ["static_gy_cards_have_unearth"],
         fn ir ->
           ir.filter == {:and, [{:in_zone, :your_graveyard}, :card, {:type, :artifact}]}
         end},
        {"Each artifact creature card in your graveyard has unearth {2}.", false,
         ["static_gy_cards_have_unearth"],
         fn ir ->
           ir.filter == {:and, [{:in_zone, :your_graveyard}, :card, @artifact_creature_pred]}
         end},
        {"Each nonland card in your graveyard has unearth {2}.", false,
         ["static_gy_cards_have_unearth"],
         fn ir ->
           ir.filter == {:and, [{:in_zone, :your_graveyard}, :card, @nonland_pred]}
         end},

        # :gy_encore_filter (both accepted phrases)
        {"Each creature card in your graveyard has encore. Its encore cost is equal to its mana cost.",
         false, ["static_gy_cards_have_encore_mana_cost"],
         fn ir ->
           ir.filter == {:and, [{:in_zone, :your_graveyard}, :card, {:type, :creature}]}
         end},
        {"Each artifact creature card in your graveyard has encore. Its encore cost is equal to its mana cost.",
         false, ["static_gy_cards_have_encore_mana_cost"],
         fn ir ->
           ir.filter == {:and, [{:in_zone, :your_graveyard}, :card, @artifact_creature_pred]}
         end},

        # P11 :card_filter graveyard templates
        {"Return a creature card from your graveyard to your hand.", true,
         ["return_from_gy_non_targeting_a"],
         fn ir ->
           match?(
             {:choose_and_move, :controller, :your_graveyard, {:and, [:card, {:type, :creature}]},
              :hand, _},
             ir.effect
           )
         end},
        {"Return a creature card at random from your graveyard to your hand.", true,
         ["return_gy_card_random_to_hand"],
         fn ir ->
           ir.effect ==
             {:move_random_card, :your_graveyard, {:and, [:card, {:type, :creature}]}, :hand, 1}
         end},
        {"If an artifact card would be put into a graveyard from anywhere, exile it instead.",
         false, ["replace_to_graveyard_exile"],
         fn ir ->
           ir.pattern ==
             {:zone_move,
              %{from: :any, object: {:and, [:card, {:type, :artifact}]}, to: :graveyard}}
         end},

        # Competing literal GY return to battlefield
        {"Return a creature card from your graveyard to the battlefield.", true,
         ["return_non_targeting_creature_gy_to_bf"],
         fn ir ->
           match?(
             {:choose_and_move, :controller, :your_graveyard, {:and, [:card, {:type, :creature}]},
              :battlefield, _},
             ir.effect
           )
         end},

        # :additional_cost graveyard exile & discard
        {"As an additional cost to cast {SELF}, exile a creature card from your graveyard.", true,
         ["additional_cost_single"],
         fn ir ->
           ir.cost == [{:exile_from_graveyard, {:and, [:card, {:type, :creature}]}, 1}]
         end},
        {"As an additional cost to cast {SELF}, exile two creature cards from your graveyard.",
         true, ["additional_cost_single"],
         fn ir ->
           ir.cost == [{:exile_from_graveyard, {:and, [:card, {:type, :creature}]}, 2}]
         end},
        {"As an additional cost to cast {SELF}, discard a land card.", true,
         ["additional_cost_single"],
         fn ir ->
           ir.cost == [{:discard, {:and, [:card, {:type, :land}]}, 1}]
         end},

        # All 7 truly independent SubjectGrammar graveyard domains
        # 1. :gy_return_subject (target, mass, flat self)
        {"Return target creature card from your graveyard to your hand.", true,
         ["return_from_gy"],
         fn ir ->
           match?(
             [
               %{
                 id: :t1,
                 filter: {:and, [:card, {:type, :creature}, {:in_zone, :your_graveyard}]}
               }
             ],
             ir.targets
           )
         end},
        {"Return all creature cards from your graveyard to your hand.", true, ["return_from_gy"],
         fn ir ->
           ir.effect ==
             {:move_zone, {:objects_in, :your_graveyard, {:and, [:card, {:type, :creature}]}},
              :hand, %{from: :graveyard}}
         end},
        {"{2}{B}: Return {SELF} from your graveyard to your hand.", false,
         ["activated_cost_colon", "return_from_gy"],
         fn ir ->
           ir.effect == {:move_zone, :self, :hand, %{from: :graveyard}}
         end},
        # 2. :gy_exile_subject (target + mass)
        {"Exile target creature card from a graveyard.", true, ["exile_gy_cards"],
         fn ir ->
           match?(
             [%{id: :t1, filter: {:and, [:card, {:type, :creature}, {:in_zone, :graveyard}]}}],
             ir.targets
           )
         end},
        {"Exile all creature cards from all graveyards.", true, ["exile_gy_cards"],
         fn ir ->
           ir.effect ==
             {:move_zone, {:objects_in, :all_graveyards, {:and, [:card, {:type, :creature}]}},
              :exile, %{from: :graveyard}}
         end},
        # 3. :gy_exile_single_subject
        {"Put target creature card from a graveyard onto the battlefield under your control.",
         true, ["put_gy_card_onto_bf_your_control"],
         fn ir ->
           match?(
             [%{id: :t1, filter: {:and, [:card, {:type, :creature}, {:in_zone, :graveyard}]}}],
             ir.targets
           )
         end},
        # 4. :gy_exile_multi_subject
        {"Exile up to two target creature cards from a single graveyard. If at least one creature card was exiled this way, each opponent loses 2 life and you gain 2 life.",
         true, ["exile_gy_if_creature_drain"],
         fn ir ->
           match?(
             [
               %{
                 id: :t1,
                 count: {:up_to, 2},
                 constraint: :same_zone,
                 filter: {:and, [:card, {:type, :creature}, {:in_zone, :graveyard}]}
               }
             ],
             ir.targets
           )
         end},
        # 5. :gy_cast_subject (requires your graveyard)
        {"You may cast target creature card from your graveyard this turn.", true,
         ["cast_target_from_gy_this_turn"],
         fn ir ->
           match?(
             [
               %{
                 id: :t1,
                 filter: {:and, [:card, {:type, :creature}, {:in_zone, :your_graveyard}]}
               }
             ],
             ir.targets
           )
         end},
        # 6. :gy_mass_subject (mass-only; target form belongs to competing :gy_exile_single_subject)
        {"Put all creature cards from your graveyard onto the battlefield under your control.",
         true, ["put_gy_mass_onto_bf_under_your_control"],
         fn ir ->
           ir.effect ==
             {:move_zone, {:objects_in, :your_graveyard, {:and, [:card, {:type, :creature}]}},
              :battlefield, %{controller: :controller}}
         end},
        {"Put target creature card from your graveyard onto the battlefield under your control.",
         true, ["put_gy_card_onto_bf_your_control"],
         fn ir ->
           match?(
             [
               %{
                 id: :t1,
                 filter: {:and, [:card, {:type, :creature}, {:in_zone, :your_graveyard}]}
               }
             ],
             ir.targets
           )
         end},
        # 7. :gy_card_types_scope (non-predicate scope enum)
        {"{SELF}'s power is equal to the number of card types among cards in all graveyards and its toughness is equal to that number plus 1.",
         false, ["cda_pt_plus_one_card_types_gy"],
         fn ir ->
           ir.kind == :static and ir.filter == :self
         end},

        # Competing subtype search & reveal-hand exile & direct Matcher may-discard
        {"Search your library for a Plains card, reveal it, put it into your hand, then shuffle.",
         true, ["search_library_subtype_hand_reveal"],
         fn ir ->
           match?(
             {:search_library, :controller, {:and, [:card, {:subtype, "Plains"}]}, _},
             ir.effect
           )
         end},
        {"Search your library for a basic Plains card, reveal it, put it into your hand, then shuffle.",
         true, ["search_library_hand_reveal"],
         fn ir ->
           match?(
             {:search_library, :controller, {:and, [{:supertype, :basic}, {:subtype, "Plains"}]},
              _},
             ir.effect
           )
         end},
        {"Target opponent reveals their hand. You choose a nonland card from it and exile that card.",
         true, ["reveal_hand_choose_exile_nonland"], fn _ -> true end},
        {"When {SELF} enters, you may discard a card. If you do, draw a card.", false,
         ["trigger_self_enters", "may_discard", "draw_card_singular"],
         fn ir ->
           match?({:may_pay_cost, :controller, [{:discard, :card, 1}], _}, ir.effect)
         end},
        {"Plainscycling {2}", false, ["typecycling_ability"],
         fn ir ->
           match?(
             {:search_library, :controller, {:and, [:card, {:subtype, "Plains"}]}, _},
             ir.effect
           )
         end},
        {"Cycling {2}", false, ["cycling_ability"],
         fn ir ->
           ir.cost == [{:mana, %{generic: 2}}, {:discard, :self}]
         end}
      ]

      for {text, spell?, expected_tids, ir_check} <- cases do
        assert_unique_match(lib, text, spell?, expected_tids, ir_check)
      end

      # Graveyard exclusions & zone/domain refusals
      for {text, spell?} <- [
            # :gy_encore_filter excludes artifact & nonland (unlike :gy_unearth_filter)
            {"Each artifact card in your graveyard has encore. Its encore cost is equal to its mana cost.",
             false},
            {"Each nonland card in your graveyard has encore. Its encore cost is equal to its mana cost.",
             false},
            # :gy_unearth_filter excludes land, permanent, Creature, and wrong zones
            {"Each land card in your graveyard has unearth {2}.", false},
            {"Each permanent card in your graveyard has unearth {2}.", false},
            {"Each Creature card in your graveyard has unearth {2}.", false},
            {"Each creature card in an opponent's graveyard has unearth {2}.", false},
            {"Each creature card in your hand has unearth {2}.", false},
            # :gy_flashback_subject refuses creature (requires instant or sorcery)
            {"Target creature card in your graveyard gains flashback until end of turn. The flashback cost is equal to that card's mana cost.",
             true},
            # :gy_cast_subject refuses "from a graveyard" (requires your graveyard)
            {"You may cast target creature card from a graveyard this turn.", true}
          ] do
        norm = %Normalizer.NormalizedAbility{line: 1, text: text, raw: text, bullets: nil}

        assert Matcher.all_matches(lib, norm, spell_card?: spell?) == [],
               "Expected no match: #{text}"
      end

      # Direct :gy_mass_subject refusal of targeting keeps put_gy_mass_onto_bf_under_your_control
      # disjoint from put_gy_card_onto_bf_your_control (:gy_exile_single_subject).
      assert {:error, {:unmatched_subject, "target creature card from your graveyard"}} =
               Slots.parse_value(
                 :gy_mass_subject,
                 "target creature card from your graveyard",
                 %{
                   subjects: lib.subjects_by_domain,
                   keywords: lib.keywords,
                   subject_parts: lib.subject_parts
                 }
               )
    end

    test "whole-sentence cross-position grid (48 phrases x 8 sentences = 384 cells)", %{
      library: lib
    } do
      rows = cross_position_rows()

      # Competing subtype-search phrases in "Search your library for a <p> card, ..."
      competing_search_subtypes = MapSet.new(["Plains", "Goblin", "Time Lord"])

      sentences = [
        %{
          id: :search_hand_a,
          spell?: true,
          carrier:
            &"Search your library for a #{&1} card, reveal it, put it into your hand, then shuffle.",
          expected: fn row ->
            case Map.fetch!(row.expect, :card_filter) do
              {:ok, pred} ->
                {:match, ["search_library_hand_reveal"],
                 fn ir -> match?({:search_library, :controller, ^pred, _}, ir.effect) end}

              _ ->
                if MapSet.member?(competing_search_subtypes, row.phrase) do
                  st = row.phrase

                  {:match, ["search_library_subtype_hand_reveal"],
                   fn ir ->
                     match?(
                       {:search_library, :controller, {:and, [:card, {:subtype, ^st}]}, _},
                       ir.effect
                     )
                   end}
                else
                  :nomatch
                end
            end
          end
        },
        %{
          id: :return_gy_a,
          spell?: true,
          carrier: &"Return a #{&1} card from your graveyard to your hand.",
          expected: fn row ->
            case Map.fetch!(row.expect, :card_filter) do
              {:ok, pred} ->
                {:match, ["return_from_gy_non_targeting_a"],
                 fn ir ->
                   match?(
                     {:choose_and_move, :controller, :your_graveyard, {:and, [:card, ^pred]},
                      :hand, _},
                     ir.effect
                   )
                 end}

              _ ->
                :nomatch
            end
          end
        },
        %{
          id: :hand_cycling,
          spell?: false,
          carrier: &"Each #{&1} card in your hand has cycling {2}.",
          expected: fn row ->
            case Map.fetch!(row.expect, :hand_cycling_card_filter) do
              {:ok, pred} ->
                {:match, ["static_hand_cards_have_cycling"],
                 fn ir -> ir.filter == {:and, [{:in_zone, :your_hand}, :card, pred]} end}

              _ ->
                :nomatch
            end
          end
        },
        %{
          id: :gy_unearth,
          spell?: false,
          carrier: &"Each #{&1} card in your graveyard has unearth {2}.",
          expected: fn row ->
            case Map.fetch!(row.expect, :gy_unearth_filter) do
              {:ok, pred} ->
                {:match, ["static_gy_cards_have_unearth"],
                 fn ir -> ir.filter == {:and, [{:in_zone, :your_graveyard}, :card, pred]} end}

              _ ->
                :nomatch
            end
          end
        },
        %{
          id: :gy_encore,
          spell?: false,
          carrier:
            &"Each #{&1} card in your graveyard has encore. Its encore cost is equal to its mana cost.",
          expected: fn row ->
            case Map.fetch!(row.expect, :gy_encore_filter) do
              {:ok, pred} ->
                {:match, ["static_gy_cards_have_encore_mana_cost"],
                 fn ir -> ir.filter == {:and, [{:in_zone, :your_graveyard}, :card, pred]} end}

              _ ->
                :nomatch
            end
          end
        },
        %{
          id: :typecycling,
          spell?: false,
          carrier: &"#{&1}cycling {2}",
          expected: fn row ->
            case Map.fetch!(row.expect, :cycling_type) do
              {:ok, pred} ->
                {:match, ["typecycling_ability"],
                 fn ir -> match?({:search_library, :controller, ^pred, _}, ir.effect) end}

              _ ->
                :nomatch
            end
          end
        },
        %{
          id: :activated_discard,
          spell?: false,
          carrier: &"Discard a #{&1} card: Draw a card.",
          expected: fn row ->
            case Map.fetch!(row.expect, :discard_cost) do
              {:ok, cost} ->
                {:match, ["activated_cost_colon", "draw_card_singular"],
                 fn ir -> ir.cost == cost end}

              _ ->
                :nomatch
            end
          end
        },
        %{
          id: :activated_discard_another,
          spell?: false,
          carrier: &"Discard another #{&1} card: Draw a card.",
          expected: fn row ->
            case Map.fetch!(row.expect, :discard_cost) do
              {:ok, [{:discard, {:and, preds}, 1}]} ->
                expected_cost = [{:discard, {:and, preds ++ [:other]}, 1}]

                {:match, ["activated_cost_colon", "draw_card_singular"],
                 fn ir -> ir.cost == expected_cost end}

              _ ->
                :nomatch
            end
          end
        }
      ]

      assert length(sentences) == 8

      for s <- sentences, row <- rows do
        text = s.carrier.(row.phrase)
        norm = %Normalizer.NormalizedAbility{line: 1, text: text, raw: text, bullets: nil}
        matches = Matcher.all_matches(lib, norm, spell_card?: s.spell?)

        case s.expected.(row) do
          :nomatch ->
            assert matches == [],
                   "Expected no match for #{s.id} with #{inspect(row.phrase)}, got #{inspect(Enum.map(matches, &elem(&1, 1).template_ids))}"

          {:match, expected_tids, ir_check} ->
            assert [{ir, meta}] = matches,
                   "Expected unique match #{inspect(expected_tids)} for #{s.id} with #{inspect(row.phrase)}, got #{length(matches)}: #{inspect(Enum.map(matches, &elem(&1, 1).template_ids))}"

            assert meta.template_ids == expected_tids,
                   "Template ID mismatch for #{s.id} with #{inspect(row.phrase)}\nExpected: #{inspect(expected_tids)}\nGot: #{inspect(meta.template_ids)}"

            assert ir_check.(ir),
                   "IR check failed for #{s.id} with #{inspect(row.phrase)}: #{inspect(ir)}"
        end
      end
    end
  end

  # --- Helpers ---

  defp assert_slot_expectation(slot, raw, regex_ok?, parsed, exp) do
    expected_tag = Map.fetch!(@default_error_tags, slot)

    case exp do
      {:ok, expected_ir} ->
        assert regex_ok?, "Expected :#{slot} regex to capture #{inspect(raw)}"

        assert parsed == {:ok, expected_ir},
               "Expected :#{slot} on #{inspect(raw)} to parse #{inspect(expected_ir)}, got #{inspect(parsed)}"

      {:refuse_regex_only, :slot_regex, _reason, direct_ir} ->
        refute regex_ok?, "Expected :#{slot} regex to refuse #{inspect(raw)}"

        assert parsed == {:ok, direct_ir},
               "Expected :#{slot} direct parser on #{inspect(raw)} to return #{inspect(direct_ir)}, got #{inspect(parsed)}"

      {:refuse, :slot_regex, _reason} ->
        refute regex_ok?, "Expected :#{slot} regex to refuse #{inspect(raw)}"
        assert_error_tag(parsed, expected_tag, slot, raw)

      {:refuse, :slot_parser, _reason} ->
        assert regex_ok?,
               "Expected :#{slot} regex to capture #{inspect(raw)} before parser refusal"

        assert_error_tag(parsed, expected_tag, slot, raw)
    end
  end

  defp assert_error_tag({:error, tuple}, expected_tag, slot, raw) when is_tuple(tuple) do
    assert elem(tuple, 0) == expected_tag,
           "Expected error tag #{inspect(expected_tag)} for :#{slot} on #{inspect(raw)}, got #{inspect({:error, tuple})}"
  end

  defp assert_error_tag(other, expected_tag, slot, raw) do
    flunk(
      "Expected error #{inspect(expected_tag)} for :#{slot} on #{inspect(raw)}, got #{inspect(other)}"
    )
  end

  defp assert_unique_match(lib, text, spell?, expected_tids, ir_check) do
    norm = %Normalizer.NormalizedAbility{line: 1, text: text, raw: text, bullets: nil}
    matches = Matcher.all_matches(lib, norm, spell_card?: spell?)

    assert [{ir, meta}] = matches,
           "Expected unique match #{inspect(expected_tids)} for #{inspect(text)} (spell?=#{spell?}), got #{length(matches)}: #{inspect(Enum.map(matches, &elem(&1, 1).template_ids))}"

    assert meta.template_ids == expected_tids,
           "Template ID mismatch for #{inspect(text)}\nExpected: #{inspect(expected_tids)}\nGot: #{inspect(meta.template_ids)}"

    assert ir_check.(ir), "IR check failed for #{inspect(text)}: #{inspect(ir)}"
  end
end
