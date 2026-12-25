defmodule Preme.PermanentNounGridTest do
  @moduledoc """
  Independent phrase-by-position comparison grid built on the P13 baseline
  crossing permanent noun phrases and near misses across the four focus
  permanent-filter slots and representative real sentences in
  `Preme.Templates.Slots` and `Preme.Templates.Matcher`.

  All expected predicates, operand orders, wrappers, error tags, and refusals
  are written as independent literals without reading production lookup tables.

  Exercises:
    * dynamic discovery of the four focus slots (`:permanent_trigger_filter`,
      `:sac_permanent_filter`, `:choose_own_permanent`, `:copy_permanent_filter`)
      and all 14 template consumers across `prefixes.yaml`, `abilities.yaml`,
      and `clauses.yaml`,
    * full slot-position grid (phrases x 4 slots): slot regex capture
      (`Slots.compile_pattern/2`), direct parser (`Slots.parse_value/3`),
      exact decoded IR (predicate shapes, `:and`/`:or` operand order, bare
      `:permanent` unwrap vs `{:and, [:permanent, ...]}`, `{:predicate, ...}`
      trigger wrapper, `:other` placement, `:nontoken`, controller vs opponent
      restrictions), exact error tags, and refusal stage (`:slot_regex` vs
      `:slot_parser`),
    * distinction between unrestricted `"permanent"` and missing/invalid nouns,
    * casing and whitespace boundaries (case-insensitive `:choose_own_permanent`
      regex vs case-sensitive regex + downcasing direct parser in
      `:sac_permanent_filter` vs fully case-sensitive `:permanent_trigger_filter`
      and `:copy_permanent_filter`),
    * end-to-end `Preme.Templates.Matcher.all_matches/3` sentence grid across
      13 representative sentences including competing prefixes, spell vs
      permanent `:other` guards, prior-target `:other` guards, and the direct
      `Matcher.parse_may_sacrifice_header/2` path,
    * end-to-end verification of remaining template consumers and the two
      primary handoff traces (`"another creature"` and
      `"a creature an opponent controls"`).
  """

  use ExUnit.Case, async: true

  alias Preme.Templates
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Slots

  @covered_slots [
    :permanent_trigger_filter,
    :sac_permanent_filter,
    :choose_own_permanent,
    :copy_permanent_filter
  ]

  @expected_templates %{
    permanent_trigger_filter: [
      "trigger_counters_put_on_other",
      "trigger_permanent_attacks",
      "trigger_permanent_combat_damage_player",
      "trigger_permanent_deals_combat_damage_during",
      "trigger_permanent_dies",
      "trigger_permanent_enters",
      "trigger_when_permanent_enters"
    ],
    sac_permanent_filter: ["may_sacrifice_when_you_do"],
    choose_own_permanent: [
      "as_enters_return_perm_with_counter",
      "player_returns_own_permanent_to_hand",
      "return_own_permanent_to_hand"
    ],
    copy_permanent_filter: [
      "enter_as_copy",
      "enter_as_copy_except",
      "if_enter_as_copy"
    ]
  }

  @default_error_tags %{
    permanent_trigger_filter: :invalid_permanent_trigger_filter,
    sac_permanent_filter: :invalid_sac_permanent_filter,
    choose_own_permanent: :invalid_choose_own_permanent,
    copy_permanent_filter: :invalid_copy_permanent_filter
  }

  # Each row specifies a phrase, a surface category, and exact expectations for
  # all 4 focus slots:
  #   * {:ok, ir} — both slot regex and direct parser accept with exact `ir`
  #   * {:refuse, :slot_regex, reason} — both slot regex and direct parser refuse
  #     (with default slot error tag)
  #   * {:refuse, :slot_regex, reason, error_tag} — both refuse, parser returns `error_tag`
  #   * {:refuse, :slot_parser, reason} — slot regex captures, direct parser refuses
  #     (with default slot error tag)
  #   * {:refuse, :slot_parser, reason, error_tag} — slot regex captures, direct parser
  #     refuses with explicit `error_tag`
  #   * {:refuse_regex_only, :slot_regex, reason, direct_ir} — slot regex refuses,
  #     direct `Slots.parse_value/3` accepts with `direct_ir`
  defp slot_grid_rows do
    [
      # --- A. Bare / article + core permanent nouns ---
      row(
        "a permanent",
        :article_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:ok, :permanent},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a creature",
        :article_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:ok, {:and, [:permanent, {:type, :creature}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a land",
        :article_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:ok, {:and, [:permanent, {:type, :land}, {:controller, :you}]}},
        choose_own_permanent: {:ok, {:and, [:permanent, {:type, :land}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "an artifact",
        :article_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:ok, {:and, [:permanent, {:type, :artifact}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "an enchantment",
        :article_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:ok, {:and, [:permanent, {:type, :enchantment}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a planeswalker",
        :article_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:refuse, :slot_regex, :possible_gap},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "permanent",
        :bare_no_article,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "creature",
        :bare_no_article,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "land",
        :bare_no_article,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),

      # --- B. Missing and invalid nouns (must never conflate with unrestricted "permanent") ---
      row(
        "",
        :invalid_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :invalid_noun},
        sac_permanent_filter: {:refuse, :slot_regex, :invalid_noun},
        choose_own_permanent: {:refuse, :slot_regex, :invalid_noun},
        copy_permanent_filter: {:refuse, :slot_regex, :invalid_noun}
      ),
      row(
        "a",
        :invalid_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :invalid_noun},
        sac_permanent_filter: {:refuse, :slot_regex, :invalid_noun},
        choose_own_permanent: {:refuse, :slot_regex, :invalid_noun},
        copy_permanent_filter: {:refuse, :slot_regex, :invalid_noun}
      ),
      row(
        "a spell",
        :invalid_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :invalid_noun},
        sac_permanent_filter: {:refuse, :slot_regex, :invalid_noun},
        choose_own_permanent: {:refuse, :slot_regex, :invalid_noun},
        copy_permanent_filter: {:refuse, :slot_regex, :invalid_noun}
      ),
      row(
        "an instant",
        :invalid_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :invalid_noun},
        sac_permanent_filter: {:refuse, :slot_regex, :invalid_noun},
        choose_own_permanent: {:refuse, :slot_regex, :invalid_noun},
        copy_permanent_filter: {:refuse, :slot_regex, :invalid_noun}
      ),
      row(
        "a card",
        :invalid_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :invalid_noun},
        sac_permanent_filter: {:refuse, :slot_regex, :invalid_noun},
        choose_own_permanent: {:refuse, :slot_regex, :invalid_noun},
        copy_permanent_filter: {:refuse, :slot_regex, :invalid_noun}
      ),
      row(
        "a foo",
        :invalid_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :invalid_noun},
        sac_permanent_filter: {:refuse, :slot_regex, :invalid_noun},
        choose_own_permanent: {:refuse, :slot_regex, :invalid_noun},
        copy_permanent_filter: {:refuse, :slot_regex, :invalid_noun}
      ),
      row(
        "a spell you control",
        :invalid_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :invalid_noun},
        sac_permanent_filter: {:refuse, :slot_regex, :invalid_noun},
        choose_own_permanent: {:refuse, :slot_regex, :invalid_noun},
        copy_permanent_filter: {:refuse, :slot_regex, :invalid_noun}
      ),
      row(
        "a foo you control",
        :invalid_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :invalid_noun},
        sac_permanent_filter: {:refuse, :slot_regex, :invalid_noun},
        choose_own_permanent: {:refuse, :slot_regex, :invalid_noun},
        copy_permanent_filter: {:refuse, :slot_regex, :invalid_noun}
      ),
      row(
        "a non-Elf foo you control",
        :invalid_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :invalid_noun},
        sac_permanent_filter: {:refuse, :slot_regex, :invalid_noun},
        choose_own_permanent: {:refuse, :slot_regex, :invalid_noun},
        copy_permanent_filter: {:refuse, :slot_regex, :invalid_noun}
      ),
      row(
        "any spell on the battlefield",
        :invalid_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :invalid_noun},
        sac_permanent_filter: {:refuse, :slot_regex, :invalid_noun},
        choose_own_permanent: {:refuse, :slot_regex, :invalid_noun},
        copy_permanent_filter: {:refuse, :slot_regex, :invalid_noun}
      ),

      # --- C. "another" and "{SELF} or another" (source exclusion) ---
      row(
        "another permanent",
        :another_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:ok, {:and, [:permanent, :other]}},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "another creature",
        :another_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        sac_permanent_filter:
          {:ok, {:and, [:permanent, {:type, :creature}, :other, {:controller, :you}]}},
        choose_own_permanent: {:ok, {:and, [:permanent, :other, {:type, :creature}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "another land",
        :another_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:ok, {:and, [:permanent, :other, {:type, :land}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "another artifact",
        :another_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:ok, {:and, [:permanent, :other, {:type, :artifact}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "another enchantment",
        :another_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:ok, {:and, [:permanent, :other, {:type, :enchantment}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "another planeswalker",
        :another_noun,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:refuse, :slot_regex, :possible_gap},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "another permanent you control",
        :another_you_control,
        permanent_trigger_filter:
          {:ok, {:predicate, {:and, [:permanent, :other, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "another creature you control",
        :another_you_control,
        permanent_trigger_filter:
          {:ok,
           {:predicate, {:and, [:permanent, :other, {:type, :creature}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "another land you control",
        :another_you_control,
        permanent_trigger_filter:
          {:ok, {:predicate, {:and, [:permanent, :other, {:type, :land}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "another artifact you control",
        :another_you_control,
        permanent_trigger_filter:
          {:ok,
           {:predicate, {:and, [:permanent, :other, {:type, :artifact}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "another enchantment you control",
        :another_you_control,
        permanent_trigger_filter:
          {:ok,
           {:predicate, {:and, [:permanent, :other, {:type, :enchantment}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "another planeswalker you control",
        :another_you_control,
        permanent_trigger_filter:
          {:ok,
           {:predicate, {:and, [:permanent, :other, {:type, :planeswalker}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "{SELF} or another creature you control",
        :self_or_another,
        permanent_trigger_filter:
          {:ok,
           {:predicate,
            {:or, [:self, {:and, [:other, :permanent, {:type, :creature}, {:controller, :you}]}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "{SELF} or another enchantment you control",
        :self_or_another,
        permanent_trigger_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "{SELF} or another Elf you control",
        :self_or_another,
        permanent_trigger_filter:
          {:ok,
           {:predicate,
            {:or, [:self, {:and, [:other, :permanent, {:subtype, "Elf"}, {:controller, :you}]}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "{SELF} or another nontoken Elf you control",
        :self_or_another,
        permanent_trigger_filter:
          {:ok,
           {:predicate,
            {:or,
             [
               :self,
               {:and, [:other, :permanent, :nontoken, {:subtype, "Elf"}, {:controller, :you}]}
             ]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "another creature an opponent controls",
        :another_opponent,
        permanent_trigger_filter: {:refuse, :slot_regex, :possible_gap},
        sac_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        choose_own_permanent: {:refuse, :slot_regex, :deliberate_exclusion},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "any other creature on the battlefield",
        :another_battlefield,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),

      # --- D. Controller, opponent, and "on the battlefield" restrictions ---
      row(
        "a permanent you control",
        :you_control,
        permanent_trigger_filter: {:ok, {:predicate, {:and, [:permanent, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "a creature you control",
        :you_control,
        permanent_trigger_filter:
          {:ok, {:predicate, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter:
          {:ok, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}
      ),
      row(
        "a land you control",
        :you_control,
        permanent_trigger_filter:
          {:ok, {:predicate, {:and, [:permanent, {:type, :land}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "an artifact you control",
        :you_control,
        permanent_trigger_filter:
          {:ok, {:predicate, {:and, [:permanent, {:type, :artifact}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "an enchantment you control",
        :you_control,
        permanent_trigger_filter:
          {:ok, {:predicate, {:and, [:permanent, {:type, :enchantment}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter:
          {:ok, {:and, [:permanent, {:type, :enchantment}, {:controller, :you}]}}
      ),
      row(
        "a planeswalker you control",
        :you_control,
        permanent_trigger_filter:
          {:ok, {:predicate, {:and, [:permanent, {:type, :planeswalker}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "a creature an opponent controls",
        :opponent_controls,
        permanent_trigger_filter:
          {:ok, {:predicate, {:and, [:permanent, {:type, :creature}, {:controller, :opponent}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        choose_own_permanent: {:refuse, :slot_regex, :deliberate_exclusion},
        copy_permanent_filter:
          {:ok, {:and, [:permanent, {:type, :creature}, {:controller, :opponent}]}}
      ),
      row(
        "a permanent an opponent controls",
        :opponent_controls,
        permanent_trigger_filter: {:refuse, :slot_regex, :possible_gap},
        sac_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        choose_own_permanent: {:refuse, :slot_regex, :deliberate_exclusion},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "an artifact an opponent controls",
        :opponent_controls,
        permanent_trigger_filter: {:refuse, :slot_regex, :possible_gap},
        sac_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        choose_own_permanent: {:refuse, :slot_regex, :deliberate_exclusion},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "a land an opponent controls",
        :opponent_controls,
        permanent_trigger_filter: {:refuse, :slot_regex, :possible_gap},
        sac_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        choose_own_permanent: {:refuse, :slot_regex, :deliberate_exclusion},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "any creature on the battlefield",
        :any_battlefield,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:ok, {:and, [:permanent, {:type, :creature}]}}
      ),
      row(
        "any artifact on the battlefield",
        :any_battlefield,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:ok, {:and, [:permanent, {:type, :artifact}]}}
      ),
      row(
        "any enchantment on the battlefield",
        :any_battlefield,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:ok, {:and, [:permanent, {:type, :enchantment}]}}
      ),
      row(
        "any land on the battlefield",
        :any_battlefield,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:ok, {:and, [:permanent, {:type, :land}]}}
      ),
      row(
        "any planeswalker on the battlefield",
        :any_battlefield,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "any permanent on the battlefield",
        :any_battlefield,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "any creature you control",
        :near_miss_scope,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a creature on the battlefield",
        :near_miss_scope,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),

      # --- E. Disjunctions and near-miss conjunctions/orders ---
      row(
        "an artifact or creature you control",
        :disjunction,
        permanent_trigger_filter: {:refuse, :slot_regex, :possible_gap},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter:
          {:ok,
           {:and,
            [:permanent, {:or, [{:type, :artifact}, {:type, :creature}]}, {:controller, :you}]}}
      ),
      row(
        "any artifact or creature on the battlefield",
        :disjunction,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter:
          {:ok, {:and, [:permanent, {:or, [{:type, :artifact}, {:type, :creature}]}]}}
      ),
      row(
        "any artifact or enchantment on the battlefield",
        :disjunction,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter:
          {:ok, {:and, [:permanent, {:or, [{:type, :artifact}, {:type, :enchantment}]}]}}
      ),
      row(
        "an artifact or enchantment you control",
        :disjunction,
        permanent_trigger_filter: {:refuse, :slot_regex, :possible_gap},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "a creature or artifact you control",
        :disjunction,
        permanent_trigger_filter: {:refuse, :slot_regex, :possible_gap},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "any creature or artifact on the battlefield",
        :disjunction,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "any creature or land on the battlefield",
        :disjunction,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "an artifact or creature",
        :disjunction,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:refuse, :slot_regex, :possible_gap},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "an artifact and creature you control",
        :disjunction,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),

      # --- F. Nonland and permanent modifiers ---
      row(
        "a nonland permanent",
        :nonland_mod,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:ok, {:and, [:permanent, {:not, {:type, :land}}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "another nonland permanent",
        :nonland_mod,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:ok, {:and, [:permanent, :other, {:not, {:type, :land}}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "any nonland permanent on the battlefield",
        :nonland_mod,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:ok, {:and, [:permanent, {:not, {:type, :land}}]}}
      ),
      row(
        "a nonland permanent you control",
        :nonland_mod,
        permanent_trigger_filter: {:refuse, :slot_regex, :possible_gap},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "a basic land",
        :modifier,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:ok, {:and, [:permanent, {:supertype, :basic}, {:type, :land}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a nonbasic land",
        :modifier,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent:
          {:ok, {:and, [:permanent, {:not, {:supertype, :basic}}, {:type, :land}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a legendary creature",
        :modifier,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent:
          {:ok, {:and, [:permanent, {:supertype, :legendary}, {:type, :creature}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a legendary creature you control",
        :modifier,
        permanent_trigger_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "a tapped creature",
        :modifier,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:ok, {:and, [:permanent, :tapped, {:type, :creature}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "an untapped land",
        :modifier,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:ok, {:and, [:permanent, {:not, :tapped}, {:type, :land}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a white creature",
        :modifier,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:ok, {:and, [:permanent, {:color, :white}, {:type, :creature}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a white creature you control",
        :modifier,
        permanent_trigger_filter:
          {:ok,
           {:predicate,
            {:and, [:permanent, {:type, :creature}, {:color, :white}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "another white creature you control",
        :modifier,
        permanent_trigger_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "a white or blue creature",
        :modifier,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent:
          {:ok,
           {:and, [:permanent, {:or, [{:color, :white}, {:color, :blue}]}, {:type, :creature}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a white or white creature",
        :modifier,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_parser, :deliberate_exclusion},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a nonblack creature",
        :modifier,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent:
          {:ok, {:and, [:permanent, {:not, {:color, :black}}, {:type, :creature}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),

      # --- G. Nontoken and non-<Subtype> restrictions ---
      row(
        "another nontoken creature",
        :nontoken,
        permanent_trigger_filter:
          {:ok, {:predicate, {:and, [:other, :permanent, :nontoken, {:type, :creature}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:refuse, :slot_regex, :possible_gap},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "a nontoken creature",
        :nontoken,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:refuse, :slot_regex, :possible_gap},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a nontoken creature you control",
        :nontoken,
        permanent_trigger_filter:
          {:ok,
           {:predicate, {:and, [:permanent, :nontoken, {:type, :creature}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "another nontoken creature you control",
        :nontoken,
        permanent_trigger_filter:
          {:ok,
           {:predicate,
            {:and, [:permanent, :other, :nontoken, {:type, :creature}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "a nontoken permanent you control",
        :nontoken,
        permanent_trigger_filter:
          {:ok, {:predicate, {:and, [:permanent, :nontoken, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "a nontoken Elf you control",
        :nontoken,
        permanent_trigger_filter:
          {:ok,
           {:predicate, {:and, [:permanent, :nontoken, {:subtype, "Elf"}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "another nontoken Elf you control",
        :nontoken,
        permanent_trigger_filter:
          {:ok,
           {:predicate,
            {:and, [:other, :permanent, :nontoken, {:subtype, "Elf"}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "a non-Elf creature you control",
        :non_subtype,
        permanent_trigger_filter:
          {:ok,
           {:predicate,
            {:and,
             [:permanent, {:not, {:subtype, "Elf"}}, {:type, :creature}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "another non-Elf creature you control",
        :non_subtype,
        permanent_trigger_filter:
          {:ok,
           {:predicate,
            {:and,
             [
               :permanent,
               :other,
               {:not, {:subtype, "Elf"}},
               {:type, :creature},
               {:controller, :you}
             ]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "a nontoken, non-Elf creature you control",
        :non_subtype,
        permanent_trigger_filter:
          {:ok,
           {:predicate,
            {:and,
             [
               :permanent,
               :nontoken,
               {:not, {:subtype, "Elf"}},
               {:type, :creature},
               {:controller, :you}
             ]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "a nontoken non-Elf creature you control",
        :non_subtype,
        permanent_trigger_filter:
          {:ok,
           {:predicate,
            {:and,
             [
               :permanent,
               :nontoken,
               {:not, {:subtype, "Elf"}},
               {:type, :creature},
               {:controller, :you}
             ]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "a nontoken, creature you control",
        :non_subtype,
        permanent_trigger_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a non-Gizmo creature you control",
        :non_subtype,
        permanent_trigger_filter: {:refuse, :slot_parser, :invalid_noun, :invalid_subtype},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a non-Equipment creature you control",
        :non_subtype,
        permanent_trigger_filter:
          {:refuse, :slot_parser, :uncorrelated_subtype, :invalid_subtype},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),

      # --- H. Power and keyword qualifiers ---
      row(
        "a creature you control with power 0 or greater",
        :power_qualifier,
        permanent_trigger_filter:
          {:ok,
           {:predicate,
            {:and,
             [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, 0}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "a creature you control with power 4 or greater",
        :power_qualifier,
        permanent_trigger_filter:
          {:ok,
           {:predicate,
            {:and,
             [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, 4}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter:
          {:ok,
           {:and,
            [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, 4}]}}
      ),
      row(
        "another creature you control with power 2 or less",
        :power_qualifier,
        permanent_trigger_filter:
          {:ok,
           {:predicate,
            {:and,
             [
               :other,
               :permanent,
               {:type, :creature},
               {:controller, :you},
               {:stat_cmp, :power, :lte, 2}
             ]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "a creature you control with power two or greater",
        :power_qualifier,
        permanent_trigger_filter: {:refuse, :slot_regex, :possible_gap},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter:
          {:ok,
           {:and,
            [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, 2}]}}
      ),
      row(
        "a creature you control with power 02 or greater",
        :power_qualifier,
        permanent_trigger_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "a creature you control with power zero or greater",
        :power_qualifier,
        permanent_trigger_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_parser, :deliberate_exclusion, :invalid_pos_number}
      ),
      row(
        "a creature you control with power foo or greater",
        :power_qualifier,
        permanent_trigger_filter: {:refuse, :slot_regex, :invalid_noun},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_parser, :invalid_noun, :invalid_pos_number}
      ),
      row(
        "a creature you control with flying",
        :keyword_qualifier,
        permanent_trigger_filter:
          {:ok,
           {:predicate,
            {:and, [:permanent, {:type, :creature}, {:controller, :you}, {:keyword, :flying}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "another creature you control with first strike",
        :keyword_qualifier,
        permanent_trigger_filter:
          {:ok,
           {:predicate,
            {:and,
             [
               :other,
               :permanent,
               {:type, :creature},
               {:controller, :you},
               {:keyword, :first_strike}
             ]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "a creature you control with Flying",
        :keyword_qualifier,
        permanent_trigger_filter:
          {:ok,
           {:predicate,
            {:and, [:permanent, {:type, :creature}, {:controller, :you}, {:keyword, :flying}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a creature you control with toxic",
        :keyword_qualifier,
        permanent_trigger_filter: {:refuse, :slot_parser, :deliberate_exclusion},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a creature you control with banding",
        :keyword_qualifier,
        permanent_trigger_filter: {:refuse, :slot_regex, :invalid_noun},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),

      # --- I. Subtypes (permanent subtypes, creature types, Time Lord, invalid subtypes) ---
      row(
        "a Dragon you control",
        :subtype,
        permanent_trigger_filter:
          {:ok, {:predicate, {:and, [:permanent, {:subtype, "Dragon"}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "another Elf you control",
        :subtype,
        permanent_trigger_filter:
          {:ok,
           {:predicate, {:and, [:other, :permanent, {:subtype, "Elf"}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),
      row(
        "a Time Lord you control",
        :subtype,
        permanent_trigger_filter:
          {:ok, {:predicate, {:and, [:permanent, {:subtype, "Time Lord"}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "an Equipment you control",
        :subtype,
        permanent_trigger_filter:
          {:ok, {:predicate, {:and, [:permanent, {:subtype, "Equipment"}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "a Jace you control",
        :subtype,
        permanent_trigger_filter:
          {:ok, {:predicate, {:and, [:permanent, {:subtype, "Jace"}, {:controller, :you}]}}},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :possible_gap}
      ),
      row(
        "an Arcane you control",
        :subtype,
        permanent_trigger_filter:
          {:refuse, :slot_parser, :invalid_noun, :invalid_permanent_subtype},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "a Foo you control",
        :subtype,
        permanent_trigger_filter:
          {:refuse, :slot_parser, :invalid_noun, :invalid_permanent_subtype},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "any Ally creature on the battlefield",
        :subtype,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:ok, {:and, [:permanent, {:type, :creature}, {:subtype, "Ally"}]}}
      ),
      row(
        "any Time Lord creature on the battlefield",
        :subtype,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter:
          {:ok, {:and, [:permanent, {:type, :creature}, {:subtype, "Time Lord"}]}}
      ),
      row(
        "any Equipment creature on the battlefield",
        :subtype,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_parser, :uncorrelated_subtype}
      ),
      row(
        "any Equipment on the battlefield",
        :subtype,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:ok, {:and, [:permanent, {:subtype, "Equipment"}]}}
      ),
      row(
        "any Elf on the battlefield",
        :subtype,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:ok, {:and, [:permanent, {:subtype, "Elf"}]}}
      ),
      row(
        "any Foo on the battlefield",
        :subtype,
        permanent_trigger_filter: {:refuse, :slot_regex, :wrong_surface},
        sac_permanent_filter: {:refuse, :slot_regex, :wrong_surface},
        choose_own_permanent: {:refuse, :slot_regex, :wrong_surface},
        copy_permanent_filter: {:refuse, :slot_parser, :invalid_noun}
      ),
      row(
        "a Goblin creature",
        :subtype,
        permanent_trigger_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:refuse, :slot_regex, :possible_gap},
        copy_permanent_filter: {:refuse, :slot_regex, :wrong_surface}
      ),
      row(
        "another Elf",
        :subtype,
        permanent_trigger_filter: {:refuse, :slot_regex, :deliberate_exclusion},
        sac_permanent_filter: {:refuse, :slot_regex, :possible_gap},
        choose_own_permanent: {:refuse, :slot_regex, :possible_gap},
        copy_permanent_filter: {:refuse, :slot_regex, :deliberate_exclusion}
      ),

      # --- J. Casing and whitespace near misses ---
      row(
        "A Land",
        :casing,
        permanent_trigger_filter: {:refuse, :slot_regex, :case_mismatch},
        sac_permanent_filter:
          {:refuse_regex_only, :slot_regex, :case_mismatch,
           {:and, [:permanent, {:type, :land}, {:controller, :you}]}},
        choose_own_permanent: {:ok, {:and, [:permanent, {:type, :land}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :case_mismatch}
      ),
      row(
        "Another Creature",
        :casing,
        permanent_trigger_filter: {:refuse, :slot_regex, :case_mismatch},
        sac_permanent_filter:
          {:refuse_regex_only, :slot_regex, :case_mismatch,
           {:and, [:permanent, {:type, :creature}, :other, {:controller, :you}]}},
        choose_own_permanent: {:ok, {:and, [:permanent, :other, {:type, :creature}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :case_mismatch}
      ),
      row(
        "A Permanent",
        :casing,
        permanent_trigger_filter: {:refuse, :slot_regex, :case_mismatch},
        sac_permanent_filter: {:refuse, :slot_regex, :case_mismatch},
        choose_own_permanent: {:ok, :permanent},
        copy_permanent_filter: {:refuse, :slot_regex, :case_mismatch}
      ),
      row(
        "A Creature You Control",
        :casing,
        permanent_trigger_filter: {:refuse, :slot_regex, :case_mismatch},
        sac_permanent_filter: {:refuse, :slot_regex, :case_mismatch},
        choose_own_permanent: {:refuse, :slot_regex, :case_mismatch},
        copy_permanent_filter: {:refuse, :slot_regex, :case_mismatch}
      ),
      row(
        "A Creature An Opponent Controls",
        :casing,
        permanent_trigger_filter: {:refuse, :slot_regex, :case_mismatch},
        sac_permanent_filter: {:refuse, :slot_regex, :case_mismatch},
        choose_own_permanent: {:refuse, :slot_regex, :case_mismatch},
        copy_permanent_filter: {:refuse, :slot_regex, :case_mismatch}
      ),
      row(
        "Any Creature On The Battlefield",
        :casing,
        permanent_trigger_filter: {:refuse, :slot_regex, :case_mismatch},
        sac_permanent_filter: {:refuse, :slot_regex, :case_mismatch},
        choose_own_permanent: {:refuse, :slot_regex, :case_mismatch},
        copy_permanent_filter: {:refuse, :slot_regex, :case_mismatch}
      ),
      row(
        "a  creature",
        :whitespace,
        permanent_trigger_filter: {:refuse, :slot_regex, :whitespace_mismatch},
        sac_permanent_filter: {:refuse, :slot_regex, :whitespace_mismatch},
        choose_own_permanent:
          {:refuse_regex_only, :slot_regex, :whitespace_mismatch,
           {:and, [:permanent, {:type, :creature}]}},
        copy_permanent_filter: {:refuse, :slot_regex, :whitespace_mismatch}
      )
    ]
  end

  defp row(phrase, surface, expectations) do
    expect_map = Map.new(expectations)

    if MapSet.new(Map.keys(expect_map)) != MapSet.new(@covered_slots) do
      raise ArgumentError, "Row #{inspect(phrase)} must specify all 4 focus slots"
    end

    %{phrase: phrase, surface: surface, expect: expect_map}
  end

  setup_all do
    library = Templates.load!()

    slot_ctx = %{
      subjects: library.subjects_by_domain,
      keywords: library.keywords,
      subject_parts: library.subject_parts
    }

    compiled_by_slot =
      Map.new(@covered_slots, fn slot ->
        {:ok, pat} = Slots.compile_pattern("{v:#{slot}}", slot_ctx)
        {slot, pat.regex}
      end)

    %{library: library, slot_ctx: slot_ctx, compiled_by_slot: compiled_by_slot}
  end

  describe "1. Focus slot and template consumer discovery" do
    test "all four focus permanent slots exist, have valid samples, and match the exact 14 template consumers",
         %{library: lib} do
      all_slots = Slots.slot_types()

      for slot <- @covered_slots do
        assert slot in all_slots, "Missing focus slot :#{slot} in Slots.slot_types/0"
        sample = Slots.sample_value(slot, 0)
        assert sample != nil, "Slots.sample_value(:#{slot}, 0) returned nil"
      end

      discovered =
        for {_source, entries} <- [
              prefixes: lib.prefixes,
              abilities: lib.abilities,
              clauses: lib.clauses
            ],
            entry <- entries,
            {_slot_name, slot_type} <- Map.get(entry, :slots, []),
            slot_type in @covered_slots do
          {slot_type, entry.id}
        end
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Map.new(fn {slot, ids} -> {slot, Enum.sort(ids)} end)

      assert discovered == @expected_templates,
             "Template consumers for focus permanent slots drifted!\nExpected: #{inspect(@expected_templates)}\nGot: #{inspect(discovered)}"

      assert Enum.sum(Enum.map(discovered, fn {_, ids} -> length(ids) end)) == 14
    end
  end

  describe "2. Independent phrase-by-position direct grid" do
    test "every phrase x slot cell matches exact regex capture, parser IR, and refusal semantics",
         %{slot_ctx: slot_ctx, compiled_by_slot: compiled_by_slot} do
      rows = slot_grid_rows()
      assert length(rows) == 128

      for row <- rows, slot <- @covered_slots do
        rx = Map.fetch!(compiled_by_slot, slot)
        regex_ok? = Regex.match?(rx, row.phrase)
        parse_res = Slots.parse_value(slot, row.phrase, slot_ctx)
        expected = Map.fetch!(row.expect, slot)
        default_err = Map.fetch!(@default_error_tags, slot)

        case expected do
          {:ok, expected_ir} ->
            assert regex_ok?,
                   "Expected regex match for :#{slot} on #{inspect(row.phrase)}"

            assert parse_res == {:ok, expected_ir},
                   "Unexpected IR for :#{slot} on #{inspect(row.phrase)}\nExpected: #{inspect({:ok, expected_ir})}\nGot: #{inspect(parse_res)}"

          {:refuse_regex_only, :slot_regex, _reason, expected_direct_ir} ->
            refute regex_ok?,
                   "Expected regex refusal (regex-only) for :#{slot} on #{inspect(row.phrase)}"

            assert parse_res == {:ok, expected_direct_ir},
                   "Expected direct parse #{inspect({:ok, expected_direct_ir})} for :#{slot} on #{inspect(row.phrase)}, got #{inspect(parse_res)}"

          {:refuse, :slot_regex, _reason} ->
            refute regex_ok?,
                   "Expected regex refusal for :#{slot} on #{inspect(row.phrase)}"

            assert_error_tag(parse_res, default_err, slot, row.phrase)

          {:refuse, :slot_regex, _reason, err_tag} ->
            refute regex_ok?,
                   "Expected regex refusal for :#{slot} on #{inspect(row.phrase)}"

            assert_error_tag(parse_res, err_tag, slot, row.phrase)

          {:refuse, :slot_parser, _reason} ->
            assert regex_ok?,
                   "Expected regex capture before parser refusal for :#{slot} on #{inspect(row.phrase)}"

            assert_error_tag(parse_res, default_err, slot, row.phrase)

          {:refuse, :slot_parser, _reason, err_tag} ->
            assert regex_ok?,
                   "Expected regex capture before parser refusal for :#{slot} on #{inspect(row.phrase)}"

            assert_error_tag(parse_res, err_tag, slot, row.phrase)
        end
      end
    end
  end

  describe "3. Whitespace trimming and unrestricted-permanent vs invalid-noun invariants" do
    test "leading and trailing spaces are refused by slot regexes and trimmed by direct parse_value",
         %{slot_ctx: slot_ctx, compiled_by_slot: compiled_by_slot} do
      cases = [
        {:permanent_trigger_filter, "  a permanent you control  ",
         {:predicate, {:and, [:permanent, {:controller, :you}]}}},
        {:permanent_trigger_filter, " a creature an opponent controls ",
         {:predicate, {:and, [:permanent, {:type, :creature}, {:controller, :opponent}]}}},
        {:sac_permanent_filter, "  a land  ",
         {:and, [:permanent, {:type, :land}, {:controller, :you}]}},
        {:sac_permanent_filter, "\tanother creature\n",
         {:and, [:permanent, {:type, :creature}, :other, {:controller, :you}]}},
        {:choose_own_permanent, "  a permanent  ", :permanent},
        {:choose_own_permanent, " another creature ",
         {:and, [:permanent, :other, {:type, :creature}]}},
        {:copy_permanent_filter, "  any creature on the battlefield  ",
         {:and, [:permanent, {:type, :creature}]}},
        {:copy_permanent_filter, " a creature an opponent controls ",
         {:and, [:permanent, {:type, :creature}, {:controller, :opponent}]}}
      ]

      for {slot, raw, expected_ir} <- cases do
        rx = Map.fetch!(compiled_by_slot, slot)
        refute Regex.match?(rx, raw), "Expected :#{slot} regex to reject padded #{inspect(raw)}"
        assert {:ok, ^expected_ir} = Slots.parse_value(slot, raw, slot_ctx)
      end
    end

    test "unrestricted permanent is strictly distinguished from missing or invalid nouns", %{
      slot_ctx: slot_ctx
    } do
      # Unrestricted permanent succeeds in positions that accept it:
      assert {:ok, :permanent} = Slots.parse_value(:choose_own_permanent, "a permanent", slot_ctx)

      assert {:ok, {:and, [:permanent, :other]}} =
               Slots.parse_value(:choose_own_permanent, "another permanent", slot_ctx)

      assert {:ok, {:predicate, {:and, [:permanent, {:controller, :you}]}}} =
               Slots.parse_value(:permanent_trigger_filter, "a permanent you control", slot_ctx)

      assert {:ok, {:predicate, {:and, [:permanent, :other, {:controller, :you}]}}} =
               Slots.parse_value(
                 :permanent_trigger_filter,
                 "another permanent you control",
                 slot_ctx
               )

      # Missing or invalid nouns never silently collapse to unrestricted permanent:
      for bad <- ["", "   ", "a ", "another ", "a spell", "a card", "a foo", "another foo"] do
        assert {:error, {:invalid_choose_own_permanent, ^bad}} =
                 Slots.parse_value(:choose_own_permanent, bad, slot_ctx)

        assert {:error, {:invalid_sac_permanent_filter, ^bad}} =
                 Slots.parse_value(:sac_permanent_filter, bad, slot_ctx)
      end

      for bad <- [
            "",
            "a you control",
            "a spell you control",
            "a foo you control",
            "another foo you control",
            "a non-Elf spell you control"
          ] do
        assert {:error, {:invalid_permanent_trigger_filter, ^bad}} =
                 Slots.parse_value(:permanent_trigger_filter, bad, slot_ctx)
      end

      for bad <- [
            "",
            "any on the battlefield",
            "any spell on the battlefield",
            "any foo on the battlefield",
            "a spell you control"
          ] do
        assert {:error, {:invalid_copy_permanent_filter, ^bad}} =
                 Slots.parse_value(:copy_permanent_filter, bad, slot_ctx)
      end
    end
  end

  describe "4. Representative whole-sentence grid (including competing templates and matcher guards)" do
    test "every phrase x sentence cell has unique multiplicity, exact template IDs, and exact IR",
         %{library: lib} do
      rows = slot_grid_rows()

      # Competing prefix templates that legitimately own phrases excluded from
      # `:permanent_trigger_filter`.
      competing_enters = %{
        "another creature" =>
          {"trigger_another_creature_enters",
           {:predicate, {:and, [:other, :permanent, {:type, :creature}]}}},
        "{SELF} or another enchantment you control" =>
          {"trigger_self_or_another_enchantment_you_control_enters",
           {:predicate,
            {:or,
             [:self, {:and, [:other, :permanent, {:type, :enchantment}, {:controller, :you}]}]}}},
        "another white creature you control" =>
          {"trigger_another_color_creature_you_control_enters",
           {:predicate,
            {:and,
             [:other, :permanent, {:type, :creature}, {:color, :white}, {:controller, :you}]}}},
        "a legendary creature you control" =>
          {"trigger_legendary_permanent_you_control_enters",
           {:predicate,
            {:and,
             [:permanent, {:supertype, :legendary}, {:type, :creature}, {:controller, :you}]}}},
        "a Goblin creature" =>
          {"trigger_subtype_creature_enters",
           {:predicate, {:and, [:permanent, {:type, :creature}, {:subtype, "Goblin"}]}}},
        "another Elf" =>
          {"trigger_another_subtype_enters",
           {:predicate, {:and, [:other, :permanent, {:subtype, "Elf"}]}}}
      }

      competing_dies = %{
        "another creature" =>
          {"trigger_another_creature_dies",
           {:predicate, {:and, [:other, :permanent, {:type, :creature}]}}},
        "a creature" =>
          {"trigger_any_creature_dies", {:predicate, {:and, [:permanent, {:type, :creature}]}}}
      }

      sentences = [
        %{
          id: :trigger_enters,
          spell?: false,
          carrier: &"Whenever #{&1} enters, draw a card.",
          expected: fn row ->
            case Map.fetch(competing_enters, row.phrase) do
              {:ok, {tid, filter}} ->
                {:match, [tid, "draw_card_singular"],
                 fn ir ->
                   ir.kind == :triggered and ir.event == :enters_battlefield and
                     ir.filter == filter
                 end}

              :error ->
                case Map.fetch!(row.expect, :permanent_trigger_filter) do
                  {:ok, filter} ->
                    {:match, ["trigger_permanent_enters", "draw_card_singular"],
                     fn ir ->
                       ir.kind == :triggered and ir.event == :enters_battlefield and
                         ir.filter == filter
                     end}

                  _ ->
                    :nomatch
                end
            end
          end
        },
        %{
          id: :trigger_dies,
          spell?: false,
          carrier: &"Whenever #{&1} dies, draw a card.",
          expected: fn row ->
            case Map.fetch(competing_dies, row.phrase) do
              {:ok, {tid, filter}} ->
                {:match, [tid, "draw_card_singular"],
                 fn ir -> ir.kind == :triggered and ir.event == :dies and ir.filter == filter end}

              :error ->
                case Map.fetch!(row.expect, :permanent_trigger_filter) do
                  {:ok, filter} ->
                    {:match, ["trigger_permanent_dies", "draw_card_singular"],
                     fn ir ->
                       ir.kind == :triggered and ir.event == :dies and ir.filter == filter
                     end}

                  _ ->
                    :nomatch
                end
            end
          end
        },
        %{
          id: :trigger_attacks,
          spell?: false,
          carrier: &"Whenever #{&1} attacks, draw a card.",
          expected: fn row ->
            case Map.fetch!(row.expect, :permanent_trigger_filter) do
              {:ok, filter} ->
                {:match, ["trigger_permanent_attacks", "draw_card_singular"],
                 fn ir ->
                   ir.kind == :triggered and ir.event == :attacks and ir.filter == filter
                 end}

              _ ->
                :nomatch
            end
          end
        },
        %{
          id: :trigger_when_enters,
          spell?: false,
          carrier: &"When #{&1} enters, draw a card.",
          expected: fn row ->
            case Map.fetch!(row.expect, :permanent_trigger_filter) do
              {:ok, filter} ->
                {:match, ["trigger_when_permanent_enters", "draw_card_singular"],
                 fn ir ->
                   ir.kind == :triggered and ir.event == :enters_battlefield and
                     ir.filter == filter
                 end}

              _ ->
                :nomatch
            end
          end
        },
        %{
          id: :trigger_counters_put,
          spell?: false,
          carrier: &"Whenever one or more +1/+1 counters are put on #{&1}, draw a card.",
          expected: fn row ->
            case Map.fetch!(row.expect, :permanent_trigger_filter) do
              {:ok, filter} ->
                {:match, ["trigger_counters_put_on_other", "draw_card_singular"],
                 fn ir ->
                   ir.kind == :triggered and ir.event == :counters_put and ir.filter == filter
                 end}

              _ ->
                :nomatch
            end
          end
        },
        %{
          id: :trigger_combat_damage_player,
          spell?: false,
          carrier: &"Whenever #{&1} deals combat damage to a player, draw a card.",
          expected: fn row ->
            case Map.fetch!(row.expect, :permanent_trigger_filter) do
              {:ok, filter} ->
                {:match, ["trigger_permanent_combat_damage_player", "draw_card_singular"],
                 fn ir ->
                   ir.kind == :triggered and ir.event == {:damage, {:combat, :player}} and
                     ir.filter == filter
                 end}

              _ ->
                :nomatch
            end
          end
        },
        %{
          id: :sac_when_you_do_perm,
          spell?: false,
          carrier: &"When {SELF} enters, you may sacrifice #{&1}. When you do, draw a card.",
          expected: fn row ->
            case Map.fetch!(row.expect, :sac_permanent_filter) do
              {:ok, pred} ->
                {:match, ["trigger_self_enters", "may_sacrifice_when_you_do"],
                 fn ir ->
                   ir.effect ==
                     {:may_pay_cost, :controller, [{:sacrifice, pred, 1}],
                      %{
                        if_paid:
                          {:queue_reflexive_trigger,
                           %{
                             text: "draw a card.",
                             effect: {:draw_cards, :controller, 1},
                             targets: []
                           }},
                        if_not_paid: nil
                      }}
                 end}

              _ ->
                :nomatch
            end
          end
        },
        %{
          id: :sac_if_you_do_perm,
          spell?: false,
          carrier: &"When {SELF} enters, you may sacrifice #{&1}. If you do, draw a card.",
          expected: fn row ->
            # Matcher.parse_may_sacrifice_header/2 calls Slots.parse_value(:sac_permanent_filter, ...)
            # directly, bypassing slot_regex_fragment — so case-folded "A Land" / "Another Creature"
            # match here even though sac_when_you_do_perm refuses them at :slot_regex.
            case Map.fetch!(row.expect, :sac_permanent_filter) do
              {:ok, pred} ->
                {:match, ["trigger_self_enters", "may_sacrifice", "draw_card_singular"],
                 fn ir ->
                   ir.effect ==
                     {:may_pay_cost, :controller, [{:sacrifice, pred, 1}],
                      %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}}
                 end}

              {:refuse_regex_only, :slot_regex, :case_mismatch, pred} ->
                {:match, ["trigger_self_enters", "may_sacrifice", "draw_card_singular"],
                 fn ir ->
                   ir.effect ==
                     {:may_pay_cost, :controller, [{:sacrifice, pred, 1}],
                      %{if_paid: {:draw_cards, :controller, 1}, if_not_paid: nil}}
                 end}

              _ ->
                :nomatch
            end
          end
        },
        %{
          id: :return_own_perm,
          spell?: false,
          carrier: &"When {SELF} enters, return #{&1} you control to its owner's hand.",
          expected: fn row ->
            case Map.fetch!(row.expect, :choose_own_permanent) do
              {:ok, pred} ->
                {:match, ["trigger_self_enters", "return_own_permanent_to_hand"],
                 fn ir ->
                   ir.effect ==
                     {:choose_and_move, :controller, :battlefield, pred, :hand,
                      %{max: 1, min: 1, prompt_reason: :return}}
                 end}

              _ ->
                :nomatch
            end
          end
        },
        %{
          id: :return_own_spell,
          spell?: true,
          carrier: &"Return #{&1} you control to its owner's hand.",
          expected: fn row ->
            # Matcher.check_static_other_slot rejects :other in :choose_own_permanent on spells.
            case Map.fetch!(row.expect, :choose_own_permanent) do
              {:ok, pred} ->
                if contains_other?(pred) do
                  :nomatch
                else
                  {:match, ["return_own_permanent_to_hand"],
                   fn ir ->
                     ir.kind == :spell and
                       ir.effect ==
                         {:choose_and_move, :controller, :battlefield, pred, :hand,
                          %{max: 1, min: 1, prompt_reason: :return}}
                   end}
                end

              _ ->
                :nomatch
            end
          end
        },
        %{
          id: :player_returns_own_target,
          spell?: false,
          carrier:
            &"When {SELF} enters, target player returns #{&1} they control to its owner's hand.",
          expected: fn row ->
            # Matcher.check_static_other_slot rejects :other in :choose_own_permanent when
            # prior targets exist ("target player").
            case Map.fetch!(row.expect, :choose_own_permanent) do
              {:ok, pred} ->
                if contains_other?(pred) do
                  :nomatch
                else
                  {:match, ["trigger_self_enters", "player_returns_own_permanent_to_hand"],
                   fn ir ->
                     ir.effect ==
                       {:choose_and_move, {:slot, :t1}, :battlefield, pred, :hand,
                        %{max: 1, min: 1, prompt_reason: :return}}
                   end}
                end

              _ ->
                :nomatch
            end
          end
        },
        %{
          id: :as_enters_return_counter,
          spell?: false,
          carrier:
            &"As {SELF} enters, you may return #{&1} you control to its owner's hand. If you do, {SELF} enters with a +1/+1 counter on it.",
          expected: fn row ->
            case Map.fetch!(row.expect, :choose_own_permanent) do
              {:ok, pred} ->
                {:match, ["as_enters_return_perm_with_counter"],
                 fn ir ->
                   ir.kind == :replacement and
                     ir.replace_with ==
                       {:optional, {:return, pred}, [{:counters, "+1/+1", 1}], []}
                 end}

              _ ->
                :nomatch
            end
          end
        },
        %{
          id: :enter_as_copy,
          spell?: false,
          carrier: &"You may have {SELF} enter as a copy of #{&1}.",
          expected: fn row ->
            case Map.fetch!(row.expect, :copy_permanent_filter) do
              {:ok, pred} ->
                {:match, ["enter_as_copy"],
                 fn ir ->
                   ir.kind == :replacement and ir.replace_with == {:enter_as_copy, pred, %{}, nil}
                 end}

              _ ->
                :nomatch
            end
          end
        }
      ]

      assert length(sentences) == 13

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
                   "IR mismatch for #{s.id} with #{inspect(row.phrase)}: #{inspect(ir)}"
        end
      end
    end
  end

  describe "5. Remaining consumers and two-trace regression checks" do
    test "remaining focus templates match uniquely with exact IR", %{library: lib} do
      cases = [
        {"Whenever a creature you control deals combat damage during your turn, draw a card.",
         false, ["trigger_permanent_deals_combat_damage_during", "draw_card_singular"],
         fn ir ->
           ir.filter ==
             {:predicate, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}} and
             ir.during == :your_turn
         end},
        {"When {SELF} enters, each opponent returns another creature they control to its owner's hand.",
         false, ["trigger_self_enters", "player_returns_own_permanent_to_hand"],
         fn ir ->
           ir.effect ==
             {:choose_and_move, :each_opponent, :battlefield,
              {:and, [:permanent, :other, {:type, :creature}]}, :hand,
              %{max: 1, min: 1, prompt_reason: :return}}
         end},
        {"You may have {SELF} enter as a copy of any artifact or creature on the battlefield, except it's an artifact in addition to its other types.",
         false, ["enter_as_copy_except"],
         fn ir ->
           match?(
             {:enter_as_copy,
              {:and, [:permanent, {:or, [{:type, :artifact}, {:type, :creature}]}]},
              %{add_types: [:artifact]}, nil},
             ir.replace_with
           )
         end},
        {"If you attacked this turn, you may have {SELF} enter as a copy of a creature an opponent controls.",
         false, ["if_enter_as_copy"],
         fn ir ->
           ir.replace_with ==
             {:enter_as_copy, {:and, [:permanent, {:type, :creature}, {:controller, :opponent}]},
              %{}, {:attacked_this_turn, :controller}}
         end},
        {"When {SELF} enters, you may sacrifice another creature. If you do, put a +1/+1 counter on {SELF} and exile the top card of your library. You may play that card this turn.",
         false, ["trigger_self_enters", "may_sacrifice_other_creature_counter_exile_play"],
         fn ir ->
           match?(
             {:may_pay_cost, :controller,
              [
                {:sacrifice,
                 {:and, [:other, :permanent, {:type, :creature}, {:controller, :you}]}, 1}
              ], %{if_not_paid: nil}},
             ir.effect
           )
         end}
      ]

      for {text, spell?, expected_tids, ir_check} <- cases do
        norm = %Normalizer.NormalizedAbility{line: 1, text: text, raw: text, bullets: nil}
        assert [{ir, meta}] = Matcher.all_matches(lib, norm, spell_card?: spell?)
        assert meta.template_ids == expected_tids
        assert ir_check.(ir), "Unexpected IR for #{inspect(text)}: #{inspect(ir)}"
      end
    end

    test "side-by-side trace: 'another creature' vs 'a creature an opponent controls' across all 4 positions",
         %{slot_ctx: slot_ctx} do
      # "another creature":
      # - :sac_permanent_filter adds implicit {:controller, :you} and places :other after type
      assert {:ok, {:and, [:permanent, {:type, :creature}, :other, {:controller, :you}]}} =
               Slots.parse_value(:sac_permanent_filter, "another creature", slot_ctx)

      # - :choose_own_permanent omits controller (supplied by template + choose_and_move / entry_offer)
      #   and places :other before type
      assert {:ok, {:and, [:permanent, :other, {:type, :creature}]}} =
               Slots.parse_value(:choose_own_permanent, "another creature", slot_ctx)

      # - :permanent_trigger_filter refuses bare "another creature" (dedicated prefixes own enters/dies)
      assert {:error, {:invalid_permanent_trigger_filter, "another creature"}} =
               Slots.parse_value(:permanent_trigger_filter, "another creature", slot_ctx)

      # - :copy_permanent_filter refuses "another creature" (Replacements excludes entering_oid)
      assert {:error, {:invalid_copy_permanent_filter, "another creature"}} =
               Slots.parse_value(:copy_permanent_filter, "another creature", slot_ctx)

      # "a creature an opponent controls":
      # - :permanent_trigger_filter accepts and wraps in {:predicate, ...}
      assert {:ok,
              {:predicate, {:and, [:permanent, {:type, :creature}, {:controller, :opponent}]}}} =
               Slots.parse_value(
                 :permanent_trigger_filter,
                 "a creature an opponent controls",
                 slot_ctx
               )

      # - :copy_permanent_filter accepts without {:predicate, ...} wrapper
      assert {:ok, {:and, [:permanent, {:type, :creature}, {:controller, :opponent}]}} =
               Slots.parse_value(
                 :copy_permanent_filter,
                 "a creature an opponent controls",
                 slot_ctx
               )

      # - :sac_permanent_filter refuses (CR 701.17a: can only sacrifice permanents you control)
      assert {:error, {:invalid_sac_permanent_filter, "a creature an opponent controls"}} =
               Slots.parse_value(
                 :sac_permanent_filter,
                 "a creature an opponent controls",
                 slot_ctx
               )

      # - :choose_own_permanent refuses (surrounding template owns "you/they control")
      assert {:error, {:invalid_choose_own_permanent, "a creature an opponent controls"}} =
               Slots.parse_value(
                 :choose_own_permanent,
                 "a creature an opponent controls",
                 slot_ctx
               )
    end
  end

  # --- Helpers ---

  defp assert_error_tag({:error, tuple}, expected_tag, slot, phrase) when is_tuple(tuple) do
    actual_tag = elem(tuple, 0)

    assert actual_tag == expected_tag,
           "Expected error tag #{inspect(expected_tag)} for :#{slot} on #{inspect(phrase)}, got #{inspect({:error, tuple})}"
  end

  defp assert_error_tag(other, expected_tag, slot, phrase) do
    flunk(
      "Expected error #{inspect(expected_tag)} for :#{slot} on #{inspect(phrase)}, got #{inspect(other)}"
    )
  end

  defp contains_other?(:other), do: true
  defp contains_other?({:and, list}) when is_list(list), do: Enum.any?(list, &contains_other?/1)
  defp contains_other?({:or, list}) when is_list(list), do: Enum.any?(list, &contains_other?/1)
  defp contains_other?({:not, inner}), do: contains_other?(inner)
  defp contains_other?(_), do: false
end
